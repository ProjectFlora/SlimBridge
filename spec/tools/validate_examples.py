#!/usr/bin/env python3
"""Check the SlimBridge protocol examples against the JSON Schemas.

- Every file in spec/examples/valid/ must validate against message.schema.json.
- Every file in spec/examples/invalid/ must fail to validate.
- Every file in spec/examples/handshake/valid/ must validate against both
  message.schema.json and handshake.schema.json.
- Every file in spec/examples/handshake/invalid/ must validate against
  message.schema.json (it is a well-formed message) but fail
  handshake.schema.json (it is not a valid handshake message).
- Every file in spec/examples/method-definitions/valid/ must validate against
  method-definition.schema.json and pass the semantic checks a schema cannot
  express (see definition_semantic_errors).
- Every file in spec/examples/method-definitions/invalid/ must fail one of
  them.
- Every ```json block in spec/protocol.md must be equal (as parsed JSON, with
  JSON types kept apart: `false` is not `0`) to one of the valid example
  files (in examples/valid/ or examples/handshake/valid/), so that the
  document cannot drift from the schemas. The same rule holds for the
  ```json blocks in spec/method-definitions.md against
  examples/method-definitions/valid/.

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
DEFINITIONS_MD = SPEC_DIR / "method-definitions.md"
DEFINITIONS_DIR = EXAMPLES_DIR / "method-definitions"
DEF_REF_PREFIX = "#/$defs/"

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


def build_validators() -> tuple[Draft202012Validator, Draft202012Validator, Draft202012Validator]:
    """Return the validators for message.schema.json, handshake.schema.json, and method-definition.schema.json."""
    resources = []
    for path in sorted(SCHEMA_DIR.glob("*.schema.json")):
        schema = load_json(path)
        Draft202012Validator.check_schema(schema)
        resources.append((schema["$id"], Resource.from_contents(schema)))
    registry = Registry().with_resources(resources)
    message = Draft202012Validator(load_json(SCHEMA_DIR / "message.schema.json"), registry=registry)
    handshake = Draft202012Validator(load_json(SCHEMA_DIR / "handshake.schema.json"), registry=registry)
    method_definition = Draft202012Validator(
        load_json(SCHEMA_DIR / "method-definition.schema.json"), registry=registry
    )
    return message, handshake, method_definition


def is_null_type(node: object) -> bool:
    """Whether a type expression is exactly the null type, {"type": "null"}."""
    return node == {"type": "null"}


def resolve_alias(node: object, defs: dict):
    """Follow $ref chains to the first non-$ref root expression.

    Returns (root, names): names are the $defs names visited along the way.
    On a reference cycle, or when a $ref does not resolve, root is None;
    the alias cycle and $ref checks report those.
    """
    names: list[str] = []
    while isinstance(node, dict) and "$ref" in node:
        name = node["$ref"][len(DEF_REF_PREFIX):]
        if name in names:
            return None, names
        names.append(name)
        node = defs.get(name)
    return node, names


def alias_target(node: object):
    """The $defs name this expression aliases, or None when it is not an alias.

    An alias is a $ref, or a nullable wrapper (an anyOf with one non-null
    branch) around an alias: a nullable wrapper does not break a cycle.
    """
    while isinstance(node, dict):
        if "$ref" in node:
            return node["$ref"][len(DEF_REF_PREFIX):]
        if "anyOf" in node:
            branches = [branch for branch in node["anyOf"] if not is_null_type(branch)]
            if len(branches) == 1:
                node = branches[0]
                continue
        return None
    return None


def definition_semantic_errors(instance: dict) -> list[str]:
    """Check a method definition file for what JSON Schema cannot express.

    Runs only on an instance that passed method-definition.schema.json, so
    its structure is known:

    - every $ref resolves to a name in the same file's $defs
    - every required name is a key of its record's properties
    - every full module.member name is at most 128 characters (protocol §8)
    - a method's params describe a JSON object (a record or a map) after
      resolving $ref chains (protocol §4: params is an object, never an
      array or null)
    - a reference cycle passes through a record, map, or array: a cycle of
      pure aliases and nullable wrappers would generate a circular type
      alias
    - a nullable anyOf holds exactly one {"type": "null"} branch, and its
      other branch is not itself nullable, directly or through a $ref chain
    """
    errors: list[str] = []
    module = instance["module"]
    defs = instance.get("$defs", {})

    for kind in ("methods", "events"):
        for member in instance.get(kind, {}):
            name = f"{module}.{member}"
            if len(name) > 128:
                errors.append(
                    f"{kind} member {member!r}: the full name {name!r} is longer than 128 characters"
                )

    # A cycle of pure aliases would generate a circular type alias
    # (type Loop = Loop), which no target language accepts. A cycle that
    # passes through a record, map, or array is fine: Reading.previous in
    # the sensor example is one.
    edges: dict[str, str] = {}
    for name, expression in defs.items():
        target = alias_target(expression)
        if target is not None:
            edges[name] = target
    reported_cycles: set[frozenset] = set()
    for name in defs:
        path: list[str] = []
        seen: set[str] = set()
        current = name
        while current in edges and current not in seen:
            seen.add(current)
            path.append(current)
            current = edges[current]
        if current in seen:
            cycle = path[path.index(current):]
            key = frozenset(cycle)
            if key not in reported_cycles:
                reported_cycles.add(key)
                arrow = " -> ".join(cycle + [current])
                errors.append(
                    f"$defs.{current}: alias cycle: {arrow} — a reference cycle must pass through a record, map, or array"
                )

    def walk(node: dict, path: str) -> None:
        if "$ref" in node:
            target = node["$ref"][len(DEF_REF_PREFIX):]
            if target not in defs:
                errors.append(
                    f"{path}: $ref {node['$ref']!r} does not resolve: $defs has no {target!r}"
                )
            return
        if "anyOf" in node:
            branches = node["anyOf"]
            nulls = sum(1 for branch in branches if is_null_type(branch))
            if nulls != 1:
                errors.append(f'{path}: anyOf must hold exactly one {{"type": "null"}} branch, found {nulls}')
            for branch in branches:
                if is_null_type(branch):
                    continue
                if "anyOf" in branch:
                    errors.append(
                        f"{path}: a nullable anyOf must not nest: the non-null branch is itself nullable"
                    )
                else:
                    # The same nesting through an alias is the same mistake,
                    # and so is a branch that resolves to the null type: it
                    # would leave a union with two null alternatives.
                    # Resolve the branch before deciding.
                    root, _ = resolve_alias(branch, defs)
                    if isinstance(root, dict) and ("anyOf" in root or is_null_type(root)):
                        errors.append(
                            f"{path}: a nullable anyOf must not reference a nullable type: the non-null branch resolves to a nullable expression"
                        )
                walk(branch, path)
            return
        type_name = node.get("type")
        if type_name == "array":
            walk(node["items"], f"{path} items")
        elif type_name == "object":
            if "properties" in node:
                for name in node.get("required", []):
                    if name not in node["properties"]:
                        errors.append(f"{path}: required name {name!r} is not a key of properties")
                for name, value in node["properties"].items():
                    walk(value, f"{path} properties.{name}")
            elif "additionalProperties" in node:
                walk(node["additionalProperties"], f"{path} additionalProperties")

    for member, definition in instance.get("methods", {}).items():
        if "params" in definition:
            root, _ = resolve_alias(definition["params"], defs)
            if root is not None and not (
                isinstance(root, dict)
                and root.get("type") == "object"
                and ("properties" in root or "additionalProperties" in root)
            ):
                errors.append(
                    f"methods.{member}.params: must describe a JSON object (a record or a map): "
                    "protocol section 4 allows an object only, never an array or null"
                )
            walk(definition["params"], f"methods.{member}.params")
        walk(definition["result"], f"methods.{member}.result")
    for member, definition in instance.get("events", {}).items():
        if "data" in definition:
            walk(definition["data"], f"events.{member}.data")
    for name, value in defs.items():
        walk(value, f"$defs.{name}")

    return errors


def check_doc_blocks(md_path: Path, label: str, examples: list[tuple[str, object]], failures: list[str]) -> None:
    """Every ```json block in md_path must equal (as parsed JSON) one of examples."""
    if not md_path.exists():
        failures.append(f"{label}: file not found")
        return
    text = md_path.read_text(encoding="utf-8")
    blocks = JSON_BLOCK.findall(text)
    if not blocks:
        failures.append(f"{label}: no ```json examples found")
    for index, block in enumerate(blocks, start=1):
        line = text[: text.index(block)].count("\n") + 1
        try:
            instance = json.loads(block)
        except json.JSONDecodeError as e:
            failures.append(f"{label}:{line}: json block {index} is not valid JSON: {e}")
            continue
        if not any(json_equal(instance, example) for _, example in examples):
            failures.append(f"{label}:{line}: json block {index} matches no valid example file")
        else:
            print(f"ok  {label} json block {index} (line {line})")


