//
// The entry point of the SlimBridge macro plugin (issue #54): the macros the
// compiler loads when it expands `@SlimBridgeModule`, `@SlimBridgeMethod`,
// and `@SlimBridgeEvent`.
//

import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct SlimBridgeMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        SlimBridgeModuleMacro.self,
        SlimBridgeMethodMacro.self,
        SlimBridgeEventMacro.self,
    ]
}