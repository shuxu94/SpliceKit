import AVFoundation
import Foundation
import WhisperKit
import WhisperTimingCore

// Usage:
//   whisper-transcriber <audio-file>   [--progress] [--model large-v3|large-v3-turbo]
//   whisper-transcriber --batch <json> [--progress] [--model large-v3|large-v3-turbo]
//
// Output contract matches parakeet-transcriber:
//   Single mode: JSON array of word dicts to stdout
//   Batch mode:  JSON array of {"file":path, "words":[...]} to stdout
//   Progress:    "PROGRESS:<fraction>:<message>" lines to stderr when --progress set
//
// Runs Whisper via CoreML on the Apple Neural Engine using WhisperKit. The
// CoreML encoder + decoder is downloaded from HuggingFace on first use into
// ~/Library/Application Support/SpliceKit/Models/whisper/.

let progressLock = NSLock()

func reportProgress(_ fraction: Double, _ message: String) {
    progressLock.lock()
    let line = "PROGRESS:\(fraction):\(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    progressLock.unlock()
}

func printError(_ message: String) {
    progressLock.lock()
    FileHandle.standardError.write("ERROR:\(message)\n".data(using: .utf8)!)
    progressLock.unlock()
}

// A transcription request. When `start`/`duration` are set (per-clip captioning),
// only that source range is decoded and word timestamps are relative to `start`
// (i.e. 0-based within the clip). When nil, the whole file is transcribed
// (transcript-panel / whole-file behavior).
struct BatchEntry {
    let file: String
    let start: Double?
    let duration: Double?
    let startSample: Int64?
    let sampleCount: Int64?
    let sampleRate: Double?
    let chunkId: String?
    let chunkIndex: Int?
    let chunkCount: Int?
    let ownershipStartSample: Int64?
    let ownershipEndSample: Int64?
    let overlapLeftSamples: Int64?
    let overlapRightSamples: Int64?

    var effectiveStart: Double? {
        if let startSample, let sampleRate, sampleRate > 0 {
            return Double(startSample) / sampleRate
        }
        return start
    }

    var effectiveDuration: Double? {
        if let sampleCount, let sampleRate, sampleRate > 0 {
            return Double(sampleCount) / sampleRate
        }
        return duration
    }
}

// Parse one manifest entry into a BatchEntry, reading optional start/duration.
func parseBatchEntry(_ entry: [String: Any]) -> BatchEntry? {
    guard let file = entry["file"] as? String else { return nil }
    let start = (entry["start"] as? NSNumber)?.doubleValue
    let duration = (entry["duration"] as? NSNumber)?.doubleValue
    let startSample = (entry["startSample"] as? NSNumber)?.int64Value
    let sampleCount = (entry["sampleCount"] as? NSNumber)?.int64Value
    let sampleRate = (entry["sampleRate"] as? NSNumber)?.doubleValue
    let chunkId = entry["chunkId"] as? String
    let chunkIndex = (entry["chunkIndex"] as? NSNumber)?.intValue
    let chunkCount = (entry["chunkCount"] as? NSNumber)?.intValue
    let ownershipStartSample = (entry["ownershipStartSample"] as? NSNumber)?.int64Value
    let ownershipEndSample = (entry["ownershipEndSample"] as? NSNumber)?.int64Value
    let overlapLeftSamples = (entry["overlapLeftSamples"] as? NSNumber)?.int64Value
    let overlapRightSamples = (entry["overlapRightSamples"] as? NSNumber)?.int64Value
    return BatchEntry(file: file, start: start, duration: duration,
                      startSample: startSample, sampleCount: sampleCount,
                      sampleRate: sampleRate, chunkId: chunkId,
                      chunkIndex: chunkIndex, chunkCount: chunkCount,
                      ownershipStartSample: ownershipStartSample,
                      ownershipEndSample: ownershipEndSample,
                      overlapLeftSamples: overlapLeftSamples,
                      overlapRightSamples: overlapRightSamples)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    printError("Usage: whisper-transcriber <audio-file> [--progress] [--model large-v3|large-v3-turbo]")
    printError("       whisper-transcriber --batch <manifest.json> [--progress] [--model large-v3|large-v3-turbo]")
    exit(1)
}

let showProgress = args.contains("--progress")
let batchMode = args.contains("--batch")
// Persistent server mode: load the model once, then service transcription
// requests (manifest paths, one per line) from stdin. This avoids the cold-start
// CoreML/ANE specialization that otherwise happens on every subprocess launch.
let serveMode = args.contains("--serve")

// Default to large-v3-turbo (much faster, nearly identical quality for captions).
// WhisperKit variant names match HuggingFace repo subdirs under argmaxinc/whisperkit-coreml.
// Turbo variant is "large-v3_turbo" (underscore), not "large-v3-turbo" (hyphen).
var modelVariant = "large-v3_turbo"
var prettyName = "Whisper large-v3-turbo"
var approxSizeMB = 950
if let idx = args.firstIndex(of: "--model"), idx + 1 < args.count {
    let choice = args[idx + 1].lowercased()
    switch choice {
    case "large-v3-turbo", "large-v3_turbo", "turbo", "v3-turbo":
        modelVariant = "large-v3_turbo"; prettyName = "Whisper large-v3-turbo"; approxSizeMB = 950
    case "large-v3", "v3":
        modelVariant = "large-v3"; prettyName = "Whisper large-v3"; approxSizeMB = 1550
    default:
        printError("Unknown model '\(choice)' — using large-v3_turbo")
    }
}

// CoreML normally uses the Neural Engine. A CPU mode is useful for diagnostics
// on machines where ANE specialization is stuck or for deterministic helper
// tests; it never changes the selected ASR model.
func requestedComputeOptions() -> ModelComputeOptions? {
    guard let raw = ProcessInfo.processInfo.environment["SPLICEKIT_WHISPER_COMPUTE"]?.lowercased() else {
        return nil
    }
    switch raw {
    case "cpu", "cpu-only":
        return ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly,
                                   textDecoderCompute: .cpuOnly, prefillCompute: .cpuOnly)
    case "gpu", "cpu-gpu":
        return ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndGPU,
                                   textDecoderCompute: .cpuAndGPU, prefillCompute: .cpuOnly)
    case "ane", "neural-engine":
        return ModelComputeOptions(melCompute: .cpuAndNeuralEngine,
                                   audioEncoderCompute: .cpuAndNeuralEngine,
                                   textDecoderCompute: .cpuAndNeuralEngine,
                                   prefillCompute: .cpuOnly)
    default:
        printError("Unknown SPLICEKIT_WHISPER_COMPUTE='\(raw)'; using WhisperKit defaults")
        return nil
    }
}

