import Testing
import Foundation
@testable import IrisKit

/// #1520: a fleet dev on an unattended loop is tainted by its first brief (a peer message arrives as outside text), so
/// every `vcs` write on its ticks used to be refused outright (#1435's taint gate), with nothing raised for Brian. The
/// write is now held like any other call an unattended loop can't make (#1425/#1462): one Inbox item with the exact
/// call bound to it, which runs on Brian's "Run it once" and not on "Don't run it".
@MainActor
@Suite("An unattended loop's tainted vcs write is held for the Inbox (#1520)", .serialized, .timeLimit(.minutes(1)))
struct VCSLoopHoldTests {
    final class Recorder: GitHubTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [String] = []
        var sent: [String] { lock.withLock { _sent } }
        func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { _sent.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")") }
            // pr_create compares the branch with main first (a clean diff), then opens the draft.
            let reply: [String: Any] = request.url?.path.contains("/compare/") == true ? ["files": [["filename": "Sources/x.swift"]]]
                // A PR's own page: its head is another role's branch (#1534's target fact).
                : request.httpMethod == "GET" && request.url?.path.contains("/pulls/") == true
                    ? ["number": 9, "state": "open", "draft": true,
                       "head": ["ref": "agent/dev-b/1522-devhome-store", "repo": ["full_name": "sackheads/iris"]],
                       "base": ["ref": "main", "repo": ["full_name": "sackheads/iris"]]]
                : ["number": 9, "html_url": "https://github.com/sackheads/iris/pull/9"]
            return (try JSONSerialization.data(withJSONObject: reply),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func scoped(_ transport: Recorder) throws -> VCSTool.Scoped {
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
        keychain.replaceSecrets(["token": "ghp_TestToken1234567890abcdef"], service: KeychainManager.githubService)
        let client = GitHubProxyClient(keychain: keychain, isRepoAllowed: { $0 == "sackheads/iris" }, transport: transport)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1520-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VCSTool.Scoped(client: client, mirror: .shared, policy: VCSPolicyStore(file: dir.appendingPathComponent("vcs-policy.json")))
    }

    private func state() throws -> AppState {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        return state
    }

    /// A dev's conversation: the role, its loop, and the taint its brief left (`sanitizeArrival` marks a peer's
    /// message `.outside`; `.fleetCode` is what a review of the other dev's PR leaves, #1466).
    private func dev(_ state: AppState, unattended: Bool = true, taint: TaintSource = .outside) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].role = "dev-a"
        state.conversations[idx].loop = ConversationLoop(prompt: "continue your brief", intervalSeconds: 600, cap: 5, unattended: unattended)
        state.markConversationReadUntrusted(id, source: taint)
        return id
    }

    private static let args: [String: JSONValue] = ["action": .string("pr_create"), "repo": .string("sackheads/iris"),
                                                    "head": .string("agent/dev-a/fix-1"), "title": .string("fix: one"),
                                                    "body": .string("Closes #1.")]

    private func reply(_ parts: [Part]) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: parts))], usageMetadata: nil)
    }

    /// One tick in which the model calls `vcs pr_create`; returns the engine and what the dispatcher answered.
    private func tick(_ state: AppState, _ id: UUID, _ scoped: VCSTool.Scoped, principal: Principal = .main,
                      args: [String: JSONValue] = Self.args) async throws -> (IrisEngine, String) {
        let call = Part(text: nil, functionCall: FunctionCall(name: VCSTool.name, args: args), functionResponse: nil,
                        thought_signature: nil, thoughtSignature: nil)
        let engine = IrisEngine(state: state, tier: .medium, principal: principal,
                                client: FakeLLMClient(responses: [reply([call]), reply([Part(text: "left it for the owner")])]),
                                retryDelays: [], protectionEnabled: false, sessionPeerCount: 0, githubToolsEnabled: true)
        // A delegate takes the mark of the tick that started it (`UnattendedLoop.turn`), so it's set here for every principal.
        try await UnattendedLoop.$turn.withValue(true) {
            try await VCSTool.$scoped.withValue(scoped) {
                let turn = Task { await engine.processInput("tick", source: IrisEngine.loopSource, conversationId: id) }
                try await value(of: turn)
            }
        }
        let results = state.conversations.first { $0.id == id }?.history.flatMap(\.parts).compactMap(\.functionResponse)
            .compactMap { $0.response["result"]?.stringValue } ?? []
        return (engine, results.joined(separator: "\n"))
    }

    @Test("a tainted dev's pr_create on an unattended tick is held, not refused: one Inbox item bound to the exact call, nothing sent",
          arguments: [TaintSource.outside, .fleetCode])
    func held(_ taint: TaintSource) async throws {
        let state = try state(), recorder = Recorder()
        let id = dev(state, taint: taint)
        let (_, result) = try await tick(state, id, try scoped(recorder))
        #expect(result.contains("Not run: this loop runs unattended"), Comment(rawValue: result))
        #expect(!result.contains("has read outside text"), "the old outright refusal")
        #expect(recorder.sent.isEmpty, "nothing reached GitHub")
        let items = try state.store.inbox.openItems()
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.emitterTainted && item.options.map(\.id) == [UnattendedLoop.runOnceOption, UnattendedLoop.dontRunOption],
                "the taint gate isn't a rule, so there's no Always allow")
        #expect(item.situation.contains("pr_create") && item.situation.contains("Closes #1.") && item.situation.contains(VCSTool.loopHeldReason),
                "Brian reads every argument he'd be sending")
        let bound = try #require(try state.store.inbox.loopCall(itemId: item.id))
        #expect(bound.conversationId == id && bound.call.toolName == VCSTool.name && bound.call.args == Self.args)
    }

    @Test("#1534: with the fleet judge on, its APPROVE sends the write, with no Inbox item, and the pill shows the judge's approval")
    func judgeApprovedVCSWriteIsRecorded() async throws {
        let state = try state()
        let suite = "iris-1534-vcs-\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        config.judgeFleetLoops = true
        state.fleetJudgeConfig = { config }
        let judge = FleetJudgeWiringTests.Judge("APPROVE")
        state.fleetJudgeFactory = { _ in .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium")) }
        let id = dev(state)
        let ws = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1534-vcs-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        state.conversations[state.conversations.firstIndex { $0.id == id }!].workspacePath = ws.path
        let recorder = Recorder()
        _ = try await tick(state, id, try scoped(recorder))
        #expect(recorder.sent.contains("POST /repos/sackheads/iris/pulls"), "the judged write reached GitHub")
        #expect(judge.prompts.first?.contains("Closes #1.") == true, "the judge read every word it sends")
        #expect(try state.store.inbox.openItems().isEmpty)
        let approvals = state.conversations.first { $0.id == id }?.messages.compactMap(\.approval) ?? []
        #expect(approvals.contains { $0.line?.hasPrefix("Approved by the fleet judge") == true }, "the pill shows the judge's approval, not ungated")
    }

    @Test("#1582: a vcs write the judge's provider refuses as unsafe is refused quietly: told why, no Inbox item, nothing sent")
    func safetyRefusedVCSWriteIsQuiet() async throws {
        let state = try state()
        let suite = "iris-1582-vcs-\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        config.judgeFleetLoops = true
        state.fleetJudgeConfig = { config }
        state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: JudgeRefusalTests.Refusing("blockReason: SAFETY"), provider: .gemini,
                                     model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        let id = dev(state)
        let ws = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1582-vcs-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        state.conversations[state.conversations.firstIndex { $0.id == id }!].workspacePath = ws.path
        let recorder = Recorder()
        let (_, result) = try await tick(state, id, try scoped(recorder))
        #expect(result.contains(FleetJudge.safetyRefusedResult(tool: VCSTool.name)), Comment(rawValue: result))
        #expect(!recorder.sent.contains { $0.hasPrefix("POST") }, "nothing reached GitHub")
        #expect(try state.store.inbox.openItems().isEmpty)
        #expect(state.conversations.first { $0.id == id }?.fleetJudgeDenied == false)
    }

    @Test("#1534: a judged pr_ready tells the judge the PR's head as GitHub reports it, and whose it is")
    func judgedReadyCarriesTheTarget() async throws {
        let state = try state()
        let suite = "iris-1534-target-\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        config.judgeFleetLoops = true
        state.fleetJudgeConfig = { config }
        let judge = FleetJudgeWiringTests.Judge("ESCALATE")
        state.fleetJudgeFactory = { _ in .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium")) }
        let id = dev(state)
        let ws = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1534-target-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }
        state.conversations[state.conversations.firstIndex { $0.id == id }!].workspacePath = ws.path
        var records: [LoopApprovalRecord] = []
        state.loopApprovalSink = { records.append($0) }
        let recorder = Recorder()
        _ = try await tick(state, id, try scoped(recorder), args: ["action": .string("pr_ready"), "repo": .string("sackheads/iris"), "pr": .int(9)])
        let prompt = try #require(judge.prompts.first)
        #expect(prompt.contains("the branch this call acts on: agent/dev-b/1522-devhome-store, another fleet role's branch"), "\(prompt)")
        #expect(recorder.sent.contains("GET /repos/sackheads/iris/pulls/9"), "read from GitHub, not the call")
        // The target-fact call logs the judge's class too (#1565 after #1558, the planner's check).
        let line = try #require(records.first { $0.tool == VCSTool.name })
        #expect(line.judge == "escalate" && line.shape == "vcs pr_ready" && line.role == "dev-a" && !line.approved)
    }

    @Test("#1534: a vcs write's log line: judged (class, role, action shape, approved) and, with the judge off, the plain hold")
    func vcsLogLine() async throws {
        for on in [true, false] {
            let state = try state()
            let suite = "iris-1534-log-\(UUID().uuidString)"
            defer {
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            }
            let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
            config.judgeFleetLoops = on
            state.fleetJudgeConfig = { config }
            state.fleetJudgeFactory = { _ in
                .success(FleetJudge.Live(engine: FleetJudgeWiringTests.Judge("APPROVE"), provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
            }
            var records: [LoopApprovalRecord] = []
            state.loopApprovalSink = { records.append($0) }
            let id = dev(state)
            let ws = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1534-log-ws-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: ws) }
            state.conversations[state.conversations.firstIndex { $0.id == id }!].workspacePath = ws.path
            _ = try await tick(state, id, try scoped(Recorder()))
            let vcs = records.filter { $0.tool == VCSTool.name }
            #expect(vcs.count == 1, "one line per vcs write: \(records.map(\.tool))")
            let line = try #require(vcs.first)
            #expect(line.shape == "vcs pr_create" && line.role == "dev-a", "the action, never the repo or branch")
            if on {
                #expect(line.judge == "approve" && line.layer == "fleet-judge" && line.approved)
            } else {
                #expect(line.judge == nil && line.layer == "unattended-held" && !line.approved)
            }
        }
    }

    @Test("Run it once sends exactly the held call; Don't run it sends nothing")
    func answers() async throws {
        for (choice, runs) in [(UnattendedLoop.runOnceOption, true), (UnattendedLoop.dontRunOption, false)] {
            let state = try state(), recorder = Recorder()
            let id = dev(state)
            let scoped = try scoped(recorder)
            let (engine, _) = try await tick(state, id, scoped)
            let item = try #require(try state.store.inbox.openItems().first)
            try await VCSTool.$scoped.withValue(scoped) {
                _ = await engine.submitInboxAnswer(itemId: item.id, choice: choice, freeText: nil, deliver: { _, _, _ in .delivered })
                if runs { try await value(of: try #require(engine.loopApprovalRunForTesting)) }
            }
            #expect(recorder.sent == (runs ? ["GET /repos/sackheads/iris/compare/main...agent/dev-a/fix-1", "POST /repos/sackheads/iris/pulls"] : []),
                    "\(choice): \(recorder.sent)")
            #expect(try state.store.inbox.loopCall(itemId: item.id)?.ran == true, "\(choice) spends the call either way")
        }
    }

    @Test("an attended loop's tick asks the owner live (#1926), with nothing held; an unattended tick with no role (no caller) is still refused as before")
    func otherTurnsUnchanged() async throws {
        let state = try state(), recorder = Recorder()
        let attended = dev(state, unattended: false)
        // #1926: the owner's own attended tick writes as their typed turn does: a live ask, not the Inbox. Denied here.
        let answering = Task { @MainActor in
            let deadline = TestClock.deadline(10)
            while TestClock.now() < deadline {
                if let request = state.pendingApprovals.first {
                    state.resolveApproval(id: request.id, .deny)
                    return request.humanOnly
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }
        let (_, result) = try await tick(state, attended, try scoped(recorder))
        #expect(try await value(of: answering), "it asked, human-only: \(result)")
        #expect(!result.contains("has read outside text"), "the old outright refusal: \(result)")
        #expect(try state.store.inbox.openItems().isEmpty && recorder.sent.isEmpty)
        // No role: no caller, so nothing for Brian to approve either; refused as before, with no item.
        let roleless = dev(state)
        state.conversations[state.conversations.firstIndex { $0.id == roleless }!].role = nil
        let (_, refused) = try await tick(state, roleless, try scoped(recorder))
        #expect(refused.contains(VCSTool.noCallerRefusal), Comment(rawValue: refused))
        #expect(try state.store.inbox.openItems().isEmpty && recorder.sent.isEmpty)
        // A delegate of an unattended tick (dev-3's review): a subagent has no vcs caller, so nothing is held for it.
        let delegated = dev(state)
        let (_, subagent) = try await tick(state, delegated, try scoped(recorder), principal: .subagent)
        #expect(!subagent.contains("Not run: this loop runs unattended"), Comment(rawValue: subagent))
        #expect(try state.store.inbox.openItems().isEmpty && recorder.sent.isEmpty)
    }
}
