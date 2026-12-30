"""Tests for scripts/doc_comments.py."""

import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

import doc_comments


def symbol(path, access="public", doc=None, located=True, synthesized=False):
    """One symbol of a symbol graph, in the shape the check reads."""
    precise = ("s:SYsSHRzSH8RawValueSYRpzrlE04hashB0Sivp::SYNTHESIZED::s:10SlimBridge3CacheO4slotSSvp"
               if synthesized else "s:10SlimBridge" + "".join(path))
    entry = {
        "identifier": {"precise": precise},
        "pathComponents": list(path),
        "accessLevel": access,
    }
    if doc is not None:
        entry["docComment"] = [{"spelling": doc, "syntax": "markdown"}]
    if located:
        entry["location"] = {"uri": "file:///Cache.swift", "position": {"line": 3, "character": 5}}
    return entry


class SwiftCoverageTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)

    def write_graph(self, module, symbols, extension=None):
        self.write_file(f"{module}.symbols.json", {"symbols": symbols})
        if extension is not None:
            self.write_file(f"{module}@Swift.symbols.json", {"symbols": extension})

    def write_file(self, name, graph):
        Path(self.directory, name).write_text(json.dumps(graph), encoding="utf-8")

    def run_check(self, *modules):
        arguments = ["--symbol-graphs", str(self.directory)]
        for module in modules:
            arguments += ["--module", module]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = doc_comments.main(arguments)
        return code, output.getvalue()

    def test_passes_when_every_public_symbol_is_documented(self):
        self.write_graph("SlimBridge", [
            symbol(["Bridge"], doc="The bridge."),
            symbol(["Bridge", "attach"], doc="Attaches."),
        ])
        code, output = self.run_check("SlimBridge")
        self.assertEqual(code, 0)
        self.assertIn("OK", output)
        self.assertIn("2 symbols", output)

    def test_fails_on_an_undocumented_public_symbol(self):
        self.write_graph("SlimBridge", [
            symbol(["Bridge"], doc="The bridge."),
            symbol(["Bridge", "attach"]),
            symbol(["Bridge", "detach"], located=False),
        ])
        code, output = self.run_check("SlimBridge")
        self.assertEqual(code, 1)
        self.assertIn("SlimBridge.Bridge.attach", output)
        # The synthesized member without a location is exempt, not reported.
        self.assertNotIn("SlimBridge.Bridge.detach", output)

    def test_fails_on_an_undocumented_open_symbol(self):
        self.write_graph("SlimBridge", [symbol(["Bridge"], access="open")])
        code, output = self.run_check("SlimBridge")
        self.assertEqual(code, 1)
        self.assertIn("SlimBridge.Bridge", output)

    def test_exempts_a_synthesized_member(self):
        self.write_graph("SlimBridge", [
            symbol(["Bridge"], doc="The bridge."),
            symbol(["Bridge", "hashValue"], synthesized=True),
            symbol(["Bridge", "init(rawValue:)"], located=False),
        ])
        code, output = self.run_check("SlimBridge")
        self.assertEqual(code, 0)
        self.assertIn("OK", output)

    def test_ignores_what_no_app_sees(self):
        self.write_graph("SlimBridge", [
            symbol(["Bridge"], doc="The bridge."),
            symbol(["Bridge", "parse"], access="internal"),
            symbol(["Bridge", "state"], access="private"),
        ])
        code, _ = self.run_check("SlimBridge")
        self.assertEqual(code, 0)

    def test_covers_the_extension_files(self):
        self.write_graph("SlimBridge", [symbol(["Bridge"], doc="The bridge.")],
                         extension=[symbol(["JSONValue", "encode(to:)"])])
        code, output = self.run_check("SlimBridge")
        self.assertEqual(code, 1)
        self.assertIn("SlimBridge.JSONValue.encode(to:)", output)

    def test_refuses_a_missing_graph(self):
        with self.assertRaisesRegex(doc_comments.DocCommentError, "no symbol graph of SlimBridge"):
            doc_comments.swift_undocumented(str(self.directory), "SlimBridge")

    def test_refuses_a_graph_with_no_public_symbol(self):
        self.write_graph("SlimBridge", [symbol(["Bridge"], access="internal")])
        with self.assertRaisesRegex(doc_comments.DocCommentError, "holds no public symbol"):
            doc_comments.swift_undocumented(str(self.directory), "SlimBridge")

    def test_reports_every_module(self):
        self.write_graph("SlimBridge", [symbol(["Bridge"])])
        self.write_graph("SlimBridgeMacros", [symbol(["SlimBridgeModule"])])
        code, output = self.run_check("SlimBridge", "SlimBridgeMacros")
        self.assertEqual(code, 1)
        self.assertIn("SlimBridge.Bridge", output)
        self.assertIn("SlimBridgeMacros.SlimBridgeModule", output)


if __name__ == "__main__":
    unittest.main()