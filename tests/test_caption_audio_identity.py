"""Regression tests for the production rendered timeline audio identity."""

from __future__ import annotations

import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PANEL = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()


def _extract_function(source: str, signature: str) -> str:
    start = source.find(signature)
    if start < 0:
        raise AssertionError(f"production helper missing: {signature}")
    opening = source.find("{", start)
    if opening < 0:
        raise AssertionError("production helper has no body")
    depth = 0
    quote = None
    escaped = False
    line_comment = False
    block_comment = False
    for index in range(opening, len(source)):
        char = source[index]
        next_char = source[index + 1] if index + 1 < len(source) else ""
        if line_comment:
            if char == "\n":
                line_comment = False
        elif block_comment:
            if char == "*" and next_char == "/":
                block_comment = False
        elif quote:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == quote:
                quote = None
        elif char == "/" and next_char == "/":
            line_comment = True
        elif char == "/" and next_char == "*":
            block_comment = True
        elif char in ('"', "'"):
            quote = char
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start : index + 1]
    raise AssertionError("unbalanced production helper body")


def _harness_source() -> str:
    fingerprint = _extract_function(
        PANEL, "static NSString *SpliceKitCaption_pcmFingerprintAtURL"
    )
    return f'''#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

{fingerprint}

static void PrintResult(NSString *fingerprint, NSString *error) {{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"fingerprint"] = fingerprint ?: [NSNull null];
    result[@"error"] = error ?: [NSNull null];
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    printf("%s\\n", [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] UTF8String]);
}}

int main(int argc, const char **argv) {{
    @autoreleasepool {{
        if (argc != 4) return 2;
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        double rate = strtod(argv[2], NULL);
        int64_t samples = strtoll(argv[3], NULL, 10);
        NSString *error = nil;
        NSString *fingerprint = SpliceKitCaption_pcmFingerprintAtURL(
            url, rate, samples, &error);
        PrintResult(fingerprint, error);
    }}
    return 0;
}}
'''


def _wav(fmt: bytes, pcm: bytes, metadata: bytes = b"") -> bytes:
    chunks = b"fmt " + struct.pack("<I", len(fmt)) + fmt
    if len(fmt) & 1:
        chunks += b"\0"
    if metadata:
        chunks += b"LIST" + struct.pack("<I", len(metadata)) + metadata
        if len(metadata) & 1:
            chunks += b"\0"
    chunks += b"data" + struct.pack("<I", len(pcm)) + pcm
    return b"RIFF" + struct.pack("<I", len(chunks) + 4) + b"WAVE" + chunks


class CaptionAudioIdentityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != "Darwin":
            raise unittest.SkipTest("the production Objective-C harness requires macOS")
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="splicekit-caption-audio-")
        cls.source_path = Path(cls.temp_dir.name) / "audio_identity_harness.m"
        cls.binary_path = Path(cls.temp_dir.name) / "audio_identity_harness"
        cls.source_path.write_text(_harness_source())
        result = subprocess.run(
            [
                "clang", "-fobjc-arc", "-fmodules",
                "-fmodules-cache-path=" + str(Path(cls.temp_dir.name) / "module-cache"),
                str(cls.source_path), "-framework", "Foundation",
                "-o", str(cls.binary_path),
            ], capture_output=True, text=True,
        )
        if result.returncode:
            raise AssertionError(f"Objective-C audio harness failed to compile:\n{result.stderr}")

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    @classmethod
    def fingerprint(cls, path: Path, rate: int = 16000, samples: int = 16):
        result = subprocess.run(
            [str(cls.binary_path), str(path), str(rate), str(samples)],
            capture_output=True, text=True, check=True,
        )
        return json.loads(result.stdout)

    def write_wav(self, content: bytes) -> Path:
        index = len(list(Path(self.temp_dir.name).glob("fixture-*.wav")))
        path = Path(self.temp_dir.name) / f"fixture-{index}.wav"
        path.write_bytes(content)
        return path

    def test_metadata_only_changes_have_the_same_production_identity(self):
        fmt = struct.pack("<HHIIHH", 1, 1, 16000, 32000, 2, 16)
        pcm = bytes(range(32))
        first = self.fingerprint(self.write_wav(_wav(fmt, pcm, b"old-title")))
        second = self.fingerprint(self.write_wav(_wav(fmt, pcm, b"new-title")))
        self.assertIsNone(first["error"])
        self.assertIsNone(second["error"])
        self.assertEqual(first["fingerprint"], second["fingerprint"])

    def test_pcm_format_and_rate_changes_have_different_production_identity(self):
        fmt = struct.pack("<HHIIHH", 1, 1, 16000, 32000, 2, 16)
        changed_fmt = struct.pack("<HHIIHH", 1, 2, 16000, 64000, 4, 16)
        pcm = bytes(range(32))
        baseline = self.fingerprint(self.write_wav(_wav(fmt, pcm)))
        changed_pcm = self.fingerprint(self.write_wav(_wav(fmt, pcm[:-1] + b"X")))
        changed_format = self.fingerprint(self.write_wav(_wav(changed_fmt, pcm)))
        changed_rate = self.fingerprint(self.write_wav(_wav(fmt, pcm)), rate=48000)
        self.assertNotEqual(baseline["fingerprint"], changed_pcm["fingerprint"])
        self.assertNotEqual(baseline["fingerprint"], changed_format["fingerprint"])
        self.assertNotEqual(baseline["fingerprint"], changed_rate["fingerprint"])

    def test_truncated_and_non_wave_data_are_rejected(self):
        fmt = struct.pack("<HHIIHH", 1, 1, 16000, 32000, 2, 16)
        valid = _wav(fmt, bytes(range(32)))
        truncated_result = self.fingerprint(self.write_wav(valid[:-3]))
        invalid_result = self.fingerprint(self.write_wav(b"not-a-wave"))
        self.assertIsNone(truncated_result["fingerprint"])
        self.assertIn("truncated", truncated_result["error"].lower())
        self.assertIsNone(invalid_result["fingerprint"])
        self.assertIn("not a riff/wave", invalid_result["error"].lower())

    def test_one_shot_generation_and_style_reads_restore_before_mutation(self):
        generate = PANEL.index("- (NSDictionary *)generateCaptions")
        generate_restore = PANEL.index("[self ensurePersistedStateLoaded]", generate)
        generate_lock = PANEL.index("@synchronized (self)", generate)
        self.assertLess(generate_restore, generate_lock)

        style = PANEL.index("- (void)setStyle:")
        style_restore = PANEL.index("[self ensurePersistedStateLoaded]", style)
        style_assignment = PANEL.index("_style = [style copy]", style)
        self.assertLess(style_restore, style_assignment)

        current_style = PANEL.index("- (SpliceKitCaptionStyle *)currentStyle")
        current_restore = PANEL.index("[self ensurePersistedStateLoaded]", current_style)
        current_copy = PANEL.index("return [self.style copy]", current_style)
        self.assertLess(current_restore, current_copy)


if __name__ == "__main__":
    unittest.main()
