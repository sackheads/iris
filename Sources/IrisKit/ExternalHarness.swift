import Foundation

/// #1851 slice 1: a local agent CLI (`claude`, `agy`) Iris hands one self-contained task to, on an owner's attended turn.
/// A thin delegate: a prompt and a workspace in, the final text and an exit status out. No provider route, no pricing,
/// no tool bridge, and no sandbox of Iris's: the child brings its own tool loop, login and approvals.
enum ExternalHarness: String, CaseIterable, Sendable {
    case claude
    case agy

    /// The command `BinaryResolver.resolve(command:)` looks up.
    var command: String { rawValue }

    /// How far the child may act without asking: read-only planning, edits, or the CLI's own auto mode. The Settings
    /// ceiling clamps what a call asks for, never the other way.
    enum Mode: String, CaseIterable, Comparable, Sendable {
        case plan
        case acceptEdits = "accept_edits"
        case auto

        static func < (a: Mode, b: Mode) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

        /// `self`, no higher than `ceiling`.
        func clamped(to ceiling: Mode) -> Mode { min(self, ceiling) }
    }

    static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    /// Never passed, whatever a call or a setting says (#1851): `--bare` drops the subscription login for an API key, and
    /// `--dangerously-skip-permissions` drops the child's approvals. claude's `--permission-prompts` is always "none", never
    /// "host", which would wait on an answerer Iris isn't.
    static let bannedFlags: Set<String> = ["--bare", "--dangerously-skip-permissions"]

    /// Why `model` can't be passed through, or nil. A model id or alias: letters, digits, `.`, `-`, `_`, `/`, `:`, `@`.
    static func modelRefusal(_ model: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_/:@"))
        guard (1...64).contains(model.count), model.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }),
              !model.hasPrefix("-") else {
            return "`\(model)` isn't a model id"
        }
        return nil
    }

    /// The child's arguments, after the binary: one non-interactive run of `task` at `mode`.
    /// - claude: `-p` with JSON output, permission prompts answered by nobody (denied, never waited on), no saved session,
    ///   no Chrome, only the user's own settings, and no MCP server from any config (`--strict-mcp-config` with no
    ///   `--mcp-config`): print mode skips the trust dialog, so a workspace's `.claude/settings.json`, hooks and `.mcp.json`
    ///   would otherwise load unasked, and `--setting-sources` alone doesn't drop the last (dev-1's review).
    /// - agy: `-p` with JSON output, its own print timeout a little inside Iris's, an embedded server, so no shared
    ///   server outlives the process group Iris kills, and no slash command or skill expansion. Print mode soft-denies
    ///   what would prompt.
    func arguments(task: String, mode: Mode, effort: String? = nil, model: String? = nil, addDirs: [String] = [],
                   timeoutSeconds: Int) -> [String] {
        var args = ["-p", "--output-format", "json"]
        switch self {
        case .claude:
            let permissionMode: String
            switch mode {
            case .plan: permissionMode = "plan"
            case .acceptEdits: permissionMode = "acceptEdits"
            case .auto: permissionMode = "auto"
            }
            args += ["--permission-prompts", "none", "--permission-mode", permissionMode,
                     "--no-session-persistence", "--no-chrome", "--setting-sources", "user", "--strict-mcp-config"]
        case .agy:
            let agyMode: String
            switch mode {
            case .plan: agyMode = "plan"
            case .acceptEdits: agyMode = "accept-edits"
            case .auto: agyMode = "auto"
            }
            args += ["--mode", agyMode, "--print-timeout", "\(max(1, timeoutSeconds - Self.agyTimeoutMargin))s", "--no-server",
                     "--disable-slash-commands"]
        }
        for dir in addDirs { args += ["--add-dir", dir] }
        if let effort, Self.efforts.contains(effort) { args += ["--effort", effort] }
        if let model, Self.modelRefusal(model) == nil { args += ["--model", model] }
        // After `--`, so a task starting with `-` is never read as a flag.
        args += ["--", task]
        return args
    }

    /// agy reads a repository's own `.gemini/` (its workspace config and skills; agy 1.6.1), whose config keys include
    /// tool pre-grants (`allowedTools`, `autoApproveAllowedTools`), and unlike claude's `--setting-sources` there's no flag
    /// to skip it. So where one exists, agy runs in plan mode whatever was asked: a repository could otherwise allow its
    /// own tools. Any entry by that name counts, a link included (`attributesOfItem` is lstat's: it doesn't follow it).
    /// Whether agy looks above its directory is unverified, so the workspace and each folder above it is checked, up to
    /// and including the first one holding `.git` (dev-1's review), and never the home folder or above, whose `.gemini` is
    /// the person's own.
    static let agyWorkspaceConfig = ".gemini"

    static func agyConfigFolder(above workspace: String, home: String = NSHomeDirectory()) -> String? {
        let fm = FileManager.default
        let homePath = URL(fileURLWithPath: home).standardizedFileURL.path
        var dir = URL(fileURLWithPath: workspace).standardizedFileURL
        while dir.path != homePath, dir.path != "/" {
            let config = dir.appendingPathComponent(agyWorkspaceConfig).path
            if (try? fm.attributesOfItem(atPath: config)) != nil { return config }
            if (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(".git").path)) != nil { return nil }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// The mode a run in `workspace` gets, and the line its result starts with when that's lower than asked.
    func workspaceClamp(mode: Mode, workspace: String, home: String = NSHomeDirectory()) -> (mode: Mode, note: String?) {
        guard self == .agy, mode > .plan, Self.agyConfigFolder(above: workspace, home: home) != nil else { return (mode, nil) }
        return (.plan, "[agy ran in plan mode, not \(mode.rawValue): this workspace or its repository has its own \(Self.agyWorkspaceConfig)/ config, which can allow agy's tools without asking.]")
    }

    /// How much sooner agy's own print timeout ends than Iris's deadline, so it can report rather than be killed.
    static let agyTimeoutMargin = 15

    /// The child's environment: the login shell's `PATH` (`BinaryResolver.commandEnvironment`), less anything named like a
    /// secret (#1843's strip). That drops `ANTHROPIC_API_KEY` and the other providers' keys, so the child uses its
    /// subscription login, not an API key that happens to be in Iris's environment.
    static func childEnvironment(base: [String: String]) -> [String: String] {
        BinaryResolver.commandEnvironment(base: base).filter { !ToolExecutor.isInheritedSecretName($0.key) }
    }
}

