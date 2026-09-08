"""Filesystem regressions for stopped-app atomic Mach-O deployment."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import os
import plistlib
import stat
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "splicekit_atomic_deploy", ROOT / "tools/atomic_deploy.py"
)
assert SPEC and SPEC.loader
atomic = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(atomic)


class AtomicDeployTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory(prefix="splicekit-atomic-deploy-")
        self.root = Path(self.temp_dir.name)
        self.destination = self.root / "installed-tool"
        self.destination.write_bytes(b"old signed Mach-O bytes")
        self.source = self.root / "built-tool"
        self.source.write_bytes(b"new signed Mach-O bytes")

    def tearDown(self):
        self.temp_dir.cleanup()

    def make_app_fixture(self) -> Path:
        app = self.root / "Final Cut Pro.app"
        executable = app / "Contents/MacOS/Final Cut Pro"
        framework = app / "Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        executable.parent.mkdir(parents=True)
        framework.parent.mkdir(parents=True)
        executable.write_bytes(b"app executable")
        framework.write_bytes(b"old framework")
        with (app / "Contents/Info.plist").open("wb") as stream:
            plistlib.dump({"CFBundleExecutable": "Final Cut Pro"}, stream)
        return app

    def make_lsof(self, output: str, exit_code: int = 0) -> Path:
        fake = self.root / "lsof"
        fake.write_text(f"#!/bin/sh\nprintf '%s\\n' '{output}'\nexit {exit_code}\n")
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        return fake

    def test_install_swaps_inode_and_existing_reader_keeps_old_bytes(self):
        old_inode = self.destination.stat().st_ino
        with self.destination.open("rb") as mapped_old_file:
            atomic.atomic_install(self.source, self.destination)
            self.assertNotEqual(old_inode, self.destination.stat().st_ino)
            self.assertEqual(self.destination.read_bytes(), b"new signed Mach-O bytes")
            mapped_old_file.seek(0)
            self.assertEqual(mapped_old_file.read(), b"old signed Mach-O bytes")

    def test_copy_failure_leaves_destination_inode_and_bytes_unchanged(self):
        old_inode = self.destination.stat().st_ino
        with self.assertRaises(atomic.DeploymentError):
            atomic.atomic_install(self.root / "missing-source", self.destination)
        self.assertEqual(old_inode, self.destination.stat().st_ino)
        self.assertEqual(self.destination.read_bytes(), b"old signed Mach-O bytes")

    def test_running_app_is_rejected_before_any_destination_write(self):
        app = self.make_app_fixture()
        fake_lsof = self.make_lsof("4242")
        old_inode = self.destination.stat().st_ino
        with self.assertRaises(atomic.DeploymentError):
            atomic.atomic_install(
                self.source, self.destination, app=app, lsof=str(fake_lsof)
            )
        self.assertEqual(old_inode, self.destination.stat().st_ino)
        self.assertEqual(self.destination.read_bytes(), b"old signed Mach-O bytes")

    def test_lsof_failure_is_fail_closed_before_any_destination_write(self):
        app = self.make_app_fixture()
        fake_lsof = self.make_lsof("", exit_code=2)
        old_inode = self.destination.stat().st_ino
        with self.assertRaises(atomic.DeploymentError):
            atomic.atomic_install(
                self.source, self.destination, app=app, lsof=str(fake_lsof)
            )
        self.assertEqual(old_inode, self.destination.stat().st_ino)
        self.assertEqual(self.destination.read_bytes(), b"old signed Mach-O bytes")

    def test_running_transition_after_staging_is_rejected_before_swap(self):
        app = self.make_app_fixture()
        counter = self.root / "lsof-count"
        stateful_lsof = self.root / "stateful-lsof"
        stateful_lsof.write_text(
            "#!/usr/bin/env python3\n"
            "from pathlib import Path\n"
            f"counter = Path({str(counter)!r})\n"
            "count = int(counter.read_text()) if counter.exists() else 0\n"
            "count += 1\n"
            "counter.write_text(str(count))\n"
            "if count >= 3:\n"
            "    print('4242')\n"
            "    raise SystemExit(0)\n"
            "raise SystemExit(1)\n"
        )
        stateful_lsof.chmod(stateful_lsof.stat().st_mode | stat.S_IXUSR)
        old_inode = self.destination.stat().st_ino
        with self.assertRaises(atomic.DeploymentError):
            atomic.atomic_install(
                self.source, self.destination, app=app, lsof=str(stateful_lsof)
            )
        self.assertGreaterEqual(int(counter.read_text()), 3)
        self.assertEqual(old_inode, self.destination.stat().st_ino)
        self.assertEqual(self.destination.read_bytes(), b"old signed Mach-O bytes")
        self.assertEqual(list(self.root.glob(f".{self.destination.name}.staged-*")), [])

    def test_partial_copy_failure_removes_staged_inode(self):
        def fail_after_partial_copy(source, destination, length):
            destination.write(b"partial bytes")
            raise OSError("simulated read failure")

        with mock.patch.object(atomic.shutil, "copyfileobj", fail_after_partial_copy):
            with self.assertRaises(atomic.DeploymentError):
                atomic.atomic_install(self.source, self.destination)
        self.assertEqual(self.destination.read_bytes(), b"old signed Mach-O bytes")
        self.assertEqual(list(self.root.glob(f".{self.destination.name}.staged-*")), [])

    def test_deploy_scripts_route_binary_replacements_through_atomic_helper(self):
        makefile = (ROOT / "Makefile").read_text()
        patcher = (ROOT / "patcher/patch_fcp.sh").read_text()
        self.assertIn("tools/atomic_deploy.py", makefile)
        self.assertNotIn("cp $(OUTPUT) \"$(FW_DIR)/Versions/A/SpliceKit\"", makefile)
        self.assertIn("check-stopped", makefile)
        self.assertIn("STAGED_BINARY", patcher)
        self.assertIn('"$DEPLOY_PYTHON" "$ATOMIC_DEPLOY_HELPER" replace', patcher)


if __name__ == "__main__":
    unittest.main()
