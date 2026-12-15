"""Tests for validate_report.py. Run: python -m unittest discover -s conformance/tools"""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import validate_report  # noqa: E402

EXAMPLE = Path(__file__).resolve().parent.parent / "examples" / "report.json"


class ValidateReportTests(unittest.TestCase):
    def run_on(self, text: str | None) -> int:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "report.json"
            if text is not None:
                path.write_text(text, encoding="utf-8")
            return validate_report.main(["validate_report.py", str(path)])

    def test_example_report_passes(self) -> None:
        self.assertEqual(self.run_on(EXAMPLE.read_text(encoding="utf-8")), 0)

    def test_apple_report_shape_passes(self) -> None:
        # The shape the Apple harness writes: members sorted by name, and
        # results as the runner page wrote them. The harness emits
        # apple-macos on macOS and apple-ios-simulator on an iOS simulator
        # (ConformanceHarness.platform), so the check runs both: a schema or
        # validator change must accept the report of each Apple job.
        for platform in ("apple-macos", "apple-ios-simulator"):
            with self.subTest(platform=platform):
                report = {
                    "capabilities": [],
                    "format": 1,
                    "implementation": {"name": "SlimBridge Apple adapter"},
                    "platform": platform,
                    "protocolVersions": [1],
                    "startedAt": "2026-12-11T04:00:00Z",
                    "results": [
                        {"id": "request/js-to-native-echo", "status": "pass", "durationMs": 12},
                        {"id": "event/js-to-native-null-payload", "status": "skipped", "durationMs": 0,
                         "reason": "The runner lacks the nativeEvents capability"},
                        {"id": "handshake/native-late", "status": "fail", "durationMs": 5000,
                         "failure": {"step": None, "message": "The case transport never found the platform transport"}},
                    ],
                }
                self.assertEqual(self.run_on(json.dumps(report)), 0)

    def test_missing_report_fails(self) -> None:
        self.assertEqual(self.run_on(None), 1)

    def test_invalid_json_fails(self) -> None:
        self.assertEqual(self.run_on("{"), 1)

    def test_non_json_constant_fails(self) -> None:
        text = EXAMPLE.read_text(encoding="utf-8")
        self.assertIn('"actual": null', text)
        self.assertEqual(self.run_on(text.replace('"actual": null', '"actual": NaN', 1)), 1)

    def test_duplicate_member_fails(self) -> None:
        # A second "status" would otherwise silently replace the first.
        text = EXAMPLE.read_text(encoding="utf-8")
        self.assertIn('"status": "pass"', text)
        self.assertEqual(self.run_on(text.replace('"status": "pass"', '"status": "fail", "status": "pass"', 1)), 1)

    def test_schema_violation_fails(self) -> None:
        report = json.loads(EXAMPLE.read_text(encoding="utf-8"))
        report["results"][0]["status"] = "unknown"
        self.assertEqual(self.run_on(json.dumps(report)), 1)


if __name__ == "__main__":
    unittest.main()
