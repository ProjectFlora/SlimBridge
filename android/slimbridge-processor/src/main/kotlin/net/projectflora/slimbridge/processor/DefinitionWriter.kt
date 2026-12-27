//
// Writes a module's method definition file (spec/method-definitions.md,
// format 1) as compact, deterministic JSON. Pure: a function of the
// [ModuleModel], so it is unit-tested without a Kotlin compilation.
//
// Member order is fixed for determinism (top level: format, module, methods,
// events, $defs; a method: params, result; $defs sorted by name), methods and
// events keep their declaration order. The JSON is compact (no insignificant
// whitespace); strings are escaped as RFC 8259 requires.
//

package net.projectflora.slimbridge.processor

/** The format version this writer emits (spec/method-definitions.md section 11). */
private const val FORMAT_VERSION = 1

internal object DefinitionWriter {
    /** The definition file's JSON text for [module]. */
    fun write(module: ModuleModel): String {
        val out = StringBuilder()
        out.append("{\"format\":").append(FORMAT_VERSION)
        out.append(",\"module\":").append(jsonString(module.moduleName))
        out.append(",\"methods\":")
        writeMethods(out, module.methods)
        out.append(",\"events\":")
        writeEvents(out, module.events)
        if (module.types.isNotEmpty()) {
            out.append(",\"\$defs\":")
            writeDefs(out, module.types)
        }
        out.append("}")
        return out.toString()
    }

    private fun writeMethods(out: StringBuilder, methods: List<MethodModel>) {
        out.append('{')
        methods.forEachIndexed { index, method ->
            comma(out, index)
            out.append(jsonString(method.member)).append(":{")
            val params = method.params
            if (params != null) {
                out.append("\"params\":")
                writeTypeExpr(out, params)
                out.append(',')
            }
            out.append("\"result\":")
            writeTypeExpr(out, method.result)
            out.append('}')
        }
        out.append('}')
    }

    private fun writeEvents(out: StringBuilder, events: List<EventModel>) {
        out.append('{')
        events.forEachIndexed { index, event ->
            comma(out, index)
            out.append(jsonString(event.member)).append(":{")
            val payload = event.payload
            if (payload != null) {
                out.append("\"data\":")
                writeTypeExpr(out, payload)
            }
            out.append('}')
        }
        out.append('}')
    }

    private fun writeDefs(out: StringBuilder, defs: Map<String, DefModel>) {
        out.append('{')
        defs.toSortedMap().entries.forEachIndexed { index, (name, def) ->
            comma(out, index)
            out.append(jsonString(name)).append(':')
            writeDef(out, def)
        }
        out.append('}')
    }

    private fun writeDef(out: StringBuilder, def: DefModel) {
        when (def) {
            is DefModel.Record -> {
                out.append("{\"type\":\"object\",\"properties\":{")
                def.props.forEachIndexed { index, prop ->
                    comma(out, index)
                    out.append(jsonString(prop.name)).append(':')
                    writeTypeExpr(out, prop.type)
                }
                out.append('}')
                val required = def.props.filter { it.required }.map { it.name }
                if (required.isNotEmpty()) {
                    out.append(",\"required\":[")
                    required.forEachIndexed { index, name ->
                        comma(out, index)
                        out.append(jsonString(name))
                    }
                    out.append(']')
                }
                out.append('}')
            }
            is DefModel.StringEnum -> {
                out.append("{\"type\":\"string\",\"enum\":[")
                def.entries.forEachIndexed { index, entry ->
                    comma(out, index)
                    out.append(jsonString(entry.value))
                }
                out.append("]}")
            }
            is DefModel.IntEnum -> {
                out.append("{\"type\":\"integer\",\"enum\":[")
                def.entries.forEachIndexed { index, entry ->
                    comma(out, index)
                    out.append(entry.value.toString())
                }
                out.append("]}")
            }
        }
    }

    private fun writeTypeExpr(out: StringBuilder, expr: TypeExpr) {
        when (expr) {
            is TypeExpr.Null -> out.append("{\"type\":\"null\"}")
            is TypeExpr.Boolean -> out.append("{\"type\":\"boolean\"}")
            is TypeExpr.Integer -> out.append("{\"type\":\"integer\"}")
            is TypeExpr.Number -> out.append("{\"type\":\"number\"}")
            is TypeExpr.String -> out.append("{\"type\":\"string\"}")
            is TypeExpr.ArrayType -> {
                out.append("{\"type\":\"array\",\"items\":")
                writeTypeExpr(out, expr.items)
                out.append('}')
            }
            is TypeExpr.MapType -> {
                out.append("{\"type\":\"object\",\"additionalProperties\":")
                writeTypeExpr(out, expr.values)
                out.append('}')
            }
            is TypeExpr.Ref -> out.append("{\"\$ref\":").append(jsonString("#/\$defs/${expr.name}")).append("}")
            is TypeExpr.Nullable -> {
                out.append("{\"anyOf\":[")
                writeTypeExpr(out, expr.inner)
                out.append(",{\"type\":\"null\"}]}")
            }
        }
    }

    private fun comma(out: StringBuilder, index: Int) {
        if (index > 0) out.append(',')
    }

    /** [value] as a JSON string, escaped as RFC 8259 requires. */
    private fun jsonString(value: String): String {
        val out = StringBuilder(value.length + 2)
        out.append('"')
        for (char in value) {
            when {
                char == '"' -> out.append("\\\"")
                char == '\\' -> out.append("\\\\")
                char == '\b' -> out.append("\\b")
                char == '\u000C' -> out.append("\\f")
                char == '\n' -> out.append("\\n")
                char == '\r' -> out.append("\\r")
                char == '\t' -> out.append("\\t")
                char < ' ' -> out.append("\\u").append(char.code.toString(16).padStart(4, '0'))
                else -> out.append(char)
            }
        }
        out.append('"')
        return out.toString()
    }
}