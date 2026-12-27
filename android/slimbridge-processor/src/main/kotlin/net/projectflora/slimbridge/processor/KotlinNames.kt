//
// The Kotlin identifier quoting of the generated source: a declaration name
// the source writes escaped — a keyword (``val `in`: String``), or any name
// that only exists in the source escaped with backticks (a declaration may
// carry a space, ``fun `say hello`()``) — is only readable backticked, so
// every generated use of it quotes. The wire values stay bare: quoting is
// for the generated source only, and quoting any identifier is always valid.
//

package net.projectflora.slimbridge.processor

/**
 * [name] as a source identifier, backtick-quoted when Kotlin does not
 * read it bare: a keyword, or any name outside the identifier shape — a
 * declaration may carry a space (``fun `say hello`()``), and the generated
 * call site, locals, named arguments, property accesses, and enum entry
 * references must quote it the same way.
 */
internal fun quote(name: String): String =
    if (name in SOURCE_KEYWORDS || !isPlainIdentifier(name)) "`$name`" else name

/**
 * A dotted qualified name with every segment [quote]d: the module object's
 * declaration name is a segment of the qualified names the generated code
 * writes (the module reference at a call site, a record's decoder type and
 * constructor call, an enum entry's reference), and one segment the source
 * escapes (`` `Demo Module` ``) makes the whole unescaped name invalid
 * Kotlin. Plain names come out unchanged.
 */
internal fun quoteSegments(qualifiedName: String): String =
    qualifiedName.split(".").joinToString(".") { quote(it) }

/**
 * Whether Kotlin reads [name] without backticks: a letter or underscore
 * first, then letters, digits, or underscores — the language's own
 * identifier rule (Unicode letters count). A name outside this shape is
 * escaped in the source, so every generated use of it must quote it.
 */
internal fun isPlainIdentifier(name: String): Boolean =
    name.isNotEmpty() && (name[0].isLetter() || name[0] == '_') &&
        name.all { it.isLetterOrDigit() || it == '_' }

/**
 * The Kotlin keywords a generated identifier must not use bare: the hard
 * keywords and the reserved `typeof`. Soft keywords (`value`, `get`, `init`,
 * …) are identifiers in every position the generated code writes them in (a
 * function-body local, a named argument, a member access, an enum entry
 * reference), so they stay bare — quoting them would only add noise to common
 * names like `value`.
 */
private val SOURCE_KEYWORDS = setOf(
    "as", "break", "class", "continue", "do", "else", "false", "for", "fun",
    "if", "in", "interface", "is", "null", "object", "package", "return",
    "super", "this", "throw", "true", "try", "typealias", "typeof", "val",
    "var", "when", "while",
)