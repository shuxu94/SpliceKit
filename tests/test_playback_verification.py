"""Ensure playback validation catches audio-only progress and restores the playhead."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('verify_playback', Path(__file__).resolve().parents[1] / 'tools/verify_playback.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PlaybackVerificationTests(unittest.TestCase):
    def samples(self):
        return [dict(isPlaying=True, seconds=i, cropped=True, width=640, height=360, sha256=str(i)) for i in range(3)]

    def test_moving_viewer(self):
        self.assertEqual(check.evaluate(self.samples())['uniqueViewerCaptures'], 3)

    def test_audio_clock_alone_cannot_pass(self):
        samples = self.samples()
        for sample in samples:
            sample['sha256'] = 'same-frame'
        with self.assertRaisesRegex(RuntimeError, 'frames were identical'):
            check.evaluate(samples)

    def test_one_frame_then_stall_cannot_pass(self):
        samples = self.samples()
        samples[-1]['sha256'] = samples[-2]['sha256']
        with self.assertRaisesRegex(RuntimeError, 'stopped changing'):
            check.evaluate(samples)

    def test_full_window_ui_changes_cannot_pass(self):
        samples = self.samples()
        samples[0]['cropped'] = False
        with self.assertRaisesRegex(RuntimeError, 'full-window'):
            check.evaluate(samples)

    def test_resizing_cannot_pass_as_video_motion(self):
        samples = self.samples()
        samples[1]['width'] = 800
        with self.assertRaisesRegex(RuntimeError, 'resized'):
            check.evaluate(samples)

    def test_end_of_project_is_not_success(self):
        samples = self.samples()
        samples[-1]['isPlaying'] = False
        with self.assertRaisesRegex(RuntimeError, 'Playback stopped'):
            check.evaluate(samples)

    def test_failure_stops_playback_and_restores_position(self):
        calls = []
        def rpc(method, params=None):
            calls.append((method, params))
            if method == 'playback.getPosition':
                return {'isPlaying': len(calls) > 1, 'seconds': 42}
            if method == 'viewer.capture':
                raise RuntimeError('capture failed')
            return {}
        with tempfile.TemporaryDirectory() as output:
            with self.assertRaisesRegex(RuntimeError, 'capture failed'):
                check.verify(output, start=10, call=rpc, wait=lambda _: None)
        self.assertEqual(calls[-2:], [('playback.action', {'action': 'stopPlaying'}), ('playback.seekToTime', {'seconds': 42})])


if __name__ == '__main__':
    unittest.main()
