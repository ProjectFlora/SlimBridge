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
import org.junit.Assert.assertFalse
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
    fun acceptsASecondaryConstructorTheDecoderCallsCannotSelect() {
        // The review's case (Orca Bot, 5068228512) from the other side: a
        // secondary constructor whose parameter matches no member name cannot
        // apply to the named-argument calls the decoder emits, so the record
        // is accepted. kctfork compiles the generated code, and the decoder
        // still calls the primary constructor by named arguments.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("secondary")
            object SecondaryModule {
                data class P(val a: Int, val b: String = "x") {
                    constructor(other: P) : this(other.a, other.b)
                }

                @SlimBridgeMethod
                fun f(params: P): String = params.b
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/SecondaryModuleSlimbridge.kt").readText()
        assertTrue("the decoder no longer calls the constructor by named arguments:\n$generated", generated.contains("a = _argA"))
    }

    @Test
    fun acceptsASecondaryConstructorWhoseParameterTypeCannotTakeTheArguments() {
        // The review's case (Orca Bot, 6524028098, comment 5068717965): a
        // secondary constructor sharing the required member's name but with
        // a type the generated argument cannot flow into (a String argument
        // into an Int parameter). The constructor is inapplicable to every
        // call the decoder emits — Kotlin 2.2.10 selects the primary
        // constructor — so the record is accepted. kctfork compiles the
        // generated code, and the decoder still calls the primary
        // constructor by named arguments.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("incompatible")
            object IncompatibleModule {
                data class Args(val key: String, val value: String = "primary") {
                    constructor(key: Int) : this(key.toString(), "secondary")
                }

                @SlimBridgeMethod
                fun f(params: Args): String = params.value
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/IncompatibleModuleSlimbridge.kt").readText()
        assertTrue("the decoder no longer calls the constructor by named arguments:\n$generated", generated.contains("key = _argKey"))
    }

    @Test
    fun acceptsASecondaryConstructorThatNeedsAnIncompatibleOptionalMember() {
        // The counterpart of the omitted optional argument (Orca Bot,
        // 5068968658): the constructor's Int parameter has no default, so a
        // call that omits the member cannot select it, and a call that
        // supplies the member passes a String. No emitted call applies.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("needed")
            object NeededModule {
                data class Args(val key: String, val value: String = "primary") {
                    constructor(key: String, value: Int) : this(key, "secondary:" + value)
                }

                @SlimBridgeMethod
                fun f(params: Args): String = params.value
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
    }

    @Test
    fun acceptsASecondaryConstructorThatCannotTakeANullableMemberArgument() {
        // The nullability side of the refinement: the decoder's argument for
        // a nullable member keeps its nullability (a present optional member
        // arrives as itself, never `!!`), so it never flows into the
        // constructor's non-null String parameter, and the compiler cannot
        // select the constructor for any emitted call. The constructor's
        // second parameter keeps its JVM signature apart from the primary
        // constructor's (String and String? erase the same).
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("nullable")
            object NullableModule {
                data class P(val v: String? = null) {
                    constructor(v: String, extra: Int = 0) : this(v as String?)
                }

                @SlimBridgeMethod
                fun f(params: P): String = params.v ?: "none"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/NullableModuleSlimbridge.kt").readText()
        assertTrue("the decoder no longer calls the constructor by named arguments:\n$generated", generated.contains("return _NullableModuleSlimbridge_T1(v = _argV)"))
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
        // The enum entry reference goes through an import alias; the entry
        // name is still quoted after it.
        assertTrue("enum entry not quoted:\n$generated", generated.contains("_sbT1.`in`"))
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
        // The module reference goes through an import alias; the call site
        // still quotes the escaped declaration name after it.
        assertTrue("call not quoted:\n$generated", generated.contains("_sbT0.`when`()"))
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
        // The module reference goes through an import alias; the call site
        // still quotes the escaped declaration name after it.
        assertTrue("call not quoted:\n$generated", generated.contains("_sbT0.`say hello`()"))
    }

    @Test
    fun quotesAnEscapedModuleNameEverywhere() {
        // The review's case (Orca Bot, 5063491797): a module object whose
        // declaration name only exists escaped (a space here) while the wire
        // name stays plain. The generated object name, the generated aliases
        // (import aliases and the record typealias) of the module reference
        // and of the types nested in the module object, and the qualified
        // names in type positions all carry that segment, so every generated
        // use of them quotes it. kctfork compiles the generated code, so
        // this fixture proves it.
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
        // The escaped module segment is quoted in the import aliases and the
        // record typealias, which carry the expression-position references,
        // and in the type positions, which keep the qualified name.
        assertTrue("module import not quoted:\n$generated", generated.contains("import demo.`Demo Module` as _sbT0"))
        assertTrue("record typealias not quoted:\n$generated", generated.contains("private typealias `_Demo ModuleSlimbridge_T2` = demo.`Demo Module`.Greeting"))
        assertTrue("call site not aliased:\n$generated", generated.contains("_sbT0.greet(decodeGreeting(params, \"\"))"))
        assertTrue("decoder type not quoted:\n$generated", generated.contains("): demo.`Demo Module`.Greeting {"))
        assertTrue("constructor call not aliased:\n$generated", generated.contains("return `_Demo ModuleSlimbridge_T2`(message = _argMessage)"))
        assertTrue("enum reference not aliased:\n$generated", generated.contains("_sbT1.LOW"))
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
        // The follow-up (Orca Bot, 6521163418): a same-package Int or Long
        // class shadows the bare type and bound references in the helpers'
        // signatures, so the record must spell kotlin.Int/kotlin.Long (as a
        // real app would when it shadows them) and the helpers qualify the
        // type and the range bounds. kctfork compiles the generated code, so
        // a regression fails here.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEnumIntValue
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            class Math
            class Int
            class Long

            @SlimBridgeModule("mathshadow")
            object MathShadowModule {
                enum class Grade {
                    @SlimBridgeEnumIntValue(0) LOW,
                }

                data class P(val count: kotlin.Int, val rate: kotlin.Long, val grade: Grade)

                @SlimBridgeMethod
                fun f(params: P): kotlin.Int = params.count
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/MathShadowModuleSlimbridge.kt").readText()
        assertTrue("floor call not qualified:\n$generated", generated.contains("kotlin.math.floor(result)"))
        assertTrue("Int helper return type not qualified:\n$generated", generated.contains("asInteger(value: JsonValue, path: kotlin.String): kotlin.Int"))
        assertTrue("Long helper return type not qualified:\n$generated", generated.contains("asLong(value: JsonValue, path: kotlin.String): kotlin.Long"))
        assertTrue("Int bounds not qualified:\n$generated", generated.contains("kotlin.Int.MIN_VALUE.toDouble()") && generated.contains("kotlin.Int.MAX_VALUE.toDouble()"))
        assertTrue("Long bounds not qualified:\n$generated", generated.contains("kotlin.Long.MAX_VALUE.toDouble()") && generated.contains("kotlin.Long.MIN_VALUE.toDouble()"))
    }

    @Test
    fun compilesWhenTheAppPackageDeclaresAStringClass() {
        // The review's case (Orca Bot, 5067210781): the generated file shares
        // the app's package, so a class named String declared there takes
        // precedence over kotlin.String for the bare type references in the
        // generated signatures — the methods map expected the package's
        // String while the method-name literals are kotlin.Strings, and the
        // register/unregister function references and the codec signatures
        // broke the same way. The generator's standard-library type references
        // are qualified now (kotlin.String, kotlin.Boolean, kotlin.Double,
        // kotlin.collections.Map). The record and the methods spell
        // kotlin.String like the Math fixture spells kotlin.Int. kctfork
        // compiles the generated code, so a regression fails here.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeEvent
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            class String

            @SlimBridgeModule("stringshadow")
            object StringShadowModule {
                data class P(
                    val name: kotlin.String,
                    val flag: Boolean,
                    val ratio: Double,
                    val tags: List<kotlin.String> = emptyList(),
                )

                @SlimBridgeMethod
                fun f(params: P): kotlin.String = params.name

                @SlimBridgeMethod("echo")
                fun echo(params: Map<kotlin.String, kotlin.String>): kotlin.String = params.values.joinToString()

                @SlimBridgeMethod("group")
                fun group(params: P): Map<kotlin.String, kotlin.String> = emptyMap()

                @SlimBridgeMethod("ping")
                fun ping(): kotlin.String = "pong"

                @SlimBridgeEvent("note")
                fun note(payload: kotlin.String) {}
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/StringShadowModuleSlimbridge.kt").readText()
        assertTrue("methods map not qualified:\n$generated", generated.contains("internal val methods: kotlin.collections.Map<kotlin.String, suspend (JsonObject) -> JsonValue>"))
        assertTrue("linkedMapOf not qualified:\n$generated", generated.contains("linkedMapOf<kotlin.String, suspend (JsonObject) -> JsonValue>("))
        assertTrue("register parameter not qualified:\n$generated", generated.contains("register: (kotlin.String, suspend (JsonObject) -> JsonValue) -> kotlin.Unit"))
        assertTrue("unregister parameter not qualified:\n$generated", generated.contains("unregister: (kotlin.String) -> kotlin.Boolean"))
        assertTrue("installed list not qualified:\n$generated", generated.contains("mutableListOf<kotlin.String>()"))
        assertTrue("decoder path not qualified:\n$generated", generated.contains("decodeP(_source: JsonValue, _path: kotlin.String)"))
        assertTrue("asString not qualified:\n$generated", generated.contains("internal fun asString(value: JsonValue, path: kotlin.String): kotlin.String"))
        assertTrue("asBoolean not qualified:\n$generated", generated.contains("internal fun asBoolean(value: JsonValue, path: kotlin.String): kotlin.Boolean"))
        assertTrue("asDouble not qualified:\n$generated", generated.contains("internal fun asDouble(value: JsonValue, path: kotlin.String): kotlin.Double"))
        assertTrue("childPath not qualified:\n$generated", generated.contains("internal fun childPath(path: kotlin.String, name: kotlin.String): kotlin.String"))
        assertTrue("buildMap not qualified:\n$generated", generated.contains("buildMap<kotlin.String, JsonValue>"))
    }

    @Test
    fun compilesWhenTheAppPackageDeclaresAUnitClass() {
        // The review's case (Orca Bot, 5067730949): the generated file shares
        // the app's package, so a class named Unit declared there takes
        // precedence over kotlin.Unit for the bare return type of the
        // register callback in the install signature. Bridge.register returns
        // kotlin.Unit, so Kotlin rejected the callable reference and the app
        // failed to compile. The generated signature qualifies Unit now
        // (kotlin.Unit), like the other standard-library types of the
        // String fixture. kctfork compiles the generated code, so a
        // regression fails here.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            class Unit

            @SlimBridgeModule("unitshadow")
            object UnitShadowModule {
                @SlimBridgeMethod("ping")
                fun ping(): kotlin.String = "pong"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/UnitShadowModuleSlimbridge.kt").readText()
        assertTrue("register callback return not qualified:\n$generated", generated.contains("register: (kotlin.String, suspend (JsonObject) -> JsonValue) -> kotlin.Unit"))
    }

    @Test
    fun isolatesDecodedLocalsFromPackageNames() {
        // The review's case (Orca Bot, 5065596395): a record property named
        // like the package root made the decoder's local shadow the package
        // segment of the generated constructor call (demo.Type(demo = demo)
        // resolved the leading demo to the local), so the generated file did
        // not compile. The decoder's locals carry the generated _arg prefix;
        // the JSON keys and the named constructor arguments keep the
        // property's own name. The follow-up (Orca Bot, 6521163418): the
        // constructor calls go through a generated alias, so
        // they carry no package segment to shadow at all — the _arg prefix
        // alone could not cover a package named like a generated local.
        // The alias is a file-level private typealias (see
        // constructsTheRecordWhenAPackageFunctionSharesItsName for why the
        // record reference is type-only).
        // kctfork compiles the generated code, so this fixture proves it.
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
        assertTrue("constructor call not aliased:\n$generated", generated.contains("private typealias _LocalShadowModuleSlimbridge_T1 = demo.LocalShadowModule.Args"))
        assertTrue("named argument lost the property name:\n$generated", generated.contains("_LocalShadowModuleSlimbridge_T1(demo = _argDemo, opt = _argOpt!!)"))
        assertTrue("fallback branch not prefixed:\n$generated", generated.contains("_LocalShadowModuleSlimbridge_T1(demo = _argDemo)"))
    }

    @Test
    fun constructsTheRecordWhenAPackageFunctionSharesItsName() {
        // The review's case (Orca Bot, 6524028098, comment 5068717959): a
        // top-level record beside a same-named top-level function of its
        // package. An import alias carried every declaration of the name
        // under the alias, so the decoder's no-arg constructor call could
        // resolve to the function, and the handler received "factory" where
        // the constructor's documented default is "declared". The generated
        // file constructs through a file-level private typealias, which is
        // type-only and can never alias the function. kctfork compiles the
        // generated code; the parity fixture proves the handler's answer.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("factory")
            object FactoryModule {
                @SlimBridgeMethod
                fun f(params: Labeled): String = params.label
            }

            data class Labeled(val label: String = "declared")

            fun Labeled(): Labeled = Labeled("factory")
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/FactoryModuleSlimbridge.kt").readText()
        assertTrue("record not aliased by a typealias:\n$generated", generated.contains("private typealias _FactoryModuleSlimbridge_T1 = demo.Labeled"))
        assertFalse("record imported under an alias:\n$generated", generated.contains("import demo.Labeled as"))
        assertTrue("no-arg constructor call not through the alias:\n$generated", generated.contains("return _FactoryModuleSlimbridge_T1()"))
    }

    @Test
    fun compilesTwoModulesOfOnePackage() {
        // The review's case (Orca Bot, 5068968655): a private typealias is
        // still a declaration of its package, so two generated files that
        // both declared _sbT1 did not compile together. The alias carries
        // the generated object's name, which is unique in the package.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("first")
            object FirstModule {
                data class FirstArgs(val x: Int)

                @SlimBridgeMethod
                fun f(params: FirstArgs): Int = params.x
            }

            @SlimBridgeModule("second")
            object SecondModule {
                data class SecondArgs(val y: String)

                @SlimBridgeMethod
                fun f(params: SecondArgs): String = params.y
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val directory = File(compilation.kspSourcesDir, "kotlin/demo")
        val first = File(directory, "FirstModuleSlimbridge.kt").readText()
        val second = File(directory, "SecondModuleSlimbridge.kt").readText()
        assertTrue("alias not unique:\n$first", first.contains("private typealias _FirstModuleSlimbridge_T1 = "))
        assertTrue("alias not unique:\n$second", second.contains("private typealias _SecondModuleSlimbridge_T1 = "))
    }

    @Test
    fun generatedAliasesStepAroundTheNamesOfThePackage() {
        // The other half of the review's case (Orca Bot, 5068968655): the
        // app's package declares the alias names itself. A class or a
        // typealias is a redeclaration; a function competes with the
        // constructor call, and a property with an import alias used as a
        // qualifier. The app's declarations live in another source file.
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("taken")
            object TakenModule {
                data class Args(val x: Int)

                @SlimBridgeMethod
                fun f(params: Args): Int = params.x
            }
            """.trimIndent(),
            """
            package demo

            val _sbT0: String = "app"

            class _TakenModuleSlimbridge_T2

            typealias _TakenModuleSlimbridge_T3 = String

            fun _TakenModuleSlimbridge_T4(x: Int): Int = x
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
        val generated = File(compilation.kspSourcesDir, "kotlin/demo/TakenModuleSlimbridge.kt").readText()
        assertTrue("import alias takes an app name:\n$generated", generated.contains("import demo.TakenModule as _sbT1"))
        assertTrue(
            "typealias takes an app name:\n$generated",
            generated.contains("private typealias _TakenModuleSlimbridge_T5 = demo.TakenModule.Args"),
        )
    }

    @Test
    fun compilesWhenThePackageRootIsADecoderLocalName() {
        // The review's case (Orca Bot, 6521163418): package _argDemo with a
        // record property demo made the decoder's local _argDemo shadow the
        // package segment of the generated constructor call, so the compiler
        // failed to resolve the Api segment. The constructor calls go through
        // generated aliases now (a file-level private typealias for the
        // record), which carry no package segment to shadow.
        // kctfork compiles the generated code, so this fixture proves it.
        val compilation = ProcessorCompilation.compile(
            """
            package _argDemo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("argshadow")
            object Api {
                data class Args(val demo: Int)

                @SlimBridgeMethod
                fun f(params: Args): Int = params.demo
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
    }

    @Test
    fun compilesWhenThePackageRootIsTheHandlerParameterName() {
        // The review's case (Orca Bot, 6521163418): a module in package
        // params made the handler call resolve its leading params segment to
        // the handler's JsonObject parameter. The module reference goes
        // through an import alias now. kctfork compiles the generated code.
        val compilation = ProcessorCompilation.compile(
            """
            package params

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("paramshadow")
            object ShadowModule {
                data class P(val x: Int)

                @SlimBridgeMethod
                fun f(params: P): Int = params.x
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
    }

    @Test
    fun compilesWhenThePackageRootIsAnEnumDecoderLocalName() {
        // The review's case (Orca Bot, 6521163418): a string enum in package
        // _text made the decoder's _text local shadow the package segment of
        // the entry references. The entry references go through an import
        // alias now. kctfork compiles the generated code.
        val compilation = ProcessorCompilation.compile(
            """
            package _text

            import net.projectflora.slimbridge.SlimBridgeEnumValue
            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("textshadow")
            object ShadowModule {
                enum class Kind {
                    @SlimBridgeEnumValue("a") A,
                }

                data class P(val kind: Kind)

                @SlimBridgeMethod
                fun f(params: P): String = params.kind.name
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
    }

    @Test
    fun compilesAWideRecordWithinTheDecoderBound() {
        // The review's case (Orca Bot, 6521163418): the decoder-argument
        // bound rejects records whose decoder would not fit one JVM method,
        // but a wide record within the bound must still generate a decoder
        // that compiles. 48 required and 8 optional members emit 13312
        // constructor arguments, within the 16384 bound; the probe behind the
        // bound confirmed this shape compiles. kctfork compiles the generated
        // decoder, so a regression fails here.
        val required = (1..48).joinToString(",\n") { "val r$it: Int" }
        val optional = (1..8).joinToString(",\n") { "val o$it: Int = $it" }
        val compilation = ProcessorCompilation.compile(
            """
            package demo

            import net.projectflora.slimbridge.SlimBridgeMethod
            import net.projectflora.slimbridge.SlimBridgeModule

            @SlimBridgeModule("widerecord")
            object WideRecordModule {
                data class P(
                $required,
                $optional
                )

                @SlimBridgeMethod fun f(params: P): String = "x"
            }
            """.trimIndent(),
        )
        val result = compilation.compile()
        assertEquals(result.messages, KotlinCompilation.ExitCode.OK, result.exitCode)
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