#!/usr/bin/env python3
"""Check the SlimBridge protocol examples against the JSON Schemas.

- Every file in spec/examples/valid/ must validate against message.schema.json.
- Every file in spec/examples/invalid/ must fail to validate.
- Every file in spec/examples/handshake/valid/ must validate against both
  message.schema.json and handshake.schema.json.
- Every file in spec/examples/handshake/invalid/ must validate against
  message.schema.json (it is a well-formed message) but fail
  handshake.schema.json (it is not a valid handshake message).
- Every ```json block in spec/protocol.md must be equal (as parsed JSON, with
  JSON types kept apart: `false` is not `0`) to one of the valid example
  files (in examples/valid/ or examples/handshake/valid/), so that the
  document cannot drift from the schemas.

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


def json_equal(a, b) -> bool:
    """Compare parsed JSON values the way JSON does, not the way Python does.

    Python treats True == 1 and False == 0, so a plain == would let a fenced
    `false` match a fixture's `0`. Booleans only equal booleans here; numbers
    (int or float, but not bool) compare by value.
    """
    if isinstance(a, bool) or isinstance(b, bool):
        return isinstance(a, bool) and isinstance(b, bool) and a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(json_equal(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(json_equal(x, y) for x, y in zip(a, b))
    if type(a) is not type(b):
        return False
    return a == b


def build_validators() -> tuple[Draft202012Validator, Draft202012Validator]:
    """Return the validators for message.schema.json and handshake.schema.json."""
    resources = []
    for path in sorted(SCHEMA_DIR.glob("*.schema.json")):
        schema = load_json(path)
        Draft202012Validator.check_schema(schema)
        resources.append((schema["$id"], Resource.from_contents(schema)))
    registry = Registry().with_resources(resources)
    message = Draft202012Validator(load_json(SCHEMA_DIR / "message.schema.json"), registry=registry)
    handshake = Draft202012Validator(load_json(SCHEMA_DIR / "handshake.schema.json"), registry=registry)
    return message, handshake


def main() -> int:
    message_validator, handshake_validator = build_validators()
    failures: list[str] = []
    valid_examples: list[tuple[str, object]] = []

    # (folder, must pass message.schema.json, handshake.schema.json: None to
    # skip, True to require a pass, False to require a failure)
    example_sets = (
        ("valid", True, None),
        ("invalid", False, None),
        ("handshake/valid", True, True),
        ("handshake/invalid", True, False),
    )
    for kind, message_ok, handshake_ok in example_sets:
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
            failed = False
            errors = list(message_validator.iter_errors(instance))
            if message_ok and errors:
                failures.append(f"{name}: expected a valid message, got: {errors[0].message}")
                failed = True
            elif not message_ok and not errors:
                failures.append(f"{name}: expected an invalid message, but it validates")
                failed = True
            if handshake_ok is not None:
                errors = list(handshake_validator.iter_errors(instance))
                if handshake_ok and errors:
                    failures.append(
                        f"{name}: expected a valid handshake message, got: {errors[0].message}"
                    )
                    failed = True
                elif not handshake_ok and not errors:
                    failures.append(
                        f"{name}: expected an invalid handshake message, but it validates"
                    )
                    failed = True
            if failed:
                continue
            if message_ok and handshake_ok is not False:
                valid_examples.append((name, instance))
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
            if not any(json_equal(instance, example) for _, example in valid_examples):
                failures.append(
                    f"protocol.md:{line}: json block {index} matches no valid example file"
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
