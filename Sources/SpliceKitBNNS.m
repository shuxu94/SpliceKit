#import "SpliceKitBNNS.h"
#import <Accelerate/Accelerate.h>

NSData *SpliceKit_compileBNNSGraph(NSURL *modelURL) {
    if (@available(macOS 15.0, *)) {
        if (!modelURL.isFileURL || !modelURL.fileSystemRepresentation) return nil;
        // The SDK links this to BNNSGraphCompileFromFile_v2. Default output
        // is malloc-backed, so NSData can take ownership without copying.
        bnns_graph_t graph = BNNSGraphCompileFromFile(modelURL.fileSystemRepresentation,
                                                     NULL, (bnns_graph_compile_options_t){0});
        if (!graph.data || !graph.size) {
            free(graph.data);
            return nil;
        }
        return [NSData dataWithBytesNoCopy:graph.data length:graph.size freeWhenDone:YES];
    }
    return nil;
}

NSDictionary *SpliceKit_bnnsGraphSize(NSURL *appURL, NSDictionary *params) {
    NSString *model = params[@"model"];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    if (![model isKindOfClass:NSString.class] || !model.length ||
        [model rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) {
        return @{@"error": @"Expected a bundled model name without a path or extension."};
    }
    if (@available(macOS 15.0, *)) {
        NSURL *resources = [appURL URLByAppendingPathComponent:
            @"Contents/Frameworks/EDEL.framework/Versions/A/Frameworks/"
            @"MAMachineLearning.framework/Versions/A/Resources" isDirectory:YES];
        NSURL *url = [resources URLByAppendingPathComponent:[model stringByAppendingPathExtension:@"mlmodelc"]];
        if (![url checkResourceIsReachableAndReturnError:nil]) {
            return @{@"error": @"Model not found in MAMachineLearning.framework."};
        }
        NSData *graph = SpliceKit_compileBNNSGraph(url);
        if (!graph) return @{@"error": @"BNNS could not compile the bundled model."};
        return @{@"model": model, @"sizeBytes": @(graph.length)};
    }
    return @{@"error": @"BNNS graph compilation requires macOS 15 or later."};
}
