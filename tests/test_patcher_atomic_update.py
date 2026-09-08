"""Executable tests for the patcher's production atomic replacement helper."""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def _helper_source(path: Path) -> str:
    source = path.read_text()
    start = source.index("private func splicekitNormalizedPath")
    end = source.index("// MARK:", start)
    return source[start:end]


HARNESS = r'''
import Foundation
import AppKit
import Darwin

%(dummy_error)s
%(helpers)s

@main
struct AtomicHelperProbe {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("splicekit-atomic-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target)
        let oldHandle = try FileHandle(forReadingFrom: target)
        let oldInode = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as! NSNumber
        try splicekitAtomicReplaceFile(from: source.path, to: target.path)
        let newInode = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as! NSNumber
        let newContents = String(data: try Data(contentsOf: target), encoding: .utf8)!
        let oldContents = String(data: oldHandle.readDataToEndOfFile(), encoding: .utf8)!
        oldHandle.closeFile()

        var failurePreserved = false
        do {
            try splicekitAtomicReplaceFile(
                from: root.appendingPathComponent("missing").path,
                to: target.path)
        } catch {
            failurePreserved = String(data: try Data(contentsOf: target), encoding: .utf8) == "new"
        }
        let leftovers = try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.contains(".splicekit-") }
        print("oldInode=\(oldInode) newInode=\(newInode) new=\(newContents) oldFD=\(oldContents) failurePreserved=\(failurePreserved) leftovers=\(leftovers.count)")
    }
}
'''


class PatcherAtomicUpdateTests(unittest.TestCase):
    def _run_probe(self, patcher_file: str, dummy_error: str) -> str:
        helper = _helper_source(ROOT / patcher_file)
        with tempfile.TemporaryDirectory(prefix="splicekit-atomic-test-") as temp:
            harness = Path(temp) / "Probe.swift"
            binary = Path(temp) / "probe"
            module_cache = Path(temp) / "module-cache"
            module_cache.mkdir()
            harness.write_text(HARNESS % {"helpers": helper, "dummy_error": dummy_error})
            compile_result = subprocess.run(
                [
                    "swiftc",
                    "-swift-version",
                    "6",
                    "-parse-as-library",
                    "-module-cache-path",
                    str(module_cache),
                    str(harness),
                    "-o",
                    str(binary),
                ],
                capture_output=True,
                text=True,
            )
            if compile_result.returncode:
                raise AssertionError(
                    f"Swift helper harness failed to compile:\n{compile_result.stderr}"
                )
            return subprocess.run(
                [str(binary)], check=True, capture_output=True, text=True
            ).stdout.strip()

    def test_gui_model_helper_replaces_atomically_and_preserves_on_failure(self):
        output = self._run_probe(
            "patcher/SpliceKit/Models/PatcherModel.swift",
            "enum PatchError: Error { case msg(String) }",
        )
        match = re.search(r"oldInode=(\d+) newInode=(\d+)", output)
        self.assertIsNotNone(match)
        self.assertNotEqual(match.group(1), match.group(2))
        self.assertIn("new=new oldFD=old", output)
        self.assertIn("failurePreserved=true leftovers=0", output)

    def test_standalone_patcher_helper_replaces_atomically_and_preserves_on_failure(self):
        output = self._run_probe("patcher/SpliceKitPatcher/main.swift", "")
        match = re.search(r"oldInode=(\d+) newInode=(\d+)", output)
        self.assertIsNotNone(match)
        self.assertNotEqual(match.group(1), match.group(2))
        self.assertIn("new=new oldFD=old", output)
        self.assertIn("failurePreserved=true leftovers=0", output)


if __name__ == "__main__":
    unittest.main()
