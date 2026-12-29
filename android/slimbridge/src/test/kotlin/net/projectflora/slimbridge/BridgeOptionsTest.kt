package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** The defaults, the validation, and the extensible shape of [Bridge.Options] (#323). */
class BridgeOptionsTest {
    @Test
    fun anOptionThatIsNotSetKeepsItsDefault() {
        val options = Bridge.Options.Builder().build()
        assertEquals(1_048_576, options.maxMessageSize)
        assertTrue(options.injectsShim)
        assertNull(options.onDiagnostic)
    }

    @Test
    fun setsEveryOption() {
        val onDiagnostic: (Diagnostic) -> Unit = {}
        val options = Bridge.Options.Builder()
            .setMaxMessageSize(2_097_152)
            .setInjectsShim(false)
            .setOnDiagnostic(onDiagnostic)
            .build()
        assertEquals(2_097_152, options.maxMessageSize)
        assertFalse(options.injectsShim)
        assertSame(onDiagnostic, options.onDiagnostic)
    }

    @Test
    fun refusesAMaxMessageSizeUnderTheMinimum() {
        val builder = Bridge.Options.Builder()
        for (size in listOf(1_048_575, 0, -1)) {
            assertThrows(IllegalArgumentException::class.java) { builder.setMaxMessageSize(size) }
        }
        // A refused size changes nothing, and the minimum itself is allowed.
        assertEquals(1_048_576, builder.build().maxMessageSize)
        assertEquals(1_048_576, builder.setMaxMessageSize(1_048_576).build().maxMessageSize)
    }

    @Test
    fun builtOptionsDoNotChangeWithTheBuilder() {
        val builder = Bridge.Options.Builder()
        val first = builder.build()
        val second = builder.setInjectsShim(false).build()
        assertTrue(first.injectsShim)
        assertFalse(second.injectsShim)
    }

    /** A public constructor would change its JVM signature with every new option. */
    @Test
    fun hasNoPublicConstructorThatANewOptionWouldChange() {
        assertEquals(emptyList<Any>(), Bridge.Options::class.java.constructors.filterNot { it.isSynthetic })
        assertEquals(listOf(0), Bridge.Options.Builder::class.java.constructors.map { it.parameterCount })
    }
}
