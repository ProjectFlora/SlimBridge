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
    <class name="Bridge" c:type="SlimBridgeBridge" parent="GObject.Object" glib:get-type="slim_bridge_bridge_get_type">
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
    <function name="get_versions" c:identifier="slim_bridge_get_versions">
      <return-value transfer-ownership="none"><array length="0" zero-terminated="0" c:type="const gint*"><type name="gint" c:type="gint"/></array></return-value>
      <parameters>
        <parameter name="n_versions" direction="out" caller-allocates="0" transfer-ownership="full"><type name="gsize" c:type="gsize*"/></parameter>
        <parameter name="n_other" direction="out" caller-allocates="0" transfer-ownership="full"><type name="gsize" c:type="gsize*"/></parameter>
      </parameters>
    </function>
    <function name="register" c:identifier="slim_bridge_register">
      <return-value transfer-ownership="none"><type name="none" c:type="void"/></return-value>
      <parameters>
        <instance-parameter name="bridge" transfer-ownership="none"><type name="Bridge" c:type="SlimBridgeBridge*"/></instance-parameter>
        <parameter name="origins" transfer-ownership="none"><array c:type="const char* const*"><type name="utf8"/></array></parameter>
        <parameter name="handler" transfer-ownership="none" scope="notified" closure="2" destroy="3"><type name="Handler" c:type="Handler"/></parameter>
        <parameter name="user_data" transfer-ownership="none" nullable="1"><type name="gpointer" c:type="gpointer"/></parameter>
        <parameter name="destroy" transfer-ownership="none" scope="async"><type name="GLib.DestroyNotify" c:type="GDestroyNotify"/></parameter>
      </parameters>
    </function>
    <novelty name="Thing"/>
  </namespace>
