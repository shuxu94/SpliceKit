// clang -fobjc-arc -I Sources -framework Foundation -framework Accelerate \
//   Sources/SpliceKitBNNS.m tests/bnns_graph_bridge.m -o build/test-bnns && build/test-bnns
#import "SpliceKitBNNS.h"
#import <Accelerate/Accelerate.h>
#import <assert.h>

int main(void) {
    @autoreleasepool {
        NSURL *app = [NSURL fileURLWithPath:@"/Applications/Final Cut Pro Trial.app"];
        for (id bad in @[@"", NSNull.null, @"../PT", @"/tmp/model", @"PT.mlmodelc", @"NoSuchModel"]) {
            NSDictionary *response = SpliceKit_bnnsGraphSize(app, @{@"model": bad});
            assert(response[@"error"] && !response[@"sizeBytes"]);
        }
        if (@available(macOS 15.0, *)) {
            NSURL *models = [app URLByAppendingPathComponent:
                @"Contents/Frameworks/EDEL.framework/Versions/A/Frameworks/"
                @"MAMachineLearning.framework/Versions/A/Resources"];
            if (![models checkResourceIsReachableAndReturnError:nil]) {
                puts("Skipped model comparison (Trial framework unavailable)");
                return 0;
            }
            NSUInteger successes = 0;
            for (NSString *name in @[@"RTPT", @"PT", @"RTPTM", @"DownbeatTrackerCondMPS"]) {
                NSURL *url = [models URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"mlmodelc"]];
                bnns_graph_t expected = BNNSGraphCompileFromFile(url.fileSystemRepresentation,
                                                               NULL, (bnns_graph_compile_options_t){0});
                NSDictionary *result = SpliceKit_bnnsGraphSize(app, @{@"model": name});
                NSLog(@"%@ %@", name, result);
                if (expected.data && expected.size) {
                    assert([result[@"sizeBytes"] unsignedLongLongValue] == expected.size);
                    successes++;
                } else {
                    assert(result[@"error"] && !result[@"sizeBytes"]);
                }
                free(expected.data);
            }
            assert(successes > 0);
        }
    }
}
