#!/usr/bin/env python3
import unittest
import subprocess
import tempfile
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
PANEL = REPO_ROOT / "Sources" / "SpliceKitTranscriptPanel.m"
HEADER = REPO_ROOT / "Sources" / "SpliceKitTranscriptPanel.h"
SERVER = REPO_ROOT / "Sources" / "SpliceKitServer.m"


def source(path):
    return path.read_text(encoding="utf-8")


def method_body(text, signature):
    start = text.index(signature)
    brace = text.index("{", start)
    depth = 0
    for index in range(brace, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[brace + 1:index]
    raise AssertionError(f"Unterminated method: {signature}")


class TranscriptSilenceAccuracyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.panel = source(PANEL)
        cls.header = source(HEADER)
        cls.server = source(SERVER)
        cls.batch_delete = method_body(
            cls.panel,
            "- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration",
        )

    def test_audio_first_mode_uses_one_frame_minimum_and_safe_voice_edges(self):
        self.assertIn("minimum cut: one frame", self.header)
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("self.silenceThreshold = 1.0 / MAX(self.frameRate, 1.0)", detector)
        self.assertIn("MAX(kSpliceKitMinimumVoiceEdgeProtectionSeconds", detector)
        self.assertIn(
            "kSpliceKitMinimumVoiceEdgeProtectionFrames * exactFrameDuration",
            detector,
        )
        self.assertIn("self.audioVoicePadding = voicePadding", detector)
        self.assertNotIn("self.audioVoicePadding = 0.0", detector)
        # The protection is already part of the detected voice mask. The delete
        # path must apply those exact confirmed ranges without adding another,
        # unrelated silence-side buffer.
        self.assertIn(
            "deleteTimelineRange:silence.startTime end:silence.endTime",
            self.batch_delete,
        )
        self.assertNotIn("boundaryPadding", self.header)

    def test_ui_and_rpc_report_voice_edge_protection(self):
        preset = method_body(self.panel, "- (void)silencePresetChanged:(NSPopUpButton *)sender")
        self.assertIn("self.audioVoicePadding = 0.150", preset)
        self.assertIn("self.audioVoicePadding = 0.150", preset)
        self.assertIn("self.audioMinimumPauseDuration", preset)
        self.assertIn("voice-edge protection", preset)

        remove_clicked = method_body(
            self.panel,
            "- (void)deleteSilencesClicked:(id)sender {",
        )
        self.assertIn("edge protection", remove_clicked)

        state = method_body(self.panel, "- (NSDictionary *)getState {")
        self.assertIn('@"voiceEdgeProtection"', state)
        self.assertIn('@"voiceEdgeProtectionFrames"', state)

    def test_descending_deletes_keep_original_earlier_coordinates(self):
        self.assertIn("a.startTime > b.startTime", self.batch_delete)
        self.assertIn(
            "deleteTimelineRange:silence.startTime end:silence.endTime",
            self.batch_delete,
        )
        self.assertNotIn("silence.startTime - totalTimeRemoved", self.batch_delete)
        self.assertNotIn("silence.endTime - totalTimeRemoved", self.batch_delete)

    def test_one_frame_delete_selects_exact_bladed_object(self):
        delete_range = method_body(
            self.panel,
            "- (NSDictionary *)deleteTimelineRange:(double)deleteStart end:(double)deleteEnd",
        )
        self.assertIn("effectiveRangeOfObject:", delete_range)
        self.assertIn("setSelectedItems:", delete_range)
        self.assertIn("exactItem", delete_range)
        self.assertNotIn("selectClipAtPlayhead:", delete_range)
        self.assertIn("indexOfObjectIdenticalTo:exactItem", delete_range)

    def test_timeline_delete_verifies_actual_duration_change(self):
        delete_range = method_body(
            self.panel,
            "- (NSDictionary *)deleteTimelineRange:(double)deleteStart end:(double)deleteEnd",
        )
        self.assertIn("durationBefore", delete_range)
        self.assertIn("durationAfter", delete_range)
        self.assertIn("actualRemoved", delete_range)
        self.assertIn("durationMatches", delete_range)
        self.assertIn("targetRemoved", delete_range)
        self.assertIn('@"verified": @YES', delete_range)
        self.assertIn("Timeline deletion did not remove the requested duration", delete_range)

    def test_timeline_duration_uses_spine_geometry_for_synchronized_clips(self):
        duration = method_body(
            self.panel,
            "- (double)durationSecondsForSequence:(id)sequence {",
        )
        self.assertIn("primaryObject", duration)
        self.assertIn("containedItems", duration)
        self.assertIn("effectiveRangeOfObject:", duration)
        self.assertIn("timelineEnd = MAX(timelineEnd, start + itemDuration)", duration)
        self.assertNotIn("@selector(duration)", duration)

    def test_reported_removed_time_uses_verified_timeline_duration(self):
        self.assertIn('totalTimeRemoved += [result[@"duration"] doubleValue]', self.batch_delete)
        self.assertNotIn("totalTimeRemoved += silence.duration", self.batch_delete)

    def test_batch_delete_verifies_audio_without_retranscription(self):
        self.assertIn("[self scheduleAudioSilenceRedetection]", self.batch_delete)
        self.assertIn('response[@"audioVerificationScheduled"] = @YES', self.batch_delete)
        self.assertNotIn("[self scheduleRetranscribe]", self.batch_delete)
        self.assertNotIn("[self resyncTimestampsFromTimeline]", self.batch_delete)
        refresh = method_body(self.panel, "- (void)scheduleAudioSilenceRedetection {")
        self.assertIn("[self detectAudioSilencesWithCompletion:nil]", refresh)
        self.assertNotIn("transcribeTimeline", refresh)

    def test_bulk_delete_never_uses_transcript_only_pauses(self):
        self.assertGreaterEqual(self.panel.count("silence.inferred = YES"), 3)
        self.assertIn("SpliceKitTranscriptSilenceIsConfirmed", self.batch_delete)
        self.assertNotIn("includeInferred", self.header)
        self.assertNotIn("includeInferred", self.batch_delete)

    def test_destructive_path_requires_ffmpeg_confirmation(self):
        self.assertIn("SpliceKitTranscriptSilenceIsConfirmed", self.batch_delete)

    def test_audio_detector_requires_vad_and_ffmpeg_energy_agreement(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("ffmpegSilencesForPath", detector)
        self.assertIn("vadSpeechForPath", detector)
        self.assertIn("SpliceKitTranscript_planSilenceEvidence", detector)
        self.assertIn("self.audioVoiceMinimumEvidence", detector)
        self.assertIn("silence.selectedForRemoval = YES", detector)

    def test_production_planner_behavior_harness(self):
        """Compile and execute the production static range planner itself."""
        def extract(signature):
            start = self.panel.index(signature)
            brace = self.panel.index("{", start)
            depth = 0
            for i in range(brace, len(self.panel)):
                if self.panel[i] == "{": depth += 1
                elif self.panel[i] == "}":
                    depth -= 1
                    if depth == 0: return self.panel[start:i + 1]
            raise AssertionError(signature)

        helpers = "\n\n".join(extract(s) for s in (
            "static NSArray<NSDictionary *> *SpliceKitTranscript_mergeTimeRanges(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_intersectTimeRanges(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_complementTimeRanges(",
            "static double SpliceKitTranscript_vadCoverageDuration(",
            "static NSDictionary *SpliceKitTranscript_planSilenceEvidence(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_deepQuietEvidence(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_resolveDeepQuiet(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_combineSilencePlacements(",
            "static NSDictionary *SpliceKitTranscript_mapSilenceCut(",
        ))
        source = """#import <Foundation/Foundation.h>
#include <math.h>
%s
int main(void) {
 @autoreleasepool {
  // DJI MOV regression: video ends 16 ms after decoded audio. Keep the
  // usable silence plan, but never infer silence in the missing audio tail.
  double covered=SpliceKitTranscript_vadCoverageDuration(202.92,202.9360666667);
  if (covered != 202.92) return 60;
  if (SpliceKitTranscript_vadCoverageDuration(202.88,202.9360666667) != 0.0) return 61;
  if (SpliceKitTranscript_vadCoverageDuration(3599,3600) != 0.0) return 62;
  if (SpliceKitTranscript_vadCoverageDuration(0,202.9360666667) != 0.0) return 63;
  if (SpliceKitTranscript_vadCoverageDuration(NAN,202.9360666667) != 0.0) return 64;
  if (SpliceKitTranscript_vadCoverageDuration(203,202.9360666667) != 202.9360666667) return 65;
  NSArray *coverageRange=@[@{@"start":@0,@"end":@(covered)}];
  NSArray *tailQuiet=SpliceKitTranscript_intersectTimeRanges(
    @[@{@"start":@201,@"end":@202.9360666667}],coverageRange);
  NSDictionary *tailPlan=SpliceKitTranscript_planSilenceEvidence(tailQuiet,@[],covered,.05);
  if ([tailPlan[@"confirmed"] count] != 1 || [tailPlan[@"confirmed"][0][@"end"] doubleValue] != covered) return 66;
  NSArray *tailDeep=SpliceKitTranscript_intersectTimeRanges(
    @[@{@"start":@201,@"end":@202.9360666667}],coverageRange);
  NSArray *tailRecovered=SpliceKitTranscript_deepQuietEvidence(tailQuiet,tailDeep,.2);
  if ([tailRecovered count] != 1 || [tailRecovered[0][@"end"] doubleValue] != covered) return 67;
  // Pauses reported at 00:05:01 / 00:10:13 after the first ripple pass.
  // Broad Silero segments span both pauses, but room-tone corroboration at
  // -46 dB recovers them while the strong speech frame before the second
  // pause still constrains its start.
  NSArray *missed=@[@{@"start":@7.088687,@"end":@8.023438},@{@"start":@12.458812,@"end":@12.953708}];
  NSArray *roomTone=@[@{@"start":@7.204187,@"end":@7.978813},@{@"start":@12.547062,@"end":@12.952750}];
  NSArray *clearVoice=@[@{@"start":@6.656,@"end":@7.168},@{@"start":@12.288,@"end":@12.544}];
  NSArray *roomConfirmed=SpliceKitTranscript_resolveDeepQuiet(missed,roomTone,clearVoice,203,.2);
  if ([roomConfirmed count] != 2) return 68;
  if ([roomConfirmed[1][@"start"] doubleValue] != 12.544) return 69;
  if (!SpliceKitTranscript_mapSilenceCut(roomConfirmed[0],3.9039,13.6136,1.768433333,.2,.12,.05)) return 70;
  if (!SpliceKitTranscript_mapSilenceCut(roomConfirmed[1],3.9039,13.6136,1.768433333,.2,.12,.05)) return 71;
  // Even very quiet corroboration cannot authorize removing strong speech.
  if ([SpliceKitTranscript_intersectTimeRanges(roomConfirmed,
       SpliceKitTranscript_complementTimeRanges(missed,0,203)) count] != 0) return 72;
  // REA regression: coarse strong VAD frames overlap measured silence at
  // word edges. A 1.85 ms spike also splits the pause at 00:09:02.
  NSArray *reaQuiet=SpliceKitTranscript_mergeTimeRanges(@[
    @{@"start":@3.770604,@"end":@5.609854},
    @{@"start":@14.991208,@"end":@16.839833},
    @{@"start":@16.841687,@"end":@16.935750},
    @{@"start":@26.613542,@"end":@27.506542}],.005);
  NSArray *reaDeep=SpliceKitTranscript_mergeTimeRanges(@[
    @{@"start":@3.912896,@"end":@5.605833},
    @{@"start":@14.996229,@"end":@15.010583},
    @{@"start":@15.027771,@"end":@15.079250},
    @{@"start":@15.079625,@"end":@15.220250},
    @{@"start":@15.220313,@"end":@16.837729},
    @{@"start":@16.843708,@"end":@16.935417},
    @{@"start":@26.617021,@"end":@27.502146}],.005);
  NSArray *reaCore=@[@{@"start":@5.376,@"end":@5.888},
    @{@"start":@14.592,@"end":@15.36},
    @{@"start":@16.896,@"end":@17.408},
    @{@"start":@26.368,@"end":@26.88},
    @{@"start":@27.136,@"end":@27.392}];
  NSArray *reaRecovered=SpliceKitTranscript_resolveDeepQuiet(reaQuiet,reaDeep,reaCore,395,.2);
  double files[]={5.2481333333,9.3188666667,16.6929,22.8991};
  double lengths[]={1.0343666667,6.1728333333,5.9726333333,8.7420666667};
  double offsets[]={1.8685333333,2.9029,9.0757333333,15.0483666667};
  double examples[]={1.8685333333,8.7087,9.0757333333,18.9189};
  for (int i=0;i<4;i++) {
    BOOL found=NO;
    for (NSDictionary *range in reaRecovered) {
      NSDictionary *mapped=SpliceKitTranscript_mapSilenceCut(range,files[i],files[i]+lengths[i],offsets[i],.2,.12,0);
      if (!mapped) continue;
      double frame=1001.0/30000.0;
      double start=ceil([mapped[@"start"] doubleValue]/frame-1e-9)*frame;
      double end=floor([mapped[@"end"] doubleValue]/frame+1e-9)*frame;
      if (end-start>=frame-1e-6 && start<examples[i]+.3 && end>examples[i]-.1) found=YES;
    }
    if (!found) return 80+i;
  }
  // A strong speech frame with only a brief quiet patch stays protected.
  NSArray *word=@[@{@"start":@10,@"end":@10.256}];
  if ([SpliceKitTranscript_resolveDeepQuiet(word,@[@{@"start":@10,@"end":@10.14}],word,20,.2) count] != 0) return 84;
  // A real 30 ms sound must not be bridged as a millisecond transient.
  if ([SpliceKitTranscript_mergeTimeRanges(@[@{@"start":@0,@"end":@.3},@{@"start":@.33,@"end":@.6}],.005) count] != 2) return 85;
  NSArray *q=@[@{@"start":@0,@"end":@1},@{@"start":@3,@"end":@4}];
  NSArray *s=@[@{@"start":@1,@"end":@2}];
  NSDictionary *p=SpliceKitTranscript_planSilenceEvidence(q,s,4,.05);
  if ([p[@"confirmed"] count] != 2) return 1;
  if ([p[@"confirmed"][0][@"start"] doubleValue] != 0.0 || [p[@"confirmed"][0][@"end"] doubleValue] != 1.0) return 2;
  if ([p[@"uncertain"] count] == 0) return 3;
  if ([SpliceKitTranscript_planSilenceEvidence(q,@[],4,.05)[@"confirmed"] count] != 2) return 4;
  NSArray *quietSpeech=@[@{@"start":@0,@"end":@2}];
  if ([SpliceKitTranscript_planSilenceEvidence(quietSpeech,quietSpeech,2,.05)[@"confirmed"] count] != 0) return 5;
  if ([SpliceKitTranscript_planSilenceEvidence(@[],s,4,.05)[@"confirmed"] count] != 0) return 6;
  if ([SpliceKitTranscript_intersectTimeRanges(q,@[]) count] != 0) return 7;
  NSArray *pause=@[@{@"start":@0.1,@"end":@0.5}];
  NSDictionary *pausePlan=SpliceKitTranscript_planSilenceEvidence(pause,@[],0.6,.3);
  if ([pausePlan[@"confirmed"] count] != 1 || [pausePlan[@"confirmed"][0][@"end"] doubleValue] != .5) return 10;
  NSArray *merged=SpliceKitTranscript_mergeTimeRanges(@[@{@"start":@24.442083,@"end":@25.265208},@{@"start":@25.266437,@"end":@26.490625}],.01);
  if ([merged count] != 1 || [merged[0][@"start"] doubleValue] != 24.442083 || [merged[0][@"end"] doubleValue] != 26.490625) return 11;
  NSArray *broad=@[@{@"start":@11.824417, @"end":@14.680917},@{@"start":@24.290479, @"end":@26.490708}];
  NSArray *deep=@[@{@"start":@11.8885, @"end":@14.66925},@{@"start":@24.442083, @"end":@25.265208},@{@"start":@25.266437, @"end":@26.490625}];
  NSArray *recovered=SpliceKitTranscript_deepQuietEvidence(broad,deep,.30);
  if ([recovered count] != 2) return 8;
  if ([recovered[0][@"start"] doubleValue] != 11.824417 || [recovered[0][@"end"] doubleValue] != 14.680917) return 9;
  if ([recovered[1][@"start"] doubleValue] != 24.290479 || [recovered[1][@"end"] doubleValue] != 26.490708) return 12;
  NSArray *smallQuiet=@[@{@"start":@1.283083,@"end":@1.595021},@{@"start":@5.002375,@"end":@5.436479},@{@"start":@87.729604,@"end":@88.192229},@{@"start":@299.111104,@"end":@299.975271}];
  NSArray *smallDeep=@[@{@"start":@1.283083,@"end":@1.595021},@{@"start":@5.002375,@"end":@5.436479},@{@"start":@87.729604,@"end":@88.192229},@{@"start":@299.111104,@"end":@299.975271}];
  NSArray *smallRecovered=SpliceKitTranscript_deepQuietEvidence(smallQuiet,smallDeep,.05);
  if ([smallRecovered count] != 4 || fabs([smallRecovered[0][@"start"] doubleValue]-1.283083)>1e-6 || fabs([smallRecovered[3][@"end"] doubleValue]-299.975271)>1e-6) return 20;
  NSDictionary *cut=SpliceKitTranscript_mapSilenceCut(@{@"start":@1,@"end":@1.4},0,2,0,.3,.1,.15);
  if (!cut || fabs([cut[@"start"] doubleValue] - 1.1) > 1e-6 || fabs([cut[@"end"] doubleValue] - 1.3) > 1e-6) return 13;
  NSDictionary *retained=SpliceKitTranscript_mapSilenceCut(@{@"start":@1,@"end":@1.4},0,2,0,.3,.1,.3);
  if (!retained || fabs([retained[@"end"] doubleValue] - [retained[@"start"] doubleValue] - .1) > 1e-6) return 14;
  NSDictionary *leading=SpliceKitTranscript_mapSilenceCut(@{@"start":@0,@"end":@1},0,2,0,.3,.1,.2);
  if (!leading || [leading[@"start"] doubleValue] != 0 || [leading[@"end"] doubleValue] != .8) return 15;
  NSDictionary *placements=@{@"i":[NSSet setWithObjects:@"same|0",@"same|2",nil]};
  NSDictionary *coverage=@{@"same|0":@{@"start":@0,@"end":@1},@"same|2":@{@"start":@0.5,@"end":@1.5}};
  NSDictionary *masks=@{@"same|0":@[@{@"start":@0,@"end":@1}],@"same|2":@[@{@"start":@0.5,@"end":@1.5}]};
  NSArray *combined=SpliceKitTranscript_combineSilencePlacements(placements,coverage,masks);
  // Each source constrains only its active coverage. Both are quiet, so the
  // combined quiet interval includes their non-overlapping tails.
  if ([combined count] != 1 || fabs([combined[0][@"start"] doubleValue]) > 1e-6 || fabs([combined[0][@"end"] doubleValue] - 1.5) > 1e-6) return 16;
  NSDictionary *speechVeto=@{@"same|0":masks[@"same|0"],@"same|2":@[]};
  NSArray *vetoed=SpliceKitTranscript_combineSilencePlacements(placements,coverage,speechVeto);
  if (vetoed.count != 1 || [vetoed[0][@"start"] doubleValue] != 0 || [vetoed[0][@"end"] doubleValue] != .5) return 18;
  NSDictionary *tinyCoverage=@{@"same|0":@{@"start":@0,@"end":@1},@"same|2":@{@"start":@0.005,@"end":@0.995}};
  NSArray *tiny=SpliceKitTranscript_combineSilencePlacements(placements,tinyCoverage,masks);
  if (tiny.count != 2 || [tiny[0][@"end"] doubleValue] != .005 || [tiny[1][@"start"] doubleValue] != .5) return 19;
  NSDictionary *mapped=SpliceKitTranscript_mapSilenceCut(@{@"start":@12.0,@"end":@12.4},0,100, -4.1043916667,.3,0,0);
  if (!mapped || fabs([mapped[@"start"] doubleValue] - 7.8956083333) > 1e-6) return 17;
  NSDictionary *mappedAgain=SpliceKitTranscript_mapSilenceCut(@{@"start":@12.0,@"end":@12.4},0,100, -4.1043916667,.3,0,0);
  if (!mappedAgain || fabs([mappedAgain[@"start"] doubleValue]-[mapped[@"start"] doubleValue])>1e-9 || fabs([mappedAgain[@"end"] doubleValue]-[mapped[@"end"] doubleValue])>1e-9) return 21;
  NSDictionary *splitA=SpliceKitTranscript_mapSilenceCut(@{@"start":@1.283083,@"end":@1.595021},.333958,1.401691,0,.05,.1,0);
  NSDictionary *splitB=SpliceKitTranscript_mapSilenceCut(@{@"start":@1.283083,@"end":@1.595021},1.468425,2.536158,1.067733,.05,.1,0);
  if (!splitA || !splitB || [splitB[@"start"] doubleValue] < [splitA[@"end"] doubleValue]) return 22;
 } return 0;
}
""" % helpers
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "harness.m"
            exe = Path(td) / "harness"
            src.write_text(source, encoding="utf-8")
            compile_result = subprocess.run(["clang", "-fobjc-arc", "-framework", "Foundation", str(src), "-o", str(exe)], capture_output=True, text=True)
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)

    def test_voice_core_preserves_strong_frames_and_decoded_endpoint(self):
        helper = source(REPO_ROOT / "tools/parakeet-transcriber/VADSources/main.swift")
        body = method_body(helper, "func clearSpeechRanges(")
        program = """import Foundation
func clearSpeechRanges(probabilities: [Float], sampleCount: Int, sampleRate: Int,
                       chunkSize: Int, threshold: Float) -> [(start: Double, end: Double)] {
%s
}
let ranges = clearSpeechRanges(probabilities: [1, 0.348145, 0.138672, 0.096191, 0.417480, 0.990723],
                              sampleCount: 22000, sampleRate: 16000, chunkSize: 4096, threshold: 0.2)
precondition(ranges.count == 2)
precondition(ranges[0].start == 0 && ranges[0].end == 0.256)
precondition(ranges[1].start == 1.28 && ranges[1].end == 1.375)
precondition(clearSpeechRanges(probabilities: [0.9], sampleCount: 4096, sampleRate: 16000,
                              chunkSize: 4096, threshold: 0.95).isEmpty)
""" % body
        with tempfile.TemporaryDirectory(prefix="splicekit-vad-core-") as td:
            src, exe = Path(td) / "main.swift", Path(td) / "core"
            src.write_text(program)
            result = subprocess.run(["swiftc", str(src), "-o", str(exe)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_synced_clip_offset_combines_parent_trim_and_sync_offset(self):
        offset = method_body(self.panel, "- (double)fileRelativeStartForClipInfo:(NSDictionary *)clipInfo")
        self.assertIn('clipInfo[@"mediaObject"]', offset)
        self.assertIn('clipInfo[@"timelineObject"]', offset)
        self.assertIn("collectionRelative + mediaRelative", offset)
        self.assertIn("timelineObject != mediaObject", offset)

    def test_vad_alone_cannot_protect_room_tone(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("SpliceKitTranscript_planSilenceEvidence", detector)
        self.assertIn("mappedConfirmedSilence", detector)
        self.assertNotIn("mappedClearVoice addObjectsFromArray:speech", detector)

    def test_detector_prefers_fcpxml_audio_plan(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("audioClipInfosFromFCPXMLWithError", detector)
        plan = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut",
        )
        self.assertIn("SpliceKit_handleFCPXMLExport", plan)
        self.assertIn('if ([enabled isEqualToString:@"0"]) continue', plan)
        self.assertIn("for (NSXMLElement *reference in references)", plan)
        self.assertIn("SpliceKitTranscript_syncReferencePlacement(", plan)
        self.assertIn("overlapStart = MAX(syncStart, sourcePlacementStart)", plan)
        self.assertIn("mappedTimelineStart = timelineStart + overlapStart - syncStart", plan)
        self.assertIn("fileStart = referenceStart - assetOrigin + overlapStart - sourcePlacementStart", plan)
        self.assertNotIn("syncStart + nestedOffset - topOrigin - assetOrigin", plan)
        self.assertIn('@"sourceDuration": @(sourceDuration)', plan)
        self.assertIn('@"sequenceDuration": @(sequenceDuration)', plan)

    def test_unsupported_audio_structures_fail_closed(self):
        plan = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut",
        )
        for marker in (
            "timeMap", "mute", "filter-audio", "adjust-volume",
            "audio-channel-source", "audioStart", "audioDuration",
        ):
            self.assertIn(marker, plan)
        self.assertIn('![elementName isEqualToString:@"sync-clip"]', plan)
        self.assertIn('![elementName isEqualToString:@"asset-clip"]', plan)
        self.assertIn('@"Silence removal does not yet support %@ timeline items"', plan)
        self.assertIn('nodesForXPath:@".//*[@lane]"', plan)
        self.assertIn("SpliceKitTranscript_syncReferencePlacement(", plan)
        self.assertIn("has no enabled, readable audio source", plan)

        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("clipInfos.count > 0 || collectError.length > 0", detector)

    def test_candidates_split_at_primary_item_boundaries(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn('clipInfo[@"timelineItemStart"]', detector)
        self.assertIn('clipInfo[@"timelineItemDuration"]', detector)
        self.assertIn("itemBoundaries", detector)
        self.assertIn("rawCandidates addObject", detector)

    def test_pause_policy_and_source_placement_mapping_are_explicit(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("minimumPauseDuration", detector)
        self.assertIn("retainedPauseDuration", detector)
        self.assertIn("SpliceKitTranscript_mapSilenceCut", detector)
        self.assertIn("confirmedByPlacement", detector)
        self.assertIn("placementsByItem", detector)
        self.assertIn("Initialize every placement, including an empty detector mask", detector)
        self.assertIn("placementKey", detector)
        self.assertIn("fileStart", detector)

    def test_audio_mask_is_bound_to_sequence_and_duration(self):
        detector = method_body(
            self.panel,
            "- (void)detectAudioSilencesWithCompletion:(void (^)(NSDictionary *result))completion",
        )
        self.assertIn("activeSequence != detectionSequence", detector)
        self.assertIn("self.audioSilenceDetectionSequence = detectionSequence", detector)
        self.assertIn("self.audioSilenceDetectionTimelineFingerprint = detectionFingerprint", detector)
        self.assertIn("staleError", detector)

        self.assertIn("[self audioSilencePlanValidationError]", self.batch_delete)
        validation = method_body(
            self.panel,
            "- (NSString *)audioSilencePlanValidationError {",
        )
        self.assertIn("!activeSequence", validation)
        self.assertIn("SpliceKitTranscript_audioPlanFingerprint(currentPlan)", validation)
        self.assertIn("self.audioSilenceDetectionTimelineFingerprint", validation)
        self.assertIn("fingerprintMatches", validation)
        self.assertNotIn("audioSilenceDetectionSequenceDuration", validation)
        self.assertIn("Audio plan validation refused", validation)
        self.assertIn("Timeline changed after audio detection", validation)

        plan = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut",
        )
        self.assertIn('@"sequenceUID": sequenceUID', plan)
        self.assertIn('@"sequenceName": sequenceName', plan)

    def test_sync_source_mapper_supports_spine_and_gap_nesting(self):
        mapper = method_body(
            self.panel,
            "static BOOL SpliceKitTranscript_syncReferencePlacement",
        )
        self.assertIn('node.name isEqualToString:@"spine"', mapper)
        self.assertIn('parent.name isEqualToString:@"spine"', mapper)
        self.assertIn("sourcePlacementStart += nodeOffset - parentStart", mapper)
        self.assertIn("connected = YES", mapper)
        self.assertIn("node != syncClip", mapper)

        plan = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut",
        )
        self.assertNotIn(
            "Synchronized clip audio nesting is not supported by the exact source mapper",
            plan,
        )
        self.assertNotIn("reference.parent != topReference", plan)

        # FCP 11.1 regression fixture: sync-clip > spine > gap > external WAV.
        # A child offset is in the gap's local timeline, so subtract gap.start.
        gap_offset = 0.0
        gap_start = 107999892 / 30000
        wav_offset = 86400097 / 24000
        source_placement_start = gap_offset + wav_offset - gap_start
        self.assertAlmostEqual(source_placement_start, 0.007641666667, places=9)

    def test_persisted_audio_mask_is_not_destructive_after_restore(self):
        restore = method_body(
            self.panel,
            "- (void)restorePersistedStateForCurrentSequenceIfNeeded",
        )
        self.assertIn("silence.audioDetected = NO", restore)
        self.assertIn("silence.selectedForRemoval = NO", restore)
        self.assertIn("silence.confidence = -1.0", restore)
        self.assertIn("self.audioSilenceDetectionTimelineFingerprint = nil", restore)

    def test_selected_pause_delete_uses_confirmed_original_coordinates(self):
        selected_delete = method_body(
            self.panel,
            "- (void)handleDeleteKeyInTextView {",
        )
        self.assertIn("SpliceKitTranscriptSilenceIsConfirmed", selected_delete)
        self.assertIn("[self audioSilencePlanValidationError]", selected_delete)
        self.assertIn(
            "[self deleteTimelineRange:silence.startTime end:silence.endTime]",
            selected_delete,
        )
        self.assertNotIn("silence.startTime - totalRemoved", selected_delete)
        self.assertIn("[self scheduleAudioSilenceRedetection]", selected_delete)

    def test_remove_button_surfaces_validation_errors(self):
        remove_clicked = method_body(
            self.panel,
            "- (void)deleteSilencesClicked:(id)sender {",
        )
        self.assertIn("NSDictionary *result", remove_clicked)
        self.assertIn('result[@"error"]', remove_clicked)
        self.assertIn("[self updateStatusUI:message]", remove_clicked)
        self.assertIn("Remove Silences refused", remove_clicked)

    def test_fcpxml_excludes_explicitly_inactive_storyline_audio(self):
        inactive_check = method_body(
            self.panel,
            "static BOOL SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive",
        )
        self.assertIn("sourceID isEqualToString:requestedSourceID", inactive_check)
        self.assertIn('active isEqualToString:@"0"', inactive_check)
        self.assertIn('enabled isEqualToString:@"0"', inactive_check)
        self.assertIn("foundRoleState && !foundEnabledActiveRole", inactive_check)

        plan = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)audioClipInfosFromFCPXMLWithError:(NSString **)errorOut",
        )
        self.assertIn('SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive(item, @"storyline")', plan)
        self.assertIn('SpliceKitTranscript_syncSourceAudioIsExplicitlyInactive(item, @"connected")', plan)
        self.assertIn("!connectedReference && storylineAudioInactive", plan)
        self.assertIn("connectedReference && connectedAudioInactive", plan)
        self.assertIn("skippedInactiveAudioRanges++", plan)

    def test_synced_external_source_coverage_uses_fcpxml_parent_time_domain(self):
        # Regression fixture from a synchronized clip whose camera timecode is
        # 25633.2409667s and whose external WAV is placed at 25633.611925s.
        # The WAV therefore starts 0.3709583s into the synchronized clip.
        top_offset = 0.0
        top_reference_start = 768997229 / 30000
        nested_offset = 1025344477 / 40000
        source_placement_start = top_offset + nested_offset - top_reference_start
        self.assertAlmostEqual(source_placement_start, 0.370958333333, places=9)

        # An untrimmed clip must shift source coverage on the timeline instead
        # of clamping a negative source time and pretending WAV time zero is at
        # timeline zero.
        sync_start = 0.0
        overlap_start = max(sync_start, source_placement_start)
        mapped_timeline_start = overlap_start - sync_start
        file_start = overlap_start - source_placement_start
        self.assertAlmostEqual(mapped_timeline_start, 0.370958333333, places=9)
        self.assertAlmostEqual(file_start, 0.0, places=9)

        # Once the synchronized clip is trimmed past the WAV placement, its
        # timeline position stays fixed and the source advances normally.
        sync_start = 1.5015
        overlap_start = max(sync_start, source_placement_start)
        mapped_timeline_start = overlap_start - sync_start
        file_start = overlap_start - source_placement_start
        self.assertAlmostEqual(mapped_timeline_start, 0.0, places=9)
        self.assertAlmostEqual(file_start, 1.130541666667, places=9)

    def test_ffmpeg_audio_asset_seek_returns_clip_relative_timestamps(self):
        runner = method_body(
            self.panel,
            "- (NSArray<NSDictionary *> *)ffmpegSilencesForPath:(NSString *)path",
        )
        self.assertLess(runner.index('@"-ss"'), runner.index('@"-i", path'))

    def test_rpc_uses_single_confirmed_range_deletion_path(self):
        handler = method_body(
            self.server,
            "static NSDictionary *SpliceKit_handleTranscriptDeleteSilences",
        )
        self.assertIn('params[@"minDuration"]', handler)
        self.assertIn("deleteSilencesLongerThan:minDuration", handler)
        self.assertNotIn("boundaryPadding", handler)
        self.assertNotIn("includeInferred", handler)

    def test_removed_experimental_settings_do_not_reappear(self):
        for setting in (
            "audioSilenceConfirmDB",
            "audioSilenceMergeGap",
            "audioSilenceRoomTone",
            "kSpliceKitDefaultSilenceBoundaryPadding",
            "kSpliceKitDefaultSilenceNoiseDB",
            "kSpliceKitDefaultSilenceConfirmDB",
        ):
            self.assertNotIn(setting, self.panel)


if __name__ == "__main__":
    unittest.main()
