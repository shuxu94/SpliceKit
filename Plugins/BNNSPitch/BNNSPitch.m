// Trial's WrappedNeuralPitchTrackerRT calls RTPT when legacy BNNS is absent.
// Use the matching RTPTM graph through that typed boundary. Never advertise
// general BNNS availability to the unrelated Mil2BNNSModel streaming backend.
#import "SpliceKitPluginAPI.h"
#import "SpliceKitBNNS.h"
#import <Accelerate/Accelerate.h>
#import <CoreML/CoreML.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <stdatomic.h>

@protocol PitchModel
- (instancetype)initWithConfiguration:(MLModelConfiguration *)configuration error:(NSError **)error;
- (id)predictionFromFeatures:(id)features options:(MLPredictionOptions *)options error:(NSError **)error;
@end
@protocol PitchInput
- (instancetype)initWithInput_1:(MLMultiArray *)input;
- (MLMultiArray *)input_1;
@end
@protocol PitchOutput
- (instancetype)initWithIdentity:(MLMultiArray *)output;
@end

typedef id (*Prediction)(id, SEL, id, MLPredictionOptions *, NSError **);
static Prediction original;
static Class inputClass, outputClass;
static atomic_ulong predictions, fallbacks;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;

// A single process-lifetime graph and workspace. Concurrent calls stay on
// FCP's original path instead of waiting for another audio stream.
static NSData *storage;
static bnns_graph_context_t context;
static char *workspace;
static size_t workspaceSize;

static BOOL execute(float *input, float *output) {
    bnns_graph_argument_t args[] = {
        {.data_ptr = output, .data_ptr_size = 360 * sizeof(float)},
        {.data_ptr = input, .data_ptr_size = 1024 * sizeof(float)}
    };
    if (!os_unfair_lock_trylock(&lock)) return NO;
    int rc = BNNSGraphContextExecute(context, NULL, 2, args, workspaceSize, workspace);
    os_unfair_lock_unlock(&lock);
    if (rc) return NO;
    for (int i = 0; i < 360; i++) if (!isfinite(output[i])) return NO;
    return YES;
}

static id predict(id self, SEL cmd, id<PitchInput> features, MLPredictionOptions *options,
                  NSError **error) {
    MLMultiArray *input = object_getClass(features) == inputClass ? features.input_1 : nil;
    MLMultiArray *output = options.outputBackings[@"Identity"];
    if (input && [output isKindOfClass:MLMultiArray.class] &&
        input.dataType == MLMultiArrayDataTypeFloat32 && output.dataType == MLMultiArrayDataTypeFloat32 &&
        input.count == 1024 && input.shape.count == 3 && input.shape.lastObject.integerValue == 1024 &&
        output.count == 360 && output.shape.count == 1 &&
        input.strides.lastObject.integerValue == 1 && output.strides.lastObject.integerValue == 1 &&
        input.dataPointer && output.dataPointer) {
        float scores[360];
        if (execute(input.dataPointer, scores)) {
            id result = [(id<PitchOutput>)[outputClass alloc] initWithIdentity:output];
            if (result) {
                memcpy(output.dataPointer, scores, sizeof(scores));
                atomic_fetch_add(&predictions, 1);
                return result;
            }
        }
    }
    atomic_fetch_add(&fallbacks, 1);
    return original(self, cmd, features, options, error);
}

@interface SKBNNSPitchBridge : NSObject
@end

@implementation SKBNNSPitchBridge
+ (NSDictionary *)status {
    return @{@"installed": @(original != NULL), @"predictions": @(atomic_load(&predictions)),
             @"fallbacks": @(atomic_load(&fallbacks))};
}