var batchEntries: [BatchEntry] = []
if batchMode {
    guard let batchIdx = args.firstIndex(of: "--batch"), batchIdx + 1 < args.count else {
        printError("--batch requires a manifest JSON file path")
        exit(1)
    }
    let manifestPath = args[batchIdx + 1]
    guard let data = FileManager.default.contents(atPath: manifestPath),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        printError("Failed to read batch manifest: \(manifestPath)")
        exit(1)
    }
    for entry in arr {
        if let be = parseBatchEntry(entry) { batchEntries.append(be) }
    }
    if batchEntries.isEmpty {
        printError("No files in batch manifest"); exit(1)
    }
} else if serveMode {
    // No audio path on the command line; requests arrive on stdin after load.
} else {
    let audioPath = args[1]
    guard FileManager.default.fileExists(atPath: audioPath) else {
        printError("File not found: \(audioPath)"); exit(1)
    }
    batchEntries.append(BatchEntry(file: audioPath, start: nil, duration: nil,
                                   startSample: nil, sampleCount: nil, sampleRate: nil,
                                   chunkId: nil, chunkIndex: nil, chunkCount: nil,
                                   ownershipStartSample: nil, ownershipEndSample: nil,
                                   overlapLeftSamples: nil, overlapRightSamples: nil))
}

// Models live under ~/Library/Application Support/SpliceKit/Models/whisper/
let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    .appendingPathComponent("SpliceKit/Models/whisper", isDirectory: true)
try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

// WhisperKit cache layout under downloadBase:
//   <downloadBase>/models/<modelRepo>/openai_whisper-<variant>/{MelSpectrogram,AudioEncoder,TextDecoder}.mlmodelc
let modelRepo = "argmaxinc/whisperkit-coreml"
let variantFolder = "openai_whisper-\(modelVariant)"
let fullModelPath = modelsDir
    .appendingPathComponent("models")
    .appendingPathComponent(modelRepo)
    .appendingPathComponent(variantFolder)
// A fully-downloaded .mlmodelc always contains weights/weight.bin. Checking just the directory
// misses interrupted downloads, producing a "Could not open weight.bin" load failure later.
let requiredComponents = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]
let isCached = requiredComponents.allSatisfy { component -> Bool in
    let mlmodelc = fullModelPath.appendingPathComponent(component)
    guard FileManager.default.fileExists(atPath: mlmodelc.path) else { return false }
    let weight = mlmodelc.appendingPathComponent("weights/weight.bin")
    return FileManager.default.fileExists(atPath: weight.path)
}

func floatValue(_ value: Any?) -> Float? {
    if let value = value as? Float { return value }
    if let value = value as? Double { return Float(value) }
    if let value = value as? NSNumber { return value.floatValue }
    if let value = value as? String { return Float(value) }
    return nil
}

// Word timings from WhisperKit are already acoustically aligned by its decoder
// alignment weights and SegmentSeeker DTW pass. Do not sort, clamp to the prior
// word, or repair a valid endpoint here: each such operation makes a local
// timing error cascade through every later caption. Invalid/missing timings are
// repaired from their own segment and explicitly marked as a fallback.
func independentlySanitizedWord(start: Float?, end: Float?,
                                segmentStart: Float, segmentEnd: Float,
                                minimumDuration: Float = 1.0 / 30.0) -> (start: Float, end: Float, valid: Bool) {
    let startValue = start ?? segmentStart
    let endValue = end ?? segmentEnd
    if startValue.isFinite && endValue.isFinite && endValue > startValue {
        return (startValue, endValue, true)
    }

    let fallbackStart = segmentStart.isFinite ? segmentStart : 0
    let fallbackEnd = segmentEnd.isFinite && segmentEnd > fallbackStart
        ? segmentEnd : fallbackStart + minimumDuration
    return (fallbackStart, fallbackEnd, false)
}

func fallbackConfidence(for segment: TranscriptionSegment) -> Float {
    // avgLogprob is a log probability, not a confidence score. For a segment
    // without token alignment use a conservative derived value and say where
    // it came from; never claim certainty with a synthetic 1.0.
    guard segment.avgLogprob.isFinite, segment.avgLogprob < 0 else { return 0.5 }
    return min(0.95, max(0.05, exp(segment.avgLogprob)))
}

enum AudioDecodeError: Error, LocalizedError {
    case noAudioTrack
    case readerSetupFailed(String)
    case readFailed(String)
    case invalidChunk(String)
    case sampleClockMismatch(String)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "No audio track found in file"
        case .readerSetupFailed(let m): return "Audio reader setup failed: \(m)"
        case .readFailed(let m): return "Audio decode failed: \(m)"
        case .invalidChunk(let m): return "Invalid audio chunk: \(m)"
        case .sampleClockMismatch(let m): return "Audio sample clock mismatch: \(m)"
    }
}
}