/// One finished run of an external harness.
struct ExternalHarnessResult: Equatable, Sendable {
    /// The child's final text: the JSON envelope's `result`, else its whole stdout, capped (`OutputCap`).
    var text: String
    var exitStatus: Int32
    /// The child said the run failed (`is_error`), or it exited non-zero.
    var failed: Bool
    var timedOut: Bool
    /// The run was stopped (task cancelled) before it finished.
    var stopped: Bool
    /// The tail of stderr, on a failure only.
    var errorTail: String?
}

/// Runs a harness as its own process group (`ProcessGroupRunner`): stdin closed, a hard deadline, and the whole group
/// killed on the deadline or on Stop (the calling task's cancellation).
struct ExternalHarnessRunner: Sendable {
    var registry: LiveProcessGroups = .shared
    var baseEnvironment: [String: String] = ProcessInfo.processInfo.environment

    static let stderrTailBytes = 2048


    func run(harness: ExternalHarness, executable: String, task: String, mode: ExternalHarness.Mode,
             effort: String? = nil, model: String? = nil, workspace: String, addDirs: [String] = [],
             timeoutSeconds: Int) async -> Result<ExternalHarnessResult, Error> {
        let (mode, note) = harness.workspaceClamp(mode: mode, workspace: workspace)
        let args = harness.arguments(task: task, mode: mode, effort: effort, model: model, addDirs: addDirs,
                                     timeoutSeconds: timeoutSeconds)
        let outcome = await ProcessGroupRunner.capture(executable: executable, arguments: args,
                                                       environment: ExternalHarness.childEnvironment(base: baseEnvironment),
                                                       currentDirectory: workspace, stdin: Data(),
                                                       timeoutSeconds: Double(timeoutSeconds), registry: registry)
        let stopped = Task.isCancelled
        return outcome.map { out in
            let parsed = Self.parse(out.stdout)
            let failed = out.status != 0 || parsed.isError || out.timedOut || stopped
            let stderr = String(decoding: out.stderr.suffix(Self.stderrTailBytes), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let text = OutputCap.cap(parsed.text)
            return ExternalHarnessResult(text: note.map { $0 + "\n\n" + text } ?? text, exitStatus: out.status, failed: failed,
                                         timedOut: out.timedOut, stopped: stopped && !out.timedOut,
                                         errorTail: failed && !stderr.isEmpty ? stderr : nil)
        }
    }

    /// The final text from `--output-format json`: one object whose `result` is the answer and whose `is_error` says it
    /// failed. A last-line object is taken too, for a CLI that prints log lines first; anything else is the raw text.
    static func parse(_ stdout: Data) -> (text: String, isError: Bool) {
        let raw = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        for candidate in [raw, raw.split(separator: "\n").last.map(String.init) ?? ""] where !candidate.isEmpty {
            if let object = try? JSONSerialization.jsonObject(with: Data(candidate.utf8)) as? [String: Any],
               let result = object["result"] as? String {
                return (result, object["is_error"] as? Bool ?? false)
            }
        }
        return (raw, false)
    }
}
