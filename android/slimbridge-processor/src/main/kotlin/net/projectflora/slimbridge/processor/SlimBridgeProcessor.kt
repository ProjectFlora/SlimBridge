//
// The SlimBridge annotation processor (#55): a KSP symbol processor that
// reads @SlimBridgeModule, @SlimBridgeMethod, and @SlimBridgeEvent and
// generates the registration code and the module's method definition file
// (spec/method-definitions.md, format 1).
//

package net.projectflora.slimbridge.processor

import com.google.devtools.ksp.processing.Resolver
import com.google.devtools.ksp.processing.SymbolProcessor
import com.google.devtools.ksp.processing.SymbolProcessorEnvironment
import com.google.devtools.ksp.processing.SymbolProcessorProvider
import com.google.devtools.ksp.symbol.KSAnnotated

/** Loads [SlimBridgeProcessor]; registered as a service (see META-INF/services). */
public class SlimBridgeProcessorProvider : SymbolProcessorProvider {
    override fun create(environment: SymbolProcessorEnvironment): SymbolProcessor = SlimBridgeProcessor(environment)
}

/** Skeleton: filled in by the later steps of #55. */
internal class SlimBridgeProcessor(
    @Suppress("unused") private val environment: SymbolProcessorEnvironment,
) : SymbolProcessor {
    override fun process(resolver: Resolver): List<KSAnnotated> = emptyList()
}