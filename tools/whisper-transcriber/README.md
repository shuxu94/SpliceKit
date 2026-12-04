# Whisper caption timing helper

This executable transcribes Final Cut Pro timeline audio with WhisperKit and
keeps `large-v3-turbo` as the default ASR model. It does not download or use a
separate forced alignment model.

WhisperKit's normal decoder produces word timestamps from its acoustic
alignment weights and dynamic time warping stage. The helper preserves those
primary endpoints as `rawStartTime` and `rawEndTime`. Valid primary endpoints
are retained without sorting, cumulative clamping, or duration stretching.

For suspicious model words, the helper may perform a bounded local re-decode
with the same WhisperKit instance and the same ASR model. A retry is accepted
only when it finds the same token in the local audio, remains within a bounded
displacement, and does not cross confident neighboring words. Accepted retries
are marked `timingQuality: "acoustic-refined"` and
`timingSource: "whisperkit-token-alignment-local-redecode"`.

WhisperKit does not expose forced alignment for arbitrary edited text. Text
without an acoustic token match cannot receive a claimed acoustic timestamp.
Words recovered from a segment without word timing use
`timingQuality: "segment-fallback"`, `timingSource: "segment-boundary-fallback"`, `isSegmentFallback: true`, and
`displayAsSegment: true`; their confidence is derived conservatively from the
segment log probability. Callers should display these as a segment rather than
as a single confidently highlighted word.

## Batch and serve result fields

Each result includes `file`, a stable `chunkId`, the requested source range,
and `words`. Timeline chunks additionally carry `chunkIndex`/`chunkCount`,
`ownershipStartSample`/`ownershipEndSample`, and `ownershipResolved` after
overlap reconciliation. Each word retains local raw timing and may include
`globalStartSample`, `globalEndSample`, `globalStartTime`, and
`globalEndTime` in the source sample clock.

The result `alignment` object records the ASR variant, `wordTimestamps`,
chunking strategy, refinement attempts and outcomes, and fallback count.
`decodedSampleRate` is 16,000 Hz. A small AVFoundation resampler tail may be
zero-padded or trimmed within the bounded correction limit and is reported as
`resamplerTailAdjustmentSamples`; larger count or PTS discrepancies fail the
chunk with an explicit error code.

Missing files, missing audio tracks, invalid ranges, decode failures, and
sample-clock mismatches return an empty word list with `error` and `errorCode`.

Core ML's generic "Unable to compute ... prediction using ML Program" error
gets one recovery attempt: reload the same cached model and retry the exact
audio samples with the same decoding options. Successful inference, invalid
inputs, cancellation, and unrelated errors do not trigger recovery. A second
failure remains an error, with no partial words returned for that chunk.
`predictionRecoveryAttempts` records the attempt count; terminal errors also
include `errorDomain` and `errorNativeCode` for diagnosis.

## Diagnostics and tests

The default Core ML compute selection is unchanged. For a diagnostic run on a
machine where Neural Engine specialization or an MPSGraph path is unhealthy,
set one of these environment values without changing the ASR model:

```sh
SPLICEKIT_WHISPER_COMPUTE=cpu
SPLICEKIT_WHISPER_COMPUTE=gpu
SPLICEKIT_WHISPER_COMPUTE=ane
```

Build and run the model-free timing and overlap regression executable:

```sh
swift run -c release whisper-timing-tests
swift build -c release --product whisper-transcriber
```

The repository-level caption timing checks can be run with:

```sh
python3 -m unittest tests.test_caption_whisper_timing
```

The prepared long CPU fixture transcribed three 45-second-overlap chunks as
540 words, reconciled duplicate overlap hypotheses, retained legitimate
repeated words, and reported no segment fallback words. This is an empirical
fixture result, not a guarantee of a fixed latency or a universal timestamp
error bound.
