//
// The canonical-spelling check for string enum raw values (issue #54): a raw
// value is accepted only when it is the one and only spelling of its canonical
// equivalence class, so the synthesized Codable lookup — which compares with
// Swift's canonical-equivalence string equality — can never select the case
// from a wire string the definition file does not list (spec/method-definitions.md
// §8).
//
// Four conditions, each closing one way an equivalence class can hold a second
// spelling of a value that is otherwise in canonical form. All four were
// verified against the toolchain's Foundation: a value passes only when no
// string byte-different from it is Swift-equal to it.
//
// 1. The value is byte-identical to both its NFC and its NFD form, so it is a
//    canonical-decomposition fixed point and NFC has nothing to compose within
//    it. (A precomposed "é" or a decomposed "e" + U+0301 fails here: each is
//    the other's alias spelling.)
// 2. No scalar of the value is a canonical-decomposition target of another
//    scalar (`canonicalAliasTargets`): "K" (U+004B) satisfies condition 1, but
//    U+212A KELVIN SIGN decomposes to "K" and Swift considers "K" equal to
//    "K", so the decoder would accept a wire string the definition file does
//    not list.
// 3. No non-composable multi-scalar canonical decomposition occurs as a
//    contiguous substring (`nonComposableDecompositions`): U+0308 U+0301 is
//    byte-identical to its own NFC and NFD forms, yet U+0344 has exactly that
//    decomposition, so the pair's value equals U+0344. A composable sequence
//    needs no entry: any value containing one is not an NFC fixed point and
//    condition 1 already rejects it.
// 4. No swap of two adjacent scalars yields a different string with the same
//    NFD: canonical ordering reorders combining marks within their segment, so
//    "x" U+0323 U+0302 equals "x" U+0302 U+0323 although both are fixed
//    points. Marks never move across a non-mark anchor, and in a sorted run
//    whose adjacent scalars all share one canonical combining class no
//    permutation is equivalent, so testing adjacent swaps decides this
//    condition exactly.
//
// Conditions 2 and 3 read Unicode data snapshots. Unicode's stability policy
// freezes the canonical decompositions of existing characters, so a snapshot
// can only age by omission (a character added to a later Unicode version
// decomposing onto an existing scalar); regenerate the tables and re-run the
// macro tests after a Unicode version bump.
//

import Foundation

/// Whether `value` is the one and only spelling of its canonical equivalence
/// class, i.e. no string byte-different from `value` is Swift-equal to it.
func isUniquelySpelled(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    // 1. Canonical fixed point: byte-identical to both of its NFC and NFD
    // forms. The comparison is on UTF-8 bytes because `==` itself would call
    // the two canonical forms of one string equal.
    guard Array(value.precomposedStringWithCanonicalMapping.utf8) == bytes,
          Array(value.decomposedStringWithCanonicalMapping.utf8) == bytes else {
        return false
    }
    // 2. No scalar may be the canonical decomposition target of another
    // scalar: that other scalar is an alias spelling Swift-equal to `value`.
    for scalar in value.unicodeScalars where canonicalAliasTargets.contains(scalar.value) {
        return false
    }
    // 3. No non-composable multi-scalar decomposition may occur as a
    // contiguous substring: its source scalar is an alias spelling. `value`
    // is its own NFD (condition 1), so the scalar-sequence containment below
    // is the byte-exact substring test.
    let scalars = value.unicodeScalars.map(\.value)
    for decomposition in nonComposableDecompositions
    where containsSubsequence(scalars, decomposition) {
        return false
    }
    // 4. No adjacent swap may produce a different string with the same NFD.
    let nfdBytes = bytes // `value` is its own NFD after condition 1.
    let swappedScalars = Array(value.unicodeScalars)
    guard swappedScalars.count > 1 else { return true }
    for index in 0..<(swappedScalars.count - 1) where swappedScalars[index] != swappedScalars[index + 1] {
        var candidate = swappedScalars
        candidate.swapAt(index, index + 1)
        let swapped = String(String.UnicodeScalarView(candidate))
        if Array(swapped.decomposedStringWithCanonicalMapping.utf8) == nfdBytes {
            return false
        }
    }
    return true
}

/// Whether `scalarValues` contains `subsequence` as a contiguous run.
private func containsSubsequence(_ scalarValues: [UInt32], _ subsequence: [UInt32]) -> Bool {
    guard !subsequence.isEmpty, subsequence.count <= scalarValues.count else { return false }
    for start in 0...(scalarValues.count - subsequence.count) {
        if Array(scalarValues[start..<start + subsequence.count]) == subsequence {
            return true
        }
    }
    return false
}