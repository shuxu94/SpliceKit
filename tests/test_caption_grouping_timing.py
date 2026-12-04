"""Execute caption normalization, grouping, and highlight timing without FCP."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_caption_frame_plan import ROOT, PANEL, _extract_braced


def extract(signature):
    return _extract_braced(PANEL, PANEL.index(signature))


class CaptionGroupingTimingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        transcript = (ROOT / "Sources/SpliceKitTranscriptPanel.m").read_text()
        word_methods = "\n".join(_extract_braced(transcript, transcript.index(signature)) for signature in (
            "- (double)endTime", "- (void)setEndTime:",
        ))
        helper_signatures = (
            "static double SpliceKitCaption_displayEndForInterGroupGap",
            "static double SpliceKitCaption_wordDisplayEnd",
            "static BOOL SpliceKitCaption_endsPhrase",
            "static BOOL SpliceKitCaption_speakerChanged",
        )
        method_signatures = (
            "- (double)captionFrameDurationSeconds {",
            "- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words\n                                                                 context:(NSString *)context {",
            "- (void)regroupSegmentsForcing:(BOOL)force {",
            "- (SpliceKitCaptionSegment *)segmentFromWords:(NSArray *)words index:(NSUInteger)idx {",
            "- (NSArray<NSDictionary *> *)runtimeEntriesForStyle:(SpliceKitCaptionStyle *)style {",
            "- (void)transcriptionFailedWithError:(NSString *)error {",
        )
        program = r'''
#import "SpliceKitCaptionPanel.h"
#include <math.h>
void SpliceKit_log(NSString *format, ...) {}
@implementation SpliceKitTranscriptWord
''' + word_methods + r'''
@end
@implementation SpliceKitCaptionSegment
@end
@implementation SpliceKitCaptionStyle
@end
''' + "\n".join(extract(signature) for signature in helper_signatures) + r'''
@interface GroupingHarness : NSObject
@property NSMutableArray *mutableWords;
@property NSMutableArray *mutableSegments;
@property SpliceKitCaptionStyle *style;
@property SpliceKitCaptionGrouping groupingMode;
@property NSUInteger maxWordsPerSegment, maxCharsPerSegment;
@property double maxSecondsPerSegment, frameRate;
@property int fdNum, fdDen;
@property BOOL suppressPersistenceWrites;
@property BOOL transcriptionInFlight;
@property SpliceKitCaptionStatus status;
@property NSString *errorMessage, *transcribedAudioFingerprint, *transcriptionEngineUsed, *transcribedAtISO;
@property double transcribedAudioDuration, transcribedAudioSampleRate;
@property NSProgressIndicator *spinner, *progressBar;
@property NSButton *transcribeButton;
@property NSTextField *statusLabel;
- (SpliceKitCaptionSegment *)segmentFromWords:(NSArray *)words index:(NSUInteger)index;
- (void)persistCaptionDraftStateForCurrentSequence;
@end
@implementation GroupingHarness
- (void)persistCaptionDraftStateForCurrentSequence {}
''' + "\n".join(extract(signature) for signature in method_signatures) + r'''
@end
int main(void) {
    @autoreleasepool {
        NSDictionary *input = [NSJSONSerialization JSONObjectWithData:
            [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile] options:0 error:nil];
        GroupingHarness *panel = [GroupingHarness new];
        panel.fdNum = 1001; panel.fdDen = 30000;
        panel.groupingMode = [input[@"mode"] integerValue];
        panel.maxWordsPerSegment = 3; panel.maxCharsPerSegment = 20; panel.maxSecondsPerSegment = 10;
        panel.style = [SpliceKitCaptionStyle new];
        panel.style.wordByWordHighlight = YES; panel.style.highlightColor = NSColor.yellowColor;
        NSMutableArray *words = [NSMutableArray array];
        for (NSDictionary *record in input[@"words"]) {
            SpliceKitTranscriptWord *word = [SpliceKitTranscriptWord new];
            word.text = record[@"text"];
            word.startTime = [record[@"start"] doubleValue]; word.endTime = [record[@"end"] doubleValue];
            word.speaker = record[@"speaker"];
            word.displayAsSegment = [record[@"fallback"] boolValue];
            word.timingQuality = word.displayAsSegment ? @"segment-fallback" : @"acoustic";
            [words addObject:word];
        }
        panel.mutableWords = [[panel normalizedCaptionWordsFromWords:words context:@"test"] mutableCopy];
        [panel regroupSegmentsForcing:YES];
        NSMutableArray *segments = [NSMutableArray array];
        for (SpliceKitCaptionSegment *segment in panel.mutableSegments) {
            [segments addObject:@{@"text": segment.text, @"start": @(segment.startTime), @"end": @(segment.endTime)}];
        }
        NSMutableArray *anchors = [NSMutableArray array];
        for (SpliceKitTranscriptWord *word in panel.mutableWords) {
            [anchors addObject:@{@"text": word.text, @"start": @(word.startTime), @"end": @(word.endTime)}];
        }
        NSMutableDictionary *result = [@{@"segments": segments, @"words": anchors, @"entries": [panel runtimeEntriesForStyle:nil]} mutableCopy];
        if ([input[@"fail"] boolValue]) {
            panel.transcriptionInFlight = YES;
            panel.transcribedAudioFingerprint = @"new-audio-with-old-words";
            panel.transcribedAudioDuration = 234.5;
            panel.transcribedAudioSampleRate = 48000;
            panel.transcriptionEngineUsed = @"whisperLargeV3Turbo";
            panel.transcribedAtISO = @"failed-job";
            [panel transcriptionFailedWithError:@"Core ML failed on last chunk"];
            result[@"failedJob"] = @{@"fingerprintCleared": @(panel.transcribedAudioFingerprint == nil),
                @"duration": @(panel.transcribedAudioDuration), @"sampleRate": @(panel.transcribedAudioSampleRate),
                @"engineCleared": @(panel.transcriptionEngineUsed == nil), @"dateCleared": @(panel.transcribedAtISO == nil),
                @"running": @(panel.transcriptionInFlight), @"status": @(panel.status),
                @"retainedWords": @(panel.mutableWords.count)};
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        [[NSFileHandle fileHandleWithStandardOutput] writeData:data];
    }
}
'''
        cls.temp = tempfile.TemporaryDirectory(prefix="splicekit-caption-grouping-")
        cls.addClassCleanup(cls.temp.cleanup)
        root = Path(cls.temp.name)
        src = root / "grouping.m"
        src.write_text(program)
        cls.binary = root / "grouping"
        result = subprocess.run([
            "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + str(root / "modules"),
            "-I", str(ROOT / "Sources"), "-framework", "Foundation", "-framework", "AppKit",
            str(src), "-o", str(cls.binary),
        ], capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(result.stderr)

    def run_case(self, words, mode=0, fail=False):
        records = [dict(text=w, start=i * .2, end=i * .2 + .18) if isinstance(w, str) else w
                   for i, w in enumerate(words)]
        result = subprocess.run([str(self.binary)], input=json.dumps(dict(words=records, mode=mode, fail=fail)),
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_tied_onsets_preserve_transcript_order_and_original_anchors(self):
        words = [dict(text="we", start=0, end=2), dict(text="really", start=0, end=1),
                 dict(text="can", start=0, end=1)]
        result = self.run_case(words)
        self.assertEqual(result["words"], words)
        self.assertEqual(result["segments"][0]["text"], "we really can")

    def test_highlight_does_not_linger_through_an_intragroup_pause(self):
        words = [dict(text="wait", start=0, end=.2), dict(text="now", start=1, end=1.4)]
        result = self.run_case(words, mode=2)
        self.assertEqual(len(result["segments"]), 1)
        self.assertEqual([(e["startTime"], e["endTime"]) for e in result["entries"]], [(0, .2), (1, 1.4)])
        self.assertEqual(result["words"], words)

    def test_short_pause_is_held_without_moving_next_word_onset(self):
        result = self.run_case([dict(text="right", start=0, end=.2), dict(text="now", start=.3, end=.6)])
        self.assertEqual(result["entries"][0]["endTime"], .3)
        self.assertEqual(result["entries"][1]["startTime"], .3)

    def test_overlap_switches_highlight_at_next_onset_and_preserves_group_tail(self):
        result = self.run_case([dict(text="first", start=0, end=2), dict(text="second", start=.5, end=1)])
        self.assertEqual(result["entries"][0]["endTime"], .5)
        self.assertEqual(result["segments"][0]["end"], 2)

    def test_four_word_phrase_is_balanced_without_an_orphan_flash(self):
        for mode in (0, 4):
            with self.subTest(mode=mode):
                result = self.run_case(["we", "are", "ready", "now"], mode=mode)
                self.assertEqual([s["text"] for s in result["segments"]], ["we are", "ready now"])

    def test_punctuation_with_closing_quotes_ends_the_phrase(self):
        for ending in ("Go!”", "Go,", "Go。", 'Go?"'):
            with self.subTest(ending=ending):
                result = self.run_case([ending, "next", "please"])
                self.assertEqual([s["text"] for s in result["segments"]], [ending, "next please"])

    def test_known_speaker_turns_do_not_share_a_caption(self):
        words = [dict(text="hello", start=0, end=.2, speaker="Host"),
                 dict(text="hi", start=.25, end=.4, speaker="Guest")]
        self.assertEqual([s["text"] for s in self.run_case(words)["segments"]], ["hello", "hi"])

    def test_segment_fallback_does_not_disable_neighbor_word_highlights(self):
        words = [dict(text="one", start=0, end=.2),
                 dict(text="uncertain phrase", start=.3, end=.6, fallback=True),
                 dict(text="two", start=.7, end=.9)]
        result = self.run_case(words)
        self.assertEqual([e["mode"] for e in result["entries"]], ["wordHighlight", "segment", "wordHighlight"])

    def test_half_second_pause_splits_default_word_groups(self):
        words = [dict(text="before", start=0, end=.25), dict(text="after", start=.75, end=1)]
        self.assertEqual([s["text"] for s in self.run_case(words)["segments"]], ["before", "after"])

    def test_social_grouping_limits_long_words_to_readable_groups(self):
        result = self.run_case(["extraordinary", "demonstration"], mode=4)
        self.assertEqual([s["text"] for s in result["segments"]], ["extraordinary", "demonstration"])

    def test_failed_retranscription_cannot_certify_old_words_against_new_audio(self):
        result = self.run_case(["old", "words"], fail=True)["failedJob"]
        self.assertEqual(result, {"fingerprintCleared": True, "duration": 0, "sampleRate": 0,
                                  "engineCleared": True, "dateCleared": True, "running": False,
                                  "status": 4, "retainedWords": 2})


if __name__ == "__main__":
    unittest.main()
