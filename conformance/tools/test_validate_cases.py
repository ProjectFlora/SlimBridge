"""Tests for validate_cases.py. Run from anywhere:

    python -m unittest discover -s conformance/tools
"""

from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import validate_cases as vc  # noqa: E402

REGISTRY, SCHEMAS = vc.build_registry()
MESSAGE_VALIDATOR = vc.validator_for("message.schema.json", REGISTRY, SCHEMAS)
POSITIONS = vc.SchemaPositions(REGISTRY, SCHEMAS["message.schema.json"])


def problems(steps: list[dict]) -> list[str]:
    case = {"id": "test/case", "title": "t", "spec": ["§4"], "steps": steps}
    return vc.CaseChecker(case, MESSAGE_VALIDATOR, POSITIONS).run()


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

    def test_order_does_not_matter_beyond_the_combination_limit(self):
        # 2 ** 14 combinations in all, more than MAX_TYPE_CHOICES, but only
        # the id is constrained: the result accepts any value.
        result = [{"$type": ["null", "string"]} for _ in range(13)]
        self.assertGreater(2 ** 14, vc.MAX_TYPE_CHOICES)
        for names in (["null", "string"], ["string", "null"]):
            with self.subTest(names=names):
                self.assertEqual(problems([wire({"id": {"$type": names}, "result": result})]), [])

    def test_constrained_positions_are_all_tried(self):
        message = {"id": {"$type": ["null", "integer", "string"]},
                   "error": {"code": {"$type": ["string", "integer"]}, "message": {"$type": ["null", "string"]},
                             "data": {"$type": ["object", "array"]}}}
        self.assertEqual(problems([wire(message)]), [])

    def test_string_sample_is_a_valid_name(self):
        for message in ({"id": {"$capture": "req"}, "method": {"$type": "string"}},
                        {"event": {"$type": "string"}},
                        {"event": {"$type": ["null", "string"]}}):
            with self.subTest(message=message):
                self.assertEqual(problems([wire(message)]), [])

    def test_any_is_usable_in_constrained_fields(self):
        for message in ({"id": {"$type": "any"}, "result": None},
                        {"id": {"$type": "any"}, "method": {"$type": "any"}, "params": {"$type": "any"}},
                        {"event": {"$type": "any"}},
                        {"id": "x-1", "error": {"$type": "any"}},
                        {"id": "x-1", "error": {"$type": "object"}},
                        {"id": "x-1", "error": {"code": {"$type": "any"}, "message": {"$type": "any"}}}):
            with self.subTest(message=message):
                self.assertEqual(problems([wire(message)]), [])

    def test_any_does_not_hide_an_invalid_message(self):
        found = problems([wire({"id": {"$type": "any"}, "result": None, "error": {"$type": "any"}})])
        self.assertEqual(len(found), 1)
        self.assertIn("not a valid message", found[0])

    def test_positions(self):
        self.assertTrue(POSITIONS.constrained(()))
        for path in (("id",), ("method",), ("event",), ("params",), ("error", "code")):
            with self.subTest(path=path):
                self.assertTrue(POSITIONS.constrained(path))
        for path in (("result",), ("result", 3), ("data", "x"), ("params", "x"), ("error", "data")):
            with self.subTest(path=path):
                self.assertFalse(POSITIONS.constrained(path))

    def test_too_many_constrained_combinations_are_reported(self):
        limit = vc.MAX_TYPE_CHOICES
        vc.MAX_TYPE_CHOICES = 3
        try:
            message = {"id": {"$type": ["null", "string"]}, "error": {"code": {"$type": ["string", "integer"]}, "message": "m"}}
            found = problems([wire(message)])
        finally:
            vc.MAX_TYPE_CHOICES = limit
        self.assertEqual(len(found), 1)
        self.assertIn("4 combinations", found[0])


