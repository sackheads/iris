import Foundation

struct HookConfig: Codable {
    let hooks: [String: [HookEvent]]
}

struct HookEvent: Codable {
    let matcher: String
    let hooks: [HookDefinition]
}

struct HookDefinition: Codable {
    let name: String?
    let type: String
    let command: String
    let timeout: Int?
    let description: String?
}

enum HookDecision {
    case proceed(modifiedData: Data?)
    case block(reason: String)
    case warning(message: String)
}

struct HookManager {
    static let shared = HookManager()

    /// Environment variables scrubbed before spawning any hook process so that
    /// provider API keys and Google OAuth secrets never leak into hook scripts.
    /// Narrower than a role command's strip on purpose (#1844, Brian's I-460): a hook is the owner's own script.
    static let sensitiveEnvKeys: [String] = [
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_CLIENT_ID",
        "GOOGLE_CLIENT_SECRET",
        "GOOGLE_ACCESS_TOKEN",
        "GOOGLE_REFRESH_TOKEN",
    ]

    var configPathOverride: String?

    /// #1066: a manager that runs nothing, whatever the owner's settings say. An MCP guest's engine
    /// holds this one, so a guest turn can fire none of the owner's commands and guest-influenced
    /// text never reaches a hook's stdin.
    var runsNothing = false

    static var inert: HookManager {
        var manager = HookManager()
        manager.runsNothing = true
        return manager
    }
    
    private var configPath: String {
        configPathOverride ?? IrisPaths.default.settingsJSON.path
    }
    
