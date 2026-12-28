#!/usr/bin/env python3
"""Generate the canonical-spelling tables used by the Swift macro's string
enum raw-value check (apple/Sources/SlimBridgeMacroImplementation/
CanonicalSpelling.swift).

A raw value is accepted only when it is the one and only spelling of its
canonical equivalence class: Swift's string equality is canonical equivalence,
so the synthesized Codable lookup selects a case from every string that
normalizes to the case's raw value, and the definition file lists only the
declared one. The check needs two Unicode data tables, both derived here from
canonical decompositions only (compatibility decompositions, tagged '<...>' in
the data, do not create canonical equivalence and are ignored):

- canonicalAliasTargets: scalars that are the complete canonical decomposition
  of some other scalar. A value containing such a scalar has an alias spelling
  (e.g. "K" U+004B has U+212A KELVIN SIGN, whose canonical decomposition is
  "K"), so its equivalence class holds more than one spelling.
- nonComposableDecompositions: multi-scalar canonical decompositions that NFC
  cannot compose back into a single scalar (e.g. U+0344 decomposes to
  U+0308 U+0301 and NFC leaves that sequence alone). A value containing one
  such sequence as a contiguous substring has an alias spelling: the source
  scalar. Composable sequences need no entry: any value containing one is not
  an NFC fixed point and is already rejected by the first check condition.

Both tables list only targets that are themselves canonical-decomposition
fixed points, because a value containing a decomposable scalar is not an NFD
fixed point either and is rejected by the first condition regardless.

Unicode's stability policy freezes the canonical decomposition of existing
characters, so these tables age by omission only: a character added to a
future Unicode version could gain a decomposition onto an existing scalar that
this snapshot does not know. Regenerate after a Unicode version bump and
re-run the macro tests.

Usage: python3 scripts/generate_canonical_spelling_tables.py [output.swift]
Requires: Python 3 with the standard-library unicodedata module.
"""

import sys
import unicodedata

OUTPUT = sys.argv[1] if len(sys.argv) > 1 else (
    "apple/Sources/SlimBridgeMacroImplementation/CanonicalSpellingTables.swift"
)


def canonical_decomposition(codepoint: int):
    """The canonical decomposition of `codepoint` as a tuple of codepoints,
    or () when it has none (or only a compatibility decomposition)."""
    text = unicodedata.decomposition(chr(codepoint))
    if not text or text.startswith("<"):
        return ()
    return tuple(int(part, 16) for part in text.split())


def decomposable():
    """Map of every scalar with a canonical decomposition to that decomposition."""
    result = {}
    for codepoint in range(0x110000):
        if 0xD800 <= codepoint <= 0xDFFF:
            continue
        decomposition = canonical_decomposition(codepoint)
        if decomposition:
            result[codepoint] = decomposition
    return result


def full_nfd(codepoint, decompositions):
    """The complete canonical decomposition of `codepoint`, recursing until
    every scalar is a fixed point."""
    parts = []
    pending = [codepoint]
    while pending:
        current = pending.pop(0)
        decomposition = decompositions.get(current)
        if decomposition:
            pending = list(decomposition) + pending
        else:
            parts.append(current)
    return tuple(parts)


def main():
    decompositions = decomposable()
    fixed_points = set(range(0x110000)) - set(decompositions)
    fixed_points -= {cp for cp in range(0xD800, 0xDFFF + 1)}

    alias_targets = set()
    non_composable: dict[tuple[int, ...], list[int]] = {}
    for codepoint in decompositions:
        nfd = full_nfd(codepoint, decompositions)
        if len(nfd) == 1:
            if nfd[0] in fixed_points:
                alias_targets.add(nfd[0])
        else:
            sequence = "".join(chr(part) for part in nfd)
            if unicodedata.normalize("NFC", sequence) == sequence:
                non_composable.setdefault(nfd, []).append(codepoint)

    header = f"""//
// GENERATED FILE - do not edit by hand.
// Regenerate with: python3 scripts/generate_canonical_spelling_tables.py
//
// Unicode data for the canonical-spelling check of string enum raw values
// (CanonicalSpelling.swift), derived from canonical decompositions only.
// Source: Python {sys.version.split()[0]}, unicodedata (Unicode
// {unicodedata.unidata_version}). See the generator script's docstring for
// what each table means and why it is complete for the check's conditions.
//
// The tables are derived from the Unicode Character Database, which is
// provided under the Unicode License v3 (Unicode-3.0). Its copyright and
// permission notice is in THIRD-PARTY-NOTICES.md at the repository root.
//

"""

    lines = [header]

    lines.append("/// Scalars that another scalar's canonical decomposition produces in full:")
    lines.append("/// a value containing one of them has an alias spelling, so its canonical")
    lines.append("/// equivalence class holds more than one string (for example U+004B \"K\",")
    lines.append("/// whose alias U+212A KELVIN SIGN normalizes to \"K\" under both NFC and NFD).")
    lines.append(f"let canonicalAliasTargets: Set<UInt32> = [")
    targets = sorted(alias_targets)
    for start in range(0, len(targets), 12):
        chunk = targets[start:start + 12]
        lines.append("    " + ", ".join(f"0x{cp:04X}" for cp in chunk) + ",")
    lines.append("]")
    lines.append("")

    lines.append("/// Multi-scalar canonical decompositions that NFC cannot compose back into")
    lines.append("/// a single scalar: a value containing one as a contiguous substring has an")
    lines.append("/// alias spelling, the source scalar (U+0344 decomposes to U+0308 U+0301 and")
    lines.append("/// NFC leaves that pair alone, so the pair's value equals U+0344). Sequences")
    lines.append("/// NFC can compose are absent: a value containing one is not an NFC fixed")
    lines.append("/// point and fails the first condition of the check.")
    lines.append("let nonComposableDecompositions: [[UInt32]] = [")
    sequences = sorted(non_composable)
    for sequence in sequences:
        lines.append("    [" + ", ".join(f"0x{cp:04X}" for cp in sequence) + "],")
    lines.append("]")
    lines.append("")

    with open(OUTPUT, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines))

    print(f"wrote {OUTPUT}: {len(targets)} alias targets, {len(sequences)} non-composable decompositions")


if __name__ == "__main__":
    main()