def main() -> int:
    message_validator, handshake_validator, method_definition_validator = build_validators()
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

    check_doc_blocks(PROTOCOL_MD, "protocol.md", valid_examples, failures)

    # Method definition examples (spec/method-definitions.md)
    definition_examples: list[tuple[str, object]] = []
    for kind, must_pass in (("valid", True), ("invalid", False)):
        folder = DEFINITIONS_DIR / kind
        paths = sorted(folder.glob("*.json"))
        if not paths:
            failures.append(f"no examples found in examples/method-definitions/{kind}/")
        for path in paths:
            name = f"examples/method-definitions/{kind}/{path.name}"
            try:
                instance = load_json(path)
            except json.JSONDecodeError as e:
                failures.append(f"{name}: not valid JSON: {e}")
                continue
            schema_errors = list(method_definition_validator.iter_errors(instance))
            # The semantic checks assume the schema passed: its structure is known.
            semantic = [] if schema_errors else definition_semantic_errors(instance)
            if must_pass:
                if schema_errors:
                    failures.append(f"{name}: expected a valid definition file, got: {schema_errors[0].message}")
                elif semantic:
                    failures.append(f"{name}: expected a valid definition file, got: {semantic[0]}")
                else:
                    definition_examples.append((name, instance))
                    print(f"ok  {name}")
            elif not schema_errors and not semantic:
                failures.append(f"{name}: expected an invalid definition file, but it validates")
            else:
                print(f"ok  {name}")

    check_doc_blocks(DEFINITIONS_MD, "method-definitions.md", definition_examples, failures)

    if failures:
        print("\nFAILED:", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1
    print("\nAll examples match the schemas.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
