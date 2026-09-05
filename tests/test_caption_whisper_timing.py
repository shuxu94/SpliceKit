"""Regression tests for exact-timeline Whisper caption transcription."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
PANEL = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()
SERVER = (ROOT / "Sources/SpliceKitServer.m").read_text()
WHISPER = (ROOT / "tools/whisper-transcriber/Sources/main.swift").read_text()


def sample_chunks(sample_count, sample_rate, chunk_seconds=45, overlap_seconds=2):
    chunk_samples = round(chunk_seconds * sample_rate)
    overlap_samples = round(overlap_seconds * sample_rate)
    step = chunk_samples - overlap_samples
    chunks = []
    start = 0
    while start < sample_count:
        count = min(chunk_samples, sample_count - start)
        chunks.append((start, count))
        if start + count >= sample_count:
            break
        start += step
    return chunks


def chunk_owns_midpoint(index, chunks, midpoint, sample_rate):
    start, count = chunks[index]
    end = start + count
    half_overlap = round(sample_rate)
    core_start = start if index == 0 else start + half_overlap
    core_end = end if index + 1 == len(chunks) else end - half_overlap
    return midpoint >= core_start and (
        midpoint <= core_end if index + 1 == len(chunks) else midpoint < core_end
    )


class CaptionWhisperTimingTests(unittest.TestCase):
    def test_2997_project_duration_maps_to_exact_integer_pcm_count(self):
        duration_value = 730730
        duration_timescale = 30000
        self.assertEqual(round(duration_value / duration_timescale * 48000), 1169168)

    def test_chunks_are_integer_sample_aligned(self):
        rate = 48000
        chunks = sample_chunks(100 * rate, rate)
        self.assertEqual(chunks, [(0, 45 * rate), (43 * rate, 45 * rate), (86 * rate, 14 * rate)])

    def test_overlap_midpoint_has_exactly_one_owner(self):
        rate = 48000
        chunks = sample_chunks(100 * rate, rate)
        for midpoint in (43 * rate, 44 * rate, 45 * rate, 87 * rate):
            owners = [
                i for i in range(len(chunks))
                if chunk_owns_midpoint(i, chunks, midpoint, rate)
            ]
            self.assertEqual(len(owners), 1)

    def test_production_uses_fcp_timeline_playback_wav_not_source_reassembly(self):
        self.assertIn("renderActiveTimelineAudioMixWithDuration:", PANEL)
        self.assertIn('objc_getClass("FFSequenceExporter")', PANEL)
        self.assertIn('sequenceExporterWithSelection:useTimelinePlayback:', PANEL)
        self.assertIn("queuedDestination, setExportOptionSel, (NSInteger)3", PANEL)
        self.assertIn("Waveform Audio File Format", PANEL)
        self.assertNotIn(
            "continuousTimelineAudioForClipInfos:transcribableClips", PANEL
        )

    def test_fcp_share_range_uses_fig_native_copy_not_mutable_copy(self):
        self.assertIn('NSSelectorFromString(@"copyWithRange:")', PANEL)
        self.assertIn('rangeAndObjectWithRange:andObject:', PANEL)
        share_helper = PANEL.split(
            "static NSArray *SpliceKitCaption_fullTimelineShareSources", 1
        )[1].split(
            "static NSString *SpliceKitCaption_fingerprintForShareSources", 1
        )[0]
        self.assertNotIn("@selector(mutableCopy)", share_helper)
        self.assertNotIn("objc_msgSend)(source, @selector(mutableCopy)", share_helper)

    def test_fcp_share_uses_native_pair_shape_and_conversion_entry_point(self):
        self.assertIn('objc_getClass("FCPair")', PANEL)
        self.assertIn('NSSelectorFromString(@"pairWithFirst:second:")', PANEL)
        self.assertIn("pairSel, source, @YES", PANEL)
        self.assertIn("SpliceKit_queueSequenceExporterSilently(", PANEL)
        self.assertIn('NSSelectorFromString(@"shareToDestination:parentWindow:")', SERVER)
        self.assertNotIn("FFSharePanel panelWithSources", PANEL)

    def test_fingerprint_receives_fig_range_wrappers(self):
        fingerprint_helper = PANEL.split(
            "static NSString *SpliceKitCaption_fingerprintForShareSources", 1
        )[1].split("#pragma mark - Word-Progress", 1)[0]
        self.assertIn("fingerprintSel, sources", fingerprint_helper)
        self.assertNotIn("representedObjects", fingerprint_helper)

    def test_render_is_sample_count_and_sequence_fingerprint_validated(self):
        self.assertIn("CMSampleBufferGetNumSamples", PANEL)
        self.assertIn("delta > 1", PANEL)
        self.assertIn("fingerPrintForSelection:", PANEL)
        self.assertIn("The project edits changed while transcription audio was rendering", PANEL)
        self.assertIn("renderTimelineAudioMixForDiagnostics", PANEL)

    def test_whisper_manifest_and_mapping_use_integer_samples(self):
        self.assertIn('@"startSample": @(startSample)', PANEL)
        self.assertIn('@"sampleCount": @(count)', PANEL)
        self.assertIn("wordStartSample / renderedTimelineSampleRate", PANEL)
        self.assertIn("let startSample: Int64?", WHISPER)
        self.assertIn("CMTime(value: startSample, timescale: timescale)", WHISPER)

    def test_caption_ranges_are_independently_frame_aligned_and_read_back(self):
        self.assertIn("SpliceKitCaption_frameCountForSeconds(entryStart", PANEL)
        self.assertIn("SpliceKitCaption_frameCountForSeconds(resolvedEnd", PANEL)
        self.assertIn("expectedTitleFrameRanges", PANEL)
        self.assertIn("SpliceKitCaption_effectiveRangeForObject(", PANEL)
        # One shared frame-tolerance constant drives every timing comparison
        self.assertIn("double tolerance = oneFrame + 1e-6;", PANEL)
        self.assertIn("if (startError > tolerance || endError > tolerance)", PANEL)
        # Titles are matched to expectations by frame range (greedy nearest
        # within tolerance), never by anchoredItems enumeration order.
        self.assertIn(
            "NSMutableDictionary<NSNumber *, NSNumber *> *matchForExpected",
            PANEL,
        )
        self.assertIn("NSMutableIndexSet *matchedActual", PANEL)
        self.assertIn('@"reason": @"missingTitle"', PANEL)
        self.assertIn('@"reason": @"unexpectedTitle"', PANEL)
        # Verification failure removes the bad insert but preserves prior captions
        self.assertIn(
            "the incorrect caption storyline was removed. Previous captions were preserved.",
            PANEL,
        )

    def test_caption_generation_is_non_destructive_and_self_verifying(self):
        # Old storylines are snapshotted before paste and removed only after the
        # new paste verifies; rollback removes ONLY newly inserted storylines.
        self.assertIn(
            "prePasteStorylines = SpliceKitCaption_spliceKitStorylineObjects(sequence)",
            PANEL,
        )
        self.assertIn(
            "SpliceKitCaption_removeSpecificStorylines(sequence, prePasteStorylines",
            PANEL,
        )
        self.assertIn("Rollback removed %lu newly inserted storyline(s)", PANEL)
        # Clipboard is snapshotted and restored around the pasteboard overwrite
        self.assertIn("SpliceKitCaption_savedPasteboardContents(", PANEL)
        self.assertIn("SpliceKitCaption_restorePasteboardContents(", PANEL)
        # Paste is polled with retries instead of blind fixed sleeps
        self.assertIn("kMaxPasteAttempts = 2", PANEL)
        self.assertIn("pasteAnchored attempt %ld handled=%@", PANEL)
        # Reported counts are VERIFIED counts, not built counts
        self.assertIn('@(verifiedTitleCount)', PANEL)
        self.assertIn('@(titleCount)', PANEL)  # kept as builtTitleCount context
        # Re-entrancy guards reject concurrent generate/transcribe
        self.assertIn("generation already in flight", PANEL)
        self.assertIn("Transcription is still in progress", PANEL)
        # Whole generation collapses into a single undoable action
        self.assertIn('"SpliceKit Captions"', PANEL)

    def test_server_generate_supports_synchronous_wait_and_cleanup_prefixes(self):
        # wait=true surfaces the real generation result instead of fire-and-forget
        self.assertIn("[params[@\"wait\"] boolValue]", SERVER)
        self.assertIn("dispatch_semaphore_signal(doneSemaphore)", SERVER)
        self.assertIn("poll captions.getState for the final result", SERVER)
        # cleanup covers both legacy import projects and SK Structure temp projects
        self.assertIn('@"SpliceKit Caption Import"', SERVER)
        self.assertIn('@"SK Structure "', SERVER)

    def test_get_state_does_not_collide_with_rpc_error_envelope(self):
        # The server converts any result with a top-level "error" key into a
        # JSON-RPC error envelope (-32000). getState must therefore expose its
        # sticky errorMessage under lastError so state stays readable.
        self.assertIn('state[@"lastError"]', PANEL)
        self.assertNotIn('state[@"error"] = self.errorMessage', PANEL)

    def test_transcript_persistence_carries_provenance(self):
        # A restored transcript must be attributable: which engine produced it,
        # when, and against what audio duration/rate.
        self.assertIn('@\"transcribedAt\"', PANEL)
        self.assertIn('@\"engine\"] = self.transcriptionEngineUsed', PANEL)
        self.assertIn('@\"audioDuration\"', PANEL)
        self.assertIn("@(self.transcribedAudioDuration)", PANEL)
        self.assertIn("state[@\"transcriptProvenance\"]", PANEL)
        # A successful transcription supersedes stale errors from prior attempts
        self.assertIn("self.errorMessage = nil;", PANEL)

    def test_timing_adjustment_endpoint_exists_and_is_bounded(self):
        # captions.adjustTiming applies an affine correction (drift calibration)
        self.assertIn("captions.adjustTiming", SERVER)
        self.assertIn("adjustWordTimingWithScale", PANEL)
        self.assertIn("t' = t * scale + offsetSeconds", SERVER)
        # Sanity bounds on both sides
        self.assertIn("scale <= 0.5 || scale > 2.0", PANEL)
        self.assertIn("0.5 <= scale <= 2.0", open(str(ROOT / "mcp/server.py")).read())

    def test_word_duration_is_set_without_reading_derived_end_time_first(self):
        self.assertEqual(
            PANEL.count("word.duration = absoluteEnd - absoluteStart;"), 2
        )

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