</repository>
"""
EXPORTED = {
    "slim_bridge_error_get_type", "slim_bridge_bridge_get_type", "slim_bridge_bridge_attach",
    "slim_bridge_get_versions", "slim_bridge_register",
}


def symbol(precise, path, text):
    return {"identifier": {"precise": precise}, "pathComponents": path, "declarationFragments": [{"spelling": text}]}


class LinuxListingTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.gir = Path(directory.name, "SlimBridge.gir")
        self.write_gir(GIR)

    def write_gir(self, text):
        self.gir.write_text(text, encoding="utf-8")
        return self.gir

    def test_lists_every_declaration(self):
        lines = api_listing.linux_listing(self.gir, EXPORTED).splitlines()
        for line in (
            "slim_bridge_bridge_attach [method Bridge.attach] (bridge: SlimBridgeBridge*, data: char* [transfer full, nullable], error: GError**) -> gboolean",
            "constant SLIM_BRIDGE_LIMIT [LIMIT] = 1048576",
            "enumeration SlimBridgeError [Error]",
            "SLIM_BRIDGE_ERROR_INVALID [Error.invalid] = 1",
            "class SlimBridgeBridge [Bridge] : GObject.Object",
            "SlimBridgeBridge::diagnostic [signal Bridge.diagnostic] () -> void",
            "SlimBridgeBridge:limit: guint [readable, writable, construct-only]",
            "slim_bridge_get_versions [function get_versions] (n_versions: gsize* [out, transfer full], n_other: gsize* [out, transfer full]) -> const gint* [array of gint, length n_versions]",
            "slim_bridge_register [function register] (bridge: SlimBridgeBridge*, origins: const char* const* [array of utf8, zero-terminated], handler: Handler [scope notified, closure user_data, destroy destroy], user_data: gpointer [nullable], destroy: GDestroyNotify [scope async]) -> void",
            "novelty Thing",
        ):
            self.assertIn(line, lines)
        self.assertNotIn("Not part of the listing.", "\n".join(lines))

    def test_shows_a_change_of_only_an_association(self):
        listing = api_listing.linux_listing(self.gir, EXPORTED)
        for before, after in (
            ('closure="2"', 'closure="3"'),
            (' closure="2"', ""),
            (' destroy="3"', ""),
            ('length="0" zero-terminated="0"', 'length="1" zero-terminated="0"'),
            ('length="0" zero-terminated="0"', 'zero-terminated="0"'),
            ('<array c:type="const char* const*">', '<array zero-terminated="0" c:type="const char* const*">'),
        ):
            with self.subTest(before=before, after=after):
                self.assertEqual(GIR.count(before), 1)
                self.gir.write_text(GIR.replace(before, after), encoding="utf-8")
                self.assertNotEqual(api_listing.linux_listing(self.gir, EXPORTED), listing)

    def test_shows_a_change_of_only_what_bindings_see(self):
        attach = '<method name="attach" c:identifier="slim_bridge_bridge_attach" throws="1">'
        limit = '<property name="limit" writable="1" construct-only="1">'
        for before, after, line in (
            (attach, attach.replace('"attach"', '"join"'), "slim_bridge_bridge_attach [method Bridge.join] ("),
            (attach, attach.replace(">", ' introspectable="0">'),
             "slim_bridge_bridge_attach [method Bridge.attach, not introspectable] ("),
            (attach, attach.replace(">", ' shadows="attach_full">'),
             "slim_bridge_bridge_attach [method Bridge.attach, shadows attach_full] ("),
            ('<function name="register"', '<function name="register" moved-to="Bridge.register"',
             "slim_bridge_register [function register, moved to Bridge.register] ("),
            ('<class name="Bridge"', '<class name="Link"', "slim_bridge_bridge_attach [method Link.attach] ("),
            ('<member name="invalid"', '<member name="wrong"', "SLIM_BRIDGE_ERROR_INVALID [Error.wrong] = 1"),
            (limit, limit.replace(">", ' introspectable="0">'),
             "SlimBridgeBridge:limit: guint [readable, writable, construct-only, not introspectable]"),
        ):
            with self.subTest(line=line):
                self.assertEqual(GIR.count(before), 1)
                self.assertNotIn(line, api_listing.linux_listing(self.write_gir(GIR), EXPORTED))
                changed = api_listing.linux_listing(self.write_gir(GIR.replace(before, after)), EXPORTED)
                self.assertIn("\n" + line, changed)

    def test_shows_the_kind_of_a_callable(self):
        method = GIR[GIR.index("      <method"):GIR.index("</method>") + len("</method>")]
        changed = GIR.replace(method, method.replace("method", "constructor"))
        self.assertIn("slim_bridge_bridge_attach [constructor Bridge.attach] (",
                      api_listing.linux_listing(self.write_gir(changed), EXPORTED))

    def test_refuses_an_association_with_no_parameter(self):
        self.gir.write_text(GIR.replace('destroy="3"', 'destroy="9"'), encoding="utf-8")
        with self.assertRaisesRegex(api_listing.ListingError, "parameter 9"):
            api_listing.linux_listing(self.gir, EXPORTED)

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


class CppListingTest(unittest.TestCase):
    def lines(self, source):
        return api_listing.CppHeader(source).list()

    def test_lists_types_members_and_enumerators_in_order(self):
        self.assertEqual(
            self.lines("""
#pragma once
#include <string>
#define LIB_LIMIT \\
    512 // The limit
namespace Lib
{
class Forward;
/// A kind; { not a brace }
enum class Kind : int
{
    Zulu, // the first
    Alpha = Value(1, 2),
};
/* public: */
class Bridge final : public Base
{
    int hidden;
    friend class Forward;
    friend bool operator==(const Bridge &a, const Bridge &b)
    {
        return true;
    }

  public:
    Bridge(Kind kind, int x = 1) : kind_(kind), x_{x}
    {
        if (x) { Run(); }
    }
    Bridge() noexcept : kind_(Kind::Zulu)
    {
    }
    ~Bridge() = default;
    struct Options
    {
        std::wstring text = L"a;{//";
        std::vector<int> values{1, 2};
    };
    template <typename T, std::enable_if_t<(sizeof(T) > 2), int> = 0> auto Get(
        const T &value) const -> T
    {
        return value;
    }
    void Close() noexcept;

