//
// The processor's golden test (#55, plan approach 8): kctfork runs the real
// provider over one rich module — records, string and integer enums, arrays,
// maps, optional and nullable members, recursion, void and no-param methods,
// events with and without a payload — and the generated registration source
// and definition file are compared against golden files. kctfork compiles the
// generated code as part of the compilation, so the golden test also proves
// the generated code compiles.
//
// The harness details (configureKsp, the ExperimentalCompilerApi opt-in, the
// kspSourcesDir layout) were verified by the probe recorded in the plan.
//

package net.projectflora.slimbridge.processor

import com.tschuchort.compiletesting.KotlinCompilation
import com.tschuchort.compiletesting.SourceFile
import com.tschuchort.compiletesting.configureKsp
import com.tschuchort.compiletesting.kspSourcesDir
import com.tschuchort.compiletesting.symbolProcessorProviders
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Compiles [sourceTexts] with the real provider and the library stubs on the classpath. */
internal object ProcessorCompilation {
    fun compile(vararg sourceTexts: String): KotlinCompilation {
        val stubs = SourceFile.kotlin(
            "stubs.kt",
            ProcessorCompilation::class.java.getResourceAsStream("/stubs/slimbridge.kt")!!
                .bufferedReader().use { it.readText() },
        )
        val named = sourceTexts.mapIndexed { index, source -> SourceFile.kotlin("source$index.kt", source) }
        return KotlinCompilation().apply {
            sources = listOf(stubs) + named
            configureKsp {
                symbolProcessorProviders.addAll(listOf(SlimBridgeProcessorProvider()))
            }
        }
    }
}

/** The rich module of the golden test: one of everything the format describes. */
internal val RICH_MODULE = """
    package demo

    import net.projectflora.slimbridge.SlimBridgeEnumIntValue
    import net.projectflora.slimbridge.SlimBridgeEnumValue
    import net.projectflora.slimbridge.SlimBridgeEvent
    import net.projectflora.slimbridge.SlimBridgeMethod
    import net.projectflora.slimbridge.SlimBridgeModule

    @SlimBridgeModule("demo")
    object DemoModule {
        data class Reading(val value: Double, val unit: Unit, val scale: Int = 1)
        data class Node(val id: Int, val next: Node? = null)
        data class Box(val tags: List<String> = emptyList(), val meta: Map<String, Int> = emptyMap(), val node: Node? = null)

        enum class Unit {
            @SlimBridgeEnumValue("celsius") CELSIUS,
            @SlimBridgeEnumValue("fahrenheit") FAHRENHEIT,
        }

        enum class Grade {
            @SlimBridgeEnumIntValue(0) LOW,
            @SlimBridgeEnumIntValue(1) HIGH,
        }

        @SlimBridgeMethod
        fun describe(params: Reading): String = "describe"

        @SlimBridgeMethod("everything")
        fun everything(params: Box): Grade = Grade.LOW

        @SlimBridgeMethod
        fun ping() {}

        @SlimBridgeMethod
        fun status(): Int = 200

        @SlimBridgeMethod
        fun add(params: Map<String, Long>): Long = 0L

        @SlimBridgeEvent("calibrationFailed")
        fun calibrationFailed() {}

        @SlimBridgeEvent("tick")
        fun tick(payload: Grade) {}
    }
""".trimIndent()

class ProcessorTest {
    @Test
    fun generatesTheRegistrationSourceAndDefinitionOfARichModule() {
        val compilation = ProcessorCompilation.compile(RICH_MODULE)
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)

        val generated = File(compilation.kspSourcesDir, "kotlin/demo/DemoModuleSlimbridge.kt")
        assertTrue("generated source missing: $generated", generated.isFile)
        assertGolden("generated/DemoModuleSlimbridge.kt", generated.readText())

        val definition = File(compilation.kspSourcesDir, "resources/slimbridge/demo.json")
        assertTrue("definition file missing: $definition", definition.isFile)
        assertGolden("golden/demo.json", definition.readText())
    }

    private fun assertGolden(resource: String, actual: String) {
        val stream = javaClass.getResourceAsStream("/$resource")
        if (stream == null) {
            // No golden yet: dump what the processor produced for review, and
            // move it to src/test/resources/<resource> once it reads right.
            val dump = File("build/dump").also { it.mkdirs() }
            File(dump, resource.replace('/', '_')).writeText(actual)
            error("no golden for $resource; the produced file is in build/dump/")
        }
        val expected = stream.bufferedReader().use { it.readText() }
        if (actual != expected) {
            println("ACTUAL ($resource):")
            println(actual)
            println("EXPECTED ($resource):")
            println(expected)
        }
        assertEquals(expected, actual)
    }
}