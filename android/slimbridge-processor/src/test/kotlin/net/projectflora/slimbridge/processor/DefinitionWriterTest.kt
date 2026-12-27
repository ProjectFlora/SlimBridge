package net.projectflora.slimbridge.processor

import org.junit.Assert.assertEquals
import org.junit.Test

class DefinitionWriterTest {
    @Test
    fun writesAModuleWithMethodsEventsAndNamedTypes() {
        val module = ModuleModel(
            moduleName = "demo",
            packageName = "com.example",
            moduleType = "com.example.Demo",
            generatedName = "DemoSlimbridge",
            methods = listOf(
                MethodModel("add", "add", TypeExpr.Ref("AddParams"), TypeExpr.Integer(long = false)),
                MethodModel("ping", "ping", null, TypeExpr.Null),
                MethodModel("status", "status", null, TypeExpr.Ref("Status")),
            ),
            events = listOf(
                EventModel("tick", TypeExpr.Ref("Level"), "com.example.Level"),
                EventModel("active", null, null),
            ),
            types = linkedMapOf(
                "AddParams" to DefModel.Record(
                    "com.example.AddParams",
                    listOf(
                        PropModel("a", TypeExpr.Integer(long = false), required = true, kotlinType = "kotlin.Int"),
                        PropModel("b", TypeExpr.Integer(long = false), required = true, kotlinType = "kotlin.Int"),
                    ),
                ),
                "Status" to DefModel.Record(
                    "com.example.Status",
                    listOf(
                        PropModel("online", TypeExpr.Boolean, required = true, kotlinType = "kotlin.Boolean"),
                        PropModel("note", TypeExpr.Nullable(TypeExpr.String), required = false, kotlinType = "kotlin.String?"),
                    ),
                ),
                "Level" to DefModel.StringEnum(
                    "com.example.Level",
                    listOf(WireValue("LOW", "low"), WireValue("HIGH", "high")),
                ),
            ),
        )
        assertWritten(module, "demo.json")
    }

    @Test
    fun writesAMinimalModuleWithoutDefs() {
        val module = ModuleModel(
            moduleName = "empty",
            packageName = "com.example",
            moduleType = "com.example.Empty",
            generatedName = "EmptySlimbridge",
            methods = emptyList(),
            events = emptyList(),
            types = emptyMap(),
        )
        assertEquals(
            """{"format":1,"module":"empty","methods":{},"events":{}}""",
            DefinitionWriter.write(module),
        )
    }

    @Test
    fun writesArraysMapsAndIntegerEnums() {
        val module = ModuleModel(
            moduleName = "kinds",
            packageName = "com.example",
            moduleType = "com.example.Kinds",
            generatedName = "KindsSlimbridge",
            methods = listOf(
                MethodModel(
                    "everything",
                    "everything",
                    TypeExpr.MapType(TypeExpr.ArrayType(TypeExpr.String)),
                    TypeExpr.ArrayType(TypeExpr.Ref("Grade")),
                ),
            ),
            events = emptyList(),
            types = linkedMapOf(
                "Grade" to DefModel.IntEnum(
                    "com.example.Grade",
                    listOf(WireValue("LOW", 0L), WireValue("HIGH", 1L)),
                ),
            ),
        )
        assertWritten(module, "kinds.json")
    }

    private fun assertWritten(module: ModuleModel, expectedResource: String) {
        val actual = DefinitionWriter.write(module)
        val expected = javaClass.getResourceAsStream("/expected/$expectedResource")!!
            .bufferedReader().use { it.readText() }.trim()
        if (actual != expected) {
            println("ACTUAL:   $actual")
            println("EXPECTED: $expected")
        }
        assertEquals(expected, actual)
    }
}