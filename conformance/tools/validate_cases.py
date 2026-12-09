#!/usr/bin/env python3
"""Check the SlimBridge conformance cases and example reports.

- Every file under conformance/cases/ validates against
  conformance/schema/case.schema.json, and its `id` is its path under
  cases/ without `.json`.
- Labels are used correctly: every `as` name is unique in the case, `await`
  and `expectEvent` name a call or a listener defined by an earlier step, and
  every call started with `as` is awaited exactly once.
- Matchers ({"$type": ...}, {"$capture": ...}, {"$ref": ...},
  {"$absent": true}, {"$literal": ...}) are well formed, appear only where
  patterns are allowed, and every `$ref` names a `$capture` made earlier.
  The `expect` of a call started with `as` is checked where its `await`
  evaluates it, in the order the `await` lists the calls.
- Every expected wire message is a valid message under
  spec/schema/message.schema.json (with matchers replaced by sample values;
  a $type passes when any of the values it allows gives a valid message,
  whatever order its names are listed in; every combination of the samples
  is tried at the positions the message schema constrains, including several
  samples for `object` and `any`, and one sample is enough where it accepts
  any value, such as inside `result`; a `$capture` is sampled like `any`,
  and a `$ref` repeats a value its capture could hold, so an integer error
  code can be captured in one message and compared in another; each message
  that refers to a capture keeps only the values valid there, so all of
  them must accept one value).
  Every `send` message or text is checked as written: it must be a valid
  message unless the step is marked `invalid`, and then it must not be one
  (text that is not JSON, has duplicate member names, or uses NaN, Infinity,
  or -Infinity, is invalid, and so is text over the spec §10 limits of the
  default native configuration: more than 1,048,576 bytes as UTF-8, or arrays
  and objects nested more than 512 levels deep; a `message` is measured as
  the compact JSON text the page sends). Case files are read with the same
  strict rules.
- `setup` and `requires` agree: a non-default native configuration needs a
  fresh page, native versions other than [1] need `nativeVersions`, and a
  call to conformance.events needs `nativeEvents`.
- Every file in conformance/examples/ validates against
  conformance/schema/result.schema.json, and names only existing cases.

Exits with status 1 if any check fails. Needs the packages in
conformance/tools/requirements.txt. Run from anywhere:

    python conformance/tools/validate_cases.py

Its own tests: python -m unittest discover -s conformance/tools
"""

from __future__ import annotations

import itertools
import json
import math
import re
import sys
from pathlib import Path

from jsonschema import Draft202012Validator
from referencing import Registry, Resource

ROOT = Path(__file__).resolve().parent.parent.parent
CONFORMANCE_DIR = ROOT / "conformance"
CASES_DIR = CONFORMANCE_DIR / "cases"
EXAMPLES_DIR = CONFORMANCE_DIR / "examples"
SCHEMA_DIRS = [CONFORMANCE_DIR / "schema", ROOT / "spec" / "schema"]

MATCHER_KEYS = {"$type", "$capture", "$ref", "$absent", "$literal"}
TYPE_NAMES = {"string", "integer", "number", "boolean", "null", "object", "array", "any"}
LABEL = re.compile(r"^[a-z][a-zA-Z0-9]*\Z")
# Sample values for each $type name. Where the message schema constrains the
# value, every sample is tried; elsewhere only the first. The string sample is
# a valid request ID and a valid method or event name, so that
# {"$type": "string"} passes wherever the protocol takes a string. The second
# object sample is a valid error object, so that {"$type": "object"} passes as
# `error`, and the third is a complete message (an event), so that a matcher
# can stand for a whole wire message. `any` tries the samples of every other
# type, `null` first.
SAMPLES: dict[str, list] = {"null": [None], "string": ["sample.name"], "integer": [0], "number": [0],
                            "boolean": [False],
                            "object": [{}, {"code": 0, "message": "sample.name"}, {"event": "sample.name"}],
                            "array": [[]]}
SAMPLES["any"] = [value for values in SAMPLES.values() for value in values]
# Spec §10 limits of the default native configuration: a `send` message or
# text above them is dropped unread, so it is not a valid message.
MAX_MESSAGE_SIZE = 1_048_576
MAX_NESTING_DEPTH = 512
# The most combinations of $type alternatives tried for one wire pattern,
# counting only the positions the message schema constrains.
MAX_TYPE_CHOICES = 4096


