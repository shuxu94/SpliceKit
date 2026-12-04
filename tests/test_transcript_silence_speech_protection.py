"""Run production pause planning and detector parsers without touching FCP."""
import json
import math
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_transcript_silence_accuracy import PANEL, method_body, source


class SilenceSpeechProtectionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        panel = source(PANEL)
        signatures = (
            "static NSArray<NSDictionary *> *SpliceKitTranscript_mergeTimeRanges(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_intersectTimeRanges(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_complementTimeRanges(",
            "static NSDictionary *SpliceKitTranscript_parseVADOutput(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_deepQuietEvidence(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_resolveDeepQuiet(",
            "static NSDictionary *SpliceKitTranscript_mapSilenceCut(",
            "static NSArray<NSDictionary *> *SpliceKitTranscript_verifyCutsAgainstMix(",
        )
        helpers = []
        for signature in signatures:
            start = panel.index(signature)
            brace = panel.index("{", start)
            helpers.append(panel[start:brace] + "{" + method_body(panel, signature) + "}")
        ffmpeg_signature = "- (NSArray<NSDictionary *> *)ffmpegSilencesForPath:(NSString *)path"
        start = panel.index(ffmpeg_signature)
        brace = panel.index("{", start)
        ffmpeg = panel[start:brace] + "{" + method_body(panel, ffmpeg_signature) + "}"
        harness = r'''
#import <Foundation/Foundation.h>
#include <math.h>
static NSDictionary *input;
static NSDictionary *SpliceKitTranscript_runTaskWithFileOutput(NSTask *task, NSString **error) {
    return @{@"status": @0, @"stderr": [input[@"output"] dataUsingEncoding:NSUTF8StringEncoding]};
}
''' + "\n".join(helpers) + r'''
@interface Parser : NSObject
@end
@implementation Parser
''' + ffmpeg + r'''
@end
int main(void) {
    @autoreleasepool {
        input = [NSJSONSerialization JSONObjectWithData:[[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile]
                                                options:0 error:nil];
        id result = nil;
        NSString *mode = input[@"mode"];
        if ([mode isEqual:@"deep"]) {
            result = SpliceKitTranscript_resolveDeepQuiet(input[@"quiet"], input[@"deep"], input[@"speech"], 20, .2);
        } else if ([mode isEqual:@"mix"]) {
            result = SpliceKitTranscript_verifyCutsAgainstMix(input[@"candidates"], input[@"quiet"], input[@"speech"], 20, .12);
        } else if ([mode isEqual:@"map"]) {
            result = SpliceKitTranscript_mapSilenceCut(input[@"quiet"], [input[@"fileStart"] doubleValue],
                [input[@"fileEnd"] doubleValue], [input[@"timelineStart"] doubleValue], .2, .12, 0);
        } else if ([mode isEqual:@"vad"]) {
            result = SpliceKitTranscript_parseVADOutput(input[@"output"]);
        } else if ([mode isEqual:@"ffmpeg"]) {
            result = [[Parser new] ffmpegSilencesForPath:@"unused" trimStart:0 duration:20 threshold:-40
                minDuration:.01 ffmpeg:@"unused" error:nil];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:result ?: [NSNull null]
                                                     options:NSJSONWritingFragmentsAllowed error:nil];
        [[NSFileHandle fileHandleWithStandardOutput] writeData:data];
    }
}
'''
        cls.temp = tempfile.TemporaryDirectory(prefix="splicekit-speech-protection-")
        cls.addClassCleanup(cls.temp.cleanup)
        root = Path(cls.temp.name)
        src = root / "planner.m"
        src.write_text(harness)
        cls.binary = root / "planner"
        result = subprocess.run([
            "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + str(root / "modules"),
            "-framework", "Foundation", str(src), "-o", str(cls.binary),
        ], capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(result.stderr)

    def run_planner(self, mode, **kwargs):
        result = subprocess.run([str(self.binary)], input=json.dumps(dict(mode=mode, **kwargs)),
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_quiet_majority_never_overrides_a_strong_speech_frame(self):
        word = {"start": 1.024, "end": 1.28}
        # 90% quiet used to erase the remaining 26 ms of a word.
        for quiet_end in (1.26, 1.28):
            with self.subTest(quiet_end=quiet_end):
                self.assertEqual(self.run_planner("deep", quiet=[word], speech=[word],
                    deep=[{"start": 1.024, "end": quiet_end}]), [])

    def test_deep_quiet_recovers_pause_without_expanding_over_soft_edges(self):
        ranges = self.run_planner("deep", quiet=[{"start": 1, "end": 3}],
            deep=[{"start": 1.4, "end": 2.8}], speech=[])
        self.assertEqual(ranges, [{"start": 1.4, "end": 2.8}])

    def test_short_utterance_splits_an_otherwise_quiet_pause(self):
        ranges = self.run_planner("deep", quiet=[{"start": 1, "end": 4}],
            deep=[{"start": 1, "end": 4}], speech=[{"start": 2.048, "end": 2.304}])
        self.assertEqual(ranges, [{"start": 1, "end": 2.048}, {"start": 2.304, "end": 4}])

    def test_deep_quiet_does_not_bridge_a_brief_sound(self):
        ranges = self.run_planner("deep", quiet=[{"start": 1, "end": 4}], speech=[],
            deep=[{"start": 1, "end": 2}, {"start": 2.004, "end": 4}])
        self.assertEqual(len(ranges), 2)
        self.assertEqual(ranges[0]["end"], 2)
        self.assertEqual(ranges[1]["start"], 2.004)

    def test_trimmed_placements_keep_source_speech_handles(self):
        quiet = {"start": 1, "end": 3}
        for file_start, file_end in ((1.04, 2.96), (1, 3), (0, 4), (1.2, 2.8)):
            with self.subTest(file_start=file_start, file_end=file_end):
                cut = self.run_planner("map", quiet=quiet, fileStart=file_start,
                                      fileEnd=file_end, timelineStart=7)
                self.assertAlmostEqual(cut["start"], 7 + max(file_start, 1.12) - file_start)
                self.assertAlmostEqual(cut["end"], 7 + min(file_end, 2.88) - file_start)
                for fps in (24, 25, 30000 / 1001, 60):
                    start = math.ceil(cut["start"] * fps - 1e-9) / fps
                    end = math.floor(cut["end"] * fps + 1e-9) / fps
                    self.assertGreaterEqual(start + file_start - 7, 1.12 - 1e-9)
                    self.assertLessEqual(end + file_start - 7, 2.88 + 1e-9)

    def test_trim_entirely_inside_voice_handle_has_no_cut(self):
        self.assertIsNone(self.run_planner("map", quiet={"start": 1, "end": 3},
            fileStart=1.02, fileEnd=1.1, timelineStart=0))
        self.assertIsNone(self.run_planner("map", quiet={"start": 1, "end": 3},
            fileStart=2.9, fileEnd=2.98, timelineStart=0))

    def test_valid_zero_speech_is_distinct_from_missing_records(self):
        valid = "VAD_SUMMARY count=0 audio_seconds=20.000000\nVAD_CORE_SUMMARY count=0\n"
        parsed = self.run_planner("vad", output=valid)
        self.assertEqual(parsed, {"duration": 20, "speech": [], "core": []})
        for invalid in (valid.replace("count=0", "count=1", 1),
                        valid.replace("VAD_CORE_SUMMARY count=0", "VAD_CORE_SUMMARY count=1"),
                        valid.replace("VAD_CORE_SUMMARY count=0", ""), valid + valid):
            with self.subTest(invalid=invalid):
                self.assertIsNone(self.run_planner("vad", output=invalid))

    def test_vad_ranges_are_complete_ordered_and_inside_decoded_audio(self):
        summary = "VAD_SUMMARY count=1 audio_seconds=20.000000\nVAD_CORE_SUMMARY count=1\n"
        records = "VAD_SEGMENT index=1 start=1.000000 end=2.000000\nVAD_CORE index=1 start=1.024000 end=1.280000\n"
        self.assertEqual(self.run_planner("vad", output=summary + records)["core"],
                         [{"start": 1.024, "end": 1.28}])
        for invalid in (records.replace("end=2.000000", "end=21.000000"),
                        records.replace("end=2.000000", "end=0.500000"),
                        records.replace("index=1", "index=2"),
                        records.replace("end=1.280000", "end=nan"), records + records):
            with self.subTest(invalid=invalid):
                self.assertIsNone(self.run_planner("vad", output=summary + invalid))

    def test_ffmpeg_scientific_timestamps_preserve_actual_boundary(self):
        ranges = self.run_planner("ffmpeg", output="[silencedetect] silence_start: 2.5e-05\n"
            "[silencedetect] silence_end: 0.8 | silence_duration: 0.799975\n")
        self.assertEqual(ranges, [{"start": .000025, "end": .8}])

    def test_ffmpeg_does_not_invent_an_unreported_quiet_tail(self):
        self.assertIsNone(self.run_planner("ffmpeg", output="[silencedetect] silence_start: 2.0\n"))
        self.assertEqual(self.run_planner("ffmpeg", output=""), [])

    def test_playback_mix_vetoes_earlier_speech_onset_than_source_detector(self):
        # Live DJI fixture: source strong speech starts at 2.048s; the rendered
        # mix's different VAD window phase reports speech starting at 1.792s.
        ranges = self.run_planner("mix", candidates=[{"start": .7674333333, "end": 1.9019}],
            quiet=[{"start": .7, "end": 2}], speech=[{"start": 1.792, "end": 6.656}])
        self.assertEqual(len(ranges), 1)
        self.assertAlmostEqual(ranges[0]["end"], 1.672)

    def test_playback_verification_never_expands_candidates_or_bridges_sounds(self):
        ranges = self.run_planner("mix", candidates=[{"start": 1, "end": 5}],
            quiet=[{"start": 0, "end": 2}, {"start": 2.001, "end": 10}],
            speech=[{"start": 3, "end": 4}])
        self.assertEqual(ranges, [{"start": 1, "end": 2}, {"start": 2.001, "end": 2.88},
                                  {"start": 4.12, "end": 5}])
        self.assertEqual(self.run_planner("mix", candidates=[{"start": 1, "end": 5}],
            quiet=[], speech=[]), [])


if __name__ == "__main__":
    unittest.main()
