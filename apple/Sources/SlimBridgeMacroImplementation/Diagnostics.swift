//
// The diagnostics of the SlimBridge macros (issue #54). Every diagnostic is
// an error: a module the generator cannot describe completely is not emitted
// half-described.
//

import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// One diagnostic of the SlimBridge macros, always an error.
struct SlimBridgeMacroMessage: DiagnosticMessage {
    let message: String
    let diagnosticID: MessageID
    var severity: DiagnosticSeverity { .error }

    init(_ message: String, id: String) {
        self.message = message
        self.diagnosticID = MessageID(domain: "SlimBridgeMacros", id: id)
    }
}

/// Diagnoses `message` at `node`. The callers count the failures themselves
/// and generate no members when any diagnostic was emitted.
func diagnoseSlimBridge(
    _ context: any MacroExpansionContext,
    at node: some SyntaxProtocol,
    _ message: String,
    id: String
) {
    context.diagnose(Diagnostic(node: node, message: SlimBridgeMacroMessage(message, id: id)))
}