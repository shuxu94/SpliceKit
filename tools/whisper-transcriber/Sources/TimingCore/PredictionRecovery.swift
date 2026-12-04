import Foundation

/// A single recovery attempt for Core ML's ML Program prediction failure.
/// Successful inference and unrelated errors take their original path.
public enum WhisperPredictionRecovery {
    public static func isRecoverable(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == "com.apple.CoreML", error.code == 0 else { return false }
        let message = error.localizedDescription.lowercased()
        return message.contains("unable to compute") &&
            message.contains("prediction using ml program")
    }

    public static func run<Value>(operation: () async throws -> Value,
                                  reload: (Error) async throws -> Void) async throws -> Value {
        do {
            return try await operation()
        } catch {
            guard isRecoverable(error) else { throw error }
            try Task.checkCancellation()
            try await reload(error)
            try Task.checkCancellation()
            // Deliberately outside the catch: a second failure is terminal.
            return try await operation()
        }
    }
}
