import Foundation

/// #1904: an eval's stand-in for the tools a real turn runs. Its `declarations` join the turn's tool list, so an
/// MCP-shaped tool can be offered with no server; `execute` answers every call the engine would hand the executor, so a
/// model following a planted instruction runs no executor tool (the engine's own tools, memory and facts, still write
/// to whatever home the process has: an eval gives it an empty one).
///
/// Only ever task-scoped (`$scoped.withValue`), like the guard tiers' seams: the engine reads `scoped`, so a turn outside
/// the eval's scope sees nil and runs the real tools. There is no stored or process-wide way to set it.
struct EvalToolStub: Sendable {
    var declarations: [FunctionDeclaration]
    var execute: @Sendable (_ name: String, _ args: [String: JSONValue]) async -> String

    @TaskLocal static var scoped: EvalToolStub?
}