// Decode any AVFoundation-readable container (including video files like .mov/.mp4)
// to 16 kHz mono Float PCM. WhisperKit's built-in loader uses AVAudioFile(forReading:),
// which rejects video containers with kAudioFileUnsupportedFileTypeError ('typ?',
// 1954115647). AVAssetReader decodes them the same way Parakeet/FluidAudio does, so
// any clip that transcribes under Parakeet also works here.
func decodeAudioTo16kMono(path: String, start: Double? = nil, duration: Double? = nil,
                          startSample: Int64? = nil, sampleCount: Int64? = nil,
                          sampleRate: Double? = nil) async throws -> [Float] {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))

    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    guard !audioTracks.isEmpty else { throw AudioDecodeError.noAudioTrack }

    let reader: AVAssetReader
    do {
        reader = try AVAssetReader(asset: asset)
    } catch {
        throw AudioDecodeError.readerSetupFailed(error.localizedDescription)
    }

    // Restrict decoding to [start, start+duration] for per-clip transcription.
    // The collected samples become a 0-based [Float] window, so model word
    // timestamps come out relative to the clip start.
    if let startSample, startSample >= 0,
       let sampleCount, sampleCount > 0,
       let sampleRate, sampleRate > 0, sampleRate <= Double(Int32.max) {
        let timescale = Int32(sampleRate.rounded())
        let t0 = CMTime(value: startSample, timescale: timescale)
        let dur = CMTime(value: sampleCount, timescale: timescale)
        reader.timeRange = CMTimeRange(start: t0, duration: dur)
    } else if let start = start, start >= 0, let duration = duration, duration > 0 {
        let t0 = CMTimeMakeWithSeconds(start, preferredTimescale: 60000)
        let dur = CMTimeMakeWithSeconds(duration, preferredTimescale: 60000)
        reader.timeRange = CMTimeRange(start: t0, duration: dur)
    }

    // Ask AVFoundation to resample/downmix to WhisperKit's required 16 kHz mono Float32.
    let outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1,
    ]
    let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else {
        throw AudioDecodeError.readerSetupFailed("cannot add audio mix output")
    }
    reader.add(output)

    guard reader.startReading() else {
        throw AudioDecodeError.readFailed(reader.error?.localizedDescription ?? "startReading returned false")
    }

    var samples: [Float] = []
    var expectedNextPresentationTime: Double?
    let expectedOrigin: Double
    if let startSample, let sampleRate, sampleRate > 0 {
        expectedOrigin = Double(startSample) / sampleRate
    } else {
        expectedOrigin = start ?? 0
    }
    let clockTolerance = 2.0 / 16000.0
    while let sampleBuffer = output.copyNextSampleBuffer() {
        defer { CMSampleBufferInvalidate(sampleBuffer) }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let presentationSeconds = CMTimeGetSeconds(presentationTime)
        guard presentationSeconds.isFinite else {
            throw AudioDecodeError.sampleClockMismatch("decoded PCM buffer has no presentation timestamp")
        }
        if let expectedNextPresentationTime {
            guard abs(presentationSeconds - expectedNextPresentationTime) <= clockTolerance else {
                throw AudioDecodeError.sampleClockMismatch(
                    "PCM presentation gap at \(presentationSeconds)s (expected \(expectedNextPresentationTime)s)")
            }
        } else {
            guard abs(presentationSeconds - expectedOrigin) <= clockTolerance else {
                throw AudioDecodeError.sampleClockMismatch(
                    "PCM origin \(presentationSeconds)s does not match requested \(expectedOrigin)s")
            }
        }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw AudioDecodeError.readFailed("audio sample buffer has no PCM data")
        }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        if length == 0 { continue }
        var dataPointer: UnsafeMutablePointer<Int8>? = nil
        var lengthAtOffset = 0
        var totalLength = 0
        let status = CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer)
        guard status == kCMBlockBufferNoErr, let dataPointer = dataPointer else {
            throw AudioDecodeError.readFailed("could not access decoded PCM bytes")
        }
        let floatCount = length / MemoryLayout<Float>.size
        expectedNextPresentationTime = presentationSeconds + Double(floatCount) / 16000.0
        dataPointer.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
            samples.append(contentsOf: UnsafeBufferPointer(start: floatPtr, count: floatCount))
        }
    }

    if reader.status == .failed {
        throw AudioDecodeError.readFailed(reader.error?.localizedDescription ?? "unknown reader failure")
    }

    return samples
}

struct DecodedAudio {
    let samples: [Float]
    let sampleRate: Double
    let sourceDuration: Double
    let expectedSampleCount: Int64
    let resamplerTailAdjustment: Int64
}

// Decode the source exactly once at Whisper's clock. Every manifest chunk is
// then a sample-indexed view into this buffer. Re-opening AVAssetReader for
// every overlapping chunk can make each resample choose a slightly different
// phase and is the source of sub-frame drift at chunk boundaries.
func decodeWholeAudioTo16kMono(path: String) async throws -> DecodedAudio {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let duration = try await asset.load(.duration).seconds
    let samples = try await decodeAudioTo16kMono(path: path)
    guard !samples.isEmpty else { throw AudioDecodeError.readFailed("decoder returned zero PCM samples") }
    guard duration.isFinite && duration >= 0 else {
        throw AudioDecodeError.sampleClockMismatch("source duration is invalid")
    }

    let expectedCount = Int64((duration * 16000.0).rounded())
    // AVFoundation's converter can omit a short fractional resampler tail.
    // Permit only a bounded tail correction (at most 8 samples at 16 kHz),
    // never a duration stretch or a shifted origin.
    guard let boundedAdjustment = WhisperTimingCore.boundedResamplerTailAdjustment(
        expected: expectedCount, decoded: Int64(samples.count)) else {
        throw AudioDecodeError.sampleClockMismatch(
            "decoded \(samples.count) samples, expected \(expectedCount) at 16000 Hz")
    }
    var clockAlignedSamples = samples
    if boundedAdjustment > 0 {
        clockAlignedSamples.append(contentsOf: repeatElement(Float.zero, count: Int(boundedAdjustment)))
    } else if boundedAdjustment < 0 {
        clockAlignedSamples = Array(clockAlignedSamples.prefix(Int(expectedCount)))
    }
    return DecodedAudio(samples: clockAlignedSamples, sampleRate: 16000.0,
                        sourceDuration: duration, expectedSampleCount: expectedCount,
                        resamplerTailAdjustment: boundedAdjustment)
}

func stableChunkID(for entry: BatchEntry) -> String {
    let start = entry.startSample ?? Int64(((entry.start ?? 0) * (entry.sampleRate ?? 16000)).rounded())
    let count = entry.sampleCount ?? Int64(((entry.duration ?? 0) * (entry.sampleRate ?? 16000)).rounded())
    return WhisperTimingCore.stableChunkID(sourceID: entry.file, startSample: start,
                                           sampleCount: count,
                                           sampleRate: entry.sampleRate ?? 16000,
                                           explicit: entry.chunkId)
}

