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
  the text JSON.stringify writes for it, so 1.0 counts as 1 and an unpaired
  surrogate as a \\u escape). `send` text with an unpaired surrogate is
  reported, since its UTF-8 size is not defined. Case files are read with the
  same strict rules.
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
from decimal import Decimal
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
        return loads_strict(f.read())


JSON_WHITESPACE = re.compile(r"[ \t\n\r]*")
# json.scanner.NUMBER_RE, with ASCII digits only, as the C scanner reads them.
JSON_NUMBER = re.compile(r"(-?(?:0|[1-9][0-9]*))(\.[0-9]+)?([eE][-+]?[0-9]+)?")
JSON_CONSTANTS = {"null": None, "true": True, "false": False}
NON_JSON_CONSTANTS = ("NaN", "Infinity", "-Infinity")


def loads_strict(text: str):
    """Parses JSON text strictly: duplicate member names and the non-JSON
    constants NaN, Infinity, and -Infinity are errors.

    Reads the same text as json.loads with object_pairs_hook=reject_duplicates
    and parse_constant=reject_constant, but keeps open arrays and objects on
    an explicit stack instead of recursing. json.loads recurses once per
    level and, before Python 3.12, raises RecursionError at about 1,000
    levels, so a case file with a deep `send` or expected message would
    abort the check on the older Python versions the README supports."""
    if text.startswith("\ufeff"):
        raise json.JSONDecodeError("Unexpected UTF-8 BOM (decode using utf-8-sig)", text, 0)
    # Each open container is [items, key]: a list for an array, or a list of
    # (name, value) pairs and the name whose value comes next for an object.
    stack: list[list] = []
    pos = JSON_WHITESPACE.match(text, 0).end()
    while True:
        # Read one value at `pos`. An array or object that is not empty is
        # pushed, and its first member is read on the next pass.
        char = text[pos:pos + 1]
        if char == '"':
            value, pos = json.decoder.scanstring(text, pos + 1, True)
        elif char in ("[", "{"):
            pos = JSON_WHITESPACE.match(text, pos + 1).end()
            close = "]" if char == "[" else "}"
            if text[pos:pos + 1] == close:
                value = [] if char == "[" else reject_duplicates([])
                pos += 1
            elif char == "[":
                stack.append([[], None])
                continue
            else:
                key, pos = read_member_name(text, pos)
                stack.append([[], key])
                continue
        else:
            for name in NON_JSON_CONSTANTS:
                if text.startswith(name, pos):
                    value = reject_constant(name)
            for name, constant in JSON_CONSTANTS.items():
                if text.startswith(name, pos):
                    value, pos = constant, pos + len(name)
                    break
            else:
                number = JSON_NUMBER.match(text, pos)
                if number is None:
                    raise json.JSONDecodeError("Expecting value", text, pos)
                integer, fraction, exponent = number.groups()
                if fraction or exponent:
                    value = float(integer + (fraction or "") + (exponent or ""))
                else:
                    value = int(integer)
                pos = number.end()
        # Store the value in its container, and close every container that
        # ends after it.
        while True:
            pos = JSON_WHITESPACE.match(text, pos).end()
            if not stack:
                if pos != len(text):
                    raise json.JSONDecodeError("Extra data", text, pos)
                return value
            items, key = stack[-1]
            items.append(value if key is None else (key, value))
            char = text[pos:pos + 1]
            if char == ",":
                pos = JSON_WHITESPACE.match(text, pos + 1).end()
                if key is not None:
                    stack[-1][1], pos = read_member_name(text, pos)
                break
            if char != ("]" if key is None else "}"):
                raise json.JSONDecodeError("Expecting ',' delimiter", text, pos)
            stack.pop()
            value = items if key is None else reject_duplicates(items)
            pos += 1


def read_member_name(text: str, pos: int) -> tuple[str, int]:
    """Reads an object member's name and the ':' after it, starting at `pos`.
    Returns the name and the position of the member's value."""
    if text[pos:pos + 1] != '"':
        raise json.JSONDecodeError("Expecting property name enclosed in double quotes", text, pos)
    key, pos = json.decoder.scanstring(text, pos + 1, True)
    pos = JSON_WHITESPACE.match(text, pos).end()
    if text[pos:pos + 1] != ":":
        raise json.JSONDecodeError("Expecting ':' delimiter", text, pos)
    return key, JSON_WHITESPACE.match(text, pos + 1).end()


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
    """Spec §10 limits that `text` exceeds, as error messages. `text` must be
    well-formed Unicode (see lone_surrogate_error)."""
    errors = []
    size = len(text.encode("utf-8"))
    if size > MAX_MESSAGE_SIZE:
        errors.append(f"{size} bytes, over the {MAX_MESSAGE_SIZE}-byte size limit (spec §10)")
    depth = nesting_depth(text)
    if depth > MAX_NESTING_DEPTH:
        errors.append(f"nested {depth} levels deep, over the {MAX_NESTING_DEPTH}-level limit (spec §10)")
    return errors


