"""Regression tests for Social Captions timeline-audio collection."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
PANEL = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()


def dedupe_ranges(clips):
    """Mirror the production source+destination dedupe decision."""
    deduped = {}
    for clip in clips:
        source = max(0.0, clip["trim_start"] - clip.get("media_origin", 0.0))
        destination = clip["timeline_start"] + clip.get("word_time_offset", 0.0)
        key = (clip["path"], round(source * 60000), round(destination * 60000))
        audible_duration = min(
            clip.get("transcribe_duration", clip["duration"]), clip["duration"]
        )
        previous = deduped.get(key)
        if previous is None or audible_duration < previous[0]:
            deduped[key] = (audible_duration, clip)
    return [entry[1] for entry in deduped.values()]


class CaptionTimelineAudioCollectionTests(unittest.TestCase):
    def test_owned_media_search_does_not_claim_connected_siblings(self):
        method = PANEL.rsplit("- (id)findAudioMediaDeep:", 1)[1].split(
            "- (double)timelineStartOfMedia:", 1
        )[0]
        self.assertIn('NSSelectorFromString(@"referencedPrimary")', method)
        self.assertNotIn("anchoredItemsForTimelineItem", method)

    def test_playback_disabled_objects_are_filtered_without_dropping_av_media(self):
        self.assertIn("audioPlaybackEnabledForTimelineObject:", PANEL)
        self.assertIn('NSSelectorFromString(@"audioPlayEnable")', PANEL)
        self.assertIn('NSSelectorFromString(@"isPlaybackEnabled")', PANEL)
        self.assertIn("isVideoOnlyTimelineObject:item", PANEL)
        self.assertIn('NSSelectorFromString(@"isVideoOnly")', PANEL)
        self.assertNotIn(
            "audioPlaybackEnabledForTimelineObject:innerMedia", PANEL
        )

    def test_video_only_filter_is_not_applied_to_inner_media_components(self):
        fallback = PANEL.rsplit("- (id)findFirstMediaDeep:", 1)[1].split(
            "- (id)findFirstMediaInContainer:", 1
        )[0]
        self.assertNotIn("isVideoOnlyTimelineObject", fallback)
        self.assertIn("return node;", fallback)

    def test_fcp_11_parent_anchor_fallback_is_used(self):
        self.assertIn('NSSelectorFromString(@"timelineParentAnchorOffset")', PANEL)
        self.assertNotIn('NSSelectorFromString(@"anchoredOffset")', PANEL)
        self.assertIn("timelineStart = defaultTimelinePos + parentAnchorOffset;", PANEL)

    def test_duplicate_wrapper_and_component_ranges_collapse(self):
        clips = [
            {
                "id": "wrapper",
                "path": "/media/voice.wav",
                "timeline_start": 3.5,
                "trim_start": 18.0,
                "duration": 2.3,
            },
            {
                "id": "component",
                "path": "/media/voice.wav",
                "timeline_start": 3.5,
                "trim_start": 18.0,
                "duration": 1.7,
            },
        ]
        result = dedupe_ranges(clips)
        self.assertEqual([clip["id"] for clip in result], ["component"])

    def test_deliberate_repeat_at_another_timeline_position_is_preserved(self):
        clips = [
            {
                "id": "first",
                "path": "/media/voice.wav",
                "timeline_start": 0.0,
                "trim_start": 5.0,
                "duration": 2.0,
            },
            {
                "id": "repeat",
                "path": "/media/voice.wav",
                "timeline_start": 10.0,
                "trim_start": 5.0,
                "duration": 2.0,
            },
        ]
        self.assertEqual(len(dedupe_ranges(clips)), 2)

    def test_legacy_collection_is_only_used_for_non_whisper_engines(self):
        dedupe_call = "deduplicatedTimelineAudioClipInfos:transcribableClips"
        self.assertIn(dedupe_call, PANEL)
        self.assertIn("if (!usesRenderedTimelineAudio)", PANEL)
        self.assertNotIn("continuousTimelineAudioForClipInfos:transcribableClips", PANEL)


if __name__ == "__main__":
    unittest.main()
