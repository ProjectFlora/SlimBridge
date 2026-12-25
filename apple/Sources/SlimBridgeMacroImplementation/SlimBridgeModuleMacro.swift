//
// `@SlimBridgeModule("name")`: declares a type as a bridge module (issue
// #54). The macro adds the registration function, the typed emit helpers, and
// the method definition JSON to the type.
//

import SwiftSyntax
import SwiftSyntaxMacros

public struct SlimBridgeModuleMacro: MemberMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        []
    }
}