struct AudioChunkSlice {
    let samples: [Float]
    let sourceStartSample: Int64
    let sourceSampleCount: Int64
    let decodedStartSample: Int64
    let decodedSampleCount: Int64
}

func annotateGlobalWordSamples(_ words: inout [[String: Any]], entry: BatchEntry,
                               slice: AudioChunkSlice, sourceRate: Double) {
    for index in words.indices {
        guard let localStart = floatValue(words[index]["startTime"]),
              let localEnd = floatValue(words[index]["endTime"]),
              localStart.isFinite, localEnd > localStart else { continue }
        let globalStart = slice.sourceStartSample + Int64((Double(localStart) * sourceRate).rounded())
        let globalEnd = slice.sourceStartSample + Int64((Double(localEnd) * sourceRate).rounded())
        words[index]["globalStartSample"] = globalStart
        words[index]["globalEndSample"] = max(globalStart + 1, globalEnd)
        words[index]["globalStartTime"] = Double(globalStart) / sourceRate
        words[index]["globalEndTime"] = Double(max(globalStart + 1, globalEnd)) / sourceRate
    }
}

func wordInterval(_ word: [String: Any]) -> (start: Int64, end: Int64)? {
    guard let start = (word["globalStartSample"] as? NSNumber)?.int64Value,
          let end = (word["globalEndSample"] as? NSNumber)?.int64Value,
          end > start else { return nil }
    return (start, end)
}

func overlapDuration(_ first: (start: Int64, end: Int64), _ second: (start: Int64, end: Int64)) -> Int64 {
    max(0, min(first.end, second.end) - max(first.start, second.start))
}

// Reconcile duplicate hypotheses in overlapping source chunks. This runs after
// all chunks in a request have been decoded, so it can compare acoustic token
// intervals in the shared source clock. Only a text-and-time match is removed;
// a legitimate repeated word with no interval overlap remains in both chunks.
// Explicit ownership bounds from the manifest take precedence over the derived
// seam rule and are copied into the result for the panel's mapping stage.
func reconcileOverlappingChunkResults(_ results: inout [[String: Any]],
                                      entries: [BatchEntry], sourceRate: Double) {
    guard results.count == entries.count else { return }
    guard sourceRate.isFinite && sourceRate > 0 else { return }
    let coreChunks: [WhisperTimingCore.Chunk] = entries.enumerated().map { index, entry in
        // Preserve one core element per result word. Punctuation and malformed
        // timings use an empty-key placeholder so core drop indices still map
        // to the original array; the core deliberately skips empty keys.
        let words = (results[index]["words"] as? [[String: Any]] ?? []).map { word -> WhisperTimingCore.Word in
            let interval = wordInterval(word)
            // A malformed interval must not become a real token at sample 0:
            // that could falsely match another malformed word and delete it.
            // Keep the placeholder in the array to preserve original indices,
            // but make its key empty so the timing core ignores it.
            let bounds = interval ?? (start: Int64(0), end: Int64(1))
            let key = interval == nil ? "" : normalizedWordKey((word["word"] as? String) ?? "")
            return WhisperTimingCore.Word(key: key, startSample: bounds.start,
                                          endSample: bounds.end,
                                          confidence: Double(floatValue(word["confidence"]) ?? 0))
        }
        return WhisperTimingCore.Chunk(
            sourceID: entry.file,
            startSample: entry.startSample ?? 0,
            sampleCount: entry.sampleCount ?? 0,
            ownershipStartSample: entry.ownershipStartSample,
            ownershipEndSample: entry.ownershipEndSample,
            words: words)
    }
    let reconciliation = WhisperTimingCore.reconcileDuplicateWords(coreChunks, sampleRate: sourceRate)
    let dropped = reconciliation.dropped
    let matched = reconciliation.matched
    for index in results.indices {
        let words = results[index]["words"] as? [[String: Any]] ?? []
        var dropSet = Set(dropped[index])
        var outsideOwnershipCore = 0
        if let ownStart = entries[index].ownershipStartSample,
           let ownEnd = entries[index].ownershipEndSample {
            for wordIndex in words.indices where !dropSet.contains(wordIndex) {
                guard let interval = wordInterval(words[wordIndex]) else { continue }
                let midpoint = (interval.start + interval.end) / 2
                if midpoint < ownStart || midpoint >= ownEnd {
                    // A matched overlap winner may straddle a seam after local
                    // acoustic jitter. The reconciliation decision is stronger
                    // than the later unmatched owner-core cleanup.
                    if matched[index].contains(wordIndex) { continue }
                    dropSet.insert(wordIndex)
                    outsideOwnershipCore += 1
                }
            }
        }
        results[index]["words"] = words.enumerated().compactMap { dropSet.contains($0.offset) ? nil : $0.element }
        results[index]["ownershipResolved"] = true
        results[index]["overlapReconciliation"] = [
            "status": "complete",
            "removedDuplicateWords": dropped[index].count,
            "removedOutsideOwnershipCore": outsideOwnershipCore,
            "clock": "source-sample-clock",
            "unmatchedOverlapPolicy": "retain-and-flag-unless-explicit-owner-core",
            "repeatedTokenPolicy": "retain-unless-shared-overlap-interval",
        ]
    }
}