# A UTF-16 surrogate code point. Python keeps a surrogate pair read from a
# case file as one character, so any surrogate left in a string is unpaired.
LONE_SURROGATE = re.compile("[\\ud800-\\udfff]")


def lone_surrogate_error(text: str) -> str | None:
    """Raw `send` text is sent as given, and its size is its length as UTF-8
    (spec §2, §10), which only well-formed Unicode has. A case file can still
    spell an unpaired surrogate with a \\u escape, so such text is reported
    instead of measured."""
    found = LONE_SURROGATE.search(text)
    if found is None:
        return None
    return (f"unpaired surrogate U+{ord(found.group()):04X} at character {found.start()}: "
            "send text must be well-formed Unicode, so that its UTF-8 size is defined")


def js_number(value: int | float) -> str:
    """A number as JSON.stringify writes it after JSON.parse read it from the
    case file: the nearest double, written by Number::toString (ECMA-262), so
    1.0 is "1", 1e21 is "1e+21", and 1e-7 is "1e-7"."""
    try:
        number = float(value)
    except OverflowError:
        return "null"  # JSON.parse gives Infinity, which JSON.stringify writes as null
    if not math.isfinite(number):
        return "null"
    if number == 0:
        return "0"
    # repr gives the shortest digits that round-trip, as Number::toString does.
    exact = Decimal(repr(abs(number))).normalize().as_tuple()
    digits = "".join(map(str, exact.digits))
    k = len(digits)
    n = k + exact.exponent  # the value is 0.digits × 10^n
    if k <= n <= 21:
        text = digits + "0" * (n - k)
    elif 0 < n <= 21:
        text = digits[:n] + "." + digits[n:]
    elif -6 < n <= 0:
        text = "0." + "0" * -n + digits
    else:
        mantissa = digits[0] + ("." + digits[1:] if k > 1 else "")
        text = f"{mantissa}e{'+' if n - 1 >= 0 else '-'}{abs(n - 1)}"
    return ("-" if number < 0 else "") + text


# JSON.stringify's escapes in a string (ECMA-262 QuoteJSONString); other
# control characters and unpaired surrogates become lowercase \u escapes.
JS_ESCAPES = {'"': '\\"', "\\": "\\\\", "\b": "\\b", "\f": "\\f", "\n": "\\n", "\r": "\\r", "\t": "\\t"}
JS_ESCAPED = re.compile('["\\\\\\x00-\\x1f\\ud800-\\udfff]')


def js_string(value: str) -> str:
    """A string as JSON.stringify writes it."""
    return '"' + JS_ESCAPED.sub(lambda m: JS_ESCAPES.get(m.group(), f"\\u{ord(m.group()):04x}"), value) + '"'


def compact_json(value) -> str:
    """The text the page sends for a `send` step's `message`: the case's value
    as JSON.parse reads it, written back by JSON.stringify without
    indentation. Member order can differ from JSON.stringify's for names that
    look like array indexes, which changes neither the size nor the depth.
    Walks the value with an explicit stack instead of recursion, so a message
    at or over the nesting limit (spec §10) is written and then measured."""
    parts: list[str] = []
    # Each entry is either a value still to write or a literal piece of text.
    stack: list[tuple[bool, object]] = [(False, value)]
    while stack:
        is_text, item = stack.pop()
        if is_text:
            parts.append(item)
        elif item is None:
            parts.append("null")
        elif isinstance(item, bool):
            parts.append("true" if item else "false")
        elif isinstance(item, (int, float)):
            parts.append(js_number(item))
        elif isinstance(item, str):
            parts.append(js_string(item))
        elif isinstance(item, list):
            pending: list[tuple[bool, object]] = [(True, "[")]
            for index, member in enumerate(item):
                if index:
                    pending.append((True, ","))
                pending.append((False, member))
            pending.append((True, "]"))
            stack.extend(reversed(pending))
        else:
            pending = [(True, "{")]
            for index, (key, member) in enumerate(item.items()):
                pending.append((True, ("," if index else "") + js_string(key) + ":"))
                pending.append((False, member))
            pending.append((True, "}"))
            stack.extend(reversed(pending))
    return "".join(parts)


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
    try:
        errors = sorted(validator.iter_errors(instance), key=lambda e: list(e.absolute_path))
    except RecursionError:
        # jsonschema descends, and writes error messages with repr(), by
        # recursion, so a value nested deep enough cannot be checked.
        # Report it rather than abort the check of later files.
        return ["(root): nested too deeply to be checked against the schema"]
    return [f"{'/'.join(map(str, e.absolute_path)) or '(root)'}: {e.message}" for e in errors]