def load_json(path: Path):
    with path.open(encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=reject_duplicates, parse_constant=reject_constant)


def loads_strict(text: str):
    """Parses JSON text strictly: duplicate member names and the non-JSON
    constants NaN, Infinity, and -Infinity are errors."""
    return json.loads(text, object_pairs_hook=reject_duplicates, parse_constant=reject_constant)


def nesting_depth(text: str) -> int:
    """The deepest nesting of arrays and objects in JSON text, counting the
    top-level array or object as 1. Brackets inside strings do not count.
    Scans the text without parsing it, so text of any depth is measured."""
    depth = deepest = 0
    in_string = escaped = False
    for char in text:
        if in_string:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                in_string = False
        elif char == '"':
            in_string = True
        elif char in "[{":
            depth += 1
            deepest = max(deepest, depth)
        elif char in "]}":
            depth -= 1
    return deepest


def limit_errors(text: str) -> list[str]:
    """Spec §10 limits that `text` exceeds, as error messages."""
    errors = []
    size = len(text.encode("utf-8"))
    if size > MAX_MESSAGE_SIZE:
        errors.append(f"{size} bytes, over the {MAX_MESSAGE_SIZE}-byte size limit (spec §10)")
    depth = nesting_depth(text)
    if depth > MAX_NESTING_DEPTH:
        errors.append(f"nested {depth} levels deep, over the {MAX_NESTING_DEPTH}-level limit (spec §10)")
    return errors