func sliceDecodedAudio(_ audio: DecodedAudio, for entry: BatchEntry) throws -> AudioChunkSlice {
    let sourceRate = entry.sampleRate ?? audio.sampleRate
    guard sourceRate.isFinite && sourceRate > 0 else {
        throw AudioDecodeError.invalidChunk("sampleRate must be positive")
    }

    let hasSampleRange = entry.startSample != nil || entry.sampleCount != nil
    if hasSampleRange && (entry.startSample == nil || entry.sampleCount == nil) {
        throw AudioDecodeError.invalidChunk("startSample and sampleCount must be provided together")
    }
    let sourceStart: Int64
    let sourceCount: Int64
    if let startSample = entry.startSample, let sampleCount = entry.sampleCount {
        guard startSample >= 0, sampleCount > 0 else {
            throw AudioDecodeError.invalidChunk("sample range must be non-negative and non-empty")
        }
        sourceStart = startSample
        sourceCount = sampleCount
    } else if let start = entry.start, let duration = entry.duration {
        guard start.isFinite && duration.isFinite && start >= 0 && duration > 0 else {
            throw AudioDecodeError.invalidChunk("start and duration must be finite and non-negative")
        }
        sourceStart = Int64((start * sourceRate).rounded())
        sourceCount = Int64((duration * sourceRate).rounded())
        guard sourceCount > 0 else { throw AudioDecodeError.invalidChunk("duration rounds to zero samples") }
    } else {
        sourceStart = 0
        sourceCount = Int64((audio.sourceDuration * audio.sampleRate).rounded())
    }

    let decodedStart = Int64((Double(sourceStart) / sourceRate * audio.sampleRate).rounded())
    let decodedEnd = Int64((Double(sourceStart + sourceCount) / sourceRate * audio.sampleRate).rounded())
    guard decodedStart >= 0, decodedEnd > decodedStart else {
        throw AudioDecodeError.invalidChunk("sample range maps to an empty 16000 Hz range")
    }
    guard decodedStart < Int64(audio.samples.count), decodedEnd <= Int64(audio.samples.count) else {
        throw AudioDecodeError.invalidChunk(
            "range [\(sourceStart), \(sourceStart + sourceCount)) exceeds decoded audio clock")
    }

    let decodedCount = decodedEnd - decodedStart
    let values = Array(audio.samples[Int(decodedStart)..<Int(decodedEnd)])
    guard Int64(values.count) == decodedCount else {
        throw AudioDecodeError.sampleClockMismatch("slice count does not match its sample clock")
    }
    return AudioChunkSlice(samples: values, sourceStartSample: sourceStart,
                           sourceSampleCount: sourceCount,
                           decodedStartSample: decodedStart,
                           decodedSampleCount: decodedCount)
}

func extractWords(from transcription: [TranscriptionResult]) -> [[String: Any]] {
    var words: [[String: Any]] = []
    for result in transcription {
        for segment in result.segments {
            if let wt = segment.words, !wt.isEmpty {
                for w in wt {
                    let trimmed = w.word.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    let timing = independentlySanitizedWord(start: w.start, end: w.end,
                                                             segmentStart: segment.start,
                                                             segmentEnd: segment.end)
                    var record: [String: Any] = [
                        "word": trimmed,
                        "startTime": timing.start,
                        "endTime": timing.end,
                        "confidence": Float(w.probability),
                        "confidenceSource": "whisperkit-token-probability",
                        "timingQuality": timing.valid ? "acoustic" : "segment-fallback",
                        "timingSource": timing.valid
                            ? "whisperkit-token-alignment" : "segment-boundary-fallback",
                        "refined": false,
                        "isSegmentFallback": !timing.valid,
                    ]
                    if timing.valid {
                        record["rawStartTime"] = w.start
                        record["rawEndTime"] = w.end
                    }
                    words.append(record)
                }
            } else {
                // Fallback: emit the whole segment as one word if no per-word timing.
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let timing = independentlySanitizedWord(start: nil, end: nil,
                                                             segmentStart: segment.start,
                                                             segmentEnd: segment.end)
                    words.append([
                        "word": trimmed,
                        "startTime": timing.start,
                        "endTime": timing.end,
                        "confidence": fallbackConfidence(for: segment),
                        "confidenceSource": "segment-average-logprob",
                        "timingQuality": "segment-fallback",
                        "timingSource": "segment-boundary-fallback",
                        "refined": false,
                        "isSegmentFallback": true,
                        "displayAsSegment": true,
                        "rawStartTime": NSNull(),
                        "rawEndTime": NSNull(),
                    ])
                }
            }
        }
    }
    // Keep WhisperKit's result order and every valid raw endpoint unchanged.
    return words
}

func normalizedWordKey(_ value: String) -> String {
    value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        .map(String.init).joined()
}

struct RefinementStats {
    var attempted = 0
    var accepted = 0
    var rejected = 0
}