class CaptureAndRefTest(unittest.TestCase):
    def test_integer_error_code_is_captured_and_compared(self):
        steps = [wire({"id": {"$capture": "req"}, "error": {"code": {"$capture": "code"}, "message": {"$type": "string"}}}),
                 wire({"id": {"$ref": "req"}, "error": {"code": {"$ref": "code"}, "message": {"$type": "string"}}})]
        self.assertEqual(problems(steps), [])

    def test_ref_in_the_same_pattern_uses_the_captured_value(self):
        message = {"id": {"$capture": "req"}, "result": {"id": {"$ref": "req"}}}
        self.assertEqual(problems([wire(message)]), [])

    def test_capture_where_any_value_is_accepted(self):
        # The capture sits where any value is accepted, but a later $ref is
        # where the schema needs an event name.
        steps = [wire({"event": "app.ready", "data": {"$capture": "name"}}), wire({"event": {"$ref": "name"}})]
        self.assertEqual(problems(steps), [])
        steps = [wire({"id": "x-1", "result": [{"$capture": "first"}]}),
                 wire({"id": {"$ref": "first"}, "result": None})]
        self.assertEqual(problems(steps), [])
        # Within one pattern, a $ref where the schema needs an integer
        # constrains the capture it repeats.
        message = {"id": "x-1", "error": {"data": {"$capture": "c"}, "code": {"$ref": "c"}, "message": "m"}}
        self.assertEqual(problems([wire(message)]), [])

    def test_ref_keeps_the_type_of_its_capture(self):
        # A capture that can only be an integer error code cannot be used as
        # the error message, which must be a string.
        steps = [wire({"id": "x-1", "error": {"code": {"$capture": "code"}, "message": "m"}}),
                 wire({"id": "x-2", "error": {"code": 1, "message": {"$ref": "code"}}})]
        found = problems(steps)
        self.assertEqual(len(found), 1)
        self.assertIn("steps/1/message", found[0])

    def test_refs_in_separate_messages_must_agree(self):
        # The capture accepts any value; the second message narrows it to an
        # integer, which is not a valid event name in the third.
        steps = [wire({"event": "app.ready", "data": {"$capture": "value"}}),
                 wire({"id": "x-1", "error": {"code": {"$ref": "value"}, "message": "m"}}),
                 wire({"event": {"$ref": "value"}})]
        found = problems(steps)
        self.assertEqual(len(found), 1)
        self.assertIn("steps/2/message", found[0])
        self.assertIn("not a valid message", found[0])

    def test_free_ref_does_not_narrow_its_capture(self):
        # The second message accepts any value as data, so the third can
        # still use the capture as an integer error code.
        steps = [wire({"event": "app.ready", "data": {"$capture": "value"}}),
                 wire({"event": "app.echo", "data": {"$ref": "value"}}),
                 wire({"id": "x-1", "error": {"code": {"$ref": "value"}, "message": "m"}})]
        self.assertEqual(problems(steps), [])

    def test_whole_message_is_captured_and_compared(self):
        # A matcher can stand for a whole wire message: capture the first
        # page.changed event and expect the next one to equal it.
        steps = [wire({"$capture": "firstMessage"}), wire({"$ref": "firstMessage"})]
        self.assertEqual(problems(steps), [])
        self.assertEqual(problems([wire({"$type": "object"})]), [])
        self.assertEqual(problems([wire({"$type": "any"})]), [])

    def test_whole_message_matcher_does_not_hide_an_invalid_message(self):
        found = problems([wire({"$type": "array"})])
        self.assertEqual(len(found), 1)
        self.assertIn("not a valid message", found[0])

    def test_capture_outside_wire_can_be_any_value(self):
        steps = [{"op": "call", "method": "conformance.echo", "params": {"text": "a"},
                  "expect": {"result": {"text": {"$capture": "text"}}}},
                 wire({"id": "x-1", "error": {"code": {"$ref": "text"}, "message": {"$ref": "text"}}})]
        found = problems(steps)
        # No single value is both an integer and a string.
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

    def test_reads_what_json_reads(self):
        # loads_strict does not use json.loads, so it must accept and reject
        # the same texts.
        for text in ('{"a": [1, -0, 2.5e3, "\u00e9", true, false, null, {}], "b": {"c": []}}', ' [ ] ', '"x"',
                     '0', '-12.5E-3'):
            with self.subTest(text=text):
                self.assertEqual(vc.loads_strict(text), vc.json.loads(text))
        for text in ("", "[1,]", '{"a":1,}', "[1 2]", '{"a" 1}', "{1:2}", "[", '"abc', "1 x", "01", "2.", ".5",
                     "[1}", '{"a":1]', "\ufeff[]", "tru", '"\x01"', "-"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                vc.loads_strict(text)

    def test_strict_at_any_depth(self):
        # Decoding keeps open arrays and objects on a stack, so the strict
        # checks still apply below the depth where json.loads recursed too
        # deeply before Python 3.12.
        deep = "[" * 5000 + "%s" + "]" * 5000
        self.assertEqual(vc.nesting_depth(vc.compact_json(vc.loads_strict(deep % '{"a":1}'))), 5001)
        for inner in ('{"a":1,"a":2}', '{"a":NaN}', "[1,]"):
            with self.subTest(inner=inner), self.assertRaises(ValueError):
                vc.loads_strict(deep % inner)


class SizeLimitTest(unittest.TestCase):
    """Spec §10: a `send` over the limits of the default native configuration
    is dropped unread, so it is not a valid message even when its shape is
    one. §10 cases mark such steps `invalid` and assert the receiver's
    behavior (no answer) with `expectNoWire`."""

    @staticmethod
    def request_text(size: int) -> str:
        """A structurally valid request whose text is exactly `size` bytes."""
        head = '{"id":"js-1","method":"conformance.echo","params":{"pad":"'
        tail = '"}}'
        return head + "x" * (size - len(head) - len(tail)) + tail

    @staticmethod
    def send(step: dict, invalid: bool) -> list[str]:
        step = dict(step, op="send")
        if invalid:
            step["invalid"] = True
        return problems([step])

    def test_request_over_the_size_limit_is_invalid(self):
        text = self.request_text(vc.MAX_MESSAGE_SIZE + 72)
        self.assertIsInstance(vc.loads_strict(text), dict)
        self.assertEqual(self.send({"text": text}, invalid=True), [])
        found = self.send({"text": text}, invalid=False)
        self.assertEqual(len(found), 1)
        self.assertIn("size limit", found[0])

    def test_request_at_the_size_limit_is_valid(self):
        text = self.request_text(vc.MAX_MESSAGE_SIZE)
        self.assertEqual(len(text.encode("utf-8")), vc.MAX_MESSAGE_SIZE)
        self.assertEqual(self.send({"text": text}, invalid=False), [])
        self.assertEqual(len(self.send({"text": text}, invalid=True)), 1)

    def test_size_is_counted_in_utf8_bytes(self):
        # 3 bytes per character: within the limit in characters, over it in bytes.
        head = '{"event":"page.ready","data":"'
        tail = '"}'
        text = head + "あ" * ((vc.MAX_MESSAGE_SIZE - len(head) - len(tail)) // 3 + 1) + tail
        self.assertLess(len(text), vc.MAX_MESSAGE_SIZE)
        self.assertEqual(self.send({"text": text}, invalid=True), [])

    def test_message_is_measured_as_compact_json(self):
        message = vc.loads_strict(self.request_text(vc.MAX_MESSAGE_SIZE + 1))
        self.assertEqual(self.send({"message": message}, invalid=True), [])
        message = vc.loads_strict(self.request_text(vc.MAX_MESSAGE_SIZE))
        self.assertEqual(self.send({"message": message}, invalid=False), [])

    @staticmethod
    def event_with(value, stringified: str, size: int) -> dict:
        """An event whose data is [value, padding], padded so that the page's
        JSON.stringify text is exactly `size` bytes, where `stringified` is
        what JSON.stringify writes for `value`."""
        head = '{"event":"page.ready","data":[' + stringified + ',"'
        tail = '"]}'
        return {"event": "page.ready", "data": [value, "x" * (size - len(head) - len(tail))]}

    def test_message_is_measured_as_json_stringify_writes_it(self):
        # Python's dump writes 1.0 as "1.0", JSON.stringify as "1".
        message = self.event_with(1.0, "1", vc.MAX_MESSAGE_SIZE)
        self.assertEqual(len(vc.compact_json(message).encode("utf-8")), vc.MAX_MESSAGE_SIZE)
        self.assertEqual(self.send({"message": message}, invalid=False), [])
        self.assertEqual(len(self.send({"message": message}, invalid=True)), 1)
        self.assertEqual(self.send({"message": self.event_with(1.0, "1", vc.MAX_MESSAGE_SIZE + 1)}, invalid=True), [])

    def test_compact_json_matches_json_stringify(self):
        # Expected texts are Node's JSON.stringify(JSON.parse(source)).
        for source, expected in (
            ("1.0", "1"),
            ("-0.0", "0"),
            ("1e21", "1e+21"),
            ("1e20", "100000000000000000000"),
            ("1e-7", "1e-7"),
            ("0.000001", "0.000001"),
            ("9007199254740993", "9007199254740992"),
            ("123456789012345678901234", "1.2345678901234569e+23"),
            ("1e400", "null"),
            ('"\\u0001\\u007f\\b"', '"\\u0001\x7f\\b"'),
            ('"\\ud800x"', '"\\ud800x"'),
            ('"\\ud83d\\ude00"', '"\U0001f600"'),
            ('{"a":[true,null,{}]}', '{"a":[true,null,{}]}'),
        ):
            with self.subTest(source=source):
                self.assertEqual(vc.compact_json(vc.loads_strict(source)), expected)

    def test_message_with_an_unpaired_surrogate_is_measured_escaped(self):
        # JSON.stringify writes an unpaired surrogate as a 6-byte \u escape.
        message = self.event_with("\ud800", '"\\ud800"', vc.MAX_MESSAGE_SIZE)
        self.assertEqual(self.send({"message": message}, invalid=False), [])
        self.assertEqual(len(self.send({"message": message}, invalid=True)), 1)
        self.assertEqual(self.send({"message": self.event_with("\ud800", '"\\ud800"', vc.MAX_MESSAGE_SIZE + 1)}, invalid=True), [])

    def test_text_with_an_unpaired_surrogate_is_reported(self):
        for text in ('{"event":"page.ready","data":"\ud800"}', '{"event":"\udfff"', "\ud83d"):
            for invalid in (False, True):
                with self.subTest(text=ascii(text), invalid=invalid):
                    found = self.send({"text": text}, invalid=invalid)
                    self.assertEqual(len(found), 1)
                    self.assertIn("unpaired surrogate", found[0])

    def test_text_with_a_surrogate_pair_is_measured(self):
        # A pair spelled with \u escapes in the case file is one character.
        text = vc.loads_strict('"{\\"event\\":\\"page.ready\\",\\"data\\":\\"\\ud83d\\ude00\\"}"')
        self.assertEqual(self.send({"text": text}, invalid=False), [])

    @staticmethod
    def nested_text(depth: int) -> str:
        """An event whose text nests arrays and objects `depth` levels deep."""
        return '{"event":"page.ready","data":' + "[" * (depth - 1) + "]" * (depth - 1) + "}"

    def test_nesting_over_the_limit_is_invalid(self):
        self.assertEqual(self.send({"text": self.nested_text(vc.MAX_NESTING_DEPTH)}, invalid=False), [])
        text = self.nested_text(vc.MAX_NESTING_DEPTH + 1)
        self.assertEqual(self.send({"text": text}, invalid=True), [])
        found = self.send({"text": text}, invalid=False)
        self.assertEqual(len(found), 1)
        self.assertIn("level limit", found[0])

    def test_message_nesting_at_and_over_the_limit(self):
        message = vc.loads_strict(self.nested_text(vc.MAX_NESTING_DEPTH))
        self.assertEqual(self.send({"message": message}, invalid=False), [])
        message = vc.loads_strict(self.nested_text(vc.MAX_NESTING_DEPTH + 1))
        self.assertEqual(self.send({"message": message}, invalid=True), [])
        found = self.send({"message": message}, invalid=False)
        self.assertEqual(len(found), 1)
        self.assertIn("level limit", found[0])

    def test_compact_json_of_deep_nesting(self):
        message = vc.loads_strict(self.nested_text(5000))
        self.assertEqual(vc.compact_json(message), self.nested_text(5000))

    def test_nesting_far_over_the_limit_is_measured(self):
        self.assertEqual(self.send({"text": self.nested_text(5000)}, invalid=True), [])

    def test_message_nesting_far_over_the_limit_is_measured(self):
        # The case checker walks the message before measuring it, so the walk
        # must not recurse either.
        message = vc.loads_strict(self.nested_text(5000))
        self.assertEqual(self.send({"message": message}, invalid=True), [])
        found = self.send({"message": message}, invalid=False)
        self.assertEqual(len(found), 1)
        self.assertIn("level limit", found[0])

    def test_matchers_in_sent_values_are_reported_in_order(self):
        found = problems([{"op": "emit", "event": "page.ready",
                           "data": {"a": [{"$type": "string"}], "b": {"$ref": "x"}}}])
        self.assertEqual(len(found), 2)
        self.assertTrue(found[0].startswith("steps/0/data/a/0: matchers"))
        self.assertTrue(found[1].startswith("steps/0/data/b: matchers"))

    def test_cli_checks_a_deeply_nested_case_file(self):
        # A deep `send.message` in a case file must not stop the check of
        # later files.
        step = '{"op":"send","message":{"event":"page.ready","data":' + "[" * 4999 + "]" * 4999 + "}%s}"
        case = '{"id":"deep/%s","title":"t","spec":["§10"],"steps":[' + step + "]}"
        for invalid, expected in ((True, ["deep/b.json"]), (False, ["deep/a.json", "deep/b.json"])):
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                cases = root / "cases" / "deep"
                cases.mkdir(parents=True)
                (root / "examples").mkdir()
                (cases / "a.json").write_text(case % ("a", ',"invalid":true' if invalid else ""), encoding="utf-8")
                (cases / "b.json").write_text('{"id":"deep/b"}', encoding="utf-8")
                output = io.StringIO()
                with mock.patch.multiple(vc, ROOT=root, CASES_DIR=root / "cases", EXAMPLES_DIR=root / "examples"), \
                        contextlib.redirect_stdout(output):
                    self.assertEqual(vc.main(), 1)
                failed = sorted({line.split(": ")[0].removeprefix("  - cases/")
                                 for line in output.getvalue().splitlines()[1:]})
                self.assertEqual(failed, expected)
                if not invalid:
                    self.assertIn("level limit", output.getvalue())

    def test_deep_expected_patterns_are_checked(self):
        # Expected values are walked and sampled without recursion, so deep
        # nesting is checked like any other pattern.
        message = vc.loads_strict(self.nested_text(5000))
        self.assertEqual(problems([wire(message)]), [])
        inner = message["data"]
        while inner:
            inner = inner[0]
        inner.append({"$type": "number"})
        self.assertEqual(problems([wire(message)]), [])
        inner[0] = {"$type": "number", "x": 1}
        found = problems([wire(message)])
        self.assertEqual(len(found), 1)
        self.assertTrue(found[0].startswith("steps/0/message/data/" + "0/" * 4998 + "0: an object with $ members"))
        found = problems([{"op": "on", "event": "page.ready", "as": "l"},
                          {"op": "expectEvent", "listener": "l", "deliveries": [message["data"]]}])
        self.assertEqual(len(found), 1)

    def test_deep_invalid_expected_message_is_reported(self):
        # jsonschema writes the failing value into its error message with
        # repr(), which recursed too deeply here before Python 3.12. Free
        # positions of a sample over the §10 limit are emptied first, so the
        # error is reported.
        message = vc.loads_strict(self.nested_text(5000))
        message["event"] = 5
        found = problems([wire(message)])
        self.assertEqual(len(found), 1)
        self.assertTrue(found[0].startswith("steps/0/message: not a valid message"), found[0])

    def test_schema_recursion_is_reported(self):
        validator = mock.Mock()
        validator.iter_errors.side_effect = RecursionError
        self.assertEqual(vc.schema_errors(validator, []), ["(root): nested too deeply to be checked against the schema"])

    def test_free_positions_are_emptied_only_over_the_limit(self):
        checker = vc.CaseChecker({"steps": []}, MESSAGE_VALIDATOR, POSITIONS)
        shallow = {"event": "page.ready", "data": [[1]]}
        self.assertIs(checker.flatten_free(shallow), shallow)
        deep = vc.loads_strict(self.nested_text(vc.MAX_NESTING_DEPTH + 1))
        self.assertEqual(checker.flatten_free(deep), {"event": "page.ready", "data": []})

    def test_deep_sample_keeps_values_and_absent_members(self):
        pattern = {"a": [{"$capture": "x"}, {"$absent": True}], "b": {"$absent": True}, "c": {"$ref": "x"}, "d": 1}
        self.assertEqual(vc.CaseChecker.sample(pattern, iter([7])), {"a": [7, ...], "c": 7, "d": 1})
        self.assertIs(vc.CaseChecker.sample({"$absent": True}, iter([])), ...)

    def test_cli_checks_a_deeply_nested_expected_wire_message(self):
        # A deep `expectWire.message` must not stop the check of later files.
        step = '{"op":"expectWire","direction":"toJs","message":{"event":"page.ready","data":' + "[" * 4999 + "]" * 4999 + "}}"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cases = root / "cases" / "deep"
            cases.mkdir(parents=True)
            (root / "examples").mkdir()
            (cases / "a.json").write_text('{"id":"deep/a","title":"t","spec":["§10"],"steps":[' + step + "]}",
                                          encoding="utf-8")
            (cases / "b.json").write_text('{"id":"deep/b"}', encoding="utf-8")
            output = io.StringIO()
            with mock.patch.multiple(vc, ROOT=root, CASES_DIR=root / "cases", EXAMPLES_DIR=root / "examples"), \
                    contextlib.redirect_stdout(output):
                self.assertEqual(vc.main(), 1)
            failed = sorted({line.split(": ")[0].removeprefix("  - cases/")
                             for line in output.getvalue().splitlines()[1:]})
            self.assertEqual(failed, ["deep/b.json"])

    def test_brackets_in_strings_are_not_nesting(self):
        self.assertEqual(vc.nesting_depth('{"a":"[[{\\"\\\\","b":[1]}'), 2)
        text = '{"event":"page.ready","data":"' + "[" * 600 + '"}'
        self.assertEqual(self.send({"text": text}, invalid=False), [])


class HandleReplyTest(unittest.TestCase):
    """handle.reply is sent as written, so its error must be a valid BridgeError."""

    CASE_VALIDATOR = vc.validator_for("case.schema.json", REGISTRY, SCHEMAS)

    def schema_problems(self, reply: dict) -> list[str]:
        case = {
            "id": "test/case",
            "title": "t",
            "spec": ["§4"],
            "steps": [{"op": "handle", "method": "page.greet", "reply": reply}],
        }
        return vc.schema_errors(self.CASE_VALIDATOR, case)

    def test_valid_replies_are_accepted(self):
        for reply in (
            {"result": {"greeting": "hello"}},
            {"error": {"code": 1001, "message": "denied"}},
            {"error": {"code": -2147483648, "message": "", "data": {"why": None}}},
            {"throw": True},
        ):
            with self.subTest(reply=reply):
                self.assertEqual(self.schema_problems(reply), [])

    def test_malformed_literal_errors_are_rejected(self):
        for error in (
            {"code": "bad", "message": 1},
            {"code": 1, "message": 1},
            {"code": 1.5, "message": "m"},
            {"code": 2147483648, "message": "m"},
            {"code": -2147483649, "message": "m"},
            {"code": 1},
            {"code": 1, "message": "m", "extra": True},
            {"code": {"$any": True}, "message": "m"},
        ):
            with self.subTest(error=error):
                self.assertNotEqual(self.schema_problems({"error": error}), [])

    def test_call_expect_still_accepts_matchers(self):
        case = {
            "id": "test/case",
            "title": "t",
            "spec": ["§4"],
            "steps": [
                {
                    "op": "call",
                    "method": "conformance.echo",
                    "expect": {"error": {"code": -32601, "message": {"$type": "string"}}},
                }
            ],
        }
        self.assertEqual(vc.schema_errors(self.CASE_VALIDATOR, case), [])


if __name__ == "__main__":
    unittest.main()