def compact_json(value) -> str:
    """The compact JSON text the page sends for a `send` step's `message`."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def reject_constant(name: str):
    raise ValueError(f"{name} is not a JSON value")


def reject_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate member name {key!r}")
        result[key] = value
    return result


def build_registry() -> tuple[Registry, dict[str, dict]]:
    """Registers every schema under its $id, so relative $refs between the
    conformance and spec schemas resolve offline."""
    schemas = {}
    resources = []
    for schema_dir in SCHEMA_DIRS:
        for path in sorted(schema_dir.glob("*.schema.json")):
            schema = load_json(path)
            schemas[path.name] = schema
            resources.append((schema["$id"], Resource.from_contents(schema)))
    return Registry().with_resources(resources), schemas


def validator_for(name: str, registry: Registry, schemas: dict[str, dict]) -> Draft202012Validator:
    schema = schemas[name]
    Draft202012Validator.check_schema(schema)
    return Draft202012Validator(schema, registry=registry)


def schema_errors(validator: Draft202012Validator, instance) -> list[str]:
    errors = sorted(validator.iter_errors(instance), key=lambda e: list(e.absolute_path))
    return [f"{'/'.join(map(str, e.absolute_path)) or '(root)'}: {e.message}" for e in errors]


def is_matcher(value) -> bool:
    return isinstance(value, dict) and len(value) == 1 and next(iter(value)) in MATCHER_KEYS


# Keywords that only annotate: a schema made of these accepts every value.
ANNOTATIONS = {"$schema", "$id", "$anchor", "$dynamicAnchor", "$comment", "$defs", "title",
               "description", "default", "examples", "deprecated", "readOnly", "writeOnly"}
# Keywords whose subschemas apply to the same value.
IN_PLACE = ("allOf", "anyOf", "oneOf")
# Keywords that look at a value's members or items as a whole, so that no
# member or item can be treated on its own.
OPAQUE = {"const", "enum", "uniqueItems", "contains", "unevaluatedProperties", "unevaluatedItems",
          "dependentSchemas", "if", "$dynamicRef"}


class SchemaPositions:
    """Tells which positions of an instance a schema constrains, so that
    $type matchers where any value is accepted need not be tried one by one.
    A position is a path of member names and item indexes from the root. The
    answer errs toward "constrained": a keyword it does not understand makes
    the position and everything under it constrained."""

    def __init__(self, registry: Registry, schema: dict):
        self.root = (schema, registry.resolver(base_uri=schema["$id"]))
        self.cache: dict[tuple, bool] = {}

    @staticmethod
    def expand(schema, resolver) -> list[tuple]:
        """The schema and every subschema applied to the same value through
        $ref, allOf, anyOf, oneOf, and not."""
        out = [(schema, resolver)]
        if isinstance(schema, dict):
            if "$ref" in schema:
                resolved = resolver.lookup(schema["$ref"])
                out += SchemaPositions.expand(resolved.contents, resolved.resolver)
            for key in IN_PLACE:
                for sub in schema.get(key, []):
                    out += SchemaPositions.expand(sub, resolver)
            if "not" in schema:
                out += SchemaPositions.expand(schema["not"], resolver)
        return out

    @staticmethod
    def child(schema, resolver, step) -> list[tuple] | None:
        """The subschemas that apply to one member or item of a value the
        schema applies to; None when that cannot be told apart."""
        if not isinstance(schema, dict):
            return [] if schema is True else None
        if OPAQUE & schema.keys():
            return None
        if isinstance(step, str):
            props = schema.get("properties", {})
            matched = [s for p, s in schema.get("patternProperties", {}).items() if re.search(p, step)]
            subs = ([props[step]] if step in props else []) + matched
            if step not in props and not matched and "additionalProperties" in schema:
                subs.append(schema["additionalProperties"])
            if "propertyNames" in schema:
                return None
        else:
            prefix = schema.get("prefixItems", [])
            subs = [prefix[step]] if step < len(prefix) else []
            if step >= len(prefix) and "items" in schema:
                subs.append(schema["items"])
        return [(s, resolver) for s in subs]

    def constrained(self, path: tuple) -> bool:
        """Whether some value at `path` could be rejected by the schema."""
        if path not in self.cache:
            nodes = [self.root]
            for step in path:
                below = []
                for schema, resolver in (n for node in nodes for n in self.expand(*node)):
                    subs = self.child(schema, resolver, step)
                    if subs is None:
                        self.cache[path] = True
                        return True
                    below += subs
                nodes = below
            self.cache[path] = any(
                schema is not True and (not isinstance(schema, dict) or schema.keys() - ANNOTATIONS - {"$ref", *IN_PLACE, "not"})
                for node in nodes for schema, _ in self.expand(*node))
        return self.cache[path]


class CaseChecker:
    """Checks the rules a schema cannot express, for one case."""

    def __init__(self, case: dict, message_validator: Draft202012Validator, positions: SchemaPositions):
        self.case = case
        self.message_validator = message_validator
        self.positions = positions
        self.problems: list[str] = []
        self.captures: set[str] = set()
        # The sample values each capture may hold: those it took in some
        # valid sample of its wire message, or every sample of `any` when it
        # was captured outside a wire message. Each later wire message that
        # refers to it narrows them to the values that also gave a valid
        # sample there, so separate messages must agree on one value.
        self.capture_values: dict[str, list] = {}

    def problem(self, where: str, text: str) -> None:
        self.problems.append(f"{where}: {text}")

    # Matchers ---------------------------------------------------------------

    def check_pattern(self, value, where: str, member: bool = False) -> None:
        """Checks a value where matchers are allowed, and records captures."""
        if isinstance(value, dict) and any(k.startswith("$") for k in value):
            if not is_matcher(value):
                self.problem(where, f"an object with $ members must be exactly one matcher ({', '.join(sorted(MATCHER_KEYS))})")
                return
            key, arg = next(iter(value.items()))
            if key == "$type":
                names = arg if isinstance(arg, list) else [arg]
                if not names or any(not isinstance(n, str) or n not in TYPE_NAMES for n in names):
                    self.problem(where, f"$type must be one of {sorted(TYPE_NAMES)} or a non-empty list of them")
            elif key == "$capture":
                if not isinstance(arg, str) or not LABEL.match(arg):
                    self.problem(where, "$capture needs a label such as \"req\"")
                elif arg in self.captures:
                    self.problem(where, f"$capture {arg!r} is already captured earlier in the case")
                else:
                    self.captures.add(arg)
                    self.capture_values[arg] = SAMPLES["any"]
            elif key == "$ref":
                if not isinstance(arg, str) or not LABEL.match(arg):
                    self.problem(where, "$ref needs a label such as \"req\"")
                elif arg not in self.captures:
                    self.problem(where, f"$ref {arg!r} names no earlier $capture")
            elif key == "$absent":
                if arg is not True:
                    self.problem(where, "$absent must be true")
                elif not member:
                    self.problem(where, "$absent is only allowed as the value of an object member")
            return
        if isinstance(value, dict):
            for k, v in value.items():
                self.check_pattern(v, f"{where}/{k}", member=True)
        elif isinstance(value, list):
            for i, v in enumerate(value):
                self.check_pattern(v, f"{where}/{i}")

    def check_literal(self, value, where: str) -> None:
        """Checks a value that is sent as is: matchers are not allowed there."""
        if is_matcher(value):
            self.problem(where, "matchers are only allowed in expected values, not in values the page sends")
        elif isinstance(value, dict):
            for k, v in value.items():
                self.check_literal(v, f"{where}/{k}")
        elif isinstance(value, list):
            for i, v in enumerate(value):
                self.check_literal(v, f"{where}/{i}")

    @staticmethod
    def matchers(value, path: tuple = ()) -> list[tuple[tuple, str, object]]:
        """The position, key, and argument of every $type, $capture, and $ref
        matcher in a pattern, in the order sample() visits them."""
        if is_matcher(value):
            key, arg = next(iter(value.items()))
            return [(path, key, arg)] if key in ("$type", "$capture", "$ref") else []
        if isinstance(value, dict):
            return [m for k, v in value.items() for m in CaseChecker.matchers(v, path + (k,))]
        if isinstance(value, list):
            return [m for i, v in enumerate(value) for m in CaseChecker.matchers(v, path + (i,))]
        return []

    @staticmethod
    def sample(value, samples, local=None):
        """Replaces matchers with sample values, so a pattern can be checked
        against the message schema. `samples` is an iterator over the value
        to use for each choice point, in visiting order: each $type, and the
        first $capture or $ref of each label. A later $ref to the same label
        repeats the value chosen there (`local`, filled while visiting), so
        a capture and its references always hold the same value. Returns the
        sentinel `...` for $absent."""
        if local is None:
            local = {}
        if is_matcher(value):
            key, arg = next(iter(value.items()))
            if key == "$absent":
                return ...
            if key == "$literal":
                return arg
            if key == "$ref" and arg in local:
                return local[arg]
            chosen = next(samples)
            if key != "$type":
                local[arg] = chosen
            return chosen
        if isinstance(value, dict):
            out = {}
            for k, v in value.items():
                s = CaseChecker.sample(v, samples, local)
                if s is not ...:
                    out[k] = s
            return out
        if isinstance(value, list):
            return [CaseChecker.sample(v, samples, local) for v in value]
        return value

    def choice_points(self, pattern) -> tuple[list[list], dict[str, int], set[str]]:
        """The sample values to try at each choice point of sample(), in
        visiting order, the index of each label's choice point (its $capture,
        or its first $ref when it was captured earlier), and the labels whose
        positions in the pattern all accept any value. A $type
        tries the samples of its names, a $capture those of `any`, and a $ref
        to an earlier pattern's capture the values that capture may hold. A
        label's $capture and $refs in the pattern share one choice point.
        Where the message schema constrains the value (at any of a label's
        positions), all of them are tried; where it accepts any value, only
        the first. Equal values are tried once."""
        found = self.matchers(pattern)
        label_constrained: dict[str, bool] = {}
        for path, key, arg in found:
            if key != "$type":
                label_constrained[arg] = label_constrained.get(arg, False) or self.positions.constrained(path)
        choices = []
        label_index: dict[str, int] = {}
        free: set[str] = set()
        seen: set[str] = set()
        for path, key, arg in found:
            if key == "$type":
                names = arg if isinstance(arg, list) else [arg]
                values = [v for name in names for v in SAMPLES[name]]
                constrained = self.positions.constrained(path)
            elif arg in seen:
                continue
            else:
                seen.add(arg)
                label_index[arg] = len(choices)
                if key == "$capture":
                    values = SAMPLES["any"]
                else:
                    values = self.capture_values.get(arg, SAMPLES["any"])
                constrained = label_constrained[arg]
            if not constrained:
                values = values[:1]
                if key != "$type":
                    free.add(arg)
            distinct: dict[str, object] = {}
            for v in values:
                distinct.setdefault(json.dumps(v), v)
            choices.append(list(distinct.values()))
        return choices, label_index, free

    def sample_errors(self, pattern) -> list[str]:
        """Schema errors of the pattern's samples: empty when some choice of
        sample values gives a valid message, so the result does not depend
        on the order the $type alternatives are listed in. Otherwise the
        errors of the first choice. Every combination is tried; a pattern
        with more than MAX_TYPE_CHOICES of them is reported instead. Records
        the values each label in the pattern took in the valid choices, for
        later $refs to try: a capture where any value is accepted may hold
        every sample of `any`, and a $ref where any value is accepted leaves
        its capture's values as they were."""
        choices, label_index, free = self.choice_points(pattern)
        total = math.prod(len(values) for values in choices)
        if total > MAX_TYPE_CHOICES:
            return [f"its $type, $capture, and $ref matchers give {total} combinations where the message schema "
                    f"constrains the value, more than the {MAX_TYPE_CHOICES} that are checked"]
        first = None
        found = False
        narrowed = {label: index for label, index in label_index.items() if label not in free}
        valid: dict[str, dict[str, object]] = {label: {} for label in narrowed}
        for choice in itertools.product(*choices):
            errors = schema_errors(self.message_validator, self.sample(pattern, iter(choice)))
            if errors:
                first = first or errors
                continue
            found = True
            if not narrowed:
                break
            for label, index in narrowed.items():
                valid[label].setdefault(json.dumps(choice[index]), choice[index])
        if not found:
            return first
        # A label left out of `valid` keeps its values: check_pattern gave a
        # new capture every sample of `any`, and a free $ref narrows nothing.
        for label, values in valid.items():
            self.capture_values[label] = list(values.values())
        return []

    def check_expected_pattern(self, value, where: str, member: bool = False) -> bool:
        """Checks a pattern, and returns whether its matchers are well formed,
        so that callers sample only patterns that can be sampled."""
        before = len(self.problems)
        self.check_pattern(value, where, member)
        return len(self.problems) == before

    def check_wire_pattern(self, pattern, where: str) -> None:
        """Checks an expected wire message: matchers are replaced by sample
        values before the message schema is applied."""
        if self.check_expected_pattern(pattern, where):
            errors = self.sample_errors(pattern)
            if errors:
                self.problem(where, "not a valid message: " + "; ".join(errors))

    def check_sent(self, text: str, message, where: str, invalid: bool, parse_error: str | None = None) -> None:
        """Checks a message the page sends exactly as written: `text` must be
        within the spec §10 limits, and the message schema is applied to the
        parsed value itself, without matcher substitution."""
        # Text over the limits is dropped unread (spec §10.2), whatever its shape.
        errors = limit_errors(text)
        if not errors:
            errors = [parse_error] if parse_error is not None else schema_errors(self.message_validator, message)
        if not invalid and errors:
            self.problem(where, "not a valid message: " + "; ".join(errors) + "; mark the step \"invalid\" if that is intended")
        elif invalid and not errors:
            self.problem(where, "marked invalid, but it is a valid message")

    # Steps ------------------------------------------------------------------

    def run(self) -> list[str]:
        case = self.case
        setup = case.get("setup", {})
        requires = set(case.get("requires", []))
        native = setup.get("native", {})
        versions = native.get("versions", [1])
        attach = native.get("attach", "beforeLoad")
        if (versions != [1] or attach != "beforeLoad") and setup.get("page") != "fresh":
            self.problem("setup", "a non-default native configuration needs \"page\": \"fresh\"")
        if versions != [1] and "nativeVersions" not in requires:
            self.problem("setup", "native versions other than [1] need \"requires\": [\"nativeVersions\"]")
        if "attachDelayMs" in native and attach != "afterLoad":
            self.problem("setup", "attachDelayMs only applies to \"attach\": \"afterLoad\"")

        labels: dict[str, str] = {}  # label -> "call" or "listener"
        # Calls started with "as", awaiting an "await": label -> (where, expect).
        # Their expect is evaluated when the "await" runs, so its captures and
        # references are checked there, in the order the "await" lists them.
        pending_calls: dict[str, tuple[str, dict]] = {}
        for index, step in enumerate(case["steps"]):
            where = f"steps/{index}"
            op = step["op"]
            label = step.get("as")
            if label is not None:
                if label in labels:
                    self.problem(where, f"label {label!r} is already used earlier in the case")
                labels[label] = "listener" if op == "on" else "call"
            if op == "call":
                if "params" in step:
                    self.check_literal(step["params"], f"{where}/params")
                if step["method"] == "conformance.events" and "nativeEvents" not in requires:
                    self.problem(where, "a call to conformance.events needs \"requires\": [\"nativeEvents\"]")
                if label is None:
                    self.check_expected_pattern(step["expect"], f"{where}/expect")
                else:
                    pending_calls[label] = (where, step["expect"])
            elif op == "await":
                for name in step["calls"]:
                    if labels.get(name) != "call":
                        self.problem(where, f"{name!r} is not a call started earlier with \"as\"")
                    elif name not in pending_calls:
                        self.problem(where, f"call {name!r} is already awaited")
                    else:
                        call_where, expect = pending_calls.pop(name)
                        self.check_expected_pattern(expect, f"{call_where}/expect (checked at {where})")
            elif op == "handle":
                self.check_literal(step["reply"], f"{where}/reply")
            elif op == "emit":
                if "data" in step:
                    self.check_literal(step["data"], f"{where}/data")
            elif op == "send":
                invalid = step.get("invalid", False)
                if "message" in step:
                    self.check_literal(step["message"], f"{where}/message")
                    self.check_sent(compact_json(step["message"]), step["message"], f"{where}/message", invalid)
                else:
                    text = step["text"]
                    try:
                        parsed = loads_strict(text)
                    except (ValueError, RecursionError) as error:
                        self.check_sent(text, None, f"{where}/text", invalid, parse_error=f"not valid JSON ({error})")
                    else:
                        self.check_sent(text, parsed, f"{where}/text", invalid)
            elif op == "expectWire":
                if "message" in step:
                    self.check_wire_pattern(step["message"], f"{where}/message")
            elif op == "expectEvent":
                if labels.get(step["listener"]) != "listener":
                    self.problem(where, f"{step['listener']!r} is not a listener added earlier with \"on\"")
                self.check_expected_pattern(step["deliveries"], f"{where}/deliveries")
        for name in sorted(pending_calls):
            self.problem("steps", f"call {name!r} is started with \"as\" but never awaited")
        return self.problems


