import Foundation
import WhisperTimingCore

func runPredictionRecoveryTests() async throws {
    let prediction = NSError(domain: "com.apple.CoreML", code: 0, userInfo: [
        NSLocalizedDescriptionKey: "Unable to compute the asynchronous prediction using ML Program. It can be an invalid input data or broken/unsupported model."
    ])
    var calls = 0
    var reloads = 0
    let unchanged = try await WhisperPredictionRecovery.run {
        calls += 1
        return ["word": "hello", "startSample": "10320000"]
    } reload: { _ in reloads += 1 }
    try check(calls == 1 && reloads == 0 && unchanged["startSample"] == "10320000",
              "successful inference must remain unchanged and never reload")

    calls = 0
    let recovered = try await WhisperPredictionRecovery.run {
        calls += 1
        if calls == 1 { throw prediction }
        return "recovered"
    } reload: { error in
        try check((error as NSError) == prediction, "recovery lost original diagnostic")
        reloads += 1
    }
    try check(recovered == "recovered" && calls == 2 && reloads == 1,
              "prediction recovery must retry exactly once")

    calls = 0
    reloads = 0
    do {
        let _: Int = try await WhisperPredictionRecovery.run {
            calls += 1
            throw prediction
        } reload: { _ in reloads += 1 }
        throw TestFailure(message: "persistent prediction failure was swallowed")
    } catch let error as NSError where error == prediction {}
    try check(calls == 2 && reloads == 1, "persistent failure created an unbounded retry")

    for error in [NSError(domain: "com.apple.CoreML", code: 1),
                  NSError(domain: "com.apple.CoreML", code: 11),
                  NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: prediction.userInfo),
                  NSError(domain: "com.apple.CoreML", code: 0)] {
        calls = 0
        reloads = 0
        do {
            let _: Int = try await WhisperPredictionRecovery.run {
                calls += 1
                throw error
            } reload: { _ in reloads += 1 }
            throw TestFailure(message: "unrelated error was swallowed")
        } catch let actual as NSError where actual == error {}
        try check(calls == 1 && reloads == 0, "unrelated error triggered recovery")
    }

    calls = 0
    let loadError = NSError(domain: NSCocoaErrorDomain, code: 260)
    do {
        let _: Int = try await WhisperPredictionRecovery.run {
            calls += 1
            throw prediction
        } reload: { _ in throw loadError }
        throw TestFailure(message: "reload failure was swallowed")
    } catch let error as NSError where error == loadError {}
    try check(calls == 1, "inference ran after failed reload")

    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        let _: Int = try await WhisperPredictionRecovery.run {
            throw prediction
        } reload: { _ in throw TestFailure(message: "cancelled task reloaded model") }
    }
    do {
        try await cancelled.value
        throw TestFailure(message: "cancellation was swallowed")
    } catch is CancellationError {}
    print("whisper-prediction-recovery-tests: PASS")
}
