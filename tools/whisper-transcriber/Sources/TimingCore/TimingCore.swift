import Foundation

/// Model-free timing and overlap primitives shared by the production helper
/// and its executable regression tests. All endpoints are integer samples in a
/// declared source clock; no cumulative floating point duration is involved.
public enum WhisperTimingCore {
    public struct Chunk {
        public let sourceID: String
        public let startSample: Int64
        public let sampleCount: Int64
        public let ownershipStartSample: Int64?
        public let ownershipEndSample: Int64?
        public let words: [Word]

        public init(sourceID: String, startSample: Int64, sampleCount: Int64,
                    ownershipStartSample: Int64? = nil,
                    ownershipEndSample: Int64? = nil,
                    words: [Word]) {
            self.sourceID = sourceID
            self.startSample = startSample
            self.sampleCount = sampleCount
            self.ownershipStartSample = ownershipStartSample
            self.ownershipEndSample = ownershipEndSample
            self.words = words
        }
    }

    public struct Word {
        public let key: String
        public let startSample: Int64
        public let endSample: Int64
        public let confidence: Double

        public init(key: String, startSample: Int64, endSample: Int64,
                    confidence: Double = 0) {
            self.key = key
            self.startSample = startSample
            self.endSample = endSample
            self.confidence = confidence
        }
    }

    public struct Reconciliation {
        public let dropped: [[Int]]
        public let matched: [[Int]]
    }

    public static func sampleChunks(sampleCount: Int64, sampleRate: Int64,
                                    chunkSeconds: Int64 = 45,
                                    overlapSeconds: Int64 = 2) -> [(start: Int64, count: Int64)] {
        guard sampleCount > 0, sampleRate > 0 else { return [] }
        let chunk = chunkSeconds * sampleRate
        let step = chunk - overlapSeconds * sampleRate
        guard chunk > 0, step > 0 else { return [] }
        var output: [(start: Int64, count: Int64)] = []
        var start: Int64 = 0
        while start < sampleCount {
            let count = min(chunk, sampleCount - start)
            output.append((start, count))
            if start + count >= sampleCount { break }
            start += step
        }
        return output
    }

    public static func boundedResamplerTailAdjustment(expected: Int64, decoded: Int64,
                                                       maxTailSamples: Int64 = 8) -> Int64? {
        let delta = expected - decoded
        return abs(delta) <= maxTailSamples ? delta : nil
    }

    public static func stableChunkID(sourceID: String, startSample: Int64,
                                     sampleCount: Int64, sampleRate: Double,
                                     explicit: String? = nil) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        let key = "\(sourceID)|\(startSample)|\(sampleCount)|\(sampleRate)"
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "chunk-%016llx", hash)
    }

    /// Returns the source-word indices to remove from each chunk. The caller
    /// keeps all other words in original order and timing.
    public static func duplicateWordIndicesToDrop(_ chunks: [Chunk], sampleRate: Double) -> [[Int]] {
        reconcileDuplicateWords(chunks, sampleRate: sampleRate).dropped
    }

    /// Returns both indices to remove and indices participating in a matched
    /// overlap. Matched winners are protected from later owner-core filtering.
    public static func reconcileDuplicateWords(_ chunks: [Chunk], sampleRate: Double) -> Reconciliation {
        guard chunks.count > 1, sampleRate > 0 else {
            let empty = Array(repeating: [Int](), count: chunks.count)
            return Reconciliation(dropped: empty, matched: empty)
        }
        var dropped = Array(repeating: Set<Int>(), count: chunks.count)
        var matched = Array(repeating: Set<Int>(), count: chunks.count)
        for leftIndex in chunks.indices {
            for rightIndex in (leftIndex + 1)..<chunks.count {
                let left = chunks[leftIndex]
                let right = chunks[rightIndex]
                guard left.sourceID == right.sourceID else { continue }
                let overlapStart = max(left.startSample, right.startSample)
                let overlapEnd = min(left.startSample + left.sampleCount,
                                     right.startSample + right.sampleCount)
                guard overlapEnd > overlapStart else { continue }
                var matchedRight = Set<Int>()
                for leftWordIndex in left.words.indices where !dropped[leftIndex].contains(leftWordIndex) {
                    let leftWord = left.words[leftWordIndex]
                    guard !leftWord.key.isEmpty else { continue }
                    let leftMidpoint = (leftWord.startSample + leftWord.endSample) / 2
                    guard leftMidpoint >= overlapStart && leftMidpoint < overlapEnd else { continue }
                    var best: (index: Int, score: Double)?
                    for rightWordIndex in right.words.indices where !dropped[rightIndex].contains(rightWordIndex) && !matchedRight.contains(rightWordIndex) {
                        let rightWord = right.words[rightWordIndex]
                        guard leftWord.key == rightWord.key,
                              rightWord.endSample > rightWord.startSample else { continue }
                        let intersection = max(0, min(leftWord.endSample, rightWord.endSample)
                            - max(leftWord.startSample, rightWord.startSample))
                        let centerDistance = abs(Double(leftWord.startSample + leftWord.endSample
                            - rightWord.startSample - rightWord.endSample) / 2.0)
                        let rightMidpoint = (rightWord.startSample + rightWord.endSample) / 2
                        guard intersection > 0, rightMidpoint >= overlapStart, rightMidpoint < overlapEnd,
                              centerDistance <= sampleRate * 0.18 else { continue }
                        let score = rightWord.confidence * 2.0 + Double(intersection) / sampleRate
                        if best == nil || score > best!.score { best = (rightWordIndex, score) }
                    }
                    guard let best else { continue }
                    matchedRight.insert(best.index)
                    let midpoint = leftMidpoint
                    let leftOwns: Bool
                    if let ownStart = left.ownershipStartSample,
                       let ownEnd = left.ownershipEndSample {
                        leftOwns = midpoint >= ownStart && midpoint < ownEnd
                    } else {
                        let seam = (overlapStart + overlapEnd) / 2
                        leftOwns = midpoint < seam
                    }
                    if leftOwns {
                        dropped[rightIndex].insert(best.index)
                        matched[leftIndex].insert(leftWordIndex)
                    } else {
                        dropped[leftIndex].insert(leftWordIndex)
                        matched[rightIndex].insert(best.index)
                    }
                }
            }
        }
        return Reconciliation(dropped: dropped.map(Array.init).map { $0.sorted() },
                              matched: matched.map(Array.init).map { $0.sorted() })
    }
}
