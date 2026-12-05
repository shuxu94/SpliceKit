import CoreML
import Foundation
import FluidAudio

/// Use individual 32 ms observations, not the 256 ms model's noisy-OR
/// aggregate. The latter can turn several weak noise observations into a
/// "strong speech" veto across an entire pause.
struct FineVAD {
    static let sampleRate = 16000
    static let chunkSize = 512
    private let model: MLModel

    static func load() async throws -> FineVAD {
        let name = "silero-vad-unified-v6.0.0.mlmodelc"
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Isolate this cache from ASR and the older VAD model: DownloadUtils
        // may replace its repo directory when recovering a failed download.
        let directory = support.appendingPathComponent("SpliceKit/Models/FineVAD")
        let models = try await DownloadUtils.loadModels(.vad, modelNames: [name],
            directory: directory, computeUnits: .cpuAndNeuralEngine)
        guard let model = models[name] else { throw VoiceActivityDetectorError.reader("Fine VAD model missing") }
        for (key, shape) in ["audio_input": [1, 576], "hidden_state": [1, 128], "cell_state": [1, 128]] {
            guard let constraint = model.modelDescription.inputDescriptionsByName[key]?.multiArrayConstraint,
                  constraint.shape.map({ $0.intValue }) == shape else {
                throw VoiceActivityDetectorError.reader("Unsupported fine VAD input: \(key)")
            }
        }
        return FineVAD(model: model)
    }

    func probabilities(_ samples: [Float]) throws -> [Float] {
        func zeros(_ count: Int) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
            array.dataPointer.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: count)
            return array
        }
        let audio = try zeros(576)
        var hidden = try zeros(128), cell = try zeros(128)
        var context = [Float](repeating: 0, count: 64)
        var probabilities: [Float] = []
        for offset in stride(from: 0, to: samples.count, by: Self.chunkSize) {
            let count = min(Self.chunkSize, samples.count - offset)
            let result: (Float, MLMultiArray, MLMultiArray) = try autoreleasepool {
                let pointer = audio.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<64 { pointer[i] = context[i] }
                for i in 0..<Self.chunkSize { pointer[64 + i] = i < count ? samples[offset + i] : 0 }
                let input = try MLDictionaryFeatureProvider(dictionary: [
                    "audio_input": audio, "hidden_state": hidden, "cell_state": cell])
                let output = try model.prediction(from: input)
                guard let value = output.featureValue(for: "vad_output")?.multiArrayValue,
                      value.count == 1,
                      let nextHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
                      let nextCell = output.featureValue(for: "new_cell_state")?.multiArrayValue,
                      nextHidden.count == 128, nextCell.count == 128 else {
                    throw VoiceActivityDetectorError.reader("Incomplete fine VAD prediction")
                }
                let probability = value[0].floatValue
                guard probability.isFinite, (0...1).contains(probability) else {
                    throw VoiceActivityDetectorError.reader("Invalid fine VAD probability")
                }
                return (probability, nextHidden, nextCell)
            }
            probabilities.append(result.0)
            hidden = result.1; cell = result.2
            for i in 0..<64 { context[i] = audio[512 + i].floatValue }
        }
        return probabilities
    }
}
