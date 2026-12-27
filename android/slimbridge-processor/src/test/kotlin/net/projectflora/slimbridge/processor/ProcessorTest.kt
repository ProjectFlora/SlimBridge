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
        fun computeEverything(params: Box): Grade = Grade.LOW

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

    @Test
    fun compilesAMapOnlyModuleWithEveryHelperItCalls() {
        // A module whose only method takes a map: the generated code calls
        // childPath (the member paths), asString (the values), and
        // invalidParams (reached through asString). Every helper the calls
        // reach must be emitted — kctfork compiles the generated code, so a
        // missing helper fails this test.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("maponly")
            object MapOnlyModule {
                @SlimBridgeMethod
                fun echo(params: Map<String, String>): String = params.values.joinToString()
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/MapOnlyModuleSlimbridge.kt").readText()
        assertTrue(generated.contains("internal fun childPath"))
        assertTrue(generated.contains("internal fun invalidParams"))
        assertTrue(generated.contains("internal fun asString"))
    }

    @Test
    fun escapesControlCharactersInEnumWireValues() {
        // The annotation values carry real control characters (the source's
        // \n and \t escapes): the definition file escapes them as JSON, and
        // the generated Kotlin literals must escape them as Kotlin, or the
        // generated source does not compile.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEnumValue
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("escaped")
            object EscapedModule {
                enum class Line {
                    @SlimBridgeEnumValue("line\nfeed") NEWLINE,
                    @SlimBridgeEnumValue("tab\there") TAB,
                }

                data class P(val line: Line)

                @SlimBridgeMethod
                fun f(params: P): String = params.line.name
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/EscapedModuleSlimbridge.kt").readText()
        assertTrue("newline not escaped for Kotlin:\n$generated", generated.contains("\"line\\nfeed\""))
        assertTrue("tab not escaped for Kotlin:\n$generated", generated.contains("\"tab\\there\""))
        val definition = File(compilation.kspSourcesDir, "resources/slimbridge/escaped.json").readText()
        assertTrue("newline not escaped as JSON: $definition", definition.contains("\"line\\nfeed\""))
    }

    @Test
    fun quotesKotlinKeywordsUsedAsIdentifiers() {
        // A record property, an enum entry, and their wire keys may carry a
        // keyword's name (valid Kotlin with backticks, valid lowerCamelCase
        // wire segments). The generated named arguments, property accesses,
        // and enum entry references must quote them — the decoder's locals
        // carry the generated _arg name instead, which is never a keyword;
        // the wire values stay bare.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEnumValue
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("quoted")
            object QuotedModule {
                enum class Keyword {
                    @SlimBridgeEnumValue("in") `in`,
                }

                data class P(val `in`: String, val `is`: Int, val kw: Keyword)

                @SlimBridgeMethod
                fun f(params: P): String = params.`in`
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/QuotedModuleSlimbridge.kt").readText()
        assertTrue("local not quoted:\n$generated", generated.contains("val _argIn: kotlin.String"))
        assertTrue("named argument not quoted:\n$generated", generated.contains("`in` = _argIn"))
        assertTrue("property access not quoted:\n$generated", generated.contains("_value.`in`"))
        assertTrue("enum entry not quoted:\n$generated", generated.contains("Keyword.`in`"))
        assertTrue("wire value quoted:\n$generated", generated.contains("\"in\" to (JsonString(_value.`in`))"))
    }

    @Test
    fun quotesAKeywordDeclarationNameAtTheCallSite() {
        // The generated handler calls the Kotlin declaration, which may carry
        // a keyword's name (backticked in the source) while the wire name
        // differs ("ping" here); the call site must quote it, or the
        // generated source does not compile. kctfork compiles the generated
        // code, so this fixture proves the quoting.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("keywordcall")
            object KeywordCallModule {
                @SlimBridgeMethod("ping")
                fun `when`(): String = "pong"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/KeywordCallModuleSlimbridge.kt").readText()
        assertTrue("call not quoted:\n$generated", generated.contains("KeywordCallModule.`when`()"))
    }

    @Test
    fun quotesAnEscapedDeclarationNameAtTheCallSite() {
        // A declaration escaped in the source with backticks is not a keyword:
        // a name with a space ("say hello" here) is only readable escaped, and
        // the keyword-only quoting left the call site invalid. The wire name
        // differs ("ping"). kctfork compiles the generated code, so this
        // fixture proves the call site quotes it.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("escapedcall")
            object EscapedCallModule {
                @SlimBridgeMethod("ping")
                fun `say hello`(): String = "pong"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/EscapedCallModuleSlimbridge.kt").readText()
        assertTrue("call not quoted:\n$generated", generated.contains("EscapedCallModule.`say hello`()"))
    }

    @Test
    fun quotesAnEscapedModuleNameEverywhere() {
        // The review's case (Orca Bot, 5063491797): a module object whose
        // declaration name only exists escaped (a space here) while the wire
        // name stays plain. The generated object name, the call site's module
        // reference, and the qualified names of the types nested in the module
        // object all carry that segment, so every generated use of them quotes
        // it. kctfork compiles the generated code, so this fixture proves it.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEnumValue
            import net.projectflora.slimbridge.SlimBridgeEvent
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("demo")
            object `Demo Module` {
                data class Greeting(val message: String)

                enum class Grade {
                    @SlimBridgeEnumValue("low") LOW,
                }

                @SlimBridgeMethod
                fun greet(params: Greeting): String = params.message

                @SlimBridgeMethod("rate")
                fun rate(): Grade = Grade.LOW

                @SlimBridgeEvent("done")
                fun done(payload: Greeting) {}
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/Demo ModuleSlimbridge.kt").readText()
        assertTrue("object name not quoted:\n$generated", generated.contains("object `Demo ModuleSlimbridge` {"))
        assertTrue("call site not quoted:\n$generated", generated.contains("demo.`Demo Module`.greet(decodeGreeting(params, \"\"))"))
        assertTrue("decoder type not quoted:\n$generated", generated.contains("): demo.`Demo Module`.Greeting {"))
        assertTrue("constructor call not quoted:\n$generated", generated.contains("return demo.`Demo Module`.Greeting(message = _argMessage)"))
        assertTrue("enum reference not quoted:\n$generated", generated.contains("demo.`Demo Module`.Grade.LOW"))
        assertTrue("emit parameter not quoted:\n$generated", generated.contains("data: demo.`Demo Module`.Greeting"))
    }

    @Test
    fun quotesEscapedPackageSegments() {
        // The review's case (Orca Bot, 5065244312): a package segment the
        // source escapes with backticks (a keyword here) arrives from KSP
        // without them, and an unquoted keyword segment makes the generated
        // package declaration invalid. kctfork compiles the generated code,
        // so this fixture proves the quoting.
        val compilation = ProcessorCompilation.compile(
            """
            package demo.`when`

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("keywordpackage")
            object KeywordPackageModule {
                @SlimBridgeMethod("ping")
                fun ping(): String = "pong"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/when/KeywordPackageModuleSlimbridge.kt").readText()
        assertTrue("package not quoted:\n$generated", generated.contains("package demo.`when`"))
    }

    @Test
    fun keepsAnInternalPayloadOutOfAPublicSignature() {
        // The review's case (Orca Bot, 5064004328): an internal payload type
        // in a public module object, directly and nested in a type argument.
        // The generated emit helper names the payload in its signature, so it
        // takes the narrower of the object's and the payload's visibility:
        // a public helper exposing an internal type does not compile.
        // kctfork compiles the generated code, so this fixture proves it.
        // The container case (Orca Bot review 6519093728): a public payload
        // inside an internal object is internal too, through its enclosing
        // declaration.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEvent
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("vismod")
            object VisibilityModule {
                internal data class Payload(val value: Int)

                internal object Container {
                    data class PublicPayload(val value: Int)
                }

                @SlimBridgeEvent internal fun changed(data: Payload) {}

                @SlimBridgeEvent internal fun changedAll(data: List<Payload>) {}

                @SlimBridgeEvent internal fun inContainer(data: Container.PublicPayload) {}
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/VisibilityModuleSlimbridge.kt").readText()
        assertTrue("direct payload emit not internal:\n$generated", generated.contains("internal fun emitChanged"))
        assertTrue("nested payload emit not internal:\n$generated", generated.contains("internal fun emitChangedAll"))
        assertTrue(
            "container payload emit not internal:\n$generated",
            generated.contains("internal fun emitInContainer"),
        )
        assertTrue("public emit helper exposed the internal payload:\n$generated", !generated.contains("public fun emit"))
    }

    @Test
    fun compilesARecordAtTheOptionalMemberLimit() {
        // TypeResolver.MAX_OPTIONAL_MEMBERS (8) optional members: the
        // generated decoder answers every subset (255 constructor branches)
        // and still compiles into one method.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("capped")
            object CappedModule {
                data class P(val required: Int, val opt1: Int = 1, val opt2: Int = 2, val opt3: Int = 3, val opt4: Int = 4, val opt5: Int = 5, val opt6: Int = 6, val opt7: Int = 7, val opt8: Int = 8)

                @SlimBridgeMethod
                fun f(params: P): Int = params.required
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
    }

    @Test
    fun compilesWhenTheAppPackageDeclaresAMathClass() {
        // The review's case (Orca Bot, 5065596384): the generated file lives
        // in the app's package, so a class named Math declared there takes
        // precedence over java.lang.Math for an unqualified reference, and
        // the integer helpers' floor check failed to compile. The helpers
        // call the qualified kotlin.math.floor instead. The Int, Long, and
        // integer-enum members reach both helpers (asInteger and asLong).
        // kctfork compiles the generated code, so a regression fails here.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEnumIntValue
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            class Math

            @SlimBridgeModule("mathshadow")
            object MathShadowModule {
                enum class Grade {
                    @SlimBridgeEnumIntValue(0) LOW,
                }

                data class P(val count: Int, val rate: Long, val grade: Grade)

                @SlimBridgeMethod
                fun f(params: P): Int = params.count
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/MathShadowModuleSlimbridge.kt").readText()
        assertTrue("floor call not qualified:\n$generated", generated.contains("kotlin.math.floor(result)"))
    }

    @Test
    fun isolatesDecodedLocalsFromPackageNames() {
        // The review's case (Orca Bot, 5065596395): a record property named
        // like the package root made the decoder's local shadow the package
        // segment of the generated constructor call (demo.Type(demo = demo)
        // resolved the leading demo to the local), so the generated file did
        // not compile. The decoder's locals carry the generated _arg prefix;
        // the JSON keys and the named constructor arguments keep the
        // property's own name. kctfork compiles the generated code, so this
        // fixture proves it.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("localshadow")
            object LocalShadowModule {
                data class Args(val demo: Int, val opt: String = "x")

                @SlimBridgeMethod
                fun f(params: Args): Int = params.demo
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/LocalShadowModuleSlimbridge.kt").readText()
        assertTrue("required local not prefixed:\n$generated", generated.contains("val _argDemo: kotlin.Int"))
        assertTrue("optional local not prefixed:\n$generated", generated.contains("val _argOpt: kotlin.String?"))
        assertTrue("named argument lost the property name:\n$generated", generated.contains("demo.LocalShadowModule.Args(demo = _argDemo, opt = _argOpt!!)"))
        assertTrue("fallback branch not prefixed:\n$generated", generated.contains("demo.LocalShadowModule.Args(demo = _argDemo)"))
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