def main() -> int:
    registry, schemas = build_registry()
    case_validator = validator_for("case.schema.json", registry, schemas)
    result_validator = validator_for("result.schema.json", registry, schemas)
    message_validator = validator_for("message.schema.json", registry, schemas)
    positions = SchemaPositions(registry, schemas["message.schema.json"])

    failures: list[str] = []
    case_ids: set[str] = set()

    case_files = sorted(CASES_DIR.rglob("*.json"))
    if not case_files:
        failures.append(f"{CASES_DIR.relative_to(ROOT)}: no case files")
    for path in case_files:
        rel = path.relative_to(ROOT).as_posix()
        try:
            case = load_json(path)
        except ValueError as error:
            failures.append(f"{rel}: not valid JSON: {error}")
            continue
        errors = schema_errors(case_validator, case)
        if errors:
            failures.extend(f"{rel}: {e}" for e in errors)
            continue
        expected_id = path.relative_to(CASES_DIR).with_suffix("").as_posix()
        if case["id"] != expected_id:
            failures.append(f"{rel}: id is {case['id']!r}, but the file's path gives {expected_id!r}")
        case_ids.add(case["id"])
        failures.extend(f"{rel}: {p}" for p in CaseChecker(case, message_validator, positions).run())

    for path in sorted(EXAMPLES_DIR.glob("*.json")):
        rel = path.relative_to(ROOT).as_posix()
        try:
            report = load_json(path)
        except ValueError as error:
            failures.append(f"{rel}: not valid JSON: {error}")
            continue
        errors = schema_errors(result_validator, report)
        if errors:
            failures.extend(f"{rel}: {e}" for e in errors)
            continue
        seen: set[str] = set()
        for index, result in enumerate(report["results"]):
            if result["id"] in seen:
                failures.append(f"{rel}: results/{index}: {result['id']!r} is reported twice")
            seen.add(result["id"])
            if result["id"] not in case_ids:
                failures.append(f"{rel}: results/{index}: no case has the id {result['id']!r}")

    if failures:
        print("Conformance case check failed:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"OK: {len(case_files)} cases and {len(list(EXAMPLES_DIR.glob('*.json')))} example reports are valid.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