  protected:
    virtual void OnClose();

  private:
    struct Secret { int value; };
    Kind kind_;
};
namespace Detail { void Internal(); }
using Handler = std::function<void(int)>;
inline constexpr int Max = 1'000;
} // namespace Lib
"""),
            [
                "#define LIB_LIMIT 512",
                "Lib: enum class Kind : int",
                "Lib::Kind: Zulu",
                "Lib::Kind: Alpha = Value(1, 2)",
                "Lib: class Bridge final : public Base",
                "Lib::Bridge: friend bool operator==(const Bridge &a, const Bridge &b)",
                "Lib::Bridge: Bridge(Kind kind, int x = 1)",
                "Lib::Bridge: Bridge() noexcept",
                "Lib::Bridge: ~Bridge() = default",
                "Lib::Bridge: struct Options",
                'Lib::Bridge::Options: std::wstring text = L"a;{//"',
                "Lib::Bridge::Options: std::vector<int> values{1, 2}",
                "Lib::Bridge: template <typename T, std::enable_if_t<(sizeof(T) > 2), int> = 0> "
                "auto Get(const T &value) const -> T",
                "Lib::Bridge: void Close() noexcept",
                "Lib::Bridge: protected virtual void OnClose()",
                "Lib: using Handler = std::function<void(int)>",
                "Lib: inline constexpr int Max = 1'000",
            ],
        )

    def test_ignores_line_breaks_and_comments(self):
        self.assertEqual(
            self.lines("void Run(int a, int b);"),
            self.lines("void Run( // first\r\n    int a, /* x */\r\n    int b);"),
        )

    def test_refuses_what_it_cannot_list(self):
        for source in (
            "class A {",
            "class A { }; }",
            "void Run(int a;",
            'extern "C" { void Run(); }',
            "struct A { } a;",
            "void Run(\n#if X\nint a);",
            # What is public after these depends on the build.
            "class A {\n#if X\npublic:\n#else\nprivate:\n#endif\nvoid Run(); };",
            "class A {\n#if X\npublic:\n#endif\nvoid Run(); };",
            "class A { public:\n#if X\n};\n#endif",
            "#if X\nnamespace Detail {\n#endif\nvoid Run();\n}",
            "#if X\nvoid Run();",
            "#endif",
        ):
            with self.subTest(source), self.assertRaises(api_listing.ListingError):
                self.lines(source)

    def test_lists_conditional_declarations_with_their_conditions(self):
        self.assertEqual(
            self.lines("#if X\nclass A { public: void Run();\n#ifdef Y\nvoid Stop();\n#endif\n};\n#endif"),
            ["#if X", "class A", "A: void Run()", "#ifdef Y", "A: void Stop()", "#endif", "#endif"],
        )

    def test_lists_friends_among_private_members(self):
        self.assertEqual(
            self.lines("class A { int x; friend void Run(A &a); template <int N, A<(N > 2)> M> friend void Use(A &a, T t) { } };"),
            ["class A", "A: friend void Run(A &a)", "A: template <int N, A<(N > 2)> M> friend void Use(A &a, T t)"],
        )

    def test_lists_every_header(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(api_listing.ListingError, "no headers"):
                api_listing.cpp_listing(directory)
            Path(directory, "lib").mkdir()
            Path(directory, "lib", "b.h").write_text("void B();", encoding="utf-8")
            Path(directory, "lib", "a.h").write_text("void A();", encoding="utf-8")
            self.assertTrue(api_listing.cpp_listing(directory).endswith(
                "\n// ---- lib/a.h ----\n\nvoid A()\n\n// ---- lib/b.h ----\n\nvoid B()\n"))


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
