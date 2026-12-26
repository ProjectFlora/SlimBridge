//
// The name rules of spec/protocol.md section 8, which the runtime enforces
// (the slimbridge library's ProtocolRules). The processor checks the same
// rules at compile time, so an invalid module or member name is a build error
// rather than a runtime BridgeRegistrationException. The processor does not
// depend on the library, so the rules live here too; they must stay in step
// with ProtocolRules.
//

package net.projectflora.slimbridge.processor

internal object NameRules {
    /** The longest method or event name (spec section 8). */
    const val MAX_NAME_LENGTH = 128

    /** The module reserved for the protocol itself (spec section 8). */
    const val RESERVED_MODULE = "slimbridge"

    /**
     * Whether [name] is one name segment: lowerCamelCase, `^[a-z][a-zA-Z0-9]*$`
     * — a lowercase first letter, then letters and digits.
     */
    fun isSegment(name: String): Boolean {
        if (name.isEmpty() || name[0] !in 'a'..'z') return false
        return name.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }
    }

    /**
     * Whether [name] is a valid module name: one [isSegment], and not the
     * reserved `slimbridge` module.
     */
    fun isModuleName(name: String): Boolean = isSegment(name) && name != RESERVED_MODULE

    /**
     * Whether [name] is a valid full method or event name: two or more
     * [isSegment]s joined by dots, at most [MAX_NAME_LENGTH] characters.
     */
    fun isFullName(name: String): Boolean {
        if (name.length > MAX_NAME_LENGTH) return false
        val segments = name.split('.')
        return segments.size >= 2 && segments.all { isSegment(it) }
    }

    /** The `module.member` full name, for checking and reporting. */
    fun fullName(module: String, member: String): String = "$module.$member"
}