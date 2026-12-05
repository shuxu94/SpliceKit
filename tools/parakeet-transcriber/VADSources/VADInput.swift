import Foundation

enum VADInputError: Error, LocalizedError {
    case nonFiniteAudio
    var errorDescription: String? { "Decoded audio contains non-finite samples" }
}

/// An additional +24 dB observation protects soft speech even when an unrelated
/// loud transient prevents whole-file peak normalization. Limit this analysis
/// signal to the model's [-1, 1] input range. Keep the original pass as well:
/// limiting loud samples must never erase its speech evidence.
func levelAdjustedSpeechSamples(_ samples: [Float]) throws -> [Float] {
    try samples.map { sample in
        guard sample.isFinite else { throw VADInputError.nonFiniteAudio }
        return max(-1, min(1, sample * 15.8489319))
    }
}

func preservingSpeechEvidence(_ original: [Float], _ levelAdjusted: [Float]) -> [Float] {
    precondition(original.count == levelAdjusted.count)
    return zip(original, levelAdjusted).map { max($0, $1) }
}
