import Foundation
import WhisperTimingCore

// Run with:
//   swift run -c release whisper-timing-tests
//
// These tests intentionally do not load CoreML or an ASR model. They exercise
// the integer sample-clock contract at the boundary where caption drift used to
// be introduced, making them safe to run in CI and during helper development.

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(message: message) }
}

func run() throws {
    let rate: Int64 = 48_000
    let ranges = WhisperTimingCore.sampleChunks(sampleCount: 100 * rate, sampleRate: rate)
    try check(ranges.count == 3, "expected three integer-aligned chunks")
    try check(ranges[0].0 == 0 && ranges[0].1 == 45 * rate, "first chunk is not 45 seconds")
    try check(ranges[1].0 == 43 * rate && ranges[1].1 == 45 * rate, "second chunk overlap drifted")
    try check(ranges[2].0 == 86 * rate && ranges[2].1 == 14 * rate, "tail chunk is not sample aligned")

    for midpoint in [43 * rate, 44 * rate, 45 * rate, 87 * rate] {
        let owners = ranges.indices.filter { index in
            let start = ranges[index].start
            let end = start + ranges[index].count
            let overlap = rate
            let coreStart = index == 0 ? start : min(end, start + overlap)
            let coreEnd = index + 1 == ranges.count ? end : max(coreStart, end - overlap)
            return Int64(midpoint) >= coreStart && (index + 1 == ranges.count
                ? Int64(midpoint) <= coreEnd : Int64(midpoint) < coreEnd)
        }
        try check(owners.count == 1, "overlap midpoint has \(owners.count) owners at \(midpoint)")
    }

    // Conversion to Whisper's 16 kHz clock is endpoint based. It must not be
    // computed by adding rounded floating durations from prior chunks.
    let start48: Int64 = 86 * rate
    let count48: Int64 = 14 * rate
    let start16 = Int64((Double(start48) / Double(rate) * 16_000).rounded())
    let end16 = Int64((Double(start48 + count48) / Double(rate) * 16_000).rounded())
    try check(start16 == 1_376_000 && end16 == 1_600_000,
              "source to Whisper clock conversion changed")

    // A bounded resampler tail correction is metadata, not a time stretch.
    let decoded = Int64(602_196)
    let expected = Int64(602_202)
    let adjustment = WhisperTimingCore.boundedResamplerTailAdjustment(expected: expected, decoded: decoded)
    try check(adjustment == 6,
              "six-sample AVFoundation tail was not accepted as bounded correction")
    try check(WhisperTimingCore.boundedResamplerTailAdjustment(expected: expected, decoded: decoded - 9) == nil,
              "oversized resampler correction was accepted")
    let stableA = WhisperTimingCore.stableChunkID(sourceID: "fixture.wav", startSample: 688_000,
                                                  sampleCount: 720_000, sampleRate: 16_000)
    let stableB = WhisperTimingCore.stableChunkID(sourceID: "fixture.wav", startSample: 688_000,
                                                  sampleCount: 720_000, sampleRate: 16_000)
    try check(stableA == stableB && stableA.hasPrefix("chunk-"),
              "chunk identity changed between equivalent requests")

    // Overlap reconciliation matches text only inside the same acoustic time
    // region. Adjacent legitimate repetitions therefore remain distinct.
    let repeatedChunks = [
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 0, sampleCount: 20_000,
                                words: [WhisperTimingCore.Word(key: "the", startSample: 10_000,
                                                               endSample: 12_000, confidence: 0.9)]),
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 10_000, sampleCount: 20_000,
                                words: [WhisperTimingCore.Word(key: "the", startSample: 13_000,
                                                               endSample: 15_000, confidence: 0.9)])
    ]
    let repeatedDrops = WhisperTimingCore.duplicateWordIndicesToDrop(repeatedChunks, sampleRate: 16_000)
    try check(repeatedDrops.allSatisfy { $0.isEmpty },
              "legitimate repeated tokens were collapsed by production reconciliation")

    let jitteredChunks = [
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 0, sampleCount: 20_000,
                                ownershipEndSample: 15_000,
                                words: [WhisperTimingCore.Word(key: "hello", startSample: 14_000,
                                                               endSample: 15_500, confidence: 0.8)]),
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 10_000, sampleCount: 20_000,
                                ownershipStartSample: 15_000,
                                words: [WhisperTimingCore.Word(key: "hello", startSample: 14_500,
                                                               endSample: 16_000, confidence: 0.9)])
    ]
    let jitteredDrops = WhisperTimingCore.duplicateWordIndicesToDrop(jitteredChunks, sampleRate: 16_000)
    try check(jitteredDrops == [[], [0]],
              "jittered seam token did not retain the explicit owner")

    let crossingChunks = [
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 0, sampleCount: 50_000,
                                ownershipStartSample: 0,
                                ownershipEndSample: 44_000,
                                words: [WhisperTimingCore.Word(key: "edge", startSample: 44_000,
                                                               endSample: 44_100, confidence: 0.8)]),
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 43_000, sampleCount: 50_000,
                                ownershipStartSample: 44_010,
                                words: [WhisperTimingCore.Word(key: "edge", startSample: 43_950,
                                                               endSample: 44_050, confidence: 0.9)])
    ]
    let crossing = WhisperTimingCore.reconcileDuplicateWords(crossingChunks, sampleRate: 1_000)
    try check(crossing.dropped == [[0], []] && crossing.matched == [[], [0]],
              "seam crossing dropped both hypotheses or failed to protect the winner: \(crossing.dropped)/\(crossing.matched)")

    let punctuationChunks = [
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 0, sampleCount: 20_000,
                                ownershipStartSample: 0, ownershipEndSample: 15_000,
                                words: [
                                    WhisperTimingCore.Word(key: "", startSample: 10_000,
                                                           endSample: 10_100),
                                    WhisperTimingCore.Word(key: "hello", startSample: 11_000,
                                                           endSample: 12_000, confidence: 0.8),
                                ]),
        WhisperTimingCore.Chunk(sourceID: "fixture", startSample: 10_000, sampleCount: 20_000,
                                ownershipStartSample: 15_000, ownershipEndSample: 30_000,
                                words: [
                                    WhisperTimingCore.Word(key: "", startSample: 10_000,
                                                           endSample: 10_100),
                                    WhisperTimingCore.Word(key: "hello", startSample: 11_100,
                                                           endSample: 12_100, confidence: 0.9),
                                ])
    ]
    let punctuation = WhisperTimingCore.reconcileDuplicateWords(punctuationChunks, sampleRate: 16_000)
    try check(punctuation.dropped == [[], [1]] && punctuation.matched == [[1], []],
              "punctuation shifted the production overlap drop index: \(punctuation.dropped)")

    print("whisper-timing-tests: PASS")
}

@main
struct TimingTests {
    static func main() async {
        do {
            try run()
            try await runPredictionRecoveryTests()
        } catch {
            FileHandle.standardError.write("whisper-timing-tests: FAIL: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }
}
