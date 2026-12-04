"""Run production transcript search/deletion methods with harmless timeline doubles."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_caption_control_restore import _function

ROOT = Path(__file__).resolve().parents[1]


def harness():
    source = (ROOT / 'Sources/SpliceKitTranscriptPanel.m').read_text()
    methods = '\n'.join(_function(source, signature) for signature in (
        '- (BOOL)editorBusy {', '- (NSRange)selectedWordRange {',
        '- (void)performSearchHighlighting {', '- (void)scrollToCurrentSearchResult {',
        '- (void)updateSearchResultsUI {', '- (void)deleteResultsClicked:(id)sender {',
    ))
    return r'''
#import <Cocoa/Cocoa.h>
static NSString *FCPAttrItemType = @"itemType";
static NSInteger SpliceKitTranscriptStatusTranscribing = 1;
// Execute queued work deterministically; no actual timeline methods are called.
static void Run(dispatch_queue_t queue, dispatch_block_t block) { block(); }
#define dispatch_async Run
@interface SpliceKitTranscriptWord : NSObject
@property NSRange textRange;
@property NSUInteger wordIndex;
@property double confidence;
@end
@implementation SpliceKitTranscriptWord
@end
@interface SpliceKitTranscriptSilence : NSObject
@property NSRange textRange;
@end
@implementation SpliceKitTranscriptSilence
@end
@interface Editor : NSObject
@property NSTextView *textView;
@property NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property NSMutableArray<SpliceKitTranscriptSilence *> *mutableSilences;
@property NSMutableArray<NSValue *> *searchResultRanges;
@property NSString *currentSearchQuery, *currentFilter, *message;
@property NSInteger currentSearchIndex, status;
@property BOOL wordEditRunning, audioSilenceMutationRunning, audioSilenceDetectionRunning, suppressTextViewCallbacks;
@property NSRange lastPlayheadHighlightRange;
@property NSTextField *resultCountLabel;
@property NSButton *prevResultButton, *nextResultButton, *deleteResultsButton;
@property NSMutableArray *cuts;
@property BOOL failCut;
- (BOOL)editorBusy;
- (NSRange)selectedWordRange;
- (void)performSearchHighlighting;
- (void)scrollToCurrentSearchResult;
- (void)updateSearchResultsUI;
- (void)deleteResultsClicked:(id)sender;
@end
@implementation Editor
- (void)updateSelectionUI {}
- (void)updateStatusUI:(NSString *)message { self.message = message; }
- (void)deleteSilencesClicked:(id)sender { [self.cuts addObject:@"pauses"]; }
- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)index count:(NSUInteger)count {
    [self.cuts addObject:@[@(index), @(count)]];
    return self.failCut ? @{@"error":@"unsafe cut"} : @{};
}
''' + methods + r'''
@end
static void Check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "%s\n", message.UTF8String); exit(1); }
}
int main(int argc, const char **argv) { @autoreleasepool {
    [NSApplication sharedApplication];
    Editor *p = [Editor new];
    p.textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,600,400)];
    p.textView.string = @"Unknown 00:00:01\nHello banana friend.";
    p.mutableWords = [NSMutableArray array]; p.mutableSilences = [NSMutableArray array];
    for (NSString *word in @[@"Hello", @"banana", @"friend."]) {
        SpliceKitTranscriptWord *w = [SpliceKitTranscriptWord new];
        w.textRange = [p.textView.string rangeOfString:word]; w.wordIndex = p.mutableWords.count; w.confidence = 1;
        [p.mutableWords addObject:w];
        [p.textView.textStorage addAttribute:FCPAttrItemType value:@"word" range:w.textRange];
    }
    p.searchResultRanges = [NSMutableArray array]; p.cuts = [NSMutableArray array];
    p.currentFilter = @"all"; p.currentSearchQuery = @"an";
    p.resultCountLabel = [NSTextField labelWithString:@""];
    p.prevResultButton = [NSButton new]; p.nextResultButton = [NSButton new]; p.deleteResultsButton = [NSButton new];
    NSString *scenario = @(argv[1]);
    if ([scenario isEqual:@"deduplicate"]) {
        [p performSearchHighlighting];
        Check(p.searchResultRanges.count == 2, @"both occurrences inside banana should be navigable");
        Check(p.selectedWordRange.location == 1 && p.selectedWordRange.length == 1, @"match selects exactly its word");
        [p deleteResultsClicked:nil];
        Check([p.cuts isEqual:@[@[@1,@1]]], @"duplicate matches must delete banana only once");
        Check([p.message isEqual:@"Removed 1 matching words"], @"report actual removals");
    } else if ([scenario isEqual:@"headers"]) {
        p.currentSearchQuery = @"Unknown"; [p performSearchHighlighting];
        Check(!p.searchResultRanges.count && !p.deleteResultsButton.enabled, @"speaker labels are not removable speech");
        Check([p.resultCountLabel.stringValue isEqual:@"No matches"], @"empty search gives feedback");
        [p deleteResultsClicked:nil]; Check(!p.cuts.count, @"empty search must do nothing");
    } else if ([scenario isEqual:@"failure"]) {
        p.currentSearchQuery = @"e"; [p performSearchHighlighting]; p.failCut = YES;
        [p deleteResultsClicked:nil];
        Check([p.cuts isEqual:@[@[@2,@1]]], @"remove backwards and stop on the first failed cut");
        Check([p.message containsString:@"Removed 0 words; stopped: unsafe cut"] && !p.wordEditRunning, @"failure must restore editing and report partial result");
    } else if ([scenario isEqual:@"busy"]) {
        [p performSearchHighlighting]; p.wordEditRunning = YES; [p updateSearchResultsUI];
        [p deleteResultsClicked:nil];
        Check(!p.cuts.count && !p.deleteResultsButton.enabled, @"prevent overlapping edits");
    } else if ([scenario isEqual:@"selection"]) {
        p.textView.selectedRange = NSMakeRange(18,14);
        Check(p.selectedWordRange.location == 0 && p.selectedWordRange.length == 3, @"partial edge selections include their words");
        p.textView.selectedRange = NSMakeRange(24,0);
        Check(!p.selectedWordRange.length, @"a caret alone is never a removal selection");
    } else if ([scenario isEqual:@"clip_boundaries"]) {
        p.currentSearchQuery = @"e"; [p performSearchHighlighting]; [p deleteResultsClicked:nil];
        Check([p.cuts isEqual:@[@[@2,@1],@[@0,@1]]], @"keep nonadjacent words as descending independent cuts");
    }
    return 0;
}}
'''


class TranscriptEditorWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        path = Path(cls.temp.name)
        src = path / 'workflow.m'
        src.write_text(harness())
        cls.binary = path / 'workflow'
        subprocess.run(['clang', '-fobjc-arc', '-framework', 'Cocoa', str(src), '-o', str(cls.binary)], check=True, capture_output=True, text=True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_workflows(self):
        for scenario in ('deduplicate', 'headers', 'failure', 'busy', 'selection', 'clip_boundaries'):
            with self.subTest(scenario=scenario):
                result = subprocess.run([str(self.binary), scenario], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
