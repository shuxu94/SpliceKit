"""Execute the production 32 ms segmentation and speech-edge protection logic."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_caption_control_restore import _function

ROOT = Path(__file__).resolve().parents[1]
VAD = ROOT / 'tools/parakeet-transcriber/VADSources'


class FineVADTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temp.cleanup)
        folder = Path(cls.temp.name)
        core = _function((VAD / 'main.swift').read_text(), 'func clearSpeechRanges(')
        probe = folder / 'Probe.swift'
        probe.write_text('import Foundation\n' + core + r'''
@main struct Probe {
 static func main() throws {
  let input = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as! [String: Any]
  if input["invalidAudio"] as? Bool == true {
   var rejected = 0
   for sample in [Float.nan, Float.infinity, -Float.infinity] {
    do { _ = try levelAdjustedSpeechSamples([sample]) } catch { rejected += 1 }
   }
   FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: ["rejected": rejected]))
   return
  }
  if let audio = input["samples"] as? [NSNumber] {
   let adjusted = try levelAdjustedSpeechSamples(audio.map { $0.floatValue })
   FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: ["adjusted": adjusted]))
   return
  }
  let probabilities = (input["probabilities"] as! [NSNumber]).map { $0.floatValue }
  let adjusted = (input["adjusted"] as? [NSNumber])?.map { $0.floatValue }
  let evidence = adjusted.map { preservingSpeechEvidence(probabilities, $0) } ?? probabilities
  let count = input["sampleCount"] as? Int ?? probabilities.count * 512
  let ranges = segmentFineSpeech(evidence, sampleCount: count, threshold: 0.2, negativeThreshold: 0.1,
      minSpeech: 0.05, minSilence: 0.3, maxSpeech: 1000, padding: 0)
  let core = clearSpeechRanges(probabilities: evidence, sampleCount: count,
      sampleRate: 16000, chunkSize: 512, threshold: 0.2)
  let result = ["speech": ranges.map { ["start": $0.start, "end": $0.end] },
                "core": core.map { ["start": $0.start, "end": $0.end] }]
  FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
 }
}
''')
        cls.binary = folder / 'probe'
        subprocess.run(['swiftc', '-parse-as-library', str(VAD / 'VADSegmentation.swift'), str(VAD / 'VADInput.swift'), str(probe), '-o', str(cls.binary)], check=True, capture_output=True, text=True)

    def run_vad(self, probabilities, sampleCount=None, adjusted=None):
        data = {'probabilities': probabilities}
        if sampleCount is not None:
            data['sampleCount'] = sampleCount
        if adjusted is not None:
            data['adjusted'] = adjusted
        result = subprocess.run([str(self.binary)], input=json.dumps(data), capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_reported_pause_has_a_real_non_speech_interior(self):
        fixture = json.loads((ROOT / 'tests/fixtures/vad/missed-pause-32ms.json').read_text())
        result = self.run_vad(fixture['probabilities'], fixture['sampleCount'])
        a, b = fixture['quietCoreStart'], fixture['quietCoreEnd']
        self.assertGreater(b - a, .7)
        self.assertFalse(any(r['start'] < b - 1e-6 and r['end'] > a + 1e-6 for r in result['core']))
        self.assertTrue(any(abs(r['start'] - b) < 1e-6 for r in result['core']), 'following word remains protected')

    def test_weak_observations_do_not_become_strong_by_aggregation(self):
        probabilities = [.09] * 8
        self.assertGreater(1 - (1 - .09) ** 8, .5)  # old noisy-OR observation
        self.assertEqual(self.run_vad(probabilities)['core'], [])

    def test_single_short_utterance_remains_in_core(self):
        result = self.run_vad([0] * 10 + [.9] + [0] * 10)
        self.assertEqual(result['speech'], [])  # shorter than duration filter
        self.assertEqual(result['core'], [{'start': .32, 'end': .352}])

    def test_tail_is_clipped_to_decoded_samples(self):
        result = self.run_vad([0, .9], sampleCount=600)
        self.assertEqual(result['core'], [{'start': .032, 'end': .0375}])

    def test_short_gap_does_not_split_a_word(self):
        result = self.run_vad([.9] * 4 + [0] * 3 + [.9] * 4)
        self.assertEqual(len(result['speech']), 1)
        self.assertAlmostEqual(result['speech'][0]['end'], 11 * .032)

    def test_long_gap_ends_at_start_of_quiet_not_end_of_holdoff(self):
        result = self.run_vad([.9] * 4 + [0] * 12 + [.9] * 4)
        self.assertEqual(len(result['speech']), 2)
        self.assertAlmostEqual(result['speech'][0]['end'], .128)
        self.assertAlmostEqual(result['speech'][1]['start'], .512)

    def test_silent_source_has_no_invented_speech(self):
        self.assertEqual(self.run_vad([0] * 40), {'speech': [], 'core': []})

    def adjust(self, samples):
        result = subprocess.run([str(self.binary)], input=json.dumps({'samples': samples}), capture_output=True, text=True, check=True)
        return json.loads(result.stdout)['adjusted']

    def test_quiet_recording_is_raised_without_clipping(self):
        adjusted = self.adjust([-.025, .01, .02])
        for original, value in zip([-.025, .01, .02], adjusted):
            self.assertAlmostEqual(value, original * 15.8489319, places=5)

    def test_noise_floor_is_not_amplified_without_limit(self):
        self.assertLess(max(map(abs, self.adjust([.00001, -.00001]))), .0002)

    def test_loud_transient_does_not_prevent_lifting_quiet_word(self):
        adjusted = self.adjust([.8, -.9, .001, 0])
        self.assertEqual(adjusted[:2], [1, -1])
        self.assertAlmostEqual(adjusted[2], .0158489319, places=6)
        self.assertEqual(adjusted[3], 0)

    def test_quiet_word_found_by_adjusted_pass_is_protected(self):
        result = self.run_vad([.05, .1, .03], adjusted=[.05, .95, .02])
        self.assertEqual(result['core'], [{'start': .032, 'end': .064}])

    def test_adjusted_pass_cannot_remove_original_speech_protection(self):
        result = self.run_vad([.9, .1, .9], adjusted=[.1, .95, .2])
        self.assertEqual(result['core'], [{'start': 0, 'end': .096}])

    def test_recorded_soft_word_edge_is_preserved(self):
        fixture = json.loads((ROOT / 'tests/fixtures/vad/quiet-word-levels.json').read_text())
        t = fixture['protectedTime']
        original = self.run_vad(fixture['probabilities'])
        protected = self.run_vad(fixture['probabilities'], adjusted=fixture['adjusted'])
        self.assertFalse(any(r['start'] <= t < r['end'] for r in original['core']))
        self.assertTrue(any(r['start'] <= t < r['end'] for r in protected['core']))

    def test_nonfinite_audio_fails_closed(self):
        result = subprocess.run([str(self.binary)], input=json.dumps({'invalidAudio': True}), capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(result.stdout)['rejected'], 3)


if __name__ == '__main__':
    unittest.main()
