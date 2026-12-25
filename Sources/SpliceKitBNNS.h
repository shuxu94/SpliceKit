#import <Foundation/Foundation.h>

// The modern graph owns its bytes and exact length together. Keep the data
// alive for as long as any BNNS call is using its bytes.
NSData * _Nullable SpliceKit_compileBNNSGraph(NSURL * _Nonnull modelURL);
NSDictionary * _Nonnull SpliceKit_bnnsGraphSize(NSURL * _Nonnull appURL, NSDictionary * _Nonnull params);
