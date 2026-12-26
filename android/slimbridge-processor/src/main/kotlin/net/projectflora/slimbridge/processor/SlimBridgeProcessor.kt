//
// The SlimBridge annotation processor (#55): a KSP symbol processor that
// reads @SlimBridgeModule, @SlimBridgeMethod, and @SlimBridgeEvent and
// generates the registration code and the module's method definition file
// (spec/method-definitions.md, format 1).
//
// One round sees every module in the compilation (the dependencies of the
// generated files are all sources), so a module whose record types live in
// another file is described completely, and a module name declared twice is
// reported instead of colliding in the output. A module with any diagnostic
// generates no code.
//

package net.projectflora.slimbridge.processor

import com.google.devtools.ksp.processing.Dependencies
import com.google.devtools.ksp.processing.Resolver
import com.google.devtools.ksp.processing.SymbolProcessor
import com.google.devtools.ksp.processing.SymbolProcessorEnvironment
import com.google.devtools.ksp.processing.SymbolProcessorProvider
import com.google.devtools.ksp.symbol.KSAnnotated
import com.google.devtools.ksp.symbol.KSClassDeclaration
import com.google.devtools.ksp.symbol.KSFunctionDeclaration

/** Loads [SlimBridgeProcessor]; registered as a service (see META-INF/services). */
public class SlimBridgeProcessorProvider : SymbolProcessorProvider {
    override fun create(environment: SymbolProcessorEnvironment): SymbolProcessor = SlimBridgeProcessor(environment)
}

internal class SlimBridgeProcessor(
    private val environment: SymbolProcessorEnvironment,
) : SymbolProcessor {
    override fun process(resolver: Resolver): List<KSAnnotated> {
        val diagnostics = Diagnostics(environment.logger)
        val moduleDeclarations = resolver.getSymbolsWithAnnotation(AnnotationNames.MODULE).toList()

        // The module name, validated, and the declarations that carry it.
        val declared = ArrayList<DeclaredModule>()
        for (symbol in moduleDeclarations) {
            val declaration = symbol as? KSClassDeclaration
            if (declaration == null) {
                diagnostics.moduleNotObject(symbol)
                continue
            }
            declared.add(declareModule(declaration, diagnostics))
        }

        // A module name declared twice in one compilation: two files would
        // collide in the output, so both declarations are reported and
        // neither generates.
        val byName = declared.groupBy { it.moduleName }
        val duplicatedNames = byName.filter { (name, list) -> name != null && list.size > 1 }.keys
        for ((name, list) in byName) {
            if (name != null && list.size > 1) {
                for (item in list) diagnostics.duplicateModuleName(name, item.declaration)
            }
        }

        // Annotated functions outside a module object (or not functions at
        // all, which Kotlin's annotation targets already prevent).
        val modules = moduleDeclarations.filterIsInstance<KSClassDeclaration>().toSet()
        for (annotation in listOf(AnnotationNames.METHOD, AnnotationNames.EVENT)) {
            for (symbol in resolver.getSymbolsWithAnnotation(annotation)) {
                if (symbol !is KSFunctionDeclaration) {
                    diagnostics.notAFunction(symbol)
                    continue
                }
                if (symbol.parentDeclaration !in modules) {
                    diagnostics.outsideModuleObject(symbol)
                }
            }
        }

        // Analyze and emit each module that carries no diagnostic: the
        // analyzer reports a module's problems and returns null for it.
        for (item in declared) {
            val moduleName = item.moduleName ?: continue // already reported
            if (moduleName in duplicatedNames) continue // already reported
            val analyzer = ModuleAnalyzer(diagnostics)
            val model = analyzer.analyze(item.declaration, moduleName) ?: continue
            emit(model)
        }
        return emptyList()
    }

    /** The module name a declaration carries, validated (null when reported). */
    private fun declareModule(declaration: KSClassDeclaration, diagnostics: Diagnostics): DeclaredModule {
        val annotation = declaration.annotations.firstOrNull { it.isAnnotation(AnnotationNames.MODULE) }
            ?: return DeclaredModule(declaration, null)
        val argument = annotation.arguments.firstOrNull { it.name?.asString() == "name" }
            ?: annotation.arguments.singleOrNull { it.name == null }
        val value = argument?.value
        if (value !is String) {
            diagnostics.nonConstantAnnotationArgument(declaration)
            return DeclaredModule(declaration, null)
        }
        if (!NameRules.isModuleName(value)) {
            diagnostics.moduleNameInvalid(value, declaration)
            return DeclaredModule(declaration, null)
        }
        return DeclaredModule(declaration, value)
    }

    private class DeclaredModule(val declaration: KSClassDeclaration, val moduleName: String?)

    /** Emits the module's generated registration source and definition file. */
    private fun emit(model: ModuleModel) {
        val dependencies = Dependencies.ALL_FILES
        val source = environment.codeGenerator.createNewFile(dependencies, model.packageName, model.generatedName)
        source.bufferedWriter().use { it.write(writeGeneratedSource(model)) }
        val definition = environment.codeGenerator.createNewFile(dependencies, "slimbridge", model.moduleName, "json")
        definition.bufferedWriter().use { it.write(DefinitionWriter.write(model)) }
    }
}