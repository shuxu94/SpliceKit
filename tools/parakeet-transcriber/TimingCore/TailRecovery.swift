import Foundation

public enum ParakeetTailRecovery {
    /// Retry only a short missing tail, with enough overlap to verify the join.
    /// Staying below the model window avoids the long-audio chunk path that
    /// produced the incomplete result. Silence is allowed to remain uncaptioned.
    public static func startSample(words: [[String: Any]], sampleCount: Int) -> Int? {
        guard let end = (words.last?["endTime"] as? NSNumber)?.doubleValue,
              end.isFinite, end > 0 else { return nil }
        let duration = Double(sampleCount) / 16000
        guard duration - end >= 1.0 else { return nil }
        let start = max(0, Int(((end - 2) * 16000).rounded()))
        guard sampleCount - start <= 14 * 16000 else { return nil }
        return start
    }

    /// Append only after a matching three-word suffix in the same acoustic
    /// region. Never replace primary words, stretch timestamps, or duplicate
    /// overlap text. Ambiguous/repeated anchors and invalid ranges fail closed.
    public static func append(existing: [[String: Any]], recovered: [[String: Any]],
                              offset: Double, duration: Double) -> [[String: Any]] {
        guard existing.count >= 3, recovered.count >= 4, offset.isFinite,
              duration.isFinite, offset >= 0, duration > offset,
              let lastEnd = (existing.last?["endTime"] as? NSNumber)?.doubleValue,
              lastEnd.isFinite else { return existing }
        func key(_ word: [String: Any]) -> String {
            (word["word"] as? String ?? "").lowercased()
                .trimmingCharacters(in: .punctuationCharacters)
        }
        let anchor = Array(existing.suffix(3))
        guard anchor.allSatisfy({ !key($0).isEmpty }) else { return existing }
        var matches: [Int] = []
        for end in 2..<recovered.count {
            let candidate = Array(recovered[(end - 2)...end])
            let agrees = zip(anchor, candidate).allSatisfy { original, retry in
                guard key(original) == key(retry),
                      let a = (original["startTime"] as? NSNumber)?.doubleValue,
                      let b = (retry["startTime"] as? NSNumber)?.doubleValue,
                      a.isFinite, b.isFinite else { return false }
                return abs(a - (b + offset)) <= 0.5
            }
            if agrees { matches.append(end) }
        }
        guard matches.count == 1, let match = matches.first else { return existing }
        var additions: [[String: Any]] = []
        var previousEnd = lastEnd
        for word in recovered.dropFirst(match + 1) {
            guard let localStart = (word["startTime"] as? NSNumber)?.doubleValue,
                  let localEnd = (word["endTime"] as? NSNumber)?.doubleValue else { return existing }
            let start = localStart + offset, end = localEnd + offset
            guard start.isFinite, end.isFinite, start >= previousEnd - 0.001,
                  end > start, end <= duration + 0.08 else { return existing }
            var appended = word
            appended["startTime"] = start
            appended["endTime"] = min(end, duration)
            guard min(end, duration) > start else { return existing }
            appended["timingSource"] = "parakeet-token-alignment-tail-redecode"
            additions.append(appended)
            previousEnd = end
        }
        return existing + additions
    }
}
