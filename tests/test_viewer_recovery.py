"""Execute production viewer recovery with native/CoreVideo fault injection."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Objective-C runtime")
class ViewerRecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="splicekit-viewer-tests-")
        cls.binary = str(Path(cls.temp.name) / "viewer-recovery")
        build = subprocess.run([
            "clang", "-fobjc-arc", "-Wno-deprecated-declarations", "-framework", "Cocoa",
            "-framework", "CoreVideo", str(ROOT / "tests/native/viewer_recovery.m"),
            "-o", cls.binary,
        ], capture_output=True, text=True)
        if build.returncode:
            cls.temp.cleanup()
            raise AssertionError(build.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()


def case(name):
    def run(self):
        result = subprocess.run([self.binary, name], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
    return run


for name in (
    "recover_and_repeat", "existing_running", "existing_idle",
    "configure_failure_1", "configure_failure_2", "configure_failure_3", "configure_failure_4",
    "start_failure_retry", "inactive_display", "pending_stop", "competing_link", "stop_race",
    "uninitialized", "missing_lock", "missing_sync", "unsupported_abi", "repair_does_not_reschedule",
    "unknown_layout", "truncated_layout", "wrong_callback_abi", "off_main_thread",
    "kvo_recovery", "kvo_unknown_storage",
):
    setattr(ViewerRecoveryTests, "test_" + name, case(name))


if __name__ == "__main__":
    unittest.main()
