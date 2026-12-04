import Foundation
import ParakeetTimingCore

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}
func same(_ a: [[String: Any]], _ b: [[String: Any]]) -> Bool { NSArray(array: a).isEqual(to: b) }
func word(_ text: String, _ start: Double, _ end: Double) -> [String: Any] {
    ["word": text, "startTime": start, "endTime": end, "confidence": 0.9]
}
let fixtureURL = Bundle.module.url(forResource: "missing-ending", withExtension: "json", subdirectory: "Fixtures")!
let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
let original = fixture["original"] as! [[String: Any]]
let retry = fixture["recovered"] as! [[String: Any]]
let fixed = ParakeetTailRecovery.append(existing: original, recovered: retry, offset: 12.4, duration: 19.5009375)
check(fixed.count == original.count + 13, "real missing-ending fixture did not recover all 13 omitted words")
check(same(Array(fixed.prefix(original.count)), original), "recovery modified primary words or timings")
check(fixed.last?["word"] as? String == "themselves.", "closing sentence was truncated")
check(abs((fixed.last?["endTime"] as! Double) - 19.2) < 0.001, "recovered ending drifted")
check(ParakeetTailRecovery.startSample(words: original, sampleCount: 311_994) == 198_400, "recovery window lost its integer sample anchor")
check(ParakeetTailRecovery.startSample(words: fixed, sampleCount: 311_994) == nil, "complete ending triggered another retry")
check(ParakeetTailRecovery.startSample(words: [], sampleCount: 311_994) == nil, "empty transcript invented an anchor")
check(ParakeetTailRecovery.startSample(words: original, sampleCount: 60 * 16000) == nil, "recovery exceeded the single model window")
check(same(ParakeetTailRecovery.append(existing: original, recovered: [], offset: 12.4, duration: 19.5), original), "silent tail changed primary words")
check(same(ParakeetTailRecovery.append(existing: original, recovered: retry, offset: 20, duration: 30), original), "text match in a different acoustic region was accepted")
var wrong = retry
wrong[6]["word"] = "without"
check(same(ParakeetTailRecovery.append(existing: original, recovered: wrong, offset: 12.4, duration: 19.5), original), "unmatched join was accepted")
var invalid = retry
invalid[7]["startTime"] = -2.0
check(same(ParakeetTailRecovery.append(existing: original, recovered: invalid, offset: 12.4, duration: 19.5), original), "recovery crossed an existing word")
invalid = retry
invalid[7]["endTime"] = Double.nan
check(same(ParakeetTailRecovery.append(existing: original, recovered: invalid, offset: 12.4, duration: 19.5), original), "non-finite timing was accepted")
check(same(ParakeetTailRecovery.append(existing: original, recovered: retry, offset: 12.4, duration: 16), original), "recovery exceeded the actual audio")
let repeated = [word("a", 1, 1.1), word("b", 1.1, 1.2), word("c", 1.2, 1.3)]
let ambiguous = repeated + [word("a", 1.3, 1.4), word("b", 1.4, 1.5), word("c", 1.5, 1.6), word("d", 1.6, 1.7)]
check(same(ParakeetTailRecovery.append(existing: repeated, recovered: ambiguous, offset: 0, duration: 3), repeated), "ambiguous repeated anchor was accepted")
print("parakeet-timing-tests: PASS (15 ending-recovery checks)")