def value_depth(value) -> int:
    """The deepest nesting of lists and dicts in `value`, counting `value`
    itself as 1 when it is one. Walks without recursion."""
    deepest = 0
    stack = [(value, 1)]
    while stack:
        item, depth = stack.pop()
        if isinstance(item, (list, dict)):
            deepest = max(deepest, depth)
            stack.extend((v, depth + 1) for v in (item.values() if isinstance(item, dict) else item))
    return deepest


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
        """Checks a value where matchers are allowed, and records captures.
        Walks the value with an explicit stack instead of recursion, so that a
        deeply nested expected value is checked instead of aborting the run."""
        stack = [(value, where, member)]
        while stack:
            item, at, is_member = stack.pop()
            if isinstance(item, dict) and not any(k.startswith("$") for k in item):
                stack.extend(reversed([(v, f"{at}/{k}", True) for k, v in item.items()]))
            elif isinstance(item, list):
                stack.extend(reversed([(v, f"{at}/{i}", False) for i, v in enumerate(item)]))
            elif isinstance(item, dict):
                self.check_matcher(item, at, is_member)

    def check_matcher(self, value: dict, where: str, member: bool) -> None:
        """Checks an object with $ members, which must be one matcher."""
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

    def check_literal(self, value, where: str) -> None:
        """Checks a value that is sent as is: matchers are not allowed there.
        Walks the value with an explicit stack instead of recursion, so that a
        `send` message at or over the nesting limit (spec §10) reaches
        check_sent and is measured there."""
        stack = [(value, where)]
        while stack:
            item, at = stack.pop()
            if is_matcher(item):
                self.problem(at, "matchers are only allowed in expected values, not in values the page sends")
            elif isinstance(item, dict):
                stack.extend(reversed([(v, f"{at}/{k}") for k, v in item.items()]))
            elif isinstance(item, list):
                stack.extend(reversed([(v, f"{at}/{i}") for i, v in enumerate(item)]))

    @staticmethod
    def matchers(value, path: tuple = ()) -> list[tuple[tuple, str, object]]:
        """The position, key, and argument of every $type, $capture, and $ref
        matcher in a pattern, in the order sample() visits them. Walks the
        pattern without recursion, like check_pattern."""
        found = []
        stack = [(value, path)]
        while stack:
            item, at = stack.pop()
            if is_matcher(item):
                key, arg = next(iter(item.items()))
                if key in ("$type", "$capture", "$ref"):
                    found.append((at, key, arg))
            elif isinstance(item, dict):
                stack.extend(reversed([(v, at + (k,)) for k, v in item.items()]))
            elif isinstance(item, list):
                stack.extend(reversed([(v, at + (i,)) for i, v in enumerate(item)]))
        return found

    @staticmethod
    def sample(value, samples, local=None):
        """Replaces matchers with sample values, so a pattern can be checked
        against the message schema. `samples` is an iterator over the value
        to use for each choice point, in visiting order: each $type, and the
        first $capture or $ref of each label. A later $ref to the same label
        repeats the value chosen there (`local`, filled while visiting), so
        a capture and its references always hold the same value. Returns the
        sentinel `...` for $absent: an object member whose value is $absent
        is left out. Builds the result without recursion, visiting the
        pattern in the same order as matchers()."""
        if local is None:
            local = {}
        root: list = [None]
        # (pattern value, container to put its sample in, key or index there)
        stack = [(value, root, 0)]
        while stack:
            item, parent, slot = stack.pop()
            if is_matcher(item):
                key, arg = next(iter(item.items()))
                if key == "$absent":
                    out = ...
                elif key == "$literal":
                    out = arg
                elif key == "$ref" and arg in local:
                    out = local[arg]
                else:
                    out = next(samples)
                    if key != "$type":
                        local[arg] = out
            elif isinstance(item, dict):
                out = {}
                stack.extend(reversed([(v, out, k) for k, v in item.items()]))
            elif isinstance(item, list):
                out = [None] * len(item)
                stack.extend(reversed([(v, out, i) for i, v in enumerate(item)]))
            else:
                out = item
            if not (out is ... and isinstance(parent, dict)):
                parent[slot] = out
        return root[0]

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

    def flatten_free(self, message):
        """The sample `message` to validate. A message nested deeper than the
        §10 limit has each array or object at a position the message schema
        does not constrain replaced by an empty one: any value is accepted
        there, so validity does not change, but jsonschema recurses through
        the value and repr()s it in error messages, which fails at about
        1,000 levels before Python 3.12. Shallower messages are kept as they
        are, so their error messages show the whole sample."""
        if value_depth(message) <= MAX_NESTING_DEPTH:
            return message
        root: list = [None]
        # (sample value, its path, container to put the result in, key there)
        stack = [(message, (), root, 0)]
        while stack:
            item, path, parent, slot = stack.pop()
            if not isinstance(item, (list, dict)):
                out = item
            elif path and not self.positions.constrained(path):
                out = type(item)()
            else:
                # Created with every slot, so members keep their order.
                out = dict.fromkeys(item) if isinstance(item, dict) else [None] * len(item)
                members = item.items() if isinstance(item, dict) else enumerate(item)
                stack.extend((v, path + (k,), out, k) for k, v in members)
            parent[slot] = out
        return root[0]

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
            errors = schema_errors(self.message_validator, self.flatten_free(self.sample(pattern, iter(choice))))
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
                    surrogate = lone_surrogate_error(text)
                    if surrogate is not None:
                        self.problem(f"{where}/text", surrogate)
                        continue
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
