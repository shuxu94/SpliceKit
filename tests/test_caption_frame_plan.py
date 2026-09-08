"""Executable regressions for native caption frame planning.

The planner is pure production code, so this harness extracts and executes the
same helper used immediately before FCP generators are constructed.  It keeps
the FCP object graph out of the test while retaining source-index mapping and
the exact 29.97 fps quantization used by insertion.
"""

from __future__ import annotations

import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PANEL = (ROOT / "Sources/SpliceKitCaptionPanel.m").read_text()


def _extract_braced(source: str, start: int) -> str:
    opening = source.find("{", start)
    if opening < 0:
        raise AssertionError("production helper has no body")
    depth = 0
    quote = None
    escaped = False
    line_comment = False
    block_comment = False
    i = opening
    while i < len(source):
        c = source[i]
        n = source[i + 1] if i + 1 < len(source) else ""
        if line_comment:
            if c == "\n":
                line_comment = False
        elif block_comment:
            if c == "*" and n == "/":
                block_comment = False
                i += 1
        elif quote:
            if escaped:
                escaped = False
            elif c == "\\":
                escaped = True
            elif c == quote:
                quote = None
        elif c == "/" and n == "/":
            line_comment = True
            i += 1
        elif c == "/" and n == "*":
            block_comment = True
            i += 1
        elif c in ('"', "'"):
            quote = c
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return source[start : i + 1]
        i += 1
    raise AssertionError("unbalanced production helper")


def _function(signature: str) -> str:
    start = PANEL.find(signature)
    if start < 0:
        raise AssertionError(f"production helper missing: {signature}")
    return _extract_braced(PANEL, start)


def _harness_source() -> str:
    frame_count = _function("static long long SpliceKitCaption_frameCountForSeconds")
    planner = _function("static NSArray<NSDictionary *> *SpliceKitCaption_planRuntimeEntries")
    return f'''#import <Foundation/Foundation.h>
#include <math.h>
#include <stdio.h>

{frame_count}
{planner}

static void PrintResult(NSArray *entries, NSString *error) {{
    NSMutableArray *safeEntries = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {{
        NSMutableDictionary *safe = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"sourceIndex", @"sourceIndices", @"text", @"activeWordIndex",
                                @"_startFrames", @"_endFrames", @"_durationFrames"]) {{
            if (entry[key]) safe[key] = entry[key];
        }}
        [safeEntries addObject:safe];
    }}
    NSDictionary *result = @{{@"entries": safeEntries,
                              @"error": error ?: [NSNull null]}};
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    printf("%s\\n", [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] UTF8String]);
}}

static NSDictionary *Entry(NSString *text, double start, double end, NSNumber *active) {{
    NSMutableDictionary *entry = [@{{@"text": text, @"startTime": @(start),
        @"endTime": @(end), @"duration": @(end - start),
        @"segmentIndex": @0}} mutableCopy];
    if (active) entry[@"activeWordIndex"] = active;
    return entry;
}}

int main(int argc, const char **argv) {{
    @autoreleasepool {{
        if (argc != 2) return 2;
        NSString *mode = [NSString stringWithUTF8String:argv[1]];
        NSArray *raw = nil;
        int fdN = 1, fdD = 30;
        if ([mode isEqualToString:@"reported_overlap"]) {{
            fdD = 30000; fdN = 1001; // 29.97002997 fps, matching FCP 29.97.
            raw = @[Entry(@"TO POLICE AI’S", 35.92, 36.40, @0),
                    Entry(@"SLOP CONTENT MUCH", 36.28, 37.00, @1)];
        }} else if ([mode isEqualToString:@"repeated_overlaps"]) {{
            raw = @[Entry(@"A", 0.0, 10.0, @0), Entry(@"B", 1.0, 2.0, @1),
                    Entry(@"C", 2.0, 3.0, @2), Entry(@"D", 3.0, 4.0, @3)];
        }} else if ([mode isEqualToString:@"same_frame_duplicate"]) {{
            raw = @[Entry(@"same", 1.000, 1.2, @0), Entry(@"same", 1.001, 1.3, @0),
                    Entry(@"later", 1.2, 1.5, @1)];
        }} else if ([mode isEqualToString:@"duplicate_then_later"]) {{
            raw = @[Entry(@"A", 0.0, 10.0, @0), Entry(@"A", 0.001, 0.5, @0),
                    Entry(@"", 1.0, 1.1, @1), Entry(@"C", 2.0, 3.0, @2)];
        }} else if ([mode isEqualToString:@"same_frame_distinct"]) {{
            raw = @[Entry(@"first", 1.000, 1.2, @0), Entry(@"second", 1.001, 1.3, @1),
                    Entry(@"later", 1.2, 1.5, @2)];
        }} else if ([mode isEqualToString:@"nonfinite"]) {{
            raw = @[Entry(@"bad", NAN, 1.0, @0)];
        }} else {{
            return 2;
        }}
        NSString *error = nil;
        NSArray *planned = SpliceKitCaption_planRuntimeEntries(raw, fdN, fdD, &error);
        PrintResult(planned, error);
    }}
    return 0;
}}
'''


class CaptionFramePlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.uname().sysname != "Darwin":
            raise unittest.SkipTest("the production Objective-C harness requires macOS")
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="splicekit-caption-frame-plan-")
        root = Path(cls.temp_dir.name)
        cls.source_path = root / "frame_plan_harness.m"
        cls.binary_path = root / "frame_plan_harness"
        cls.source_path.write_text(_harness_source())
        result = subprocess.run(
            ["clang", "-fobjc-arc", "-fmodules",
             "-fmodules-cache-path=" + str(root / "module-cache"),
             str(cls.source_path), "-framework", "Foundation",
             "-o", str(cls.binary_path)], capture_output=True, text=True,
        )
        if result.returncode:
            raise AssertionError(f"Objective-C frame-plan harness failed to compile:\n{result.stderr}")

    @classmethod
    def tearDownClass(cls):
        cls.temp_dir.cleanup()

    @classmethod
    def run_case(cls, mode):
        result = subprocess.run([str(cls.binary_path), mode], capture_output=True, text=True)
        if result.returncode:
            raise AssertionError(f"{mode} failed ({result.returncode}): {result.stderr}")
        return json.loads(result.stdout)

    def test_reported_2997_overlap_shortens_previous_without_moving_later_start(self):
        result = self.run_case("reported_overlap")
        self.assertIsNone(result["error"])
        self.assertEqual([entry["sourceIndex"] for entry in result["entries"]], [0, 1])
        self.assertEqual(result["entries"][0]["_startFrames"], 1077)
        self.assertEqual(result["entries"][1]["_startFrames"], 1087)
        self.assertEqual(result["entries"][0]["_endFrames"], 1087)
        self.assertEqual(result["entries"][0]["_durationFrames"], 10)

    def test_repeated_overlaps_preserve_all_starts_without_cumulative_drift(self):
        result = self.run_case("repeated_overlaps")
        self.assertIsNone(result["error"])
        entries = result["entries"]
        self.assertEqual([e["sourceIndex"] for e in entries], [0, 1, 2, 3])
        self.assertEqual([e["_startFrames"] for e in entries], [0, 30, 60, 90])
        self.assertEqual([e["_endFrames"] for e in entries], [30, 60, 90, 120])

    def test_same_frame_duplicate_is_coalesced_without_losing_later_source_mapping(self):
        result = self.run_case("same_frame_duplicate")
        self.assertIsNone(result["error"])
        self.assertEqual([entry["sourceIndex"] for entry in result["entries"]], [0, 2])
        self.assertEqual(result["entries"][0]["sourceIndices"], [0, 1])
        self.assertEqual([entry["text"] for entry in result["entries"]], ["same", "later"])

    def test_same_frame_distinct_text_is_merged_with_full_source_mapping(self):
        result = self.run_case("same_frame_distinct")
        self.assertIsNone(result["error"])
        self.assertEqual(len(result["entries"]), 2)
        self.assertEqual(result["entries"][0]["text"], "first second")
        self.assertEqual(result["entries"][0]["sourceIndices"], [0, 1])
        self.assertEqual(result["entries"][1]["sourceIndex"], 2)

    def test_duplicate_then_later_entry_caps_merged_owner_and_keeps_source_indices(self):
        result = self.run_case("duplicate_then_later")
        self.assertIsNone(result["error"])
        self.assertEqual(len(result["entries"]), 2)
        owner, later = result["entries"]
        self.assertEqual(owner["sourceIndices"], [0, 1])
        self.assertEqual(owner["_startFrames"], 0)
        self.assertEqual(owner["_endFrames"], 60)
        self.assertEqual(later["sourceIndex"], 3)
        self.assertEqual(later["_startFrames"], 60)

    def test_nonfinite_timing_is_rejected(self):
        result = self.run_case("nonfinite")
        self.assertEqual(result["entries"], [])
        self.assertIsNotNone(result["error"])
        self.assertIn("invalid start", result["error"].lower())


if __name__ == "__main__":
    unittest.main()