    private var config: HookConfig? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)) else { return nil }
        return try? JSONDecoder().decode(HookConfig.self, from: data)
    }
    
    // `useSandbox` is the caller's principal-based sandbox decision for command hooks: the main
    // agent forwards its resolved host-vs-sandboxed policy; subagents forward `true`. It is
    // threaded per-call (never stored) because the shared singleton fires hooks for concurrent
    // main/subagent turns. Defaults to `false` (host) for callers without a principal context
    // (e.g. SessionStart at conversation creation).
    func fireBeforeTool(toolName: String, args: [String: JSONValue], useSandbox: Bool = false) async -> HookDecision {
        return await fireEvent(eventName: "BeforeTool", targetMatcher: toolName, payload: try? JSONEncoder().encode(args), useSandbox: useSandbox)
    }

    func fireAfterTool(toolName: String, result: String, useSandbox: Bool = false) async -> HookDecision {
        let payload = ["result": result]
        return await fireEvent(eventName: "AfterTool", targetMatcher: toolName, payload: try? JSONSerialization.data(withJSONObject: payload), useSandbox: useSandbox)
    }

    func fireBeforeAgent(input: String, useSandbox: Bool = false) async -> HookDecision {
        let payload = ["input": input]
        return await fireEvent(eventName: "BeforeAgent", targetMatcher: "BeforeAgent", payload: try? JSONSerialization.data(withJSONObject: payload), useSandbox: useSandbox)
    }

    func fireBeforeModel(request: GeminiRequest, useSandbox: Bool = false) async -> HookDecision {
        return await fireEvent(eventName: "BeforeModel", targetMatcher: "BeforeModel", payload: Self.beforeModelPayload(request), useSandbox: useSandbox)
    }

    /// What a `BeforeModel` hook reads on stdin. Split out so a test can pin it without a hook.
    static func beforeModelPayload(_ request: GeminiRequest) -> Data? {
        try? JSONEncoder().encode(request)
    }

    func fireAfterModel(response: GeminiResponse, useSandbox: Bool = false) async -> HookDecision {
        return await fireEvent(eventName: "AfterModel", targetMatcher: "AfterModel", payload: try? JSONEncoder().encode(response), useSandbox: useSandbox)
    }

    func fireBeforeToolSelection(tools: [FunctionDeclaration], useSandbox: Bool = false) async -> HookDecision {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return await fireEvent(eventName: "BeforeToolSelection", targetMatcher: "BeforeToolSelection", payload: try? encoder.encode(tools), useSandbox: useSandbox)
    }

    func firePreCompress(history: [Content], useSandbox: Bool = false) async -> HookDecision {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return await fireEvent(eventName: "PreCompress", targetMatcher: "PreCompress", payload: try? encoder.encode(history), useSandbox: useSandbox)
    }

    /// #1421: after a history compaction, metadata only. The compacted span is never piped to a shell hook: it may be
    /// outside text. A fleet can use it to snapshot its own state file. Its decision is ignored: compaction has happened.
    func fireHistoryCompacted(_ event: HistoryCompactedEvent, useSandbox: Bool = false) async {
        _ = await fireEvent(eventName: "HistoryCompacted", targetMatcher: "HistoryCompacted",
                            payload: Self.historyCompactedPayload(event), useSandbox: useSandbox)
    }

    struct HistoryCompactedEvent: Codable, Equatable, Sendable {
        let conversationId: String
        /// "summarized", or "omitted" when the hard limit dropped turns with no summary.
        let kind: String
        let turns: Int
        let tokensBefore: Int
        let tokensAfter: Int
        let tainted: Bool
    }

    static func historyCompactedPayload(_ event: HistoryCompactedEvent) -> Data? {
        try? JSONEncoder().encode(event)
    }

    func fireNotification(title: String, body: String, useSandbox: Bool = false) async {
        let payload = ["title": title, "body": body]
        _ = await fireEvent(eventName: "Notification", targetMatcher: "Notification", payload: try? JSONSerialization.data(withJSONObject: payload), useSandbox: useSandbox)
    }

    func fireSessionStart(conversationId: UUID, useSandbox: Bool = false) async -> HookDecision {
        let payload = ["conversationId": conversationId.uuidString]
        return await fireEvent(eventName: "SessionStart", targetMatcher: "SessionStart", payload: try? JSONSerialization.data(withJSONObject: payload), useSandbox: useSandbox)
    }

    func fireAfterAgent(output: String, useSandbox: Bool = false) async -> HookDecision {
        let payload = ["output": output]
        return await fireEvent(eventName: "AfterAgent", targetMatcher: "AfterAgent", payload: try? JSONSerialization.data(withJSONObject: payload), useSandbox: useSandbox)
    }

    private func fireEvent(eventName: String, targetMatcher: String, payload: Data?, useSandbox: Bool = false) async -> HookDecision {
        guard !runsNothing else { return .proceed(modifiedData: nil) }
        guard let config = config, let eventHooks = config.hooks[eventName] else {
            return .proceed(modifiedData: nil) // No hooks registered — not counted
        }
        let __turnID = PerformanceProfiler.currentTurnID
        let __start = UptimeClock.live.now()   // uptime: a sleep is not time spent (#640)
        defer {
            PerformanceProfiler.shared.record(turnID: __turnID, category: .hooks,
                                              durationMs: UptimeClock.live.seconds(since: __start) * 1000.0)
        }

        var currentData = payload
        
        for eventConfig in eventHooks {
            // Check regex matcher
            guard let regex = try? NSRegularExpression(pattern: eventConfig.matcher),
                  regex.firstMatch(in: targetMatcher, range: NSRange(targetMatcher.startIndex..., in: targetMatcher)) != nil else {
                continue
            }
            
            for hook in eventConfig.hooks {
                if hook.type != "command" { continue }
                
                let decision = await executeCommandHook(hook: hook, payload: currentData, useSandbox: useSandbox,
                                                         gating: !Self.warnOnlyEvents.contains(eventName))
                switch decision {
                case .block:
                    return decision // Immediate hard block
                case .proceed(let modifiedData):
                    if let new = modifiedData {
                        currentData = new // Pass modified data to next hook
                    }
                case .warning:
                    // Treat as proceed, could log warning
                    break
                }
            }
        }
        
        return .proceed(modifiedData: currentData)
    }
    
    /// How long a hook gets when its definition sets no `timeout`.
    static let defaultTimeoutSeconds = 60

    private func executeCommandHook(hook: HookDefinition, payload: Data?, useSandbox: Bool = false,
                                    gating: Bool) async -> HookDecision {
        let executable: String
        let arguments: [String]
        // Named, so a timeout or a cancel can delete it: killing the `container run` client does
        // not stop the container (#353).
        var ephemeralContainer: (binary: String, name: String)? = nil
        if useSandbox {
            guard let containerPath = SandboxingManager.shared.containerBinaryPath else {
                return .block(reason: "Sandboxing enabled but container missing for hook execution.")
            }
            guard let name = ContainerNames.make(prefix: SandboxSessionManager.namePrefix, kind: "hook") else {
                return .block(reason: ContainerNames.tooLong(prefix: SandboxSessionManager.namePrefix, kind: "hook"))
            }
            // #1435 slice 4: Iris's image is built first; a build that fails blocks the hook with its reason.
            let image: String
            do { image = try await SandboxImage.resolve(ConfigManager.shared.sandboxImage) }
            catch { return .block(reason: "\(error)") }
            ephemeralContainer = (containerPath, name)
            executable = containerPath
            arguments = ["run", "--rm", "--name", name] + SandboxImage.identityArguments() + [image, "bash", "-c", hook.command]
        } else {
            executable = "/bin/zsh"
            arguments = ["-c", hook.command]
        }
        let timeout = hook.timeout ?? Self.defaultTimeoutSeconds
        // It carries `SandboxSessionManager.namePrefix`, so the launch sweep would take it for an
        // orphan; registered for its whole life, and one a crash left behind is still swept.
        if let ephemeralContainer, !(await EphemeralContainerRegistry.shared.register(ephemeralContainer.name)) {
            return .block(reason: LiveContainerNames.exitingError)
        }
        // Deleted by the runner's ladder once the client is dead, off the cooperative pool (#377);
        // the hook also gives the name back. Any other ending left nothing in the VM.
        let ephemeralName = ephemeralContainer?.name
        let onKilled: (@Sendable () -> Void)?
        if let binary = ephemeralContainer?.binary, let name = ephemeralName {
            onKilled = { EphemeralContainerRegistry.deleteNow(binary: binary, name: name) }
        } else {
            onKilled = nil
        }
        let outcome = await Self.runHookProcess(executable: executable, arguments: arguments,
                                                payload: payload, timeoutSeconds: Double(timeout), onKilled: onKilled)
        if let ephemeralContainer, (try? outcome.get())?.killed != true {
            await EphemeralContainerRegistry.shared.unregister(ephemeralContainer.name)
        }
        // A cancel kills the hook, so its verdict never arrived: fail closed, or a hook that would
        // have blocked lets the tool through as a warning (#364 review).
        if Task.isCancelled { return Self.cancelledDecision }
        return Self.decision(for: outcome, timeoutSeconds: timeout, gating: gating)
    }

    static let cancelledDecision = HookDecision.block(reason: "cancelled before the hook decided")

    /// Events where a block means nothing: their decision is discarded or only posts a notice.
    /// A hook its timeout killed warns here and fails closed on every other event, including
    /// one added later: an `AfterTool` or `PreCompress` hook may be redacting what goes to the
    /// provider, and an `AfterModel` block vetoes the tool calls (#452; docs/tool_hooks.md,
    /// "Timeouts and background jobs").
    static let warnOnlyEvents: Set<String> = ["Notification", "SessionStart", "AfterAgent"]

    /// Spawns one hook in a process group of its own (#364): the payload goes in on stdin while
    /// stdout and stderr drain, so neither side can fill a pipe and stall; on timeout or cancel
    /// the whole group gets SIGTERM, then SIGKILL; and a background job the hook left holding its
    /// pipes cannot keep the turn waiting. Secrets are scrubbed and the login-shell PATH applied.
    /// What a hook inherits from `base`: all of it but `sensitiveEnvKeys`. Its other tokens and a URL's credentials stay,
    /// since an owner's hook may need them (#1844, I-460); a role command and `delegate_external` get the wide strip.
    static func hookEnvironment(_ base: [String: String]) -> [String: String] {
        base.filter { !sensitiveEnvKeys.contains($0.key) }
    }

    /// `base`: the environment the hook inherits from, Iris's own; a test passes its own (dev-3's #1945 review).
    static func runHookProcess(executable: String, arguments: [String], payload: Data?, timeoutSeconds: Double,
                               onKilled: (@Sendable () -> Void)? = nil,
                               base: [String: String] = ProcessInfo.processInfo.environment) async -> Result<ProcessGroupRunner.Output, Error> {
        var env = hookEnvironment(base)
        env["GEMINI_CWD"] = FileManager.default.currentDirectoryPath
        env = BinaryResolver.commandEnvironment(base: env)
        return await ProcessGroupRunner.capture(executable: executable, arguments: arguments, environment: env,
                                                stdin: payload, timeoutSeconds: timeoutSeconds, onKilled: onKilled)
    }

    /// A hook its own timeout killed blocks, unless the event is warn-only; otherwise
    /// exit 2 blocks with stderr as the reason, exit 0 proceeds, with stdout as the new payload
    /// when it is JSON, and anything else is a warning.
    static func decision(for outcome: Result<ProcessGroupRunner.Output, Error>, timeoutSeconds: Int,
                         gating: Bool) -> HookDecision {
        let output: ProcessGroupRunner.Output
        switch outcome {
        case .success(let o): output = o
        case .failure(is CancellationError):
            return cancelledDecision
        case .failure(let error):
            return .warning(message: "Failed to spawn hook: \(error.localizedDescription)")
        }
        // Read before the status: a killed hook never gave its verdict, and its status can be 0
        // anyway (a `trap 'exit 0' TERM`, or a shell that outlives its child's SIGKILL by an
        // instant). Per docs/tool_hooks.md, "Timeouts and background jobs" (#452): it fails
        // closed, as a cancel does, so a hung redaction hook cannot let the unredacted payload
        // through; only on a warn-only event, whose decision nothing acts on, does it warn.
        if output.killed {
            let reason = output.timedOut ? "Hook timed out after \(timeoutSeconds) seconds" : "Hook was killed before it decided"
            return gating ? .block(reason: reason) : .warning(message: reason)
        }
        if output.status == 2 {
            let reason = String(data: output.stderr, encoding: .utf8) ?? "Unknown hook error"
            return .block(reason: reason.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if output.status == 0 {
            // Try parsing output as JSON to enforce the rule
            if output.stdout.isEmpty {
                return .proceed(modifiedData: nil)
            } else if (try? JSONSerialization.jsonObject(with: output.stdout)) != nil {
                return .proceed(modifiedData: output.stdout)
            } else {
                // Pollution = Warning/Failure, treated as proceed for now
                return .warning(message: "Hook output was not valid JSON")
            }
        } else {
            return .warning(message: "Hook exited with status \(output.status)")
        }
    }
}

/// The one-off containers in flight — a sandboxed hook's `<prefix>hook-*` and a session-less
/// `run_command`'s `<prefix>run-*` — which `SandboxSessionManager.reapOrphans` spares the way it
/// spares live sessions and gates (`GateContainerRegistry`). A snapshot, like that one.
actor EphemeralContainerRegistry {
    static let shared = EphemeralContainerRegistry()

    private var names: Set<String> = []
    /// The same names, readable without an actor hop by an exiting CLI (#463).
    private let live: LiveContainerNames

    init(live: LiveContainerNames = .shared) { self.live = live }

    /// False when the process is exiting (`LiveContainerNames` is closed): the one-off must not
    /// start, since nothing would delete it before `_exit` (#463).
    func register(_ name: String) -> Bool {
        guard live.add(name) else { return false }
        names.insert(name)
        return true
    }
    func unregister(_ name: String) { names.remove(name); live.remove(name) }
    func current() -> Set<String> { names }

    /// Deletes a one-off container whose client a kill ladder has just ended, then gives the name
    /// back to the sweep. Called from the ladder's own queue: the delete runs on a queue of its
    /// own, so it needs no pool thread, and only the bookkeeping after it waits for one (#377).
    nonisolated static func deleteNow(binary: String, name: String, registry: EphemeralContainerRegistry = .shared) {
        BlockingSpawn.detached(binary, ["delete", "--force", name],
                               timeoutSeconds: Double(CLIContainerRuntime.housekeepingTimeoutSeconds)) { _ in
            Task { await registry.unregister(name) }
        }
    }
}

/// Whether a hook's output differs from what it was given, compared as sorted-key JSON so a hook
/// that re-serialises its input unchanged is not a rewrite. `fireEvent` hands back the payload
/// itself whenever any hook is registered for the event, so `.proceed(data)` alone says nothing.
enum HookRewrite {
    static func changes<T: Encodable>(_ original: T, _ rewritten: T) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(original)) != (try? encoder.encode(rewritten))
    }
}
