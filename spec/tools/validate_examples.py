#!/usr/bin/env python3
"""Check the SlimBridge protocol examples against the JSON Schemas.

- Every file in spec/examples/valid/ must validate against message.schema.json.
- Every file in spec/examples/invalid/ must fail to validate.
- Every ```json block in spec/protocol.md must be equal (as parsed JSON) to one
  of those example files, so that the document cannot drift from the schemas.

Exits with status 1 if any check fails. Run from anywhere:

    python spec/tools/validate_examples.py
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

from jsonschema import Draft202012Validator
from referencing import Registry, Resource

SPEC_DIR = Path(__file__).resolve().parent.parent
SCHEMA_DIR = SPEC_DIR / "schema"
EXAMPLES_DIR = SPEC_DIR / "examples"
PROTOCOL_MD = SPEC_DIR / "protocol.md"

JSON_BLOCK = re.compile(r"^```json[ \t]*\n(.*?)^```[ \t]*$", re.MULTILINE | re.DOTALL)


def load_json(path: Path):
    with path.open(encoding="utf-8") as f:
        return json.load(f)


def build_validator() -> Draft202012Validator:
    resources = []
    for path in sorted(SCHEMA_DIR.glob("*.schema.json")):
        schema = load_json(path)
        Draft202012Validator.check_schema(schema)
        resources.append((schema["$id"], Resource.from_contents(schema)))
    registry = Registry().with_resources(resources)
    root = load_json(SCHEMA_DIR / "message.schema.json")
    return Draft202012Validator(root, registry=registry)


def main() -> int:
    validator = build_validator()
    failures: list[str] = []
    examples: list[tuple[str, object]] = []

    for kind, should_pass in (("valid", True), ("invalid", False)):
        paths = sorted((EXAMPLES_DIR / kind).glob("*.json"))
        if not paths:
            failures.append(f"no examples found in examples/{kind}/")
        for path in paths:
            name = f"examples/{kind}/{path.name}"
            try:
                instance = load_json(path)
            except json.JSONDecodeError as e:
                failures.append(f"{name}: not valid JSON: {e}")
                continue
            examples.append((name, instance))
            errors = list(validator.iter_errors(instance))
            if should_pass and errors:
                failures.append(f"{name}: expected valid, got: {errors[0].message}")
            elif not should_pass and not errors:
                failures.append(f"{name}: expected invalid, but it validates")
            else:
                print(f"ok  {name}")

    if PROTOCOL_MD.exists():
        text = PROTOCOL_MD.read_text(encoding="utf-8")
        blocks = JSON_BLOCK.findall(text)
        if not blocks:
            failures.append("protocol.md: no ```json examples found")
        for index, block in enumerate(blocks, start=1):
            line = text[: text.index(block)].count("\n") + 1
            try:
                instance = json.loads(block)
            except json.JSONDecodeError as e:
                failures.append(f"protocol.md:{line}: json block {index} is not valid JSON: {e}")
                continue
            if not any(instance == example for _, example in examples):
                failures.append(
                    f"protocol.md:{line}: json block {index} matches no file in examples/"
                )
            else:
                print(f"ok  protocol.md json block {index} (line {line})")
    else:
        failures.append("protocol.md: file not found")

    if failures:
        print("\nFAILED:", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1
    print("\nAll examples match the schemas.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
