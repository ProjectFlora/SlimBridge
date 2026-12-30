#!/usr/bin/env python3
"""Checks the documentation coverage of the Swift package's public API.

    python3 scripts/doc_comments.py --symbol-graphs DIR \\
        --module SlimBridge --module SlimBridgeMacros

It reads the symbol graphs `swift package dump-symbol-graph` writes; the
apple CI job dumps them with `--minimum-access-level public
--skip-synthesized-members` for the API listing (docs/public-api.md).
The check fails when a public symbol carries no `docComment` (#239):
every declaration written in a source file needs a documentation
comment.

Members the compiler synthesizes have no declaration of their own to
comment and are exempt: they carry no source location, or their precise
identifier holds the `::SYNTHESIZED::` marker. An implementation of a
protocol requirement written in a source file is not exempt; it is a
declaration, and it needs a comment like any other.
"""

import argparse
import json
import sys
from pathlib import Path

# The access levels the check covers: what an app outside the package sees.
PUBLIC = ("public", "open")


class DocCommentError(Exception):
    """The coverage cannot be checked."""


def swift_undocumented(directory, module):
    """The public symbols of a module with no documentation comment.

    Returns their names, prefixed with the module, and the number of public
    symbols the check saw.
    """
    paths = sorted(Path(directory).glob(f"{module}.symbols.json"))
    if not paths:
        raise DocCommentError(f"{directory} has no symbol graph of {module}")
    # Members the module adds to types of other modules are in their own files.
    paths += sorted(Path(directory).glob(f"{module}@*.symbols.json"))
    undocumented, checked = [], 0
    for path in paths:
        graph = json.loads(path.read_text(encoding="utf-8"))
        for symbol in graph["symbols"]:
            if symbol.get("accessLevel") not in PUBLIC:
                continue
            checked += 1
            if symbol.get("docComment"):
                continue
            if "location" not in symbol:
                continue
            if "::SYNTHESIZED::" in symbol["identifier"]["precise"]:
                continue
            undocumented.append(f"{module}.{'.'.join(symbol['pathComponents'])}")
    if not checked:
        raise DocCommentError(f"The symbol graph of {module} holds no public symbol")
    return undocumented, checked


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Checks that a package's public API carries documentation comments.")
    parser.add_argument("--symbol-graphs", required=True,
                        help="the directory swift package dump-symbol-graph wrote to")
    parser.add_argument("--module", action="append", required=True,
                        help="a module of the package; repeat it per module")
    options = parser.parse_args(argv)
    try:
        problems, total = [], 0
        for module in options.module:
            undocumented, checked = swift_undocumented(options.symbol_graphs, module)
            problems += undocumented
            total += checked
    except DocCommentError as error:
        print(error)
        return 1
    if problems:
        print("These public declarations have no documentation comment:")
        for name in problems:
            print(f"  {name}")
        print("Add a doc comment to each declaration (/// in Swift), or make it internal.")
        return 1
    print(f"OK: every public declaration of {', '.join(options.module)} "
          f"has a documentation comment ({total} symbols)")
    return 0


if __name__ == "__main__":
    sys.exit(main())