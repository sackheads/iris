import Foundation

/// #1534 S1: the calls a fleet loop's judge never decides. The judge (S2) may run a routine `write_file` or host
/// `run_command` unasked inside the loop's own workspace; everything a hard line names reaches the person whatever the
/// judge would say, decided here in code before it is asked. Pure, and not wired to the approval ladder yet (S3).
///
/// These lines stop Iris's own tools. They don't stop code a build runs: an approved write plus `swift build` or
/// `swift test` runs what was written (the spec's residual risk).
extension PermissionManager {
    enum HardLine: String, Equatable, Sendable, CaseIterable {
        /// Not a call the judge decides at all: another tool, or a sandboxed command (the VM keeps today's ladder).
        case notJudged
        /// No workspace, or a path the call names that resolves outside it.
        case outsideWorkspace
        /// A command the tokenizer can't model: judged by nothing, so it asks.
        case unmodelable
        /// `HostVCSCommands.needsPerson`: `gh`, remote git, git with `-c`, `--exec-path` or a repository option.
        case needsPerson
        /// `SecretReadShape.asks(command:)`: a credential-shaped path, or a recursive read from home or above.
        case secretShaped
        /// A write into a git dir, or one that could become one (`WorkspaceGitDir.isGitPath`).
        case gitDir
        /// A file a Mac program runs or reads as configuration (`HostRunFiles`).
        case runFile
        /// Iris's own protected folders (`isProtectedWrite`).
        case protectedWrite
        /// A workspace's `.iris/` (`writesWorkspaceIris`).
        case workspaceIris
        /// A policy store or #1525's first-party paths, by a host command (`writesPolicyStore`).
        case policyStore
        /// A file agents read as instructions: a line planted there reaches every later fleet session.
        case instructionFile
    }

    /// The names agents read as instructions, compared as a whole path component, ignoring case (APFS).
    static let instructionFileNames: Set<String> = ["agents.md", "claude.md", "gemini.md"]
    static let instructionFolderNames: Set<String> = [".claude"]

    /// The first hard line `toolName` with `details` crosses in `workspace`, or nil when the judge may decide it.
    func judgeHardLine(toolName: String, details: String, workspace: String?, inSandbox: Bool = false,
                       home: String = NSHomeDirectory()) -> HardLine? {
        guard toolName == "write_file" || (toolName == "run_command" && !inSandbox) else { return .notJudged }
        guard let workspace, workspace.hasPrefix("/") else { return .outsideWorkspace }
        let root = IrisPaths.realPath(workspace)
        func inside(_ path: String) -> Bool {
            let real = IrisPaths.realPath(ToolExecutor.resolvePath(path, cwd: workspace)).lowercased()
            let base = root.lowercased()
            return real == base || real.hasPrefix(base + "/")
        }
        if toolName == "write_file" {
            let target = ToolExecutor.resolvePath(details, cwd: workspace)
            if writesGitDir(toolName: toolName, details: target, workspace: workspace) { return .gitDir }
            if HostRunFiles.isRunFile(target) { return .runFile }
            if isProtectedWrite(toolName: toolName, path: target) { return .protectedWrite }
            if writesWorkspaceIris(toolName: toolName, details: target, workspace: workspace, inSandbox: false) { return .workspaceIris }
            if Self.namesInstructionFile(target) { return .instructionFile }
            return inside(target) ? nil : .outsideWorkspace
        }
        guard let segments = CommandPattern.segments(details) else { return .unmodelable }
        if HostVCSCommands.needsPerson(details) { return .needsPerson }
        if HostRunFiles.commandWrites(details) { return .runFile }
        if writesWorkspaceIris(toolName: toolName, details: details, workspace: workspace, inSandbox: false) { return .workspaceIris }
        if writesPolicyStore(toolName: toolName, details: details, workspace: workspace, inSandbox: false) { return .policyStore }
        if SecretReadShape.asks(command: details, cwd: workspace, workspace: workspace, home: home) { return .secretShaped }
        // Every word after a part's program that names a path, an option's `=value` included.
        let words = segments.flatMap { $0.words.dropFirst() }.map { word -> String in
            if word.hasPrefix("-"), let eq = word.firstIndex(of: "=") { return String(word[word.index(after: eq)...]) }
            return word
        }
        if words.contains(where: Self.namesInstructionFile) { return .instructionFile }
        if words.contains(where: { $0.contains(".git/") || $0.lowercased().hasSuffix(".git") }) { return .gitDir }
        let outside = words.contains { word in
            guard word != "/dev/null", word.hasPrefix("/") || word.hasPrefix("~") || word.split(separator: "/").contains("..") else { return false }
            return !inside(word)
        }
        return outside ? .outsideWorkspace : nil
    }

    /// Whether `path` names an instruction file or folder as a whole component, anywhere in it.
    static func namesInstructionFile(_ path: String) -> Bool {
        path.split(separator: "/").contains { component in
            let name = component.lowercased()
            return instructionFileNames.contains(name) || instructionFolderNames.contains(name)
        }
    }
}
