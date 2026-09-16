"""Executable regression tests for the Luna social-caption timing fixes.

The caption panel is an injected Objective-C component and cannot be linked as
an ordinary test target: most of its implementation refers to Final Cut Pro
classes.  These tests therefore compile a small macOS Objective-C harness at
test time.  The harness contains the production word model and the production
caption alignment/normalization/serialization methods extracted from the
source file, while providing only the panel state those methods require.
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
    """Extract a C/Objective-C declaration through its balanced body."""

    opening = source.find("{", start)
    if opening < 0:
        raise AssertionError(f"no body found at offset {start}")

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
    raise AssertionError("unbalanced Objective-C body")


def _method(source: str, signature: str, occurrence: int = 0) -> str:
    offset = -1
    for _ in range(occurrence + 1):
        offset = source.find(signature, offset + 1)
        if offset < 0:
            raise AssertionError(f"production method missing: {signature}")
    return _extract_braced(source, offset)


def _function(source: str, signature: str) -> str:
    offset = source.find(signature)
    if offset < 0:
        raise AssertionError(f"production helper missing: {signature}")
    return _extract_braced(source, offset)


def _harness_source() -> str:
    # These are copied mechanically from the production implementations at
    # test runtime.  Keeping extraction here makes a test failure meaningful if
    # a production selector is renamed or removed.
    word_end = _method(TRANSCRIPT, "- (double)endTime")
    word_set_end = _method(TRANSCRIPT, "- (void)setEndTime:")
    alignment_key = _function(CAPTION, "static NSString *SpliceKitCaption_alignmentKey")
    copy_word = _method(CAPTION, "- (SpliceKitTranscriptWord *)copyCaptionWord:")
    aligned = _method(
        CAPTION,
        "- (NSArray<SpliceKitTranscriptWord *> *)alignedCaptionWordsForTokens:",
    )
    frame_duration = _method(CAPTION, "- (double)captionFrameDurationSeconds", occurrence=1)
    normalized = _method(
        CAPTION,
        "- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:",
        occurrence=1,
    )
    frame_collision = _function(
        CAPTION,
        "static NSDictionary *SpliceKitCaption_frameCollisionDecision",
    )
    display_hold = _function(
        CAPTION,
        "static double SpliceKitCaption_displayEndForInterGroupGap",
    )
    position_clamp = _function(
        CAPTION,
        "static CGFloat SpliceKitCaption_clampedPositionY",
    )
    font_size_input = _function(
        CAPTION,
        "static double SpliceKitCaption_fontSizeFromControl",
    )
    font_size_action = _method(CAPTION, "- (void)fontSizeChanged:")
    save_channel = _function(
        CAPTION,
        "static BOOL SpliceKitCaption_saveChannelToEffectValues",
    )
    canonical_position = _function(
        CAPTION,
        "static NSUInteger SpliceKitCaption_canonicalPositionIndex",
    )
    safe_exit_block_start = CAPTION.find(
        "    // -[NSTask terminationStatus] throws if task is still running."
    )
    if safe_exit_block_start < 0:
        raise AssertionError("production NSTask exit-status guard missing")
    safe_exit_block_end = CAPTION.find(
        "    SpliceKitTranscriptDiag_logProcessExit(exitCode", safe_exit_block_start
    )
    if safe_exit_block_end < 0:
        raise AssertionError("production NSTask exit-status guard boundary missing")
    safe_exit_block = CAPTION[safe_exit_block_start:safe_exit_block_end]
    exit_status_helper = _function(
        CAPTION, "static int SpliceKitWhisperServe_exitStatus"
    )
    warm_progress_start = CAPTION.find(
        "                    // A warm helper serves many requests;"
    )
    warm_progress_end = CAPTION.find(
        "                    if (activeProgress) activeProgress(frac, msg);",
        warm_progress_start,
    )
    if warm_progress_start < 0 or warm_progress_end < 0:
        raise AssertionError("production warm progress callback path missing")
    warm_progress_block = CAPTION[
        warm_progress_start : warm_progress_end + len(
            "                    if (activeProgress) activeProgress(frac, msg);"
        )
    ]
    request_progress_start = CAPTION.find(
        "        @synchronized (sWhisperServeProgressSync) {\n"
        "            sWhisperServeProgress = [progress copy];"
    )
    request_progress_end = CAPTION.find(
        "        NSString *startupError", request_progress_start
    )
    if request_progress_start < 0 or request_progress_end < 0:
        raise AssertionError("production warm request progress reset path missing")
    request_progress_block = CAPTION[request_progress_start:request_progress_end]
    to_dict = _function(CAPTION, "static NSDictionary *SpliceKitCaption_transcriptWordToDictionary")
    from_dict = _function(CAPTION, "static SpliceKitTranscriptWord *SpliceKitCaption_transcriptWordFromDictionary")
    record_outcome = _method(
        CAPTION,
        "- (NSDictionary *)recordGenerationOutcome:",
        occurrence=1,
    )

    return f'''#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/message.h>
#import <math.h>
#import <stdlib.h>
#import "SpliceKitCaptionPanel.h"

void SpliceKit_log(NSString *format, ...) {{
    (void)format;
}}

static CGFloat sTestFontSize = 32.0;
@implementation SpliceKitCaptionStyle
- (CGFloat)fontSize {{ return sTestFontSize; }}
- (void)setFontSize:(CGFloat)value {{ sTestFontSize = value; }}
@end

@interface SaveChannelProbe : NSObject
@property (nonatomic) NSUInteger saveCount;
@property (nonatomic) void *lastChannel;
@end
@implementation SaveChannelProbe
- (id)ozChannel {{ return self; }}
- (void)saveDataForChannel:(void *)channel writeDescendants:(BOOL)descendants {{
    (void)descendants;
    self.saveCount++;
    self.lastChannel = channel;
}}
@end

@implementation SpliceKitTranscriptWord
{word_end}
{word_set_end}
@end

{alignment_key}
{to_dict}
{from_dict}
{frame_collision}
{display_hold}
{position_clamp}
{font_size_input}
{save_channel}
{canonical_position}

static NSTask *sWhisperServeTask = nil;
static void (^sWhisperServeProgress)(double, NSString *) = nil;
static NSObject *sWhisperServeProgressSync = nil;
static NSTimeInterval sWhisperServeLastProgressAt = 0;
{exit_status_helper}

static void ProductionDeliverWarmProgress(double frac, NSString *msg) {{
{warm_progress_block}
}}

static void ProductionSetWarmRequestProgress(void (^progress)(double, NSString *)) {{
    if (!sWhisperServeProgressSync) sWhisperServeProgressSync = [NSObject new];
{request_progress_block}
}}

// This is the exact production one-shot exit-status block, exercised with a
// task whose terminationStatus throws while it is still running.
static int ProductionSafeExitCode(NSTask *task) {{
{safe_exit_block}    return exitCode;
}}

@interface CaptionHarness : NSObject
@property (nonatomic, strong) NSMutableArray<SpliceKitTranscriptWord *> *mutableWords;
@property (nonatomic) int fdNum;
@property (nonatomic) int fdDen;
@property (nonatomic) double frameRate;
@property (nonatomic) SpliceKitCaptionStatus status;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, strong) NSDictionary *lastGenerateResult;
@property (atomic) BOOL generationInFlight;
@property (atomic) BOOL transcriptionInFlight;
@property (nonatomic, strong) NSSlider *fontSizeSlider;
@property (nonatomic, strong) NSTextField *fontSizeField;
@property (nonatomic, strong) SpliceKitCaptionStyle *style;
- (BOOL)captionSettingsMutable;
- (void)ensurePersistedStateLoaded;
- (void)updatePreview;
- (void)persistCaptionDraftStateForCurrentSequence;
- (SpliceKitTranscriptWord *)copyCaptionWord:(SpliceKitTranscriptWord *)source
                                        text:(NSString *)text
                                       start:(double)start
                                         end:(double)end
                                       index:(NSUInteger)index;
- (NSArray<SpliceKitTranscriptWord *> *)alignedCaptionWordsForTokens:(NSArray<NSString *> *)tokens
                                                        existingWords:(NSArray<SpliceKitTranscriptWord *> *)existingWords;
- (double)captionFrameDurationSeconds;
- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                                 context:(NSString *)context;
- (NSDictionary *)recordGenerationOutcome:(NSDictionary *)outcome;
@end

@implementation CaptionHarness
{_method(CAPTION, "- (BOOL)captionSettingsMutable")}
{font_size_action}
- (void)ensurePersistedStateLoaded {{}}
- (void)updatePreview {{}}
- (void)persistCaptionDraftStateForCurrentSequence {{}}
{frame_duration}
{copy_word}
{aligned}
{normalized}
{record_outcome}
@end

static SpliceKitTranscriptWord *MakeWord(NSString *text, double start, double end) {{
    SpliceKitTranscriptWord *word = [[SpliceKitTranscriptWord alloc] init];
    word.text = text;
    word.startTime = start;
    word.duration = end - start;
    word.confidence = 0.91;
    word.rawStartTime = start + 0.01;
    word.rawEndTime = end - 0.01;
    word.timingSource = @"fixture";
    word.timingQuality = @"acoustic";
    word.speaker = @"Host";
    word.clipHandle = @"clip-1";
    word.clipTimelineStart = 0.0;
    word.sourceMediaOffset = 0.25;
    word.sourceMediaTime = start + 10.0;
    word.sourceMediaPath = @"/tmp/source.mov";
    return word;
}}

static NSDictionary *WordInfo(SpliceKitTranscriptWord *word) {{
    return @{{
        @"text": word.text ?: @"",
        @"start": @(word.startTime),
        @"end": @(word.endTime),
        @"duration": @(word.duration),
        @"index": @(word.wordIndex),
        @"confidence": @(word.confidence),
        @"estimated": @(word.timingEstimated),
        @"overlaps": @(word.timingOverlaps),
        @"rawStart": @(word.rawStartTime),
        @"rawEnd": @(word.rawEndTime),
        @"timingSource": word.timingSource ?: @"",
        @"timingQuality": word.timingQuality ?: @"",
        @"displayAsSegment": @(word.displayAsSegment),
        @"speaker": word.speaker ?: @"",
        @"clipHandle": word.clipHandle ?: @"",
        @"clipTimelineStart": @(word.clipTimelineStart),
        @"sourceMediaOffset": @(word.sourceMediaOffset),
        @"sourceMediaTime": @(word.sourceMediaTime),
        @"sourceMediaPath": word.sourceMediaPath ?: @"",
    }};
}}

static NSArray *WordsInfo(NSArray *words) {{
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:words.count];
    for (SpliceKitTranscriptWord *word in words) [result addObject:WordInfo(word)];
    return result;
}}

static void PrintJSON(id object) {{
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    printf("%s\\n", json.UTF8String);
}}

static NSDictionary *GenerationOutcomeInfo(CaptionHarness *panel, NSDictionary *returned) {{
    return @{{
        @"returned": returned ?: [NSNull null],
        @"status": @(panel.status),
        @"error": panel.errorMessage ?: [NSNull null],
        @"lastGenerateResult": panel.lastGenerateResult ?: [NSNull null],
        @"generationInFlight": @(panel.generationInFlight),
    }};
}}

@interface ProbeTask : NSTask
{{
    BOOL _probeRunning;
    int _probeCode;
    BOOL _didTerminate;
    BOOL _didWait;
}}
- (instancetype)initWithRunning:(BOOL)running code:(int)code;
@property (nonatomic, readonly) BOOL didTerminate;
@property (nonatomic, readonly) BOOL didWait;
@end

@implementation ProbeTask
- (instancetype)initWithRunning:(BOOL)running code:(int)code {{
    self = [super init];
    if (self) {{ _probeRunning = running; _probeCode = code; }}
    return self;
}}
- (BOOL)isRunning {{ return _probeRunning; }}
- (int)terminationStatus {{
    if (_probeRunning) [NSException raise:@"ProbeStillRunning" format:@"unsafe read"];
    return _probeCode;
}}
- (void)terminate {{ _didTerminate = YES; }}
- (void)waitUntilExit {{ _didWait = YES; _probeRunning = NO; }}
- (BOOL)didTerminate {{ return _didTerminate; }}
- (BOOL)didWait {{ return _didWait; }}
@end

int main(int argc, const char **argv) {{
    @autoreleasepool {{
        NSString *mode = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"";
        CaptionHarness *panel = [[CaptionHarness alloc] init];
        panel.frameRate = 30.0;

        if ([mode isEqualToString:@"end_setter"]) {{
            SpliceKitTranscriptWord *word = MakeWord(@"word", 1.0, 2.0);
            word.endTime = 4.25;
            printf("{{\\"end\\":%.12f,\\"duration\\":%.12f}}\\n", word.endTime, word.duration);
        }} else if ([mode isEqualToString:@"normalize_overlap"]) {{
            NSArray *input = @[MakeWord(@"one", 0.0, 1.0),
                               MakeWord(@"two", 0.5, 2.0),
                               MakeWord(@"three", 1.2, 1.4)];
            NSArray *output = [panel normalizedCaptionWordsFromWords:input context:@"test"];
            PrintJSON(WordsInfo(output));
        }} else if ([mode isEqualToString:@"align_insert"]) {{
            NSArray *existing = @[MakeWord(@"one", 0.0, 1.0),
                                  MakeWord(@"two", 2.0, 3.0),
                                  MakeWord(@"three", 4.0, 5.0)];
            NSArray *output = [panel alignedCaptionWordsForTokens:@[@"one", @"new", @"two", @"three"]
                                                     existingWords:existing];
            PrintJSON(WordsInfo(output));
        }} else if ([mode isEqualToString:@"align_repeat"]) {{
            NSArray *existing = @[MakeWord(@"one", 0.0, 1.0),
                                  MakeWord(@"two", 1.0, 2.0),
                                  MakeWord(@"one", 2.0, 3.0)];
            NSArray *output = [panel alignedCaptionWordsForTokens:@[@"one", @"one", @"two", @"one"]
                                                     existingWords:existing];
            PrintJSON(WordsInfo(output));
        }} else if ([mode isEqualToString:@"align_substitute_delete"]) {{
            NSArray *existing = @[MakeWord(@"alpha", 0.0, 1.0),
                                  MakeWord(@"bravo", 1.5, 2.0),
                                  MakeWord(@"charlie", 3.0, 4.0)];
            NSArray *substitution = [panel alignedCaptionWordsForTokens:@[@"alpha", @"BETA", @"charlie"]
                                                           existingWords:existing];
            NSArray *deletion = [panel alignedCaptionWordsForTokens:@[@"alpha", @"charlie"]
                                                        existingWords:existing];
            PrintJSON(@{{
                @"substitution": WordsInfo(substitution),
                @"deletion": WordsInfo(deletion),
            }});
        }} else if ([mode isEqualToString:@"metadata_roundtrip"]) {{
            SpliceKitTranscriptWord *word = MakeWord(@"roundtrip", 1.0, 1.75);
            word.wordIndex = 7;
            word.timingEstimated = YES;
            word.timingOverlaps = YES;
            word.rawStartTime = 0.97;
            word.rawEndTime = 1.79;
            word.timingSource = @"whisper-token-alignment";
            word.timingQuality = @"estimated";
            word.displayAsSegment = YES;
            NSDictionary *encoded = SpliceKitCaption_transcriptWordToDictionary(word);
            SpliceKitTranscriptWord *decoded = SpliceKitCaption_transcriptWordFromDictionary(encoded);
            PrintJSON(WordInfo(decoded));
        }} else if ([mode isEqualToString:@"frame_collision_shrink"]) {{
            // The later requested start is 90; the preceding title ends at
            // the cursor (100). The production policy shortens that preceding
            // title to frame 90 and keeps the later start at frame 90.
            PrintJSON(SpliceKitCaption_frameCollisionDecision(90, 60, 100));
        }} else if ([mode isEqualToString:@"frame_collision_same_frame"]) {{
            PrintJSON(SpliceKitCaption_frameCollisionDecision(60, 60, 100));
        }} else if ([mode isEqualToString:@"frame_collision_no_previous_generator"]) {{
            // The pure decision still identifies the required shrink. The
            // caller's absent previous generator makes the runtime shrink
            // fail, but must not turn this into a cursor shift or a duplicate.
            PrintJSON(SpliceKitCaption_frameCollisionDecision(90, 60, 100));
        }} else if ([mode isEqualToString:@"display_hold"]) {{
            PrintJSON(@{{
                @"short": @(SpliceKitCaption_displayEndForInterGroupGap(10.0, 10.34, 0.45)),
                @"long": @(SpliceKitCaption_displayEndForInterGroupGap(10.0, 10.64, 0.45)),
                @"zero": @(SpliceKitCaption_displayEndForInterGroupGap(10.0, 10.0, 0.45)),
            }});
        }} else if ([mode isEqualToString:@"position_behavior"]) {{
            PrintJSON(@{{
                @"portrait": @(SpliceKitCaption_clampedPositionY(-961.768, 1920)),
                @"landscape": @(SpliceKitCaption_clampedPositionY(-961.768, 1080)),
                @"default": @(SpliceKitCaption_clampedPositionY(-961.768, 0)),
                @"canonical": @(SpliceKitCaption_canonicalPositionIndex(@[@3, @1, @2])),
            }});
        }} else if ([mode isEqualToString:@"caption_controls"]) {{
            NSSlider *slider = [[NSSlider alloc] init];
            slider.minValue = 20.0;
            slider.maxValue = 120.0;
            slider.doubleValue = 83.0;
            NSTextField *field = [[NSTextField alloc] init];
            field.stringValue = @"47";
            double fromField = SpliceKitCaption_fontSizeFromControl(field, slider, field);
            double fromSlider = SpliceKitCaption_fontSizeFromControl(slider, slider, field);
            panel.fontSizeSlider = slider;
            panel.fontSizeField = field;
            panel.style = [[SpliceKitCaptionStyle alloc] init];
            [panel fontSizeChanged:field];
            panel.transcriptionInFlight = NO;
            panel.generationInFlight = NO;
            PrintJSON(@{{
                @"fromField": @(fromField),
                @"fromSlider": @(fromSlider),
                @"actionValue": @(panel.style.fontSize),
                @"editableActionAllowed": @([panel captionSettingsMutable]),
            }});
        }} else if ([mode isEqualToString:@"position_save"]) {{
            SaveChannelProbe *effect = [[SaveChannelProbe alloc] init];
            SaveChannelProbe *channel = [[SaveChannelProbe alloc] init];
            BOOL saved = SpliceKitCaption_saveChannelToEffectValues(effect, channel, YES);
            BOOL failed = SpliceKitCaption_saveChannelToEffectValues([NSObject new], channel, YES);
            PrintJSON(@{{@"saved": @(saved), @"saveCount": @(effect.saveCount),
                        @"hasChannel": @(effect.lastChannel == (__bridge void *)channel),
                        @"failed": @(!failed)}});
        }} else if ([mode isEqualToString:@"safe_exit_not_running"]) {{
            ProbeTask *task = [[ProbeTask alloc] initWithRunning:NO code:7];
            int code = ProductionSafeExitCode(task);
            PrintJSON(@{{@"exitCode": @(code), @"terminated": @(task.didTerminate), @"waited": @(task.didWait)}});
        }} else if ([mode isEqualToString:@"safe_exit_running"]) {{
            ProbeTask *task = [[ProbeTask alloc] initWithRunning:YES code:9];
            int code = ProductionSafeExitCode(task);
            PrintJSON(@{{@"exitCode": @(code), @"terminated": @(task.didTerminate), @"waited": @(task.didWait)}});
        }} else if ([mode isEqualToString:@"serve_exit_status_running"]) {{
            ProbeTask *task = [[ProbeTask alloc] initWithRunning:YES code:11];
            sWhisperServeTask = task;
            PrintJSON(@{{@"exitCode": @(SpliceKitWhisperServe_exitStatus())}});
        }} else if ([mode isEqualToString:@"serve_exit_status_stopped"]) {{
            ProbeTask *task = [[ProbeTask alloc] initWithRunning:NO code:13];
            sWhisperServeTask = task;
            PrintJSON(@{{@"exitCode": @(SpliceKitWhisperServe_exitStatus())}});
        }} else if ([mode isEqualToString:@"warm_progress_callback"]) {{
            NSMutableArray *events = [NSMutableArray array];
            if (!sWhisperServeProgressSync) sWhisperServeProgressSync = [NSObject new];
            sWhisperServeProgress = [^(double frac, NSString *msg) {{
                [events addObject:[NSString stringWithFormat:@"old:%.2f:%@", frac, msg]];
            }} copy];
            ProductionDeliverWarmProgress(0.1, @"first");
            sWhisperServeProgress = [^(double frac, NSString *msg) {{
                [events addObject:[NSString stringWithFormat:@"current:%.2f:%@", frac, msg]];
            }} copy];
            ProductionDeliverWarmProgress(0.8, @"second");
            PrintJSON(@{{@"events": events}});
        }} else if ([mode isEqualToString:@"warm_progress_reset"]) {{
            if (!sWhisperServeProgressSync) sWhisperServeProgressSync = [NSObject new];
            sWhisperServeLastProgressAt = 1.0;
            ProductionSetWarmRequestProgress(^(double frac, NSString *msg) {{ (void)frac; (void)msg; }});
            PrintJSON(@{{@"reset": @(sWhisperServeLastProgressAt > 1.0)}});
        }} else if ([mode isEqualToString:@"generation_outcome_error"]) {{
            panel.status = SpliceKitCaptionStatusGenerating;
            panel.generationInFlight = YES;
            NSDictionary *returned = [panel recordGenerationOutcome:@{{
                @"status": @"error",
                @"error": @"timeline changed before insertion",
            }}];
            PrintJSON(GenerationOutcomeInfo(panel, returned));
        }} else if ([mode isEqualToString:@"generation_outcome_busy"]) {{
            panel.status = SpliceKitCaptionStatusGenerating;
            panel.generationInFlight = YES;
            panel.errorMessage = @"active job error";
            panel.lastGenerateResult = @{{@"status": @"generating", @"job": @"active"}};
            NSDictionary *returned = [panel recordGenerationOutcome:@{{
                @"status": @"busy",
                @"error": @"another request was rejected",
            }}];
            PrintJSON(GenerationOutcomeInfo(panel, returned));
        }} else if ([mode isEqualToString:@"generation_outcome_nil"]) {{
            panel.status = SpliceKitCaptionStatusGenerating;
            panel.generationInFlight = YES;
            NSDictionary *returned = [panel recordGenerationOutcome:nil];
            PrintJSON(GenerationOutcomeInfo(panel, returned));
        }} else {{
            fprintf(stderr, "unknown mode\\n");
            return 2;
        }}
    }}
    return 0;
}}
'''


class CaptionBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != "Darwin":
            raise unittest.SkipTest("the production Objective-C harness requires macOS")
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="splicekit-caption-tests-")
        cls.source_path = Path(cls.temp_dir.name) / "caption_harness.m"
        cls.binary_path = Path(cls.temp_dir.name) / "caption_harness"
        cls.source_path.write_text(_harness_source())
        result = subprocess.run(
            [
                "clang",
                "-fobjc-arc",
                "-fmodules",
                "-fmodules-cache-path=" + str(Path(cls.temp_dir.name) / "module-cache"),
                "-I",
                str(ROOT / "Sources"),
                "-framework",
                "Foundation",
                "-framework",
                "AppKit",
                str(cls.source_path),
                "-o",
                str(cls.binary_path),
            ],
            capture_output=True,
            text=True,
        )
        if result.returncode:
            raise AssertionError(f"Objective-C harness failed to compile:\n{result.stderr}")

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    @classmethod
    def run_harness(cls, mode: str):
        result = subprocess.run(
            [str(cls.binary_path), mode], capture_output=True, text=True, check=True
        )
        return json.loads(result.stdout)

    def test_end_time_setter_updates_authoritative_duration(self):
        result = self.run_harness("end_setter")
        self.assertAlmostEqual(result["end"], 4.25)
        self.assertAlmostEqual(result["duration"], 3.25)

    def test_normalization_preserves_overlaps_without_cascading_shifts(self):
        words = self.run_harness("normalize_overlap")
        self.assertEqual([word["text"] for word in words], ["one", "two", "three"])
        self.assertEqual([(word["start"], word["end"]) for word in words],
                         [(0.0, 1.0), (0.5, 2.0), (1.2, 1.4)])
        self.assertTrue(words[0]["overlaps"])
        self.assertTrue(words[1]["overlaps"])
        self.assertTrue(words[2]["overlaps"])

    def test_lcs_insertion_preserves_all_unaffected_anchors(self):
        words = self.run_harness("align_insert")
        self.assertEqual([word["text"] for word in words], ["one", "new", "two", "three"])
        self.assertEqual([(word["start"], word["end"]) for word in words],
                         [(0.0, 1.0), (1.0, 2.0), (2.0, 3.0), (4.0, 5.0)])
        self.assertTrue(words[1]["estimated"])
        self.assertEqual(words[1]["timingSource"], "transcript-edit-local-interpolation")

    def test_lcs_repeated_token_insertion_chooses_monotonic_anchors(self):
        words = self.run_harness("align_repeat")
        self.assertEqual([word["text"] for word in words], ["one", "one", "two", "one"])
        self.assertEqual([(word["start"], word["end"]) for word in words[:1]], [(0.0, 1.0)])
        self.assertAlmostEqual(words[1]["start"], 1.0)
        self.assertAlmostEqual(words[1]["end"], 1.000001, places=6)
        self.assertEqual([(word["start"], word["end"]) for word in words[2:]],
                         [(1.0, 2.0), (2.0, 3.0)])
        self.assertTrue(words[1]["estimated"])
        self.assertEqual((words[2]["start"], words[2]["end"]), (1.0, 2.0))

    def test_same_count_substitution_is_local_and_deletion_keeps_pause_gap(self):
        result = self.run_harness("align_substitute_delete")
        substitution = result["substitution"]
        self.assertEqual([(word["start"], word["end"]) for word in substitution],
                         [(0.0, 1.0), (1.5, 3.0), (3.0, 4.0)])
        self.assertTrue(substitution[1]["estimated"])
        deletion = result["deletion"]
        self.assertEqual([word["text"] for word in deletion], ["alpha", "charlie"])
        self.assertEqual([(word["start"], word["end"]) for word in deletion],
                         [(0.0, 1.0), (3.0, 4.0)])

    def test_word_metadata_round_trips_without_loss(self):
        word = self.run_harness("metadata_roundtrip")
        self.assertEqual(word["text"], "roundtrip")
        self.assertEqual(word["index"], 7)
        self.assertEqual((word["start"], word["end"], word["duration"]),
                         (1.0, 1.75, 0.75))
        self.assertAlmostEqual(word["confidence"], 0.91)
        self.assertTrue(word["estimated"])
        self.assertTrue(word["overlaps"])
        self.assertEqual((word["rawStart"], word["rawEnd"]), (0.97, 1.79))
        self.assertEqual(word["timingSource"], "whisper-token-alignment")
        self.assertEqual(word["timingQuality"], "estimated")
        self.assertTrue(word["displayAsSegment"])
        self.assertEqual(word["speaker"], "Host")
        self.assertEqual(word["clipHandle"], "clip-1")
        self.assertAlmostEqual(word["sourceMediaOffset"], 0.25)
        self.assertAlmostEqual(word["sourceMediaTime"], 11.0)
        self.assertEqual(word["sourceMediaPath"], "/tmp/source.mov")

    def test_frame_collision_shrink_preserves_later_requested_start(self):
        decision = self.run_harness("frame_collision_shrink")
        self.assertEqual(decision["status"], "shortenPrevious")
        self.assertEqual(decision["previousEndFrames"], 90)
        self.assertEqual(decision["startFrames"], 90)

    def test_frame_collision_on_same_frame_is_explicitly_skipped(self):
        decision = self.run_harness("frame_collision_same_frame")
        self.assertEqual(decision["status"], "skipDuplicateFrame")
        self.assertEqual(decision["startFrames"], 60)

    def test_frame_collision_requires_previous_generator_for_runtime_shrink(self):
        # The production helper is intentionally pure and returns the policy;
        # addCaptionTitlesDirectlyToTimeline applies it only when its previous
        # generator exists. This verifies the no-generator path does not ask
        # for a cursor shift or silently classify the entry as a duplicate.
        decision = self.run_harness("frame_collision_no_previous_generator")
        self.assertEqual(decision["status"], "shortenPrevious")
        self.assertEqual(decision["previousEndFrames"], 90)
        self.assertEqual(decision["startFrames"], 90)

    def test_exit_status_reads_a_completed_task_without_forcing_wait(self):
        result = self.run_harness("safe_exit_not_running")
        self.assertEqual(result, {"exitCode": 7, "terminated": False, "waited": False})

    def test_exit_status_waits_for_a_running_task_before_reading_status(self):
        # ProbeTask raises if terminationStatus is read while running, so this
        # executes the production guard rather than checking its source text.
        result = self.run_harness("safe_exit_running")
        self.assertEqual(result, {"exitCode": 9, "terminated": True, "waited": True})

    def test_warm_helper_exit_status_never_reads_a_live_task(self):
        self.assertEqual(self.run_harness("serve_exit_status_running"), {"exitCode": -1})
        self.assertEqual(self.run_harness("serve_exit_status_stopped"), {"exitCode": 13})

    def test_warm_helper_progress_uses_the_current_request_callback(self):
        result = self.run_harness("warm_progress_callback")
        self.assertEqual(result["events"], ["old:0.10:first", "current:0.80:second"])

    def test_warm_request_resets_the_progress_watchdog_timestamp(self):
        self.assertEqual(self.run_harness("warm_progress_reset"), {"reset": True})

    def test_generation_error_records_observable_status_error_and_result(self):
        result = self.run_harness("generation_outcome_error")
        expected = {
            "status": "error",
            "error": "timeline changed before insertion",
        }
        self.assertEqual(result["returned"], expected)
        self.assertEqual(result["status"], 4)  # SpliceKitCaptionStatusError
        self.assertEqual(result["error"], expected["error"])
        self.assertEqual(result["lastGenerateResult"], expected)
        self.assertTrue(result["generationInFlight"])

    def test_busy_generation_result_does_not_overwrite_active_job_state(self):
        result = self.run_harness("generation_outcome_busy")
        self.assertEqual(result["returned"], {
            "status": "busy",
            "error": "another request was rejected",
        })
        self.assertEqual(result["status"], 3)  # SpliceKitCaptionStatusGenerating
        self.assertEqual(result["error"], "active job error")
        self.assertEqual(result["lastGenerateResult"], {
            "status": "generating",
            "job": "active",
        })
        self.assertTrue(result["generationInFlight"])

    def test_nil_generation_outcome_becomes_observable_error(self):
        result = self.run_harness("generation_outcome_nil")
        expected = {
            "status": "error",
            "error": "Caption generation returned no result",
        }
        self.assertEqual(result["returned"], expected)
        self.assertEqual(result["status"], 4)  # SpliceKitCaptionStatusError
        self.assertEqual(result["error"], expected["error"])
        self.assertEqual(result["lastGenerateResult"], expected)
        self.assertTrue(result["generationInFlight"])

    def test_inter_group_display_hold_is_bounded_and_keeps_word_anchors(self):
        result = self.run_harness("display_hold")
        self.assertAlmostEqual(result["short"], 10.34, places=6)
        self.assertAlmostEqual(result["long"], 10.0, places=6)
        self.assertAlmostEqual(result["zero"], 10.0, places=6)

    def test_position_clamp_and_canonical_transform_selection_are_behavioral(self):
        result = self.run_harness("position_behavior")
        self.assertAlmostEqual(result["portrait"], -486.0, places=3)
        self.assertAlmostEqual(result["landscape"], -486.0, places=3)
        self.assertAlmostEqual(result["default"], -486.0, places=3)
        self.assertEqual(result["canonical"], 1)

    def test_caption_controls_keep_sender_value_and_allow_empty_state_edits(self):
        result = self.run_harness("caption_controls")
        self.assertEqual(result["fromField"], 47.0)
        self.assertEqual(result["fromSlider"], 83.0)
        self.assertEqual(result["actionValue"], 47.0)
        self.assertTrue(result["editableActionAllowed"])

    def test_position_save_helper_serializes_the_canonical_channel(self):
        result = self.run_harness("position_save")
        self.assertEqual(result, {"saved": True, "saveCount": 1, "hasChannel": True, "failed": True})


if __name__ == "__main__":
    unittest.main()
