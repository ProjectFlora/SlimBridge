"""Tests for scripts/api_listing.py."""

import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

import api_listing

GIR = """<?xml version="1.0"?>
<repository xmlns="http://www.gtk.org/introspection/core/1.0"
            xmlns:c="http://www.gtk.org/introspection/c/1.0"
            xmlns:glib="http://www.gtk.org/introspection/glib/1.0">
  <namespace name="SlimBridge">
    <constant name="LIMIT" value="1048576" c:type="SLIM_BRIDGE_LIMIT"><type name="gint"/></constant>
    <enumeration name="Error" c:type="SlimBridgeError" glib:get-type="slim_bridge_error_get_type">
      <doc>Not part of the listing.</doc>
      <member name="invalid" value="1" c:identifier="SLIM_BRIDGE_ERROR_INVALID"/>
    </enumeration>
    <class name="Bridge" c:type="SlimBridgeBridge" glib:get-type="slim_bridge_bridge_get_type">
      <method name="attach" c:identifier="slim_bridge_bridge_attach" throws="1">
        <return-value transfer-ownership="none"><type name="gboolean" c:type="gboolean"/></return-value>
        <parameters>
          <instance-parameter name="bridge" transfer-ownership="none"><type name="Bridge" c:type="SlimBridgeBridge*"/></instance-parameter>
          <parameter name="data" nullable="1" transfer-ownership="full"><type name="utf8" c:type="char*"/></parameter>
        </parameters>
      </method>
      <property name="limit" writable="1" construct-only="1"><type name="guint"/></property>
      <glib:signal name="diagnostic"><return-value transfer-ownership="none"><type name="none" c:type="void"/></return-value></glib:signal>
    </class>
    <novelty name="Thing"/>
  </namespace>
</repository>
"""
EXPORTED = {"slim_bridge_error_get_type", "slim_bridge_bridge_get_type", "slim_bridge_bridge_attach"}


def symbol(precise, path, text):
    return {"identifier": {"precise": precise}, "pathComponents": path, "declarationFragments": [{"spelling": text}]}


class LinuxListingTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.gir = Path(directory.name, "SlimBridge.gir")
        self.gir.write_text(GIR, encoding="utf-8")

    def test_lists_every_declaration(self):
        lines = api_listing.linux_listing(self.gir, EXPORTED).splitlines()
        for line in (
            "slim_bridge_bridge_attach (bridge: SlimBridgeBridge*, data: char* [transfer full, nullable], error: GError**) -> gboolean",
            "constant SLIM_BRIDGE_LIMIT = 1048576",
            "SLIM_BRIDGE_ERROR_INVALID = 1",
            "SlimBridgeBridge::diagnostic () -> void",
            "SlimBridgeBridge:limit: guint [readable, writable, construct-only]",
            "novelty Thing",
        ):
            self.assertIn(line, lines)
        self.assertNotIn("Not part of the listing.", "\n".join(lines))

    def test_refuses_an_internal_export(self):
        with self.assertRaisesRegex(api_listing.ListingError, "not in the public header: sb_json_parse"):
            api_listing.linux_listing(self.gir, EXPORTED | {"sb_json_parse"})

    def test_refuses_a_missing_export(self):
        with self.assertRaisesRegex(api_listing.ListingError, "not exported: slim_bridge_bridge_attach"):
            api_listing.linux_listing(self.gir, EXPORTED - {"slim_bridge_bridge_attach"})


class SwiftListingTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)

    def write(self, name, symbols, relationships=()):
        graph = {"symbols": symbols, "relationships": list(relationships)}
        (self.directory / name).write_text(json.dumps(graph), encoding="utf-8")

    def test_lists_symbols_conformances_and_extensions(self):
        self.write(
            "Lib.symbols.json",
            [symbol("b", ["Bridge"], "final class\n  Bridge"), symbol("a", ["Bridge", "emit(_:)"], "func emit(_ x: Int)")],
            [
                {"kind": "conformsTo", "source": "b", "target": "s", "targetFallback": "Swift.Sendable"},
                {"kind": "conformsTo", "source": "b", "target": "c", "targetFallback": "Swift.Copyable"},
                {"kind": "memberOf", "source": "a", "target": "b"},
            ],
        )
        self.write("Lib@Swift.symbols.json", [symbol("e", ["String", "extra"], "var extra: Int { get }")])
        self.assertEqual(
            api_listing.swift_module_lines(self.directory, "Lib"),
            [
                "Bridge conforms to Swift.Sendable",
                "Bridge.emit(_:): func emit(_ x: Int)",
                "Bridge: final class Bridge",
                "String.extra: var extra: Int { get }",
            ],
        )

    def test_fails_without_symbols(self):
        with self.assertRaises(api_listing.ListingError):
            api_listing.swift_module_lines(self.directory, "Lib")
        self.write("Lib.symbols.json", [])
        with self.assertRaises(api_listing.ListingError):
            api_listing.swift_module_lines(self.directory, "Lib")


class CompareTest(unittest.TestCase):
    def test_checks_updates_and_saves(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as output:
            listing = Path(directory, "api", "listing.txt")
            saved = Path(directory, "saved.txt")
            self.assertEqual(api_listing.compare("a\nb\n", listing, save=saved), 1)
            self.assertEqual(saved.read_text(encoding="utf-8"), "a\nb\n")
            self.assertEqual(api_listing.compare("a\nb\n", listing, update=True), 0)
            self.assertEqual(api_listing.compare("a\nb\n", listing), 0)
            self.assertEqual(api_listing.compare("a\nc\n", listing), 1)
            self.assertIn("-b\n+c", output.getvalue())


if __name__ == "__main__":
    unittest.main()
