#!/usr/bin/env python3
"""Select the CodeQL languages affected by a set of changed files.

The CodeQL workflow (.github/workflows/codeql.yml) pipes a set of changed
files into this script and runs only the analysis jobs for the languages it
selects, so an unrelated pull request or push allocates no runners (in
particular no macOS runner for the Swift build). A pull request pipes the
files it changes against the base branch. A push to main goes through
codeql-select-outstanding.py instead: it pipes one range per language, the
diff between the language's last completed analysis (the
codeql/analyzed/<language> tag) and the new tip, so a run cancelled by a
later push does not leave its languages unanalyzed (#293). A language whose
tag is missing or unusable has no baseline and is selected without a diff.
A range that is not comparable (a force push, a base commit that is gone)
selects every language instead. The scheduled run always analyzes every
language.

Usage:
    git diff --name-only -z --no-renames "$BASE"...HEAD | \\
        python3 scripts/codeql-select-languages.py
    git diff --name-only -z --no-renames "$SINCE" "$AFTER" | \\
        python3 scripts/codeql-select-languages.py
    python3 scripts/codeql-select-languages.py --all

Changed paths are read from stdin, NUL-separated as printed by
``git diff -z`` (plain newline-separated input also works), and the
selected languages are printed to stdout as a JSON array, in the canonical
order of LANGUAGES. NUL separation matters: without it, Git C-quotes paths
with non-ASCII characters, tabs, or newlines, and a quoted path would miss
every rule while the diff still succeeded, silently skipping the analysis.
A path with no rule (Kotlin, JSON, Markdown outside the ignore list) selects
no language, because the current matrix analyzes none of them. Paths that
must rescan everything (the analysis workflow itself, this script) and the
diff-level fallbacks live in the workflow.

Rule evaluation, per path:
    1. An ignore pattern matches -> the path selects nothing.
    2. An always-all path -> every language (the result is all languages).
    3. Otherwise, every rule whose include patterns match and whose exclude
       patterns do not matches contributes its languages; the union is the
       result.

Run the tests with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import argparse
import fnmatch
import json
import sys

# The matrix languages of .github/workflows/codeql.yml, in canonical order.
LANGUAGES = ["actions", "c-cpp", "javascript-typescript", "python", "ruby",
             "swift"]

# Paths that must never be skipped: a change to the analysis workflow itself,
# or to the selection logic, has to rescan everything.
ALWAYS_ALL_PATHS = frozenset([
    ".github/workflows/codeql.yml",
    "scripts/codeql-select-languages.py",
    "scripts/codeql-select-outstanding.py",
])

# Documentation never changes what CodeQL extracts. Checked before the rules.
IGNORE_PATTERNS = (
    "docs/**",
    "**/*.md",
    "LICENSE",
)

# Source extensions the javascript-typescript extractor reads. The generated
# shim copies (apple/Sources/SlimBridge/Resources/slimbridge.js and the
# android/, windows/ and linux/ copies) are covered by the extension rules.
JS_INCLUDES = (
    "**/*.js",
    "**/*.mjs",
    "**/*.cjs",
    "**/*.jsx",
    "**/*.ts",
    "**/*.tsx",
    "js/**",  # package.json and friends are build inputs of the shim
)

# Each rule: (include patterns, exclude patterns, languages).
RULES = (
    ((".github/workflows/**",), (), ("actions",)),
    (JS_INCLUDES, (), ("javascript-typescript",)),
    (("**/*.py",), (), ("python",)),
    (("**/*.rb",), (), ("ruby",)),
    # Swift needs the real build of the example app and the package, so every
    # build input counts. The exclusions keep the generated JS shim copy in
    # apple/ from allocating the macOS runner.
    (("apple/**", "examples/apple/**", "Package.swift"),
     ("**/*.js", "**/*.ts"),
     ("swift",)),
    # The Linux adapter is C (#48), built with Meson for both WebKitGTK APIs,
    # so everything under linux/ is a build input of that analysis except the
    # JavaScript resources: the generated shim copy and the hand-written
    # facade/relay are embedded as GResource data, never compiled, and select
    # javascript-typescript alone (#227). The include stays broad on purpose:
    # a missed scan is worse than one extra Linux run for, say, linux/ci/.
    (("linux/**",), ("**/*.js",), ("c-cpp",)),
)


def matches(pattern, path):
    """Match one path against one pattern.

    Supports ``dir/**`` (every file below dir), ``**/name`` patterns such as
    ``**/*.ext`` (fnmatch's ``*`` crosses ``/``, which is the meaning here),
    and exact paths.
    """
    if pattern.endswith("/**"):
        return path.startswith(pattern[:-3] + "/")
    if pattern.startswith("**/"):
        # fnmatch's "*" also crosses "/", which is what "**/" means here.
        return fnmatch.fnmatchcase(path, pattern[3:])
    return fnmatch.fnmatchcase(path, pattern)


def read_paths(text):
    """Split the selector input into paths.

    ``git diff -z`` separates paths with NUL and never quotes them, so the
    paths reach the rules exactly as Git stores them. Newline-separated input
    (piped by hand) also works; a filename containing a newline cannot.
    """
    if "\0" in text:
        return [path for path in text.split("\0") if path]
    return [path for path in text.splitlines() if path]


def select(paths):
    """Return the languages affected by ``paths``, in canonical order."""
    selected = set()
    for path in paths:
        if not path:
            continue
        if any(matches(pattern, path) for pattern in IGNORE_PATTERNS):
            continue
        if path in ALWAYS_ALL_PATHS:
            return list(LANGUAGES)
        for includes, excludes, languages in RULES:
            if not any(matches(pattern, path) for pattern in includes):
                continue
            if any(matches(pattern, path) for pattern in excludes):
                continue
            selected.update(languages)
    return [language for language in LANGUAGES if language in selected]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--all", action="store_true",
                        help="print every language instead of reading stdin")
    args = parser.parse_args(argv)
    if args.all:
        languages = list(LANGUAGES)
    else:
        languages = select(read_paths(sys.stdin.read()))
    print(json.dumps(languages))
    return 0


if __name__ == "__main__":
    sys.exit(main())
