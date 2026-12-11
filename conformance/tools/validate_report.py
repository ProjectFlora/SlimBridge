#!/usr/bin/env python3
"""Checks a conformance report against conformance/schema/result.schema.json.

Platform runners call it in CI on the report they wrote (see
conformance/README.md, "How the harness reads results"):

    python conformance/tools/validate_report.py conformance-report-apple-macos.json

Exits with status 1 and lists the problems when the report is missing, is not
valid JSON (duplicate member names and NaN or Infinity included), or does not
follow the schema. Dev-only: needs the packages in
requirements.txt.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

sys.path.insert(0, str(Path(__file__).resolve().parent))

from validate_cases import loads_strict  # noqa: E402

SCHEMA = Path(__file__).resolve().parent.parent / "schema" / "result.schema.json"


def report_errors(report: object) -> list[str]:
    """The schema errors of a parsed report, as `path: message` lines."""
    schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    errors = sorted(validator.iter_errors(report), key=lambda error: list(error.absolute_path))
    return [f"/{'/'.join(str(part) for part in error.absolute_path)}: {error.message}" for error in errors]


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(f"usage: {argv[0]} REPORT", file=sys.stderr)
        return 2
    path = Path(argv[1])
    try:
        report = loads_strict(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        print(f"FAIL: {path}: no report was written", file=sys.stderr)
        return 1
    except ValueError as error:
        print(f"FAIL: {path}: not valid JSON: {error}", file=sys.stderr)
        return 1
    errors = report_errors(report)
    for error in errors:
        print(f"FAIL: {path}{error}", file=sys.stderr)
    if errors:
        return 1
    print(f"OK: {path} follows {SCHEMA.name}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