// Exercise the same generated Core ML wrapper used by FCP, without a timeline.
+ (NSDictionary *)checkPrediction {
    if (!original) return [self status];
    NSError *error = nil;
    MLModelConfiguration *config = [MLModelConfiguration new];
    config.computeUnits = MLComputeUnitsCPUOnly;
    id<PitchModel> model = [(id<PitchModel>)[NSClassFromString(@"RTPT") alloc]
                             initWithConfiguration:config error:&error];
    MLMultiArray *input = [[MLMultiArray alloc] initWithShape:@[@1,@1,@1024]
        dataType:MLMultiArrayDataTypeFloat32 error:&error];
    MLMultiArray *output = [[MLMultiArray alloc] initWithShape:@[@360]
        dataType:MLMultiArrayDataTypeFloat32 error:&error];
    if (!input || !output || !model) return @{@"error": error.localizedDescription ?: @"Model unavailable"};
    float *wave = input.dataPointer;
    for (int i = 0; i < 1024; i++) wave[i] = sin(2 * M_PI * 440 * i / 16000);
    MLPredictionOptions *options = [MLPredictionOptions new];
    options.outputBackings = @{@"Identity": output};
    id features = [(id<PitchInput>)[inputClass alloc] initWithInput_1:input];
    unsigned long before = atomic_load(&predictions);
    id result = [model predictionFromFeatures:features options:options error:&error];
    if (!result || atomic_load(&predictions) == before) return @{@"error": @"Prediction did not use BNNS"};
    float *scores = output.dataPointer;
    int peak = 0;
    for (int i = 1; i < 360; i++) if (scores[i] > scores[peak]) peak = i;
    return @{@"peak": @(peak), @"score": @(scores[peak]), @"passed": @(peak == 225 && scores[peak] > 0.8f)};
}

+ (BOOL)prepare:(NSURL *)model {
    storage = SpliceKit_compileBNNSGraph(model);
    if (!storage) return NO;
    bnns_graph_t graph = {(void *)storage.bytes, storage.length};
    if (BNNSGraphGetArgumentCount(graph, NULL) != 2 ||
        BNNSGraphGetArgumentPosition(graph, NULL, "Identity") != 0 ||
        BNNSGraphGetArgumentPosition(graph, NULL, "input_1") != 1) return NO;
    context = BNNSGraphContextMake(graph);
    if (!context.data) return NO;
    workspaceSize = BNNSGraphContextGetWorkspaceSize(context, NULL);
    if (workspaceSize && posix_memalign((void **)&workspace, getpagesize(), workspaceSize)) return NO;
    // Warm the graph and check a known 440 Hz input before changing dispatch.
    float wave[1024], scores[360];
    for (int i = 0; i < 1024; i++) wave[i] = sin(2 * M_PI * 440 * i / 16000);
    if (!execute(wave, scores)) return NO;
    for (int i = 0; i < 360; i++) if (scores[i] > scores[225]) return NO;
    return scores[225] > 0.8f;
}

+ (NSDictionary *)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class rtpt = NSClassFromString(@"RTPT");
        if (!rtpt || dlsym(RTLD_DEFAULT, "BNNSGraphGetSize")) return;
        NSBundle *framework = [NSBundle bundleForClass:rtpt];
        NSString *suffix = @"/Contents/Frameworks/EDEL.framework/Versions/A/Frameworks/MAMachineLearning.framework";
        NSString *path = framework.bundlePath;
        if (![path hasSuffix:suffix]) return;
        NSBundle *app = [NSBundle bundleWithPath:[path substringToIndex:path.length - suffix.length]];
        if (![app.bundleIdentifier isEqual:@"com.apple.FinalCutTrial"] ||
            ![app.infoDictionary[@"CFBundleVersion"] isEqual:@"440108"]) return;
        inputClass = NSClassFromString(@"RTPTInput");
        outputClass = NSClassFromString(@"RTPTOutput");
        SEL selector = NSSelectorFromString(@"predictionFromFeatures:options:error:");
        Method method = class_getInstanceMethod(rtpt, selector);
        if (!method || strcmp(method_getTypeEncoding(method), "@40@0:8@16@24^@32") ||
            ![inputClass instancesRespondToSelector:@selector(input_1)] ||
            ![outputClass instancesRespondToSelector:@selector(initWithIdentity:)]) return;
        NSURL *model = [framework URLForResource:@"RTPTM" withExtension:@"mlmodelc"];
        if (!model || ![self prepare:model]) {
            if (context.data) BNNSGraphContextDestroy(context);
            free(workspace);
            storage = nil;
            return;
        }
        // The method outlives the plugin loader's handle, including on reload.
        Dl_info info;
        if (!dladdr((void *)predict, &info) ||
            !dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LOCAL | RTLD_NOW)) return;
        original = (Prediction)method_getImplementation(method);
        method_setImplementation(method, (IMP)predict);
    });
    return [self status];
}
@end

__attribute__((visibility("default")))
void SpliceKitPlugin_init(SpliceKitPluginAPI *api) {
    if (api->apiVersion != 1) return;
    api->log(@"[BNNSPitch] %@", [SKBNNSPitchBridge install]);
}
