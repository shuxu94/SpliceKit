"""Executable AppKit regression tests for caption restore/control state.

The native caption panel is normally hosted inside Final Cut Pro, so this test
compiles the production persistence and control methods into a small harness.
FCP sequence/state calls are stubbed, while the controls are real AppKit
controls.  Extracting the methods at test time makes selector or behavior
changes fail at compile time instead of silently testing a Python mirror.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CAPTION = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()
TRANSCRIPT = (ROOT / "Sources/SpliceKitTranscriptPanel.m").read_text()


def _extract_braced(source: str, start: int) -> str:
    opening = source.find("{", start)
    if opening < 0:
        raise AssertionError("production declaration has no body")
    depth = 0
    quote = None
    escaped = False
    line_comment = False
    block_comment = False
    i = opening
    while i < len(source):
        c = source[i]
        n = source[i + 1] if i + 1 < len(source) else ""
        if line_comment:
            if c == "\n":
                line_comment = False
        elif block_comment:
            if c == "*" and n == "/":
                block_comment = False
                i += 1
        elif quote:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == quote:
                quote = None
        elif c == "/" and n == "/":
            line_comment = True
            i += 1
        elif c == "/" and n == "*":
            block_comment = True
            i += 1
        elif c in ('"', "'"):
            quote = c
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return source[start : i + 1]
        i += 1
    raise AssertionError("unbalanced production body")


def _method(source: str, signature: str) -> str:
    start = source.find(signature)
    if start < 0:
        raise AssertionError(f"production method missing: {signature}")
    return _extract_braced(source, start)


def _function(source: str, signature: str) -> str:
    start = source.find(signature)
    if start < 0:
        raise AssertionError(f"production helper missing: {signature}")
    return _extract_braced(source, start)


def _implementation(source: str, marker: str) -> str:
    start = source.find(marker)
    if start < 0:
        raise AssertionError(f"production implementation missing: {marker}")
    end = source.find("\n@end", start)
    if end < 0:
        raise AssertionError(f"unterminated production implementation: {marker}")
    return source[start : end + len("\n@end")]


def _harness_source() -> str:
    style_helpers = "\n".join(
        _function(CAPTION, signature)
        for signature in (
            "static NSString *SpliceKitCaption_colorToFCPXML",
            "static NSColor *SpliceKitCaption_colorFromString",
        )
    )
    style_impl = _implementation(CAPTION, "@implementation SpliceKitCaptionStyle")
    word_impl = _implementation(TRANSCRIPT, "@implementation SpliceKitTranscriptWord")
    word_from_dict = _function(
        CAPTION, "static SpliceKitTranscriptWord *SpliceKitCaption_transcriptWordFromDictionary"
    )
    clamp = _function(CAPTION, "static CGFloat SpliceKitCaption_clampedPositionY")
    restore = _method(CAPTION, "- (void)restorePersistedStateForCurrentSequenceIfNeeded")
    ensure = _method(CAPTION, "- (void)ensurePersistedStateLoaded")
    settings_gate = _method(CAPTION, "- (BOOL)captionSettingsMutable")
    set_style = _method(CAPTION, "- (void)setStyle:")
    current_style = _method(CAPTION, "- (SpliceKitCaptionStyle *)currentStyle")
    font = _method(CAPTION, "- (void)fontChanged:")
    font_size = _method(CAPTION, "- (void)fontSizeChanged:")
    font_size_helper = _function(CAPTION, "static double SpliceKitCaption_fontSizeFromControl")
    position = _method(CAPTION, "- (void)positionChanged:")
    position_y = _method(CAPTION, "- (void)positionYChanged:")
    grouping = _method(CAPTION, "- (void)groupingChanged:")

    return f'''#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <dispatch/dispatch.h>
#import <math.h>
#import <stdio.h>
#import "SpliceKitCaptionPanel.h"

void SpliceKit_log(NSString *format, ...) {{ (void)format; }}

@interface FakeSequence : NSObject
@property(nonatomic, copy) NSString *key;
@end
@implementation FakeSequence
@end

static id gCurrentSequence;
static NSMutableDictionary *gStates;
static NSMutableDictionary *gIdentities;
static NSDictionary *gNoState = @{{}};

static id SpliceKitCaption_currentSequence(void) {{ return gCurrentSequence; }}
static NSDictionary *SpliceKit_loadSequenceState(id sequence) {{
    return gStates[((FakeSequence *)sequence).key] ?: gNoState;
}}
static NSDictionary *SpliceKit_sequenceIdentity(id sequence) {{
    return gIdentities[((FakeSequence *)sequence).key] ?: @{{}};
}}
static BOOL SpliceKitCaption_resolutionFromSequence(id sequence, int *width, int *height,
                                                     NSString **error) {{
    (void)sequence; (void)error;
    if (width) *width = 1080;
    if (height) *height = 1920;
    return YES;
}}
static void SpliceKit_executeOnMainThread(dispatch_block_t block) {{
    if ([NSThread isMainThread]) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
}}

{style_helpers}
{style_impl}
{word_impl}
{word_from_dict}
{clamp}

static double SpliceKitCaption_fontSizeFromControl(id sender, NSSlider *slider, NSTextField *field);
{font_size_helper}

@interface CaptionHarness : NSObject {{
    NSMutableArray *_mutableWords;
}}
@property(nonatomic, strong) NSPanel *panel;
@property(nonatomic, strong) NSTextField *statusLabel;
@property(nonatomic, strong) SpliceKitCaptionStyle *style;
@property(nonatomic, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property(nonatomic, strong) NSMutableArray *mutableSegments;
@property(nonatomic) SpliceKitCaptionStatus status;
@property(nonatomic, copy) NSString *errorMessage;
@property(nonatomic) BOOL generationInFlight;
@property(nonatomic) BOOL transcriptionInFlight;
@property(nonatomic) BOOL applyingTranscriptEditInternally;
@property(nonatomic, copy) NSString *transcriptionEngineUsed;
@property(nonatomic, copy) NSString *transcribedAtISO;
@property(nonatomic) double transcribedAudioDuration;
@property(nonatomic) double transcribedAudioSampleRate;
@property(nonatomic, copy) NSString *transcribedAudioFingerprint;
@property(nonatomic, strong) id transcriptionJobSequence;
@property(nonatomic, copy) NSString *transcriptionJobSequenceKey;
@property(nonatomic, copy) NSString *transcriptionJobFingerprint;
@property(nonatomic) SpliceKitCaptionGrouping groupingMode;
@property(nonatomic) NSUInteger maxWordsPerSegment;
@property(nonatomic) NSUInteger maxCharsPerSegment;
@property(nonatomic) double maxSecondsPerSegment;
@property(nonatomic, strong) NSPopUpButton *fontPopup;
@property(nonatomic, strong) NSTextField *fontSizeField;
@property(nonatomic, strong) NSSlider *fontSizeSlider;
@property(nonatomic, strong) NSPopUpButton *positionPopup;
@property(nonatomic, strong) NSSlider *positionYSlider;
@property(nonatomic, strong) NSTextField *positionYField;
@property(nonatomic, strong) NSPopUpButton *groupingPopup;
@property(nonatomic, strong) NSTextField *groupingValueField;
@property(nonatomic) int fdNum;
@property(nonatomic) int fdDen;
@property(nonatomic) double frameRate;
@property(nonatomic) int videoWidth;
@property(nonatomic) int videoHeight;
@property(nonatomic) BOOL suppressPersistenceWrites;
@property(nonatomic, copy) NSString *lastRestoredSequenceKey;
@property(nonatomic, copy) NSString *lastHeadlessRestoredSequenceKey;
@property(nonatomic, copy) NSString *lastHealedSequenceKey;
@property(nonatomic) NSUInteger automaticRestoreGeneration;
- (void)ensurePersistedStateLoaded;
- (void)restorePersistedStateForCurrentSequenceIfNeeded;
- (BOOL)captionSettingsMutable;
- (void)setStyle:(SpliceKitCaptionStyle *)style;
- (SpliceKitCaptionStyle *)currentStyle;
- (void)fontChanged:(id)sender;
- (void)fontSizeChanged:(id)sender;
- (void)positionChanged:(id)sender;
- (void)positionYChanged:(id)sender;
- (void)groupingChanged:(id)sender;
- (void)initializeHarnessState;
@end

@implementation CaptionHarness
@synthesize mutableWords = _mutableWords;
- (void)initializeHarnessState {{
    _style = [[SpliceKitCaptionStyle alloc] init];
}}
{ensure}
{restore}
{settings_gate}
{set_style}
{current_style}
{font}
{font_size}
{position}
{position_y}
{grouping}
- (NSArray *)normalizedCaptionWordsFromWords:(NSArray *)words context:(NSString *)context {{
    (void)context; return words ?: @[];
}}
- (void)regroupSegments {{
    self.mutableSegments = [NSMutableArray array];
}}
- (void)updateTranscriptEditorFromWords {{}}
- (void)syncUIFromStyle {{
    if (self.fontPopup && self.style.font) [self.fontPopup selectItemWithTitle:self.style.font];
    if (self.fontSizeSlider) self.fontSizeSlider.doubleValue = self.style.fontSize;
    if (self.fontSizeField) self.fontSizeField.stringValue = [NSString stringWithFormat:@"%.0f", self.style.fontSize];
}}
- (void)syncPositionValueControls {{}}
- (void)updatePreview {{}}
- (void)persistCaptionDraftStateForCurrentSequence {{}}
@end

static void Fail(NSString *message) {{
    fprintf(stderr, "FAIL: %s\\n", message.UTF8String);
    exit(1);
}}
static void Check(BOOL condition, NSString *message) {{ if (!condition) Fail(message); }}
static void PrintResult(NSString *name, CaptionHarness *panel) {{
    NSDictionary *result = @{{
        @"case": name,
        @"wordCount": @(panel.mutableWords.count),
        @"firstWord": panel.mutableWords.firstObject.text ?: [NSNull null],
        @"font": panel.style.font ?: [NSNull null],
        @"fontSize": @(panel.style.fontSize),
        @"position": @(panel.style.position),
        @"customYOffset": @(panel.style.customYOffset),
        @"grouping": @(panel.groupingMode),
        @"maxSeconds": @(panel.maxSecondsPerSegment),
    }};
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    printf("%s\\n", [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] UTF8String]);
}}

static SpliceKitCaptionStyle *FixtureStyle(void) {{
    SpliceKitCaptionStyle *style = [SpliceKitCaptionStyle presetWithID:@"clean_minimal"];
    return style ?: [[SpliceKitCaptionStyle alloc] init];
}}
static NSDictionary *FixtureState(NSString *key, NSString *wordText) {{
    SpliceKitCaptionStyle *style = FixtureStyle();
    NSDictionary *word = @{{@"index": @0, @"text": wordText, @"startTime": @0.0,
        @"duration": @1.0, @"endTime": @1.0, @"confidence": @0.9,
        @"rawStartTime": @0.0, @"rawEndTime": @1.0}};
    return @{{
        @"sequenceIdentity": @{{@"cacheKey": key}},
        @"captions": @{{@"draftStyle": style.toDictionary,
            @"draftGrouping": @{{@"mode": @"words", @"maxWords": @3}}}},
        @"transcript": @{{@"words": @[word], @"audioFingerprint": @"pcm-hash",
            @"engine": @"whisperLargeV3Turbo", @"audioDuration": @1.0,
            @"audioSampleRate": @16000, @"timelineFingerprint": @"graph",
            @"frameRate": @30.0}}
    }};
}}
static NSDictionary *StyleOnlyState(NSString *key) {{
    SpliceKitCaptionStyle *style = FixtureStyle();
    return @{{@"sequenceIdentity": @{{@"cacheKey": key}},
        @"captions": @{{@"draftStyle": style.toDictionary}}}};
}}
static CaptionHarness *NewPanel(void) {{
    CaptionHarness *panel = [CaptionHarness new];
    panel.mutableWords = [NSMutableArray array];
    panel.mutableSegments = [NSMutableArray array];
    [panel initializeHarnessState];
    panel.status = SpliceKitCaptionStatusIdle;
    panel.videoWidth = 1080; panel.videoHeight = 1920;
    panel.frameRate = 30.0; panel.fdNum = 1; panel.fdDen = 30;
    panel.maxWordsPerSegment = 5; panel.maxCharsPerSegment = 40;
    panel.maxSecondsPerSegment = 3.0;
    return panel;
}}
static void AddControls(CaptionHarness *panel) {{
    panel.fontPopup = [[NSPopUpButton alloc] init];
    [panel.fontPopup addItemsWithTitles:@[@"Helvetica", @"Futura"]];
    panel.fontSizeSlider = [[NSSlider alloc] init];
    panel.fontSizeSlider.minValue = 20; panel.fontSizeSlider.maxValue = 120;
    panel.fontSizeField = [[NSTextField alloc] init];
    panel.positionPopup = [[NSPopUpButton alloc] init];
    [panel.positionPopup addItemsWithTitles:@[@"Bottom", @"Center", @"Top", @"Custom"]];
    panel.positionYSlider = [[NSSlider alloc] init];
    panel.positionYSlider.minValue = -486; panel.positionYSlider.maxValue = 486;
    panel.positionYField = [[NSTextField alloc] init];
    panel.groupingPopup = [[NSPopUpButton alloc] init];
    [panel.groupingPopup addItemsWithTitles:@[@"Words", @"Sentence", @"Time", @"Chars", @"Social"]];
    panel.groupingValueField = [[NSTextField alloc] init];
}}
static void Prepare(NSString *key, NSDictionary *state) {{
    FakeSequence *sequence = [FakeSequence new]; sequence.key = key;
    gCurrentSequence = sequence;
    gStates[key] = state ?: gNoState;
    gIdentities[key] = @{{@"cacheKey": key}};
}}

int main(int argc, const char **argv) {{
    @autoreleasepool {{
        if (argc != 2) return 2;
        gStates = [NSMutableDictionary dictionary];
        gIdentities = [NSMutableDictionary dictionary];
        NSString *testCase = [NSString stringWithUTF8String:argv[1]];
        if ([testCase isEqualToString:@"restore_controls"]) {{
            Prepare(@"A", FixtureState(@"A", @"alpha"));
            CaptionHarness *panel = NewPanel(); AddControls(panel);
            [panel ensurePersistedStateLoaded];
            Check(panel.mutableWords.count == 1 && [panel.mutableWords[0].text isEqual:@"alpha"], @"cached word restored");
            [panel.fontPopup selectItemWithTitle:@"Futura"];
            [panel fontChanged:panel.fontPopup];
            panel.fontSizeField.stringValue = @"88";
            [panel fontSizeChanged:panel.fontSizeField];
            [panel.positionPopup selectItemAtIndex:SpliceKitCaptionPositionCustom];
            [panel positionChanged:panel.positionPopup];
            panel.positionYField.stringValue = @"-400";
            [panel positionYChanged:panel.positionYField];
            [panel.groupingPopup selectItemAtIndex:SpliceKitCaptionGroupingByTime];
            panel.groupingValueField.stringValue = @"1.75";
            [panel groupingChanged:panel.groupingValueField];
            [panel ensurePersistedStateLoaded];
            Check([panel.style.font isEqual:@"Futura"], @"font edit survived repeat restore");
            Check(fabs(panel.style.fontSize - 88.0) < 0.01, @"font size field applied");
            Check(panel.style.position == SpliceKitCaptionPositionCustom && fabs(panel.style.customYOffset + 400.0) < 0.01, @"position field applied");
            Check(panel.groupingMode == SpliceKitCaptionGroupingByTime && fabs(panel.maxSecondsPerSegment - 1.75) < 0.01, @"grouping field applied");
            Check(panel.mutableWords.count == 1, @"word retained after control edits");
            PrintResult(testCase, panel);
        }} else if ([testCase isEqualToString:@"switch_sequences"]) {{
            Prepare(@"A", FixtureState(@"A", @"alpha"));
            CaptionHarness *panel = NewPanel();
            [panel ensurePersistedStateLoaded];
            Check(panel.mutableWords.count == 1, @"A restored");
            Prepare(@"B", nil);
            [panel ensurePersistedStateLoaded];
            Check(panel.mutableWords.count == 0, @"stale A words cleared on B");
            Check([panel.lastRestoredSequenceKey isEqual:@"B"], @"empty B restore remembered");
            Prepare(@"A", FixtureState(@"A", @"alpha"));
            [panel ensurePersistedStateLoaded];
            Check(panel.mutableWords.count == 1 && [panel.mutableWords[0].text isEqual:@"alpha"], @"A reloaded after B");
            PrintResult(testCase, panel);
        }} else if ([testCase isEqualToString:@"empty_state_style"]) {{
            Prepare(@"B", nil);
            CaptionHarness *panel = NewPanel(); AddControls(panel);
            [panel ensurePersistedStateLoaded];
            [panel.fontPopup selectItemWithTitle:@"Futura"];
            [panel fontChanged:panel.fontPopup];
            [panel ensurePersistedStateLoaded];
            Check([panel.style.font isEqual:@"Futura"], @"style-only edit survived empty restore");
            Check(panel.mutableWords.count == 0, @"empty sequence remained empty");
            PrintResult(testCase, panel);
        }} else if ([testCase isEqualToString:@"style_only_state"]) {{
            Prepare(@"A", StyleOnlyState(@"A"));
            CaptionHarness *panel = NewPanel(); AddControls(panel);
            // Make restore take the same UI synchronization path as the live
            // panel. The object is inert; syncUIFromStyle only updates controls.
            panel.panel = (NSPanel *)[NSObject new];
            [panel ensurePersistedStateLoaded];
            [panel.fontPopup selectItemWithTitle:@"Futura"];
            [panel fontChanged:panel.fontPopup];
            [panel ensurePersistedStateLoaded];
            Check([panel.style.font isEqual:@"Futura"], @"style-only draft survived repeat restore");
            Check(panel.mutableWords.count == 0, @"style-only state has no transcript words");
            PrintResult(testCase, panel);
        }} else if ([testCase isEqualToString:@"first_style_call"]) {{
            Prepare(@"A", FixtureState(@"A", @"alpha"));
            CaptionHarness *panel = NewPanel();
            SpliceKitCaptionStyle *style = [[SpliceKitCaptionStyle alloc] init]; style.font = @"Futura";
            [panel setStyle:style];
            Check(panel.mutableWords.count == 1 && [panel.mutableWords[0].text isEqual:@"alpha"], @"setStyle restored before mutation");
            Check([[panel currentStyle].font isEqual:@"Futura"], @"currentStyle returned applied style");
            PrintResult(testCase, panel);
        }} else {{
            return 2;
        }}
    }}
    return 0;
}}
'''


class CaptionControlRestoreTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != "Darwin":
            raise unittest.SkipTest("the production Objective-C harness requires macOS")
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="splicekit-caption-controls-")
        root = Path(cls.temp_dir.name)
        cls.source_path = root / "caption_controls_harness.m"
        cls.binary_path = root / "caption_controls_harness"
        cls.source_path.write_text(_harness_source())
        result = subprocess.run(
            ["clang", "-fobjc-arc", "-fmodules",
             "-fmodules-cache-path=" + str(root / "module-cache"),
             "-I", str(ROOT / "Sources"), str(cls.source_path),
             "-framework", "Foundation", "-framework", "AppKit",
             "-o", str(cls.binary_path)], capture_output=True, text=True,
        )
        if result.returncode:
            raise AssertionError(f"Objective-C control harness failed to compile:\n{result.stderr}")

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    def run_case(self, name):
        result = subprocess.run([str(self.binary_path), name], capture_output=True,
                                text=True, check=True)
        return json.loads(result.stdout)

    def test_cached_restore_and_real_appkit_controls(self):
        result = self.run_case("restore_controls")
        self.assertEqual(result["firstWord"], "alpha")
        self.assertEqual(result["font"], "Futura")
        self.assertEqual(result["grouping"], 2)

    def test_sequence_switch_clears_stale_words_and_reloads(self):
        result = self.run_case("switch_sequences")
        self.assertEqual(result["firstWord"], "alpha")
        self.assertEqual(result["wordCount"], 1)

    def test_empty_sequence_restore_is_idempotent_for_style_edits(self):
        result = self.run_case("empty_state_style")
        self.assertEqual(result["font"], "Futura")
        self.assertEqual(result["wordCount"], 0)

    def test_style_only_persisted_draft_is_not_reapplied_over_edit(self):
        result = self.run_case("style_only_state")
        self.assertEqual(result["font"], "Futura")
        self.assertEqual(result["wordCount"], 0)

    def test_first_style_call_restores_cached_transcript(self):
        result = self.run_case("first_style_call")
        self.assertEqual(result["firstWord"], "alpha")
        self.assertEqual(result["font"], "Futura")


if __name__ == "__main__":
    unittest.main()
