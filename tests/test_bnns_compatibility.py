"""Exercise the production Swift patch against an optional read-only Trial fixture."""

from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
TRIAL = Path("/Applications/Final Cut Pro Trial.app/Contents")
FRAMEWORK = TRIAL / ("Frameworks/EDEL.framework/Versions/A/Frameworks/"
                     "MAMachineLearning.framework/Versions/A/MAMachineLearning")

PROBE = """
import Foundation

func reject(_ input: Data) throws {
    var bytes = input
    do {
        _ = try BNNSCompatibility.patch(&bytes)
        fatalError("Accepted unknown framework")
    } catch BNNSCompatibility.Failure.unknownBinary {
        precondition(bytes == input)
    }
}

try reject(Data())
try reject(Data(repeating: 0, count: 48))
if let path = CommandLine.arguments.dropFirst().first {
    let original = try Data(contentsOf: URL(fileURLWithPath: path))
    var bytes = original
    let changed = try BNNSCompatibility.patch(&bytes)
    precondition(changed)
    let differences = bytes.indices.filter { bytes[$0] != original[$0] }
    precondition(differences == [229376 + 0x28069])
    let repeated = try BNNSCompatibility.patch(&bytes)
    precondition(!repeated)
    try reject(original.prefix(240000))
    bytes[229376 + 0x7de8] ^= 1
    try reject(bytes)
}
"""


@unittest.skipUnless(sys.platform == "darwin", "macOS patcher")
class BNNSCompatibilityTests(unittest.TestCase):
    def test_import_guard(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            main = directory / "main.swift"
            main.write_text(PROBE)
            binary = directory / "probe"
            subprocess.run([
                "swiftc", "-swift-version", "6", "-module-cache-path", directory / "cache",
                ROOT / "patcher/SpliceKit/Models/BNNSCompatibility.swift", main, "-o", binary,
            ], check=True)
            args = [binary]
            if FRAMEWORK.exists():
                info = plistlib.loads((TRIAL / "Info.plist").read_bytes())
                if info["CFBundleVersion"] == "440108":
                    args.append(FRAMEWORK)
            subprocess.run(args, check=True)
