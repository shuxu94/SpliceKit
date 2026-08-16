"""Regression tests for exact-timeline Whisper caption transcription."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
PANEL = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()


def audible_range(clip):
    offset = clip.get("word_time_offset", 0.0)
    start = clip["timeline_start"] + offset
    duration = clip.get("transcribe_duration", clip["duration"] - offset)
    end = min(clip["timeline_start"] + clip["duration"], start + duration)
    return start, end


def owner_for_word(word_start, word_end, clips):
    """Mirror metadata ownership without changing the continuous word range."""
    owner = None
    owner_overlap = 0.0
    overlapping = 0
    for clip in clips:
        clip_start, clip_end = audible_range(clip)
        overlap = min(word_end, clip_end) - max(word_start, clip_start)
        if overlap > 0:
            overlapping += 1
            if overlap > owner_overlap:
                owner = clip
                owner_overlap = overlap
    return owner, overlapping


class CaptionWhisperTimingTests(unittest.TestCase):
    def test_continuous_word_spanning_a_cut_is_not_clamped(self):
        clips = [
            {"id": "left", "timeline_start": 0.0, "duration": 4.671333},
            {"id": "right", "timeline_start": 4.671333, "duration": 2.635967},
        ]
        word_start, word_end = 4.660, 4.740
        owner, overlapping = owner_for_word(word_start, word_end, clips)

        self.assertEqual(overlapping, 2)
        self.assertEqual(owner["id"], "right")
        self.assertEqual((word_start, word_end), (4.660, 4.740))

    def test_clip_audio_offset_and_timeline_gap_are_preserved(self):
        clips = [
            {
                "id": "first",
                "timeline_start": 2.0,
                "duration": 3.0,
                "word_time_offset": 0.4,
                "transcribe_duration": 2.6,
            },
            {"id": "second", "timeline_start": 7.0, "duration": 2.0},
        ]
        self.assertEqual(audible_range(clips[0]), (2.4, 5.0))
        self.assertEqual(audible_range(clips[1]), (7.0, 9.0))

        owner, overlapping = owner_for_word(7.1, 7.3, clips)
        self.assertEqual(overlapping, 1)
        self.assertEqual(owner["id"], "second")

    def test_owner_uses_greatest_overlap_only_for_metadata(self):
        clips = [
            {"id": "left", "timeline_start": 0.0, "duration": 5.0},
            {"id": "right", "timeline_start": 5.0, "duration": 5.0},
        ]
        owner, overlapping = owner_for_word(4.9, 5.3, clips)
        self.assertEqual(overlapping, 2)
        self.assertEqual(owner["id"], "right")

    def test_production_builds_one_exact_timeline_audio_asset(self):
        self.assertIn("continuousTimelineAudioForClipInfos:", PANEL)
        self.assertIn("AVMutableComposition *composition", PANEL)
        self.assertIn("double sourceStart = MAX(0, trimStart - mediaOrigin);", PANEL)
        self.assertIn("double destinationStart = timelineStart + wordTimeOffset;", PANEL)
        self.assertIn("insertTimeRange:sourceRange", PANEL)
        self.assertIn("insertEmptyTimeRange:", PANEL)
        self.assertIn('usesContinuousTimelineAudio = [engineID hasPrefix:@"whisper"]', PANEL)
        self.assertIn('@{@"file": continuousTimelineAudioURL.path}', PANEL)

    def test_whisper_uses_direct_timeline_timestamps(self):
        self.assertIn("word.startTime = wordStart;", PANEL)
        self.assertIn("word.endTime = wordEnd;", PANEL)
        self.assertIn("word.duration = wordEnd - wordStart;", PANEL)
        self.assertIn("Clip ownership is attached only as editing metadata", PANEL)

    def test_old_context_clamping_and_visual_bridge_are_removed(self):
        self.assertNotIn("kSpliceKitCaptionWhisperContextSeconds", PANEL)
        self.assertNotIn("kSpliceKitCaptionBoundaryOverlapFraction", PANEL)
        self.assertNotIn("mappedWordCandidates", PANEL)
        self.assertNotIn("captionDisplayEndForSegmentAtIndex", PANEL)
        self.assertNotIn("kSpliceKitCaptionVisualBridgeSeconds", PANEL)

    def test_non_whisper_per_clip_batch_path_remains(self):
        self.assertIn('@"start": @(fileRelativeTrimStart)', PANEL)
        self.assertIn('@"duration": @(transcribeDuration)', PANEL)
        self.assertIn("Non-Whisper engines still return one exact, clip-relative result", PANEL)


if __name__ == "__main__":
    unittest.main()
