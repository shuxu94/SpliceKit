"""Run production caption repair setters against instrumented Motion effects."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

from test_caption_control_restore import _function

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / 'Sources/SpliceKitCaptionPanel.m').read_text()


def harness():
    functions = '\n'.join(_function(SOURCE, name) for name in (
        'static NSAttributedString *SpliceKitCaption_effectFieldAttributedTextTemplate',
        'static NSAttributedString *SpliceKitCaption_mergeAttributedTextWithTemplate',
        'static BOOL SpliceKitCaption_setGeneratorAttributedTextWithOptions',
        'static BOOL SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair',
    ))
    return r'''
#import <Foundation/Foundation.h>
#import <objc/message.h>
static NSUInteger pumps, notifications;
void SpliceKit_log(NSString *format, ...) {}
static NSString *SpliceKitCaption_previewText(NSString *text, NSUInteger count) { return text; }
static NSString *SpliceKitCaption_describeObject(id obj) { return @"fake"; }
static NSUInteger SpliceKitCaption_attributedStringRunCount(NSAttributedString *text) { return 1; }
static NSString *SpliceKitCaption_attributedStringSummary(NSAttributedString *text) { return @"fake"; }
static id SpliceKitCaption_directTextChannelForEffect(id effect) { return nil; }
static NSAttributedString *SpliceKitCaption_channelAttributedTextTemplate(id channel) { return nil; }
static void SpliceKitCaption_pumpMainRunLoopFor(NSTimeInterval duration) { pumps++; }
static void SpliceKitCaption_notifyEffectChannelChanged(id effect, id channel, BOOL rebuild) { notifications++; }
static void SpliceKitCaption_scheduleEffectTextRefreshPulses(id effect, BOOL rebuild) { notifications++; }
@interface FakeEffect : NSObject
@property NSAttributedString *text;
@property BOOL rejectWrites;
@property NSUInteger writes, primes, normalizations, saves, syncs;
@end
@implementation FakeEffect
- (id)textForField:(NSUInteger)field { return self.text; }
- (id)_newAttributedString:(id)text forField:(NSUInteger)field { self.normalizations++; return text; }
- (void)setText:(NSAttributedString *)text forField:(NSUInteger)field { self.writes++; if (!self.rejectWrites) self.text = text; }
- (void)setTextString:(NSString *)text forField:(NSUInteger)field { self.primes++; }
- (BOOL)wantsXMLStyledText { return YES; }
- (void)syncChannelStateForXMLExport { self.syncs++; }
- (void)saveDirtyTextToEffectValues { self.saves++; }
@end
@interface FakeGenerator : NSObject
@property FakeEffect *effect;
@end
@implementation FakeGenerator
@end
''' + functions + r'''
static NSAttributedString *text(NSString *string, NSString *color) {
    return [[NSAttributedString alloc] initWithString:string attributes:@{@"color": color, @"font": @"Futura"}];
}
int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *scenario = @(argv[1]);
        FakeEffect *effect = [FakeEffect new];
        FakeGenerator *generator = [FakeGenerator new]; generator.effect = effect;
        NSAttributedString *desired = text(@"hello world", @"white");
        effect.text = desired;
        if ([scenario isEqual:@"metadata"]) {
            NSMutableAttributedString *current = [desired mutableCopy];
            [current addAttribute:@"motion-private" value:@42 range:NSMakeRange(0, current.length)];
            [current addAttribute:@"another-private" value:@1 range:NSMakeRange(6, 5)];
            effect.text = current;
        } else if ([scenario isEqual:@"highlight"]) {
            NSMutableAttributedString *current = [desired mutableCopy];
            [current addAttribute:@"color" value:@"yellow" range:NSMakeRange(6, 5)];
            effect.text = current;
        } else if ([scenario isEqual:@"placeholder"] || [scenario isEqual:@"reject"]) {
            effect.text = text(@"Title", @"white");
            effect.rejectWrites = [scenario isEqual:@"reject"];
        } else if ([scenario isEqual:@"font"]) {
            effect.text = [[NSAttributedString alloc] initWithString:desired.string attributes:@{@"color": @"white"}];
        }
        BOOL ok = SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(generator, desired);
        BOOL noOp = [scenario isEqual:@"healthy"] || [scenario isEqual:@"metadata"];
        BOOL rejected = [scenario isEqual:@"reject"];
        if (ok == rejected || effect.writes != (noOp ? 0 : 1) ||
            effect.normalizations != (noOp ? 0 : 1) ||
            effect.saves != (noOp || rejected ? 0 : 1) ||
            effect.syncs != (noOp || rejected ? 0 : 1) ||
            effect.primes || pumps || notifications) return 1;
        return 0;
    }
}
'''


class CaptionRepairSafetyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != 'Darwin':
            raise unittest.SkipTest('requires macOS Objective-C runtime')
        cls.temp = tempfile.TemporaryDirectory(prefix='caption-repair-safety-')
        root = Path(cls.temp.name)
        source = root / 'repair.m'
        source.write_text(harness())
        cls.binary = root / 'repair'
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

    def test_repair_does_not_invalidate_healthy_text_or_reenter_run_loop(self):
        for scenario in ('healthy', 'metadata', 'highlight', 'font', 'placeholder', 'reject'):
            with self.subTest(scenario=scenario):
                subprocess.run([str(self.binary), scenario], check=True)
