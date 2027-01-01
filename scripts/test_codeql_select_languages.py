#!/usr/bin/env python3
"""Tests for scripts/codeql-select-languages.py.

Covers the acceptance criteria of issue #159: docs-only changes select no
language, single-language and mixed changes select exactly the affected
languages, renamed and deleted files select their language, generated shim
copies select javascript-typescript without the Swift build, and changes to
the analysis workflow or to the selection logic itself select everything.

Issue #227 adds the C/C++ selection: everything under linux/ except the
JavaScript resources selects c-cpp, and the generated shim copy alone does
not.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
SELECT = os.path.join(SCRIPTS_DIR, "codeql-select-languages.py")

_spec = importlib.util.spec_from_file_location("codeql_select_languages", SELECT)
select_languages = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(select_languages)

ALL = select_languages.LANGUAGES


def select(*paths):
    return select_languages.select(list(paths))


class SelectionTest(unittest.TestCase):
    def test_docs_only_selects_nothing(self):
        self.assertEqual(select("docs/README.md"), [])
        self.assertEqual(select("docs/ci.md", "README.md", "LICENSE"), [])

    def test_apple_change_selects_swift_only(self):
        self.assertEqual(select("apple/Sources/SlimBridge/SlimBridge.swift"),
                         ["swift"])
        self.assertEqual(select("apple/Tests/SlimBridgeTests/HandshakeTests.swift"),
                         ["swift"])
        self.assertEqual(select("Package.swift"), ["swift"])
        self.assertEqual(
            select("examples/apple/Sources/ExampleApp.swift",
                   "examples/apple/ExampleApp.xcodeproj/project.pbxproj"),
            ["swift"])

    def test_js_change_selects_javascript_only(self):
        self.assertEqual(select("js/src/index.ts"), ["javascript-typescript"])
        self.assertEqual(select("js/test/bridge.test.ts"), ["javascript-typescript"])
        # package.json is a build input of the shim, not a source file
        self.assertEqual(select("js/package.json"), ["javascript-typescript"])

    def test_python_change_selects_python_only(self):
        self.assertEqual(select("conformance/tools/validate_cases.py"), ["python"])
        self.assertEqual(select("spec/tools/validate_examples.py"), ["python"])
        self.assertEqual(select("scripts/test_agent_claim.py"), ["python"])

    def test_ruby_change_selects_ruby_only(self):
        self.assertEqual(select("scripts/check-ci-path-filters.rb"), ["ruby"])
        self.assertEqual(select("scripts/check-action-pinning.rb"), ["ruby"])

    def test_workflow_change_selects_actions_only(self):
        self.assertEqual(select(".github/workflows/ci.yml"), ["actions"])
        self.assertEqual(select(".github/workflows/ci-platform.yml"), ["actions"])

    def test_analysis_workflow_change_selects_everything(self):
        self.assertEqual(select(".github/workflows/codeql.yml"), ALL)

    def test_selection_script_change_selects_everything(self):
        self.assertEqual(select("scripts/codeql-select-languages.py"), ALL)
        self.assertEqual(select("scripts/codeql-select-outstanding.py"), ALL)

    def test_always_all_wins_over_its_own_rules(self):
        # codeql.yml matches the actions rule too; the result is still all.
        self.assertEqual(
            select(".github/workflows/codeql.yml", "js/src/index.ts"), ALL)

    def test_mixed_change_selects_every_affected_language(self):
        self.assertEqual(
            select("apple/Sources/SlimBridge/SlimBridge.swift",
                   "js/src/index.ts",
                   "conformance/tools/validate_cases.py",
                   "scripts/check-ci-path-filters.rb",
                   ".github/workflows/ci-apple.yml"),
            ["actions", "javascript-typescript", "python", "ruby", "swift"])

    def test_result_is_in_canonical_order_and_deduplicated(self):
        self.assertEqual(
            select("scripts/check-ci-path-filters.rb",
                   "apple/Sources/SlimBridge/SlimBridge.swift",
                   "scripts/check-action-pinning.rb"),
            ["ruby", "swift"])

    def test_rename_selects_the_language_of_both_paths(self):
        # The workflow diffs with --no-renames, so a rename arrives as the
        # old path (deleted) plus the new path (added).
        self.assertEqual(
            select("apple/Sources/SlimBridge/Old.swift",
                   "apple/Sources/SlimBridge/New.swift"),
            ["swift"])
        self.assertEqual(
            select("conformance/runner/old-name.js",
                   "conformance/runner/new-name.ts"),
            ["javascript-typescript"])

    def test_deleted_file_still_selects_its_language(self):
        self.assertEqual(select("conformance/tools/validate_report.py"), ["python"])
        self.assertEqual(select("apple/Sources/SlimBridge/Removed.swift"), ["swift"])
        self.assertEqual(select(".github/workflows/ci-linux.yml"), ["actions"])

    def test_generated_shim_copies_select_javascript_not_swift(self):
        self.assertEqual(
            select("apple/Sources/SlimBridge/Resources/slimbridge.js"),
            ["javascript-typescript"])
        self.assertEqual(
            select("android/slimbridge/src/main/assets/slimbridge/slimbridge.js",
                   "windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js",
                   "linux/src/resources/slimbridge.js"),
            ["javascript-typescript"])
        self.assertEqual(
            select("windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js"),
            ["javascript-typescript"])
        self.assertEqual(
            select("conformance/runner/cases.js", "conformance/runner/runner.js"),
            ["javascript-typescript"])

    def test_linux_build_inputs_select_c_cpp(self):
        # The CodeQL job builds linux/ with Meson for both WebKitGTK APIs
        # (#227), so every build input it compiles selects c-cpp; Markdown
        # stays on the ignore list, which is checked before the rules.
        self.assertEqual(select("linux/src/sb-core.c"), ["c-cpp"])
        self.assertEqual(
            select("linux/include/slimbridge/slimbridge.h"), ["c-cpp"])
        self.assertEqual(select("linux/meson.build"), ["c-cpp"])
        self.assertEqual(select("linux/meson_options.txt"), ["c-cpp"])
        self.assertEqual(select("linux/tests/test-core.c"), ["c-cpp"])
        self.assertEqual(
            select("linux/src/slimbridge.gresource.xml"), ["c-cpp"])
        # The include stays broad: a CI script or a fuzz target costs one
        # extra run, a missed scan is worse (#227).
        self.assertEqual(select("linux/ci/build-and-test.sh"), ["c-cpp"])
        self.assertEqual(select("linux/README.md"), [])

    def test_linux_shim_copy_does_not_select_c_cpp(self):
        # The acceptance criterion of #227: the generated shim copy and the
        # hand-written resources are embedded as GResource data, never
        # compiled, so changing them alone selects javascript-typescript
        # and no c-cpp.
        self.assertEqual(
            select("linux/src/resources/slimbridge.js"),
            ["javascript-typescript"])
        self.assertEqual(
            select("linux/src/resources/facade.js",
                   "linux/src/resources/relay.js"),
            ["javascript-typescript"])

    def test_mixed_c_and_js_change_selects_both_in_canonical_order(self):
        self.assertEqual(
            select("linux/src/sb-core.c", "js/src/index.ts"),
            ["c-cpp", "javascript-typescript"])

    def test_paths_no_language_analyzes_select_nothing(self):
        self.assertEqual(
            select("android/slimbridge/src/main/kotlin/SlimBridge.kt",
                   "examples/android/app/src/main/kotlin/ExampleActivity.kt",
                   "conformance/cases/handshake.json",
                   "spec/schema/protocol.schema.json",
                   ".github/dependabot.yml",
                   "scripts/agent-claim.sh",
                   "android/build.gradle.kts"),
            [])

    def test_examples_apple_change_selects_swift(self):
        # The example app is what the Swift analysis builds; anything under
        # examples/apple/ counts as a build input, Markdown excepted.
        self.assertEqual(select("examples/apple/web/index.html"), ["swift"])
        self.assertEqual(select("examples/apple/README.md"), [])

    def test_ignored_documentation_does_not_add_languages(self):
        self.assertEqual(
            select("docs/README.md",
                   "apple/Sources/SlimBridge/SlimBridge.swift"),
            ["swift"])

    def test_empty_input_selects_nothing(self):
        self.assertEqual(select(), [])
        self.assertEqual(select(""), [])


class CommandLineTest(unittest.TestCase):
    def run_script(self, stdin_text, extra_args=()):
        return subprocess.run(
            [sys.executable, SELECT, *extra_args],
            input=stdin_text, capture_output=True, text=True, check=True)

    def test_reads_paths_from_stdin_and_prints_json(self):
        result = self.run_script(
            "apple/Sources/SlimBridge/SlimBridge.swift\n"
            "js/src/index.ts\n"
            "\n")  # an empty line must not break anything
        self.assertEqual(json.loads(result.stdout),
                         ["javascript-typescript", "swift"])

    def test_reads_nul_separated_paths(self):
        # git diff -z output: NUL-separated, never quoted.
        result = self.run_script("js/a.ts\0apple/b.swift\0")
        self.assertEqual(json.loads(result.stdout),
                         ["javascript-typescript", "swift"])

    def test_read_paths_keeps_paths_exactly(self):
        # Trimming or quote-stripping would corrupt legitimate paths (Orca
        # Bot review of #164): only the empty segment of a trailing NUL goes.
        self.assertEqual(
            select_languages.read_paths("js/a.ts\0scripts/x.py \0apple/b.swift\0"),
            ["js/a.ts", "scripts/x.py ", "apple/b.swift"])
        self.assertEqual(select_languages.read_paths("js/a.ts\njs/b.ts\n"),
                         ["js/a.ts", "js/b.ts"])

    def test_all_flag_prints_every_language_without_reading_stdin(self):
        result = self.run_script("", extra_args=("--all",))
        self.assertEqual(json.loads(result.stdout), ALL)


class GitPipelineTest(unittest.TestCase):
    """The real ``git diff -z`` output must reach the selector unquoted.

    Without -z, Git C-quotes paths with non-ASCII characters, tabs, or
    newlines; a quoted path would miss every rule while the diff still
    succeeded, silently skipping the analysis (Orca Bot review of #164).
    """

    def git(self, cwd, *args):
        return subprocess.run(
            ["git", "-C", cwd,
             "-c", "user.name=test", "-c", "user.email=test@example.test",
             *args],
            check=True, capture_output=True)

    def select_diff_of_committed_file(self, name):
        with tempfile.TemporaryDirectory() as tmp:
            self.git(tmp, "init", "-q")
            self.git(tmp, "commit", "-q", "--allow-empty", "-m", "base")
            path = os.path.join(tmp, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write("// content\n")
            self.git(tmp, "add", "-A")
            self.git(tmp, "commit", "-q", "-m", "Add a file")
            diff = self.git(tmp, "diff", "--name-only", "-z", "--no-renames",
                            "HEAD~1", "HEAD").stdout
            # -z prints the raw path, not a C-quoted one.
            self.assertIn(name.encode("utf-8"), diff)
            result = subprocess.run(
                [sys.executable, SELECT], input=diff,
                capture_output=True, check=True)
            return json.loads(result.stdout)

    def test_non_ascii_javascript_filename_selects_javascript(self):
        self.assertEqual(
            self.select_diff_of_committed_file("js/スリムブリッジ.ts"),
            ["javascript-typescript"])

    def test_non_ascii_swift_filename_selects_swift(self):
        self.assertEqual(
            self.select_diff_of_committed_file(
                "apple/Sources/SlimBridge/ブリッジ.swift"),
            ["swift"])


if __name__ == "__main__":
    unittest.main()
