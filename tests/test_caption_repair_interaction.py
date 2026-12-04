"""Exercise production repair gating and retries with instrumented FCP modules."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

from test_caption_control_restore import _function

ROOT = Path(__file__).resolve().parents[1]
CAPTION = (ROOT / 'Sources/SpliceKitCaptionPanel.m').read_text()
SERVER = (ROOT / 'Sources/SpliceKitServer.m').read_text()


def harness():
    guards = '\n'.join((
        _function(SERVER, 'BOOL SpliceKit_timelineIsSkimming'),
        _function(CAPTION, 'static BOOL SpliceKitCaption_moduleTreeHasBoundMotionInspector'),
        _function(CAPTION, 'static BOOL SpliceKitCaption_repairInteractionUnsafe'),
    ))
    methods = '\n'.join(_function(CAPTION, name) for name in (
        '- (void)scheduleDeferredCaptionRepair',
        '- (void)repairPersistedCaptionsOnCurrentSequenceIfNeeded',
    ))
    return r'''
#import <Foundation/Foundation.h>
#import <objc/message.h>
typedef double CFTimeInterval;
static double now = 100;
static double TestTime(void) { return now; }
#define CACurrentMediaTime TestTime
#define CFAbsoluteTimeGetCurrent TestTime
static BOOL sMixerSkimmingLatched;
static double sMixerLastSkimUpdateTime, sMixerLastSkimEndTime;
static NSMutableArray *callbacks;
static void TestAfter(dispatch_time_t time, dispatch_queue_t queue, dispatch_block_t block) {
    [callbacks addObject:[block copy]];
}
#define dispatch_after TestAfter
void SpliceKit_log(NSString *format, ...) {}
static void Check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "%s\n", message.UTF8String); exit(1); }
}
@interface FakeModule : NSObject
@property (weak) id supermodule;
@property NSArray *submodules;
@property BOOL isToolSkimming, isPlaying, rejectQueries;
@end
@implementation FakeModule
- (BOOL)isPlaying {
    if (self.rejectQueries) [NSException raise:@"NotReady" format:@"Restoring"];
    return _isPlaying;
}
@end
@interface FFMotionInspector : FakeModule
@property id motionEffect;
@property id motionEffects;
@end
@implementation FFMotionInspector
@end
@interface FakePanel : NSObject
@property BOOL isVisible;
@end
@implementation FakePanel
@end
@interface SpliceKitCaptionStyle : NSObject
+ (id)fromDictionary:(id)dict;
@end
@implementation SpliceKitCaptionStyle
+ (id)fromDictionary:(id)dict { return [self new]; }
@end
static FakeModule *timeline;
static NSString *sequence = @"A", *writtenText;
static NSUInteger textWrites, positionWrites, titleReads;
static id SpliceKit_getActiveTimelineModule(void) { return timeline; }
static id SpliceKitCaption_currentSequence(void) { return sequence; }
static void SpliceKit_executeOnMainThread(dispatch_block_t block) { block(); }
static NSDictionary *SpliceKit_loadSequenceState(id seq) {
    return @{@"sequenceIdentity": @{@"cacheKey": seq}, @"captions": @{
        @"generatedRuntimeEntries": @[@{@"text": seq}], @"generatedStyle": @{}}};
}
static NSArray *SpliceKitCaption_collectTitlesForPersistedStorylines(id seq) {
    titleReads++;
    return @[seq];
}
static BOOL SpliceKitCaption_generatorTextFieldsLoaded(id title) { return YES; }
static NSAttributedString *SpliceKitCaption_makeGeneratorAttributedString(NSString *text, id style) {
    return [[NSAttributedString alloc] initWithString:text];
}
static NSAttributedString *SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(
    NSArray *words, NSUInteger index, id style) { return nil; }
static BOOL SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(id title, NSAttributedString *attr) {
    textWrites++;
    writtenText = attr.string;
    return YES;
}
static BOOL SpliceKitCaption_applyGeneratorPositionYOffset(id title, CGFloat offset, BOOL notify) {
    positionWrites++;
    return YES;
}
''' + guards + r'''
@interface CaptionRepairHarness : NSObject
@property FakePanel *panel;
@property BOOL generationInFlight, transcriptionInFlight;
@property NSString *lastHealedSequenceKey, *lastHeadlessRestoredSequenceKey;
@property NSUInteger automaticRestoreGeneration;
@property NSNumber *deferredRepairGeneration;
@property CFTimeInterval lastUnsafeRepairTime;
- (void)scheduleDeferredCaptionRepair;
- (void)repairPersistedCaptionsOnCurrentSequenceIfNeeded;
@end
@implementation CaptionRepairHarness
- (CGFloat)yOffsetForStyle:(id)style { return -236; }
''' + methods + r'''
@end
static void RunNext(void) {
    Check(callbacks.count > 0, @"expected deferred callback");
    dispatch_block_t block = callbacks.firstObject;
    [callbacks removeObjectAtIndex:0];
    block();
}
static void ExpectDeferred(CaptionRepairHarness *panel) {
    [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
    [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
    Check(textWrites == 0 && positionWrites == 0 && titleReads == 0,
          @"unsafe repair must not access title channels");
    Check(!panel.lastHeadlessRestoredSequenceKey && !panel.lastHealedSequenceKey,
          @"deferred sequence must remain eligible for repair");
    Check(callbacks.count == 1, @"overlapping restore attempts must share one retry");
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *scenario = @(argv[1]);
        callbacks = [NSMutableArray array];
        FakeModule *root = [FakeModule new];
        timeline = [FakeModule new]; timeline.supermodule = root;
        FFMotionInspector *inspector = [FFMotionInspector new]; inspector.supermodule = root;
        // The inspector is a sibling, not a child of the timeline.
        root.submodules = @[timeline, inspector];
        CaptionRepairHarness *panel = [CaptionRepairHarness new];
        panel.automaticRestoreGeneration = 1;
        if ([scenario isEqual:@"idle"]) {
            [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        } else {
            if ([scenario isEqual:@"native_skim"]) timeline.isToolSkimming = YES;
            else if ([scenario isEqual:@"latched_skim"]) sMixerSkimmingLatched = YES;
            else if ([scenario isEqual:@"recent_skim"]) sMixerLastSkimUpdateTime = now - 0.1;
            else if ([scenario isEqual:@"ended_skim"]) sMixerLastSkimEndTime = now - 0.1;
            else if ([scenario isEqual:@"playback"]) timeline.isPlaying = YES;
            else if ([scenario isEqual:@"inspector"]) inspector.motionEffect = [NSObject new];
            else if ([scenario isEqual:@"multi_inspector"]) inspector.motionEffects = [NSSet setWithObject:[NSObject new]];
            else if ([scenario isEqual:@"unavailable"]) timeline.rejectQueries = YES;
            else if ([scenario isEqual:@"active_job"]) panel.generationInFlight = YES;
            else if ([scenario isEqual:@"cycle"]) {
                root.supermodule = timeline;
                inspector.motionEffect = [NSObject new];
            } else timeline.isToolSkimming = YES;
            ExpectDeferred(panel);
            timeline.isToolSkimming = NO; timeline.isPlaying = NO; timeline.rejectQueries = NO;
            sMixerSkimmingLatched = NO; inspector.motionEffect = nil; inspector.motionEffects = nil;
            root.supermodule = nil;
            panel.generationInFlight = NO;
            if ([scenario isEqual:@"quiet_interval"]) {
                now += 0.25;
                RunNext();
                Check(textWrites == 0 && callbacks.count == 1, @"wait for the quiet interval");
            } else if ([scenario isEqual:@"new_generation"]) {
                panel.automaticRestoreGeneration++;
                timeline.isToolSkimming = YES;
                [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
                Check(callbacks.count == 2, @"new generation needs its own retry");
                RunNext();
                Check(panel.deferredRepairGeneration.unsignedIntegerValue == 2 && textWrites == 0,
                      @"stale callback must not clear the new retry or repair titles");
                timeline.isToolSkimming = NO;
            } else if ([scenario isEqual:@"cancel_generation"]) {
                panel.automaticRestoreGeneration++;
                RunNext();
                Check(!panel.deferredRepairGeneration && callbacks.count == 0 && textWrites == 0,
                      @"invalidated retry must not mutate the timeline");
                return 0;
            } else if ([scenario isEqual:@"switch_sequence"]) sequence = @"B";
            now += 1;
            RunNext();
        }
        Check(textWrites == 1 && positionWrites == 1, @"idle repair must resume exactly once");
        Check([writtenText isEqual:sequence] && [panel.lastHeadlessRestoredSequenceKey isEqual:sequence],
              @"repair must target and mark the current sequence");
        [panel repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        Check(textWrites == 1 && callbacks.count == 0, @"healed sequence must not be rewritten");
    }
    return 0;
}
'''


class CaptionRepairInteractionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != 'Darwin':
            raise unittest.SkipTest('requires macOS Objective-C runtime')
        cls.temp = tempfile.TemporaryDirectory(prefix='caption-repair-interaction-')
        root = Path(cls.temp.name)
        source = root / 'interaction.m'
        source.write_text(harness())
        cls.binary = root / 'interaction'
        result = subprocess.run([
            'clang', '-fobjc-arc', '-fmodules',
            '-fmodules-cache-path=' + str(root / 'modules'), str(source),
            '-framework', 'Foundation', '-o', str(cls.binary),
        ], capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(result.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_defers_mutation_and_resumes_on_current_sequence(self):
        for scenario in (
            'idle', 'native_skim', 'latched_skim', 'recent_skim', 'ended_skim',
            'playback', 'inspector', 'multi_inspector', 'unavailable', 'active_job',
            'cycle', 'quiet_interval', 'new_generation', 'cancel_generation', 'switch_sequence',
        ):
            with self.subTest(scenario=scenario):
                subprocess.run([str(self.binary), scenario], check=True)


if __name__ == '__main__':
    unittest.main()
