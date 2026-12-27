//
// One diagnostic test per invalid input of the plan's "Diagnostics" list
// (#55): each compiles a module that carries exactly one problem and asserts
// the processor's message. Two list items are unreachable from Kotlin and
// carry no test: a non-constant annotation argument (Kotlin rejects it before
// KSP runs) and an alias/nullable-only reference cycle (every $defs entry this
// processor writes is a record or an enum, and both break a cycle — the PR
// records this). An annotated non-function is likewise unreachable (the
// annotations target functions).
//

package net.projectflora.slimbridge.processor

import com.tschuchort.compiletesting.KotlinCompilation
import com.tschuchort.compiletesting.kspSourcesDir
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiagnosticsTest {
    // ---------------------------------------------------------- module names

    @Test
    fun refusesAModuleNameThatIsNotASegment() =
        assertDiagnostic(annotated("@SlimBridgeModule(\"Bad\") object Demo"), "not a valid module name")

    @Test
    fun refusesTheReservedModuleName() =
        assertDiagnostic(annotated("@SlimBridgeModule(\"slimbridge\") object Demo"), "not a valid module name")

    @Test
    fun refusesAModuleNameDeclaredTwice() = assertDiagnostic(
        annotated(
            """
            @SlimBridgeModule("demo") object First
            @SlimBridgeModule("demo") object Second
            """.trimIndent(),
        ),
        "declared more than once",
    )

    // ----------------------------------------------------------- generated names

    @Test
    fun refusesGeneratedRegistrationNamesThatCollide() = assertDiagnostic(
        annotated(
            """
            @SlimBridgeModule("first") object First {
                @SlimBridgeModule("firstApi") object Api
            }
            @SlimBridgeModule("second") object Second {
                @SlimBridgeModule("secondApi") object Api
            }
            """.trimIndent(),
        ),
        "generate the registration name",
    )

    // ------------------------------------------------------------- placement

    @Test
    fun refusesAModuleThatIsNotAnObject() =
        assertDiagnostic(annotated("@SlimBridgeModule(\"demo\") class Demo"), "must annotate an object")

    @Test
    fun refusesAPrivateModule() =
        assertDiagnostic(annotated("@SlimBridgeModule(\"demo\") private object Demo"), "must not be private or local")

    @Test
    fun refusesAPrivateMethod() = assertDiagnostic(
        module("""
            @SlimBridgeMethod private fun ping() {}
        """.trimIndent()),
        "must not be private or protected",
    )

    @Test
    fun refusesAMethodOutsideAModuleObject() = assertDiagnostic(
        annotated(
            """
            @SlimBridgeMethod fun orphan() {}
            """.trimIndent(),
        ),
        "must be a member function of a @SlimBridgeModule object",
    )

    @Test
    fun refusesAFunctionThatIsBothAMethodAndAnEvent() = assertDiagnostic(
        module("""
            @SlimBridgeMethod
            @SlimBridgeEvent
            fun both() {}
        """.trimIndent()),
        "cannot be both a method and an event",
    )

    // ----------------------------------------------------------- member names

    @Test
    fun refusesAMemberNameThatIsNotASegment() = assertDiagnostic(
        module("""
            @SlimBridgeMethod("Bad") fun bad() {}
        """.trimIndent()),
        "not a valid member name",
    )

    @Test
    fun refusesAFullNameOverTheLengthLimit() = assertDiagnostic(
        module("""
            @SlimBridgeMethod("${"a".repeat(124)}") fun long() {}
        """.trimIndent()),
        "longer than 128 characters",
    )

    @Test
    fun refusesADuplicateMethodMemberName() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun add(params: Map<String, Int>): Int = 0
            @SlimBridgeMethod fun add(params: Map<String, Long>): Long = 1L
        """.trimIndent()),
        "duplicate method member name",
    )

    @Test
    fun refusesADuplicateEventMemberName() = assertDiagnostic(
        module("""
            @SlimBridgeEvent("tick") fun a() {}
            @SlimBridgeEvent("tick") fun b() {}
        """.trimIndent()),
        "duplicate event member name",
    )

    // -------------------------------------------------------- method shapes

    @Test
    fun refusesAMethodWithTwoParameters() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun two(a: Int, b: Int): Int = 0
        """.trimIndent()),
        "no parameter or exactly one",
    )

    @Test
    fun refusesAMemberExtensionMethod() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun String.ping(): String = this
        """.trimIndent()),
        "member extension",
    )

    @Test
    fun refusesAMethodWithTypeParameters() = assertDiagnostic(
        // The review's case (Orca Bot, 5065596396): the generated call
        // carries no type arguments, so the compiler cannot infer T and
        // reports the error in the generated source; the diagnostic
        // identifies the annotated declaration instead.
        module("""
            @SlimBridgeMethod fun <T> ping(): String = "pong"
        """.trimIndent()),
        "type parameters",
    )

    @Test
    fun refusesAVarargMethod() = assertDiagnostic(
        // The review's case (Orca Bot, 5066173132): KSP resolves the vararg
        // parameter to its element type, so the record-or-map check passes;
        // the generated call passes a single map and Kotlin selects the
        // unannotated overload. The fixture carries both overloads the review
        // describes: the annotated vararg and the unannotated non-vararg one.
        module("""
            @SlimBridgeMethod fun go(vararg p: Map<String, Int>): Int = p.size
            fun go(p: Map<String, Int>): Int = 123
        """.trimIndent()),
        "vararg",
    )

    @Test
    fun refusesAUnitParameter() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun unit(params: Unit): Int = 0
        """.trimIndent()),
        "unsupported type",
    )

    @Test
    fun refusesParamsThatAreNotARecordOrAMap() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun list(params: List<String>): Int = 0
        """.trimIndent()),
        "params must be a record",
    )

    @Test
    fun refusesParamsThatAreNullable() = assertDiagnostic(
        module("""
            data class P(val x: Int)

            @SlimBridgeMethod fun maybe(params: P?): Int = 0
        """.trimIndent()),
        "params must be a record",
    )

    // ---------------------------------------------------------- event shapes

    @Test
    fun refusesAnEventThatReturnsAValue() = assertDiagnostic(
        module("""
            @SlimBridgeEvent fun returns(): Int = 1
        """.trimIndent()),
        "must return Unit",
    )

    @Test
    fun refusesAnEventWithTwoParameters() = assertDiagnostic(
        module("""
            @SlimBridgeEvent fun two(a: Int, b: Int) {}
        """.trimIndent()),
        "no parameter or exactly one",
    )

    // -------------------------------------------------------- unsupported types

    @Test
    fun refusesAFloatMember() = assertUnsupportedMember("Float")

    @Test
    fun refusesAJsonValueMember() = assertUnsupportedMember("JsonValue")

    @Test
    fun refusesASetMember() = assertUnsupportedMember("Set<String>")

    @Test
    fun refusesANullableMapKey() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun f(): Map<String?, Int> = emptyMap()
        """.trimIndent()),
        "map key must not be nullable",
    )

    @Test
    fun refusesAUnitListItemOfAResult() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun values(): List<Unit> = emptyList<Unit>()
        """.trimIndent()),
        "never an item of one",
    )

    @Test
    fun refusesAUnitMapValueOfAResult() = assertDiagnostic(
        module("""
            @SlimBridgeMethod fun values(): Map<String, Unit> = emptyMap()
        """.trimIndent()),
        "never an item of one",
    )

    @Test
    fun refusesANonDataClassRecord() = assertDiagnostic(
        module("""
            class P(val x: Int)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "unsupported type",
    )

    @Test
    fun refusesAGenericRecord() = assertDiagnostic(
        module("""
            data class Box<T>(val x: T)

            data class P(val box: Box<Int>)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "unsupported type",
    )

    @Test
    fun refusesARecordBodyProperty() = assertDiagnostic(
        module("""
            data class P(val x: Int) {
                val extra: Int = 1
            }

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "body property",
    )

    @Test
    fun refusesAPrivateRecordMember() = assertDiagnostic(
        module("""
            data class P(private val secret: Int)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "the record member",
    )

    @Test
    fun refusesAProtectedRecordMember() = assertDiagnostic(
        // The review's case (Orca Bot, 6518642205): the constructor is
        // callable, but the generated encoder reads the member from its own
        // file, which a protected property forbids.
        module("""
            data class P(protected val secret: Int)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "the record member",
    )

    @Test
    fun refusesARecordWithAPrivateConstructor() = assertDiagnostic(
        // The review's case (Orca Bot, 5063491792): the properties are
        // public, but the generated decoder calls the constructor from its
        // own file, which a private constructor forbids.
        module("""
            data class P private constructor(val count: Int)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "the record's primary constructor",
    )

    @Test
    fun refusesARecordWhoseSecondaryConstructorTakesOverTheDecoderCalls() = assertDiagnostic(
        // The review's case (Orca Bot, 5068228512): the member has a default,
        // so the decoder emits P() when the JSON leaves it out — and the
        // no-arg secondary constructor applies to that call, delivering
        // "secondary" where the primary constructor's default is documented.
        module("""
            data class P(val value: String = "primary") {
                constructor() : this("secondary")
            }

            @SlimBridgeMethod fun f(params: P): String = params.value
        """.trimIndent()),
        "secondary constructor",
    )

    @Test
    fun refusesARecordWhoseSecondaryConstructorTakesANamedArgumentCall() = assertDiagnostic(
        // The same conflict through a named-argument call: the decoder emits
        // P(a = ...) for the required member, the secondary constructor takes
        // that call, and the omitted member carries its value instead of the
        // primary constructor's default.
        module("""
            data class P(val a: Int, val b: String = "x") {
                constructor(a: Int) : this(a, "")
            }

            @SlimBridgeMethod fun f(params: P): String = params.b
        """.trimIndent()),
        "secondary constructor",
    )

    @Test
    fun refusesARecordWhoseSecondaryConstructorTakesAMemberWiderType() = assertDiagnostic(
        // The refinement (Orca Bot, 6524028098) excludes only the
        // inapplicable constructors: a CharSequence parameter takes the
        // String argument the decoder emits, so the constructor applies to
        // the named-argument call and the rejection stands.
        module("""
            data class P(val value: String) {
                constructor(value: CharSequence) : this(value.toString())
            }

            @SlimBridgeMethod fun f(params: P): String = params.value
        """.trimIndent()),
        "secondary constructor",
    )

    @Test
    fun refusesARecordWhoseSecondaryConstructorTakesACallOmittingAnIncompatibleMember() = assertDiagnostic(
        // The review's case (Orca Bot, 5068968658): the constructor cannot
        // take the String member value, but it has its own default for it, so
        // it applies to the call that omits the member, P(key = ...), and
        // delivers "secondary:7" where the primary default is documented.
        module("""
            data class P(val key: String, val value: String = "primary", val extra: String = "") {
                constructor(key: String, value: Int = 7) : this(key, "secondary:" + value)
            }

            @SlimBridgeMethod fun f(params: P): String = params.value
        """.trimIndent()),
        "secondary constructor",
    )

    @Test
    fun refusesARecordWhoseSecondaryConstructorHasAVararg() = assertDiagnostic(
        // A vararg parameter needs no argument either, so the constructor
        // applies to P(key = ...) without declaring a default.
        module("""
            data class P(val key: String, val value: String = "primary") {
                constructor(key: String, vararg rest: Int) : this(key, "secondary:" + rest.size)
            }

            @SlimBridgeMethod fun f(params: P): String = params.value
        """.trimIndent()),
        "secondary constructor",
    )

    @Test
    fun refusesAPrivateEventPayload() = assertDiagnostic(
        // The review's case (Orca Bot, 5065244308): the event is never
        // called, so the private payload reaches the resolver, but the
        // generated emit helper and codecs name the type from a different
        // file — no helper visibility makes a private type accessible.
        module("""
            private data class Payload(val value: Int)

            @SlimBridgeEvent private fun changed(data: Payload) {}
        """.trimIndent()),
        "the named type must not be private, protected, or local",
    )

    @Test
    fun refusesAPayloadInsideAPrivateEnclosingDeclaration() = assertDiagnostic(
        // The same case through the enclosing declaration: the payload is
        // public, but the container it is nested in is private, so the
        // generated file cannot name it either.
        module("""
            private object Container {
                data class Payload(val value: Int)
            }

            @SlimBridgeEvent fun changed(data: Container.Payload) {}
        """.trimIndent()),
        "the named type must not be private, protected, or local",
    )

    @Test
    fun refusesARecordMemberNameThatIsNotASegment() = assertDiagnostic(
        module("""
            data class P(val Bad: Int)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "not a valid member name for a record property",
    )

    @Test
    fun refusesANonAsciiDefName() = assertDiagnostic(
        module("""
            data class Café(val x: Int)

            @SlimBridgeMethod fun f(params: Café): String = "x"
        """.trimIndent()),
        "not a valid \$defs name",
    )

    @Test
    fun refusesNestedRecordsThatShareADefName() = assertDiagnostic(
        // The review's case (Orca Bot, 5067210784): the method's record has a
        // member whose type is another record with the same simple name. The
        // inner record entered $defs first and the outer record then
        // overwrote its entry, so the generated decoder called the outer
        // codec for the inner field — a type mismatch in the generated file
        // instead of this diagnostic. The name is now reserved against its
        // declaration before the members are walked, and the second claim
        // stops generation.
        module("""
            object Api {
                data class Item(val inner: Outer.Item)
            }

            object Outer {
                data class Item(val value: Int)
            }

            @SlimBridgeMethod fun f(params: Api.Item): String = "x"
        """.trimIndent()),
        "two types named",
    )

    @Test
    fun refusesCompletedRecordsThatShareADefNameAndWritesNoOutput() {
        // The review's case (Orca Bot, 5067730953): one method uses
        // First.Item and a later method uses Second.Item. The first
        // definition is already complete in $defs when the second claim
        // arrives: this branch logged the diagnostic but returned a
        // reference to the first type, so the analyzer still produced a
        // model and the processor wrote both output files for the rejected
        // module. It returns null now, like the reservation branch, and
        // neither file is written.
        val compilation = ProcessorCompilation.compile(
            module("""
                object First {
                    data class Item(val value: Int)
                }

                object Second {
                    data class Item(val value: Int)
                }

                @SlimBridgeMethod fun f(params: First.Item): String = "x"
                @SlimBridgeMethod fun g(params: Second.Item): String = "y"
            """.trimIndent()),
        )
        val result = compilation.compile()
        assertEquals(
            "expected a diagnostic; compilation ended ${result.exitCode}:\n${result.messages}",
            KotlinCompilation.ExitCode.COMPILATION_ERROR,
            result.exitCode,
        )
        assertTrue(
            "diagnostic \"two types named\" missing from:\n${result.messages}",
            result.messages.contains("two types named"),
        )
        assertFalse(
            "generated source written for a rejected module: ${compilation.kspSourcesDir}",
            File(compilation.kspSourcesDir, "kotlin/demo/DemoModuleSlimbridge.kt").exists(),
        )
        assertFalse(
            "definition file written for a rejected module: ${compilation.kspSourcesDir}",
            File(compilation.kspSourcesDir, "resources/slimbridge/demo.json").exists(),
        )
    }

    @Test
    fun refusesARecordWithTooManyOptionalMembers() = assertDiagnostic(
        module("""
            data class P(
                val opt1: Int = 1,
                val opt2: Int = 2,
                val opt3: Int = 3,
                val opt4: Int = 4,
                val opt5: Int = 5,
                val opt6: Int = 6,
                val opt7: Int = 7,
                val opt8: Int = 8,
                val opt9: Int = 9,
            )

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "optional members",
    )

    @Test
    fun refusesARecordWhoseDecoderWouldNotFitOneMethod() {
        // The review's case (Orca Bot, 6521163418): 100 required and 8
        // optional members pass the optional-member limit, but the decoder's
        // 256 branches each repeat the 100 required arguments — 26624
        // constructor arguments, which the JVM rejects with "Method too
        // large". The bound rejects the record at its declaration instead of
        // generating a decoder that does not compile.
        val required = (1..100).joinToString(",\n") { "val r$it: Int" }
        val optional = (1..8).joinToString(",\n") { "val o$it: Int = $it" }
        assertDiagnostic(
            module("""
                data class P(
                $required,
                $optional
                )

                @SlimBridgeMethod fun f(params: P): String = "x"
            """.trimIndent()),
            "constructor arguments do not fit",
        )
    }

    // ------------------------------------------------------------------ enums

    @Test
    fun refusesAnEnumWithMixedEntryKinds() = assertDiagnostic(
        module("""
            enum class E {
                @SlimBridgeEnumValue("x") A,
                @SlimBridgeEnumIntValue(0) B,
            }

            data class P(val e: E)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "all be string or all integer",
    )

    @Test
    fun refusesAnIntegerEnumEntryWithoutItsAnnotation() = assertDiagnostic(
        module("""
            enum class E {
                @SlimBridgeEnumIntValue(0) A,
                B,
            }

            data class P(val e: E)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "needs @SlimBridgeEnumIntValue on every entry",
    )

    @Test
    fun refusesDuplicatedEnumValues() = assertDiagnostic(
        module("""
            enum class E {
                @SlimBridgeEnumValue("x") A,
                @SlimBridgeEnumValue("x") B,
            }

            data class P(val e: E)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "must be unique",
    )

    @Test
    fun refusesAnIntegerEnumValueOutsideTheSafeRange() = assertDiagnostic(
        module("""
            enum class E {
                @SlimBridgeEnumIntValue(9007199254740992) A,
            }

            data class P(val e: E)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "safe-integer range",
    )

    @Test
    fun refusesAnEmptyEnum() = assertDiagnostic(
        module("""
            enum class E

            data class P(val e: E)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent()),
        "at least one entry",
    )

    // ----------------------------------------------------------------- helpers

    private fun assertUnsupportedMember(type: String) {
        val source = module("""
            data class P(val x: $type)

            @SlimBridgeMethod fun f(params: P): String = "x"
        """.trimIndent())
        assertDiagnostic(source, "unsupported type")
    }

    /** The imports the stub annotations need, for sources without a module object. */
    private fun annotated(source: String): String =
        "package demo\n\n" +
            "import net.projectflora.slimbridge.SlimBridgeEvent\n" +
            "import net.projectflora.slimbridge.SlimBridgeMethod\n" +
            "import net.projectflora.slimbridge.SlimBridgeModule\n\n" +
            source

    private fun module(body: String): String = """
        package demo

        import net.projectflora.slimbridge.SlimBridgeEnumIntValue
        import net.projectflora.slimbridge.SlimBridgeEnumValue
        import net.projectflora.slimbridge.SlimBridgeEvent
        import net.projectflora.slimbridge.SlimBridgeMethod
        import net.projectflora.slimbridge.SlimBridgeModule

        @SlimBridgeModule("demo")
        object DemoModule {
        $body
        }
    """.trimIndent()

    private fun assertDiagnostic(source: String, expected: String) {
        val compilation = ProcessorCompilation.compile(source)
        val result = compilation.compile()
        assertEquals(
            "expected a diagnostic; compilation ended ${result.exitCode}:\n${result.messages}",
            KotlinCompilation.ExitCode.COMPILATION_ERROR,
            result.exitCode,
        )
        assertTrue(
            "diagnostic \"$expected\" missing from:\n${result.messages}",
            result.messages.contains(expected),
        )
    }
}