// WhisperKit has no public API for forced-aligning an arbitrary edited string.
// For model-produced words, however, a short same-model re-decode is a useful
// audio-grounded refinement: it runs WhisperKit's normal acoustic token
// alignment again on the local PCM and only replaces a timing when the same
// token is found. This is deliberately bounded so a noisy segment cannot cause
// an unbounded inference loop. It does not invent timings for edited text.
func refineSuspiciousWords(_ words: inout [[String: Any]], samples: [Float],
                           whisper: WhisperKit, options: DecodingOptions,
                           maxAttempts: Int = 8) async -> RefinementStats {
    guard !words.isEmpty, samples.count >= 6400 else { return RefinementStats() }
    let sampleRate = 16000.0
    var stats = RefinementStats()
    var attempted = 0

    for index in words.indices {
        if attempted >= maxAttempts { break }
        guard let text = words[index]["word"] as? String,
              let start = floatValue(words[index]["startTime"]),
              let end = floatValue(words[index]["endTime"]),
              start.isFinite, end.isFinite, end > start else { continue }

        let quality = words[index]["timingQuality"] as? String
        let confidence = floatValue(words[index]["confidence"]) ?? 0
        let suspicious = quality == "segment-fallback" || confidence < 0.55 || end - start > 1.5
        guard suspicious else { continue }

        let contextStart = max(0, Int(((Double(start) - 1.0) * sampleRate).rounded()))
        let contextEnd = min(samples.count, Int(((Double(end) + 1.0) * sampleRate).rounded()))
        guard contextEnd - contextStart >= Int(0.4 * sampleRate) else { continue }
        attempted += 1
        stats.attempted += 1

        let local = Array(samples[contextStart..<contextEnd])
        do {
            let localResults = try await whisper.transcribe(audioArray: local,
                                                             decodeOptions: options)
            let localWords = extractWords(from: localResults).filter {
                ($0["timingQuality"] as? String) == "acoustic"
            }
            let targetKey = normalizedWordKey(text)
            guard !targetKey.isEmpty else { stats.rejected += 1; continue }
            let targetCenter = (Double(start) + Double(end)) / 2.0
            let previousKey: String? = index > words.startIndex
                ? (words[index - 1]["word"] as? String).map(normalizedWordKey)
                : nil
            let nextKey: String? = index + 1 < words.endIndex
                ? (words[index + 1]["word"] as? String).map(normalizedWordKey)
                : nil
            let candidates = localWords.enumerated()
                .compactMap { localIndex, candidate -> (index: Int, word: [String: Any], score: Double, distance: Double)? in
                    guard let candidateText = candidate["word"] as? String,
                          normalizedWordKey(candidateText) == targetKey,
                          let candidateStart = floatValue(candidate["startTime"]),
                          let candidateEnd = floatValue(candidate["endTime"]),
                          candidateEnd > candidateStart else { return nil }
                    let globalCenter = Double(candidateStart) + Double(contextStart) / sampleRate
                        + (Double(candidateEnd - candidateStart) / 2.0)
                    let distance = abs(globalCenter - targetCenter)
                    guard distance <= 0.75 else { return nil }
                    let candidatePrevious = localIndex > 0
                        ? normalizedWordKey((localWords[localIndex - 1]["word"] as? String) ?? "")
                        : nil
                    let candidateNext = localIndex + 1 < localWords.count
                        ? normalizedWordKey((localWords[localIndex + 1]["word"] as? String) ?? "")
                        : nil
                    var score = distance
                    if let previousKey, !previousKey.isEmpty {
                        score += candidatePrevious == previousKey ? -0.20 : 0.20
                    }
                    if let nextKey, !nextKey.isEmpty {
                        score += candidateNext == nextKey ? -0.20 : 0.20
                    }
                    return (localIndex, candidate, score, distance)
                }
                .sorted { $0.score < $1.score }

            guard let candidate = candidates.first else { stats.rejected += 1; continue }
            // Two repeated tokens with nearly equal context scores are
            // ambiguous. Keeping the original timestamp is safer than moving
            // a caption onto the neighboring occurrence.
            if candidates.count > 1 && abs(candidates[1].score - candidate.score) < 0.08 {
                stats.rejected += 1
                continue
            }
            let candidateConfidence = floatValue(candidate.word["confidence"]) ?? 0
            guard candidateConfidence >= max(0.30, confidence - 0.15) else {
                stats.rejected += 1
                continue
            }
            let localStart = floatValue(candidate.word["startTime"])!
            let localEnd = floatValue(candidate.word["endTime"])!
            let refinedStart = localStart + Float(Double(contextStart) / sampleRate)
            let refinedEnd = localEnd + Float(Double(contextStart) / sampleRate)
            guard refinedStart.isFinite, refinedEnd > refinedStart,
                  refinedStart >= 0, refinedEnd <= Float(samples.count) / Float(sampleRate) + 0.01 else {
                stats.rejected += 1
                continue
            }
            // A local repeated-token hypothesis must remain between confident
            // neighboring anchors from the primary decode. This prevents a
            // retry from crossing an adjacent word even when its text matches.
            if index > words.startIndex,
               (words[index - 1]["timingQuality"] as? String) == "acoustic",
               (floatValue(words[index - 1]["confidence"]) ?? 0) >= 0.8,
               let previousEnd = floatValue(words[index - 1]["endTime"]),
               refinedStart < previousEnd - 0.02 {
                stats.rejected += 1
                continue
            }
            if index + 1 < words.endIndex,
               (words[index + 1]["timingQuality"] as? String) == "acoustic",
               (floatValue(words[index + 1]["confidence"]) ?? 0) >= 0.8,
               let nextStart = floatValue(words[index + 1]["startTime"]),
               refinedEnd > nextStart + 0.02 {
                stats.rejected += 1
                continue
            }
            words[index]["startTime"] = refinedStart
            words[index]["endTime"] = refinedEnd
            words[index]["confidence"] = candidate.word["confidence"] ?? confidence
            words[index]["confidenceSource"] = "whisperkit-token-probability-local-redecode"
            words[index]["timingQuality"] = "acoustic-refined"
            words[index]["timingSource"] = "whisperkit-token-alignment-local-redecode"
            words[index]["refined"] = true
            stats.accepted += 1
        } catch {
            // A refinement failure must not discard a valid primary transcript;
            // retain the original timing and surface the count in metadata.
            stats.rejected += 1
        }
    }
    return stats
}

// Shared decode options for every transcription path (serve, batch, single).
// VAD creates contiguous chunks and resets WhisperKit's long-form seek state at
// each chunk, avoiding seek jumps over real speech. Keeping noSpeechThreshold
// nil prevents music beds from gating out low-volume speech. The model's normal
// compression and log-probability checks still reject repetitive hallucinations.
func makeDecodeOptions() -> DecodingOptions {
    DecodingOptions(
        verbose: false,
        task: .transcribe,
        language: nil,
        temperature: 0.0,
        skipSpecialTokens: true,
        wordTimestamps: true,
        logProbThreshold: -1.5,
        noSpeechThreshold: nil,
        chunkingStrategy: ChunkingStrategy.vad
    )
}

let semaphore = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0

