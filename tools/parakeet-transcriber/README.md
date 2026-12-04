# Parakeet transcription helper

Parakeet v2/v3 transcribe decoded audio locally through FluidAudio. Word timing
and speaker output are used by the transcript editor and Social Captions.

If the primary transcript leaves at least one second at the end and that tail
plus two seconds of overlap fits in a 14-second model window, the helper makes
one short re-decode. It appends words only after a unique three-word match near
the original endpoint. Earlier words and timings are retained exactly. An
empty retry, ambiguous match, invalid timing, or inference failure leaves the
primary result intact; silence is not filled with captions merely to reach EOF.
Batch results report `tailRecoveryAttempted` and `tailRecoveredWordCount`.

Run the model-free tests, including the reproduced missing-ending fixture:

```sh
swift run --build-system native -c release parakeet-timing-tests
```
