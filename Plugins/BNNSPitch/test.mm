// Run the actual FCP C++ tracker in an isolated process before and after loading the plugin.
#import <Foundation/Foundation.h>
#import "SpliceKitPluginAPI.h"
#import <CoreML/CoreML.h>
#include <algorithm>
#include <array>
#include <vector>
#include <dlfcn.h>
#include <cassert>
#include <cmath>

@protocol TestModel
- (instancetype)initWithConfiguration:(MLModelConfiguration *)configuration error:(NSError **)error;
- (instancetype)initWithInput_1:(MLMultiArray *)input;
- (id)predictionFromFeatures:(id)input options:(MLPredictionOptions *)options error:(NSError **)error;
@end

@protocol Bridge
+ (NSDictionary *)install;
+ (NSDictionary *)status;
+ (NSDictionary *)checkPrediction;
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 3);
        void *handle = dlopen(argv[1], RTLD_NOW);
        if (!handle) { puts(dlerror()); return 1; }
        auto ctor = (void(*)(void*))dlsym(handle, "_ZN27WrappedNeuralPitchTrackerRTC1Ev");
        auto dtor = (void(*)(void*))dlsym(handle, "_ZN27WrappedNeuralPitchTrackerRTD1Ev");
        auto predict = (void(*)(void*, const float*, std::vector<float>&))dlsym(handle,
            "_ZN27WrappedNeuralPitchTrackerRT7PredictEPKfRNSt3__16vectorIfNS2_9allocatorIfEEEE");
        assert(ctor && dtor && predict);
        alignas(16) unsigned char tracker[256] = {};
        ctor(tracker);
        auto evaluate = [&](int hz) {
            float input[1024];
            for (int i = 0; i < 1024; i++) input[i] = sin(i * hz * 2 * M_PI / 16000);
            std::vector<float> scores(360);
            predict(tracker, input, scores);
            return scores;
        };
        std::array<int, 5> frequencies = {0, 110, 220, 440, 880};
        std::vector<std::vector<float>> baseline;
        for (int hz : frequencies) baseline.push_back(evaluate(hz));
        void *plugin = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
        if (!plugin) { puts(dlerror()); return 1; }
        auto init = (SpliceKitPluginInitFunc)dlsym(plugin, "SpliceKitPlugin_init");
        assert(init);
        SpliceKitPluginAPI api = {};
        api.apiVersion = 1;
        api.log = NSLog;
        init(&api);
        dlclose(plugin);
        Class<Bridge> bridge = NSClassFromString(@"SKBNNSPitchBridge");
        NSDictionary *status = [bridge status];
        NSLog(@"%@", status);
        assert([status[@"installed"] boolValue]);
        for (int index = 0; index < frequencies.size(); ++index) {
            const auto &before = baseline[index];
            auto after = evaluate(frequencies[index]);
            float delta = 0;
            for (int i = 0; i < 360; ++i) {
                assert(std::isfinite(after[i]));
                delta = std::max(delta, std::abs(after[i] - before[i]));
            }
            auto peak = std::max_element(after.begin(), after.end()) - after.begin();
            printf("%d Hz peak %ld max delta %.5f\n", frequencies[index], peak, delta);
            assert(peak == std::max_element(before.begin(), before.end()) - before.begin());
            assert(delta < 0.05);
        }
        status = [bridge status];
        NSLog(@"%@", status);
        assert([status[@"predictions"] intValue] == frequencies.size());
        NSDictionary *check = [bridge checkPrediction];
        NSLog(@"%@", check);
        assert([check[@"passed"] boolValue]);
        // Missing output backings must preserve the Core ML implementation.
        MLModelConfiguration *config = [MLModelConfiguration new];
        config.computeUnits = MLComputeUnitsCPUOnly;
        id<TestModel> model = [(id<TestModel>)[NSClassFromString(@"RTPT") alloc]
                               initWithConfiguration:config error:nullptr];
        MLMultiArray *samples = [[MLMultiArray alloc] initWithShape:@[@1,@1,@1024]
            dataType:MLMultiArrayDataTypeFloat32 error:nullptr];
        memset(samples.dataPointer, 0, 1024 * sizeof(float));
        id features = [(id<TestModel>)[NSClassFromString(@"RTPTInput") alloc] initWithInput_1:samples];
        id result = [model predictionFromFeatures:features options:[MLPredictionOptions new] error:nullptr];
        assert([[result valueForKey:@"Identity"] count] == 360);
        assert([[bridge status][@"fallbacks"] intValue] == 1);
        dtor(tracker);
    }
}