Task {
    do {
        if showProgress {
            if isCached {
                reportProgress(0.05, "Loading \(prettyName) model (cached)...")
            } else {
                reportProgress(0.03, "Downloading \(prettyName) CoreML model (~\(approxSizeMB) MB)... First run only.")
            }
        }

        let config = WhisperKitConfig(
            model: modelVariant,
            downloadBase: modelsDir,
            modelRepo: modelRepo,
            computeOptions: requestedComputeOptions(),
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: false,
            download: false
        )

        var whisper: WhisperKit
        do {
            whisper = try await WhisperKit(config)
        } catch {
            printError("Failed to initialize WhisperKit: \(error.localizedDescription)")
            throw error
        }

        if !isCached {
            do {
                let downloadedURL = try await WhisperKit.download(
                    variant: modelVariant,
                    downloadBase: modelsDir,
                    useBackgroundSession: false,
                    from: modelRepo,
                    progressCallback: { progress in
                        if showProgress {
                            let frac = 0.05 + 0.55 * progress.fractionCompleted
                            reportProgress(frac, "Downloading \(prettyName)... \(Int(progress.fractionCompleted * 100))%")
                        }
                    }
                )
                whisper.modelFolder = downloadedURL
            } catch {
                let msg = error.localizedDescription
                if msg.contains("rate") || msg.contains("429") || msg.contains("503") {
                    printError("Model download rate-limited by HuggingFace. Wait a few minutes and try again.")
                } else if msg.contains("network") || msg.contains("connect") || msg.contains("NSURL") {
                    printError("Network error downloading model. Check internet connection: \(msg)")
                } else if msg.contains("space") || msg.contains("disk") {
                    printError("Not enough disk space for \(prettyName) (~\(approxSizeMB) MB).")
                } else {
                    printError("Model download failed: \(msg)")
                }
                printError("TIP: Delete \(fullModelPath.path) and retry.")
                throw error
            }
        }

        // When model is cached, WhisperKit's init() didn't discover it (download: false).
        // Set modelFolder to the cached path so loadModels() can find it.
        if isCached && whisper.modelFolder == nil {
            whisper.modelFolder = fullModelPath
        }

        if showProgress { reportProgress(0.62, "Compiling CoreML models for your device...") }

        do {
            try await whisper.loadModels()
        } catch {
            printError("Failed to load \(prettyName): \(error.localizedDescription)")
            printError("TIP: Whisper CoreML requires Apple Silicon. Delete \(fullModelPath.path) and retry if models are corrupt.")
            throw error
        }

        if showProgress { reportProgress(0.68, "\(prettyName) ready") }

        // Shared decode options (see note below on chunkingStrategy: .none and
        // the loosened no-speech/logprob thresholds).
        let sharedOptions = makeDecodeOptions()
        let refinementOptions = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: nil,
            temperature: 0.0,
            skipSpecialTokens: true,
            wordTimestamps: true,
            logProbThreshold: -1.5,
            noSpeechThreshold: nil,
            chunkingStrategy: ChunkingStrategy.none
        )
        var decodedAudioCache: [String: DecodedAudio] = [:]

        func transcribeEntry(_ entry: BatchEntry) async -> [String: Any] {
            let chunkId = stableChunkID(for: entry)
            let sourceRate = entry.sampleRate ?? 16000.0
            let startEcho = entry.effectiveStart ?? -1
            let startSampleEcho = entry.startSample ?? -1
            var result: [String: Any] = [
                "file": entry.file,
                "chunkId": chunkId,
                "start": startEcho,
                "startSample": startSampleEcho,
            ]
            if let chunkIndex = entry.chunkIndex { result["chunkIndex"] = chunkIndex }
            if let chunkCount = entry.chunkCount { result["chunkCount"] = chunkCount }

            guard FileManager.default.fileExists(atPath: entry.file) else {
                result["words"] = [] as [Any]
                result["error"] = "File not found: \(entry.file)"
                result["errorCode"] = "missing-audio"
                return result
            }
            guard sourceRate.isFinite && sourceRate > 0 else {
                result["words"] = [] as [Any]
                result["error"] = "Invalid sampleRate in chunk manifest"
                result["errorCode"] = "invalid-sample-rate"
                return result
            }

            var predictionRecoveryAttempts = 0
            do {
                let decoded: DecodedAudio
                if let cached = decodedAudioCache[entry.file] {
                    decoded = cached
                } else {
                    decoded = try await decodeWholeAudioTo16kMono(path: entry.file)
                    decodedAudioCache[entry.file] = decoded
                }
                let slice = try sliceDecodedAudio(decoded, for: entry)
                guard !slice.samples.isEmpty else {
                    throw AudioDecodeError.invalidChunk("decoded chunk contains no samples")
                }
                let transcription: [TranscriptionResult] = try await WhisperPredictionRecovery.run {
                    try await whisper.transcribe(audioArray: slice.samples, decodeOptions: sharedOptions)
                } reload: { error in
                    predictionRecoveryAttempts += 1
                    let nativeError = error as NSError
                    printError("Core ML prediction failed for \(chunkId) (\(nativeError.domain):\(nativeError.code)); reloading the same model for one retry: \(error.localizedDescription)")
                    if showProgress { reportProgress(0.68, "Reloading \(prettyName) after a prediction error; retrying this chunk once...") }
                    let modelFolder = whisper.modelFolder
                    await whisper.unloadModels()
                    let replacement = try await WhisperKit(config)
                    replacement.modelFolder = modelFolder
                    try await replacement.loadModels()
                    whisper = replacement
                }
                var words = extractWords(from: transcription)
                let stats = await refineSuspiciousWords(&words, samples: slice.samples,
                                                        whisper: whisper,
                                                        options: refinementOptions)
                annotateGlobalWordSamples(&words, entry: entry, slice: slice, sourceRate: sourceRate)
                let fallbackCount = words.reduce(into: 0) { count, word in
                    if (word["timingQuality"] as? String) == "segment-fallback" { count += 1 }
                }
                result["words"] = words
                result["sampleRate"] = sourceRate
                result["decodedSampleRate"] = decoded.sampleRate
                result["decodedOriginSample"] = slice.decodedStartSample
                result["decodedSampleCount"] = slice.decodedSampleCount
                result["decodedExpectedSampleCount"] = decoded.expectedSampleCount
                result["resamplerTailAdjustmentSamples"] = decoded.resamplerTailAdjustment
                result["sourceSampleCount"] = slice.sourceSampleCount
                result["alignment"] = [
                    "status": "complete",
                    "method": "whisperkit-token-alignment-plus-bounded-local-redecode",
                    "asrModel": prettyName,
                    "asrModelVariant": modelVariant,
                    "wordTimestampMode": "acoustic-token-alignment",
                    "wordTimestamps": true,
                    "chunkingStrategy": "vad",
                    "noSpeechThreshold": NSNull(),
                    "refinementAttempted": stats.attempted,
                    "refinementAccepted": stats.accepted,
                    "refinementRejected": stats.rejected,
                    "fallbackWordCount": fallbackCount,
                    "predictionRecoveryAttempts": predictionRecoveryAttempts,
                ]
                if let ownershipStart = entry.ownershipStartSample {
                    result["ownershipStartSample"] = ownershipStart
                }
                if let ownershipEnd = entry.ownershipEndSample {
                    result["ownershipEndSample"] = ownershipEnd
                }
                if let overlapLeft = entry.overlapLeftSamples {
                    result["overlapLeftSamples"] = overlapLeft
                }
                if let overlapRight = entry.overlapRightSamples {
                    result["overlapRightSamples"] = overlapRight
                }
                return result
            } catch {
                result["words"] = [] as [Any]
                result["error"] = error.localizedDescription
                result["errorDomain"] = (error as NSError).domain
                result["errorNativeCode"] = (error as NSError).code
                result["predictionRecoveryAttempts"] = predictionRecoveryAttempts
                let code: String
                switch error {
                case AudioDecodeError.noAudioTrack:
                    code = "missing-audio-track"
                case AudioDecodeError.invalidChunk:
                    code = "invalid-audio-chunk"
                case AudioDecodeError.sampleClockMismatch:
                    code = "sample-clock-mismatch"
                case AudioDecodeError.readerSetupFailed, AudioDecodeError.readFailed:
                    code = "audio-decode-failed"
                default:
                    code = "chunk-transcription-failed"
                }
                result["errorCode"] = code
                result["alignment"] = [
                    "status": "failed",
                    "method": "whisperkit-token-alignment-plus-bounded-local-redecode",
                    "asrModel": prettyName,
                    "asrModelVariant": modelVariant,
                ]
                return result
            }
        }

        // ── Persistent server mode ──────────────────────────────────────────
        // Model is now loaded/specialized once. Loop over stdin requests, keeping
        // the model warm so no further CoreML compilation happens per transcription.
        if serveMode {
            // Tell the host the model is loaded and we're ready for requests.
            FileHandle.standardError.write("READY\n".data(using: .utf8)!)
            if showProgress { reportProgress(0.7, "\(prettyName) ready — awaiting requests") }

            while let raw = readLine(strippingNewline: true) {
                let manifestPath = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if manifestPath.isEmpty { continue }
                if manifestPath == "__QUIT__" { break }

                var entries: [BatchEntry] = []
                if let data = FileManager.default.contents(atPath: manifestPath),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for e in arr { if let be = parseBatchEntry(e) { entries.append(be) } }
                } else {
                    printError("Failed to read request manifest: \(manifestPath)")
                }

                var results: [[String: Any]] = []
                let total = Double(max(entries.count, 1))
                for (idx, entry) in entries.enumerated() {
                    if showProgress {
                        let pct = 0.05 + 0.9 * Double(idx) / total
                        reportProgress(pct, "Transcribing \(idx + 1)/\(entries.count): \((entry.file as NSString).lastPathComponent)...")
                    }
                    results.append(await transcribeEntry(entry))
                }
                reconcileOverlappingChunkResults(&results, entries: entries,
                                                 sourceRate: entries.first?.sampleRate ?? 16000.0)

                if showProgress {
                    let totalWords = results.reduce(0) { $0 + (($1["words"] as? [[String: Any]])?.count ?? 0) }
                    reportProgress(1.0, "Done — \(totalWords) words")
                }

                // Emit the result framed by a unique token so any CoreML/E5RT noise
                // printed to stdout can't be mistaken for a response. Written via the
                // raw fd because stdout is fully buffered when it's a pipe.
                let payload: Data
                if let jsonData = try? JSONSerialization.data(withJSONObject: results, options: [.sortedKeys]) {
                    payload = jsonData
                } else {
                    payload = "[]".data(using: .utf8)!
                }
                var line = "__SK_JSON__".data(using: .utf8)!
                line.append(payload)
                line.append("\n".data(using: .utf8)!)
                FileHandle.standardOutput.write(line)
            }

            exitCode = 0
            semaphore.signal()
            return
        }

        let totalFiles = Double(batchEntries.count)
        var allResults: [[String: Any]] = []

        for (index, entry) in batchEntries.enumerated() {
            if showProgress {
                let pct = 0.68 + (0.30 * Double(index) / totalFiles)
                let name = (entry.file as NSString).lastPathComponent
                reportProgress(pct, "Transcribing \(index + 1)/\(Int(totalFiles)): \(name)...")
            }

            let result = await transcribeEntry(entry)
            if batchMode {
                allResults.append(result)
            } else if let error = result["error"] as? String {
                throw AudioDecodeError.readFailed(error)
            } else if let words = result["words"] as? [[String: Any]] {
                allResults = words
            }
        }

        if batchMode {
            reconcileOverlappingChunkResults(&allResults, entries: batchEntries,
                                             sourceRate: batchEntries.first?.sampleRate ?? 16000.0)
        }

        if showProgress {
            let totalWords = allResults.reduce(0) { sum, r in
                if let words = r["words"] as? [[String: Any]] { return sum + words.count }
                if r["word"] != nil { return sum + 1 }
                return sum
            }
            reportProgress(1.0, "Done — \(totalWords) words from \(batchEntries.count) file(s)")
        }

        let jsonData = try JSONSerialization.data(withJSONObject: allResults, options: [.sortedKeys])
        if let jsonString = String(data: jsonData, encoding: .utf8) { print(jsonString) }

    } catch {
        let errMsg = error.localizedDescription
        printError("Whisper transcription failed: \(errMsg)")
        if errMsg.contains("memory") || errMsg.contains("Memory") {
            printError("TIP: Close other apps to free RAM — Whisper large-v3 needs ~3 GB available.")
        }
        if errMsg.contains("CoreML") || errMsg.contains("mlmodel") {
            printError("TIP: Delete \(fullModelPath.path) and re-run to redownload the model.")
        }
        exitCode = 1
    }
    semaphore.signal()
}

semaphore.wait()
exit(exitCode)
