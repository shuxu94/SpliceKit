import Foundation

struct VADTimeRange {
    var start: Double
    var end: Double
}

func segmentFineSpeech(_ probabilities: [Float], sampleCount: Int, threshold: Float,
                       negativeThreshold: Float, minSpeech: Double, minSilence: Double,
                       maxSpeech: Double, padding: Double) -> [VADTimeRange] {
    let duration = Double(sampleCount) / 16000.0
    let step = 512.0 / 16000.0
    var start: Double?, quietStart: Double?
    var ranges: [VADTimeRange] = []
    func append(_ a: Double, _ b: Double) {
        guard b > a, b - a + 1e-9 >= minSpeech else { return }
        let range = VADTimeRange(start: max(0, a - padding), end: min(duration, b + padding))
        if let last = ranges.last, range.start <= last.end {
            ranges[ranges.count - 1].end = max(last.end, range.end)
        } else { ranges.append(range) }
    }
    for (index, probability) in probabilities.enumerated() {
        let t = Double(index) * step
        let end = min(duration, t + step)
        guard end > t else { break }
        if start == nil {
            if probability >= threshold { start = t }
        } else if probability >= negativeThreshold {
            quietStart = nil
        } else {
            if quietStart == nil { quietStart = t }
            if let quiet = quietStart, end - quiet + 1e-9 >= minSilence {
                append(start!, quiet)
                start = nil; quietStart = nil
            }
        }
        if let a = start, end - a >= maxSpeech {
            append(a, end); start = nil; quietStart = nil
        }
    }
    if let a = start { append(a, quietStart ?? duration) }
    return ranges
}
