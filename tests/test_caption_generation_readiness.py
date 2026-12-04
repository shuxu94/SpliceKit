"""Exercise production generation readiness against delayed Motion fields."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_caption_control_restore import _function

ROOT = Path(__file__).resolve().parents[1]


class CaptionGenerationReadinessTests(unittest.TestCase):
    def test_nonblocking_readiness_and_project_change(self):
        source = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()
        helpers = "\n".join(_function(source, name) for name in (
            "static BOOL SpliceKitCaption_generatorTextFieldsLoaded",
            "static BOOL SpliceKitCaption_prepareGeneratedTextFields",
        ))
        self.assertNotIn("waitForBackgroundLoadBeforeDate", helpers)
        self.assertNotIn("pumpMainRunLoopFor", helpers)
        self.assertNotIn("_startAsyncDocLoad", helpers)
        harness = r'''
#import <Foundation/Foundation.h>
#import <objc/message.h>
static id currentSequence;
static NSUInteger priorities;
static id SpliceKitCaption_currentSequence(void) { return currentSequence; }
@interface Effect : NSObject
@property BOOL loaded;
@property NSUInteger documents;
@end
@implementation Effect
- (NSUInteger)textFieldCount { return self.loaded ? 1 : 0; }
- (void)increaseBackgroundLoadPriority { priorities++; }
@end
@interface Title : NSObject
@property Effect *effect;
@end
@implementation Title
@end
''' + helpers + r'''
int main(void) { @autoreleasepool {
    currentSequence = [NSObject new];
    id originalSequence = currentSequence;
    Title *ready = [Title new]; ready.effect = [Effect new]; ready.effect.loaded = YES;
    Title *delayed = [Title new]; delayed.effect = [Effect new];
    Title *other = [Title new]; other.effect = [Effect new];
    NSArray *titles = @[@{@"title":ready}, @{@"title":delayed}, @{@"title":other}];
    NSCAssert(!SpliceKitCaption_prepareGeneratedTextFields(titles, currentSequence), @"unready fields accepted");
    NSCAssert(priorities == 2, @"must request every unready title and skip ready titles");
    delayed.effect.loaded = YES;
    NSCAssert(!SpliceKitCaption_prepareGeneratedTextFields(titles, currentSequence), @"partially ready batch accepted");
    NSCAssert(priorities == 3, @"already ready title was touched");
    other.effect.loaded = YES;
    NSCAssert(SpliceKitCaption_prepareGeneratedTextFields(titles, currentSequence), @"completed batch rejected");
    NSCAssert(priorities == 3, @"ready batch was reloaded");
    currentSequence = [NSObject new];
    NSCAssert(!SpliceKitCaption_prepareGeneratedTextFields(titles, originalSequence), @"project switch accepted");
    return 0;
}}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / "test.m").write_text(harness)
            subprocess.run(["clang", "-fobjc-arc", "-framework", "Foundation",
                            str(path / "test.m"), "-o", str(path / "test")],
                           check=True, capture_output=True)
            subprocess.run([str(path / "test")], check=True, capture_output=True)
