"""Tests for validate_cases.py. Run from anywhere:

    python -m unittest discover -s conformance/tools
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import validate_cases as vc  # noqa: E402

REGISTRY, SCHEMAS = vc.build_registry()
MESSAGE_VALIDATOR = vc.validator_for("message.schema.json", REGISTRY, SCHEMAS)


def problems(steps: list[dict]) -> list[str]:
    case = {"id": "test/case", "title": "t", "spec": ["§4"], "steps": steps}
    return vc.CaseChecker(case, MESSAGE_VALIDATOR).run()


def wire(message: dict) -> dict:
    return {"op": "expectWire", "direction": "toJs", "message": message}


class TypeAlternativesTest(unittest.TestCase):
    def test_order_of_alternatives_does_not_matter(self):
        for names in (["null", "string"], ["string", "null"]):
            with self.subTest(names=names):
                self.assertEqual(problems([wire({"id": {"$type": names}, "result": None})]), [])

    def test_no_valid_alternative_is_reported(self):
        found = problems([wire({"id": {"$type": ["boolean", "array"]}, "result": None})])
        self.assertEqual(len(found), 1)
        self.assertIn("not a valid message", found[0])


class StrictJsonTest(unittest.TestCase):
    def send_text(self, text: str, invalid: bool) -> list[str]:
        step = {"op": "send", "text": text}
        if invalid:
            step["invalid"] = True
        return problems([step])

    def test_non_json_constants_are_invalid(self):
        for constant in ("NaN", "Infinity", "-Infinity"):
            text = '{"event":"page.ready","data":%s}' % constant
            with self.subTest(constant=constant):
                self.assertEqual(self.send_text(text, invalid=True), [])
                self.assertEqual(len(self.send_text(text, invalid=False)), 1)

    def test_valid_text_is_valid(self):
        text = '{"event":"page.ready","data":1}'
        self.assertEqual(self.send_text(text, invalid=False), [])
        self.assertEqual(len(self.send_text(text, invalid=True)), 1)

    def test_case_files_reject_non_json_constants(self):
        with self.assertRaises(ValueError):
            vc.loads_strict('{"a": NaN}')


if __name__ == "__main__":
    unittest.main()
