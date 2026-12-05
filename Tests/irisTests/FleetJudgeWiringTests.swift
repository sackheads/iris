import Testing
import Foundation
@testable import IrisKit

/// #1534 S3: the fleet judge in an unattended loop's ladder. Only a role-holding loop's own call in its workspace, past
/// every hard line, with the toggle on and a qualifying judge, is judged. An exact APPROVE runs it as judged; anything
/// else holds it with the judge's reason, and a DENY stops judging in that conversation.
@MainActor
@Suite("The fleet judge decides a loop role's calls in its own workspace (#1534 S3)", .serialized, .timeLimit(.minutes(1)))
struct FleetJudgeWiringTests {
    final class Judge: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var _prompts: [String] = []
        let verdict: String
        init(_ verdict: String) { self.verdict = verdict }
        var prompts: [String] { lock.withLock { _prompts } }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            lock.withLock { _prompts.append(prompt) }
            return #"{"decision":"\#(verdict)","reason":"because"}"#
        }
    }

    private struct Rig {
        let state: AppState
        let root: URL
        let ws: URL
        let config: ConfigManager
        let suite: String
    }

    private func rig(on: Bool = true, judge: Judge?) throws -> Rig {
        let root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-1534s3-\(UUID().uuidString)")
        let ws = root.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: ws.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let paths = IrisPaths(root: root.appendingPathComponent("home/.iris"))
        state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        let suite = "iris-1534s3-\(UUID().uuidString)"
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        config.judgeFleetLoops = on
        state.fleetJudgeConfig = { config }
        state.fleetJudgeFactory = { _ in
            guard let judge else { return .failure(.noCredentials(.gemini)) }
            return .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        return Rig(state: state, root: root, ws: URL(fileURLWithPath: IrisPaths.realPath(ws.path)), config: config, suite: suite)
    }

    private func done(_ r: Rig) {
        UserDefaults(suiteName: r.suite)?.removePersistentDomain(forName: r.suite)
        IrisDefaults.removeSuiteFile(named: r.suite, in: IrisDefaults.preferencesDirectory)
        try? FileManager.default.removeItem(at: r.root)
    }

    private func loop(_ state: AppState, role: String? = "dev-a", tainted: Bool = true) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].role = role
        state.conversations[idx].loop = ConversationLoop(prompt: "continue your brief", intervalSeconds: 600, cap: 5, unattended: true)
        state.conversations[idx].hasUntrustedToolOutput = tainted
        state.conversations[idx].taintHasOutsideInput = tainted
        return id
    }

    private func call(_ r: Rig, _ id: UUID, tool: String, details: String, args: [String: JSONValue] = [:]) async -> AppState.ApprovalSource? {
        await UnattendedLoop.$turn.withValue(true) {
            await r.state.requestApprovalSource(toolName: tool, details: details, args: args, workspace: r.ws.path,
                                                conversationId: id, isOwner: true)
        }
    }

    @Test("APPROVE runs a write in the workspace, judged with its content, and a command as judged: its PATH and the workspace")
    func approves() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        let id = loop(r.state)
        let file = r.ws.appendingPathComponent("Sources/x.swift").path
        let write = await call(r, id, tool: "write_file", details: file, args: ["path": .string(file), "content": .string("let x = 1")])
        guard case .fleetJudge(_, let ws, let reason)? = write else { Issue.record("not judged: \(String(describing: write))"); return }
        #expect(ws == r.ws.path && reason == "because")
        #expect(judge.prompts.first?.contains("let x = 1") == true, "the judge reads the write's content (fork 2)")
        #expect(judge.prompts.first?.contains("outside text of an unrecorded kind") == true, "the conversation's taint, as a kind")
        let build = await call(r, id, tool: "run_command", details: "swift build", args: ["command": .string("swift build")])
        guard case .fleetJudge(let path, let ws2, _)? = build else { Issue.record("not judged: \(String(describing: build))"); return }
        #expect(!path.isEmpty && ws2 == r.ws.path)
        #expect(try r.state.store.inbox.openItems().isEmpty, "nothing reached the person")
        #expect(ToolApproval(try #require(build)).line?.hasPrefix("Approved by the fleet judge") == true)
    }

    @Test("each judged call's log line has the judge's class and the role; a call it didn't see has none (pilot counting)")
    func logLines() async throws {
        var lines: [(String, LoopApprovalRecord)] = []
        for verdict in ["APPROVE", "ESCALATE", "DENY", "GARBLE"] {
            let r = try rig(judge: Judge(verdict)); defer { done(r) }
            var records: [LoopApprovalRecord] = []
            r.state.loopApprovalSink = { records.append($0) }
            _ = await call(r, loop(r.state), tool: "run_command", details: "swift build", args: ["command": .string("swift build")])
            lines += records.map { (verdict, $0) }
        }
        let byVerdict = Dictionary(lines.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
        #expect(byVerdict["APPROVE"]?.judge == "approve" && byVerdict["APPROVE"]?.layer == "fleet-judge" && byVerdict["APPROVE"]?.approved == true)
        #expect(byVerdict["ESCALATE"]?.judge == "escalate" && byVerdict["ESCALATE"]?.layer == "unattended-held")
        #expect(byVerdict["DENY"]?.judge == "deny")
        #expect(byVerdict["GARBLE"]?.judge == "notAVerdict", "a reply that isn't a verdict fails closed, by name")
        #expect(lines.allSatisfy { $0.1.role == "dev-a" && $0.1.shape == "swift build" })
        // The toggle off: no judge class, the plain hold.
        let off = try rig(on: false, judge: Judge("APPROVE")); defer { done(off) }
        var records: [LoopApprovalRecord] = []
        off.state.loopApprovalSink = { records.append($0) }
        _ = await call(off, loop(off.state), tool: "run_command", details: "swift build", args: ["command": .string("swift build")])
        #expect(records.count == 1 && records[0].judge == nil && records[0].layer == "unattended-held")
    }

    @Test("#1582: a loop call the judge's provider refuses as unsafe is refused quietly: no item, no freeze, logged by its class")
    func safetyRefusalIsQuiet() async throws {
        let r = try rig(judge: nil); defer { done(r) }
        r.state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: JudgeRefusalTests.Refusing("finishReason: SAFETY"), provider: .gemini,
                                     model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        var records: [LoopApprovalRecord] = []
        r.state.loopApprovalSink = { records.append($0) }
        let id = loop(r.state)
        let outer = LoopApprovalProbe()
        let source = await LoopApprovalProbe.$current.withValue(outer) {
            await call(r, id, tool: "run_command", details: "swift build", args: ["command": .string("swift build")])
        }
        #expect(source == nil, "nothing runs")
        #expect(records.last?.judge == "safetyRefused" && records.last?.layer == "denied", "\(String(describing: records.last))")
        #expect(outer.judge == "safetyRefused", "the caller's probe learns why, for the result text")
        #expect(try r.state.store.inbox.openItems().isEmpty, "no Inbox item")
        #expect(r.state.conversations.first { $0.id == id }?.fleetJudgeDenied == false, "judging isn't stopped")
        // The next call is judged again.
        let judge = Judge("APPROVE")
        r.state.fleetJudgeFactory = { _ in .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium")) }
        let next = await call(r, id, tool: "run_command", details: "swift build", args: ["command": .string("swift build")])
        guard case .fleetJudge? = next else { Issue.record("not judged: \(String(describing: next))"); return }
        #expect(judge.prompts.count == 1)
    }

    @Test("#1582: on a real unattended tick, the model is told the judge's provider refused the call, not that it waits in the Inbox")
    func safetyRefusalResultOnATick() async throws {
        let r = try rig(judge: nil); defer { done(r) }
        r.state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: JudgeRefusalTests.Refusing("finishReason: SAFETY"), provider: .gemini,
                                     model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        let id = loop(r.state)
        r.state.conversations[r.state.conversations.firstIndex { $0.id == id }!].workspacePath = r.ws.path
        let file = r.ws.appendingPathComponent("Sources/x.swift").path
        let call = Part(text: nil, functionCall: FunctionCall(name: "write_file", args: ["path": .string(file), "content": .string("x")]),
                        functionResponse: nil, thought_signature: nil, thoughtSignature: nil)
        let engine = IrisEngine(state: r.state, tier: .medium,
                                client: FakeLLMClient(responses: [
                                    GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [call]))], usageMetadata: nil),
                                    GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))], usageMetadata: nil)]),
                                retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        try await UnattendedLoop.$turn.withValue(true) {
            let turn = Task { await engine.processInput("tick", source: IrisEngine.loopSource, conversationId: id) }
            try await value(of: turn)
        }
        let results = r.state.conversations.first { $0.id == id }?.history.flatMap(\.parts).compactMap(\.functionResponse)
            .compactMap { $0.response["result"]?.stringValue } ?? []
        #expect(results.last == FleetJudge.safetyRefusedResult(tool: "write_file"), "\(results)")
        #expect(!FileManager.default.fileExists(atPath: file), "nothing was written")
        #expect(try r.state.store.inbox.openItems().isEmpty)
    }

    @Test("the class names each way the judge fails closed; an old log line without judge or role still reads")
    func classesAndOldLines() throws {
        #expect(FleetJudge.judgeClass(.approve(reason: ""), .verdict) == "approve")
        #expect(FleetJudge.judgeClass(.hold(reason: ""), .verdict) == "escalate")
        #expect(FleetJudge.judgeClass(.deny(reason: ""), .verdict) == "deny")
        for outcome in [FleetJudge.Outcome.timedOut, .unreachable, .notAVerdict, .refused, .notAsked] {
            #expect(FleetJudge.judgeClass(.hold(reason: ""), outcome) == outcome.rawValue)
        }
        #expect(FleetJudge.judgeClass(.deny(reason: ""), .safetyRefused) == "safetyRefused", "#1582: its own class, not deny")
        let old = #"{"kind":"approval","at":0,"conversationId":"\#(UUID())","loopId":"\#(UUID())","tick":true,"ownerTurn":false,"tool":"write_file","shape":"write_file","tainted":false,"layer":"denied","asked":false,"approved":false}"#
        let record = try JSONDecoder().decode(LoopApprovalRecord.self, from: Data(old.utf8))
        #expect(record.judge == nil && record.role == nil)
    }

    @Test("not judged: the toggle off, no role, a hard line, or a sandboxed command; today's hold instead, and no judge call")
    func notJudged() async throws {
        let judge = Judge("APPROVE")
        let off = try rig(on: false, judge: judge); defer { done(off) }
        #expect(await call(off, loop(off.state), tool: "run_command", details: "swift build") == nil)
        let r = try rig(judge: judge); defer { done(r) }
        #expect(await call(r, loop(r.state, role: nil), tool: "run_command", details: "swift build") == nil)
        let id = loop(r.state)
        #expect(await call(r, id, tool: "write_file", details: "/etc/hosts", args: ["content": .string("x")]) == nil)
        #expect(await call(r, id, tool: "write_file", details: r.ws.appendingPathComponent("AGENTS.md").path, args: ["content": .string("x")]) == nil)
        #expect(await call(r, id, tool: "run_command", details: "git push origin x") == nil)
        let sandboxed = await UnattendedLoop.$turn.withValue(true) {
            await r.state.requestApprovalSource(toolName: "run_command", details: "swift build", workspace: r.ws.path,
                                                conversationId: id, inSandbox: true, isOwner: true)
        }
        _ = sandboxed
        // A call that isn't the owner's (the vcs path asks with `callIsOwner`).
        let notOwner = await UnattendedLoop.$turn.withValue(true) {
            await r.state.fleetJudgeOutcome(toolName: "run_command", details: "swift build", args: [:], workspace: r.ws.path,
                                            inSandbox: false, conversationId: id, isOwner: false)
        }
        #expect(notOwner == .notJudged)
        #expect(judge.prompts.isEmpty, "no call reached the judge")
    }

    @Test("ESCALATE holds with the judge's reason; DENY holds, sticks on the conversation, and stops judging there")
    func holdsAndDenies() async throws {
        let hold = try rig(judge: Judge("ESCALATE")); defer { done(hold) }
        let a = loop(hold.state)
        #expect(await call(hold, a, tool: "run_command", details: "swift build") == nil)
        let item = try #require(try hold.state.store.inbox.openItems().first)
        #expect(item.situation.contains("The fleet judge left it to you: because"))
        let denyJudge = Judge("DENY")
        let deny = try rig(judge: denyJudge); defer { done(deny) }
        let b = loop(deny.state)
        #expect(await call(deny, b, tool: "run_command", details: "swift build") == nil)
        #expect(deny.state.conversations.first { $0.id == b }?.fleetJudgeDenied == true)
        #expect(await call(deny, b, tool: "run_command", details: "swift test") == nil)
        #expect(denyJudge.prompts.count == 1, "after a DENY, nothing more there is judged")
        deny.state.clearFleetJudgeDenied(b)
        _ = await call(deny, b, tool: "run_command", details: "swift test")
        #expect(denyJudge.prompts.count == 2, "the person's clear lets it judge again")
    }

    @Test("no qualifying judge: today's holds, and the conversation is told once, not per call")
    func judgeOff() async throws {
        let r = try rig(judge: nil); defer { done(r) }
        let id = loop(r.state)
        _ = await call(r, id, tool: "run_command", details: "swift build")
        _ = await call(r, id, tool: "run_command", details: "swift test")
        let notices = r.state.conversations.first { $0.id == id }?.messages.filter { $0.content.contains("Judge fleet loops' calls is on") } ?? []
        #expect(notices.count == 1)
        #expect(FleetJudge.live(config: r.config, credentials: { _, _ in false }).failureReason == .noCredentials(.gemini)
                || r.config.primaryProvider != "Gemini", "no credentials, no judge")
    }

    @Test("a judged command runs zsh -f with its PATH and no credentials, never the pinned git-read path")
    func judgedSpawn() {
        let judged = ToolExecutor.JudgedRun(path: ["/usr/bin", "/bin"], workspace: "/tmp/ws")
        let spawn = ToolExecutor.hostSpawn("git commit -m x", restrictedPath: ["/usr/bin"], base: ["HOME": "/Users/x", "GH_TOKEN": "t", "PATH": "/x"],
                                           judged: judged)
        #expect(spawn.executable == "/bin/zsh" && spawn.arguments == ["-f", "-c", "git commit -m x"])
        #expect(spawn.environment["PATH"] == "/usr/bin:/bin" && spawn.environment["GH_TOKEN"] == nil)
        // Planner: a judged commit routes through Iris's git identity, as a person-approved one does.
        let routed = ToolExecutor.hostSpawn("git commit -m x", restrictedPath: nil, base: ["HOME": "/Users/x", "PATH": "/x"],
                                            gitIdentityRepos: ["o/r"], gitIdentityRoutingPath: "/h/.iris/config/routing-1", judged: judged)
        let person = ToolExecutor.hostSpawn("git commit -m x", restrictedPath: nil, base: ["HOME": "/Users/x", "PATH": "/x"],
                                            gitIdentityRepos: ["o/r"], gitIdentityRoutingPath: "/h/.iris/config/routing-1")
        let keys = { (e: [String: String]) in e.filter { $0.key.hasPrefix("GIT_CONFIG_") } }
        #expect(!keys(routed.environment).isEmpty && keys(routed.environment) == keys(person.environment))
        #expect(GitIdentityEnvironment.fragmentPath(beside: "/h/.iris/config/routing-1") == "/h/.iris/config/git-identity")
    }

    @Test("the batch's kinds: a sibling web read or MCP tool is told to the judge; a workspace read isn't")
    func batchKinds() {
        let kinds = IrisEngine.fleetJudgeBatchKinds([("search_web", ["query": .string("x")]),
                                                     (MCPManager.qualifiedName(server: "s", tool: "t"), [:]),
                                                     ("run_command", ["command": .string("ls")])], cwd: "/tmp/ws")
        #expect(kinds.contains(.web) && kinds.contains(.mcp))
        #expect(IrisEngine.fleetJudgeBatchKinds([("run_command", ["command": .string("ls")])], cwd: "/tmp/ws").isEmpty)
        // A sibling that returns only Iris's own words adds nothing (dev-1's review): a write, a vcs send.
        let write: (name: String, args: [String: JSONValue]) = ("write_file", ["path": .string("/tmp/ws/x"), "content": .string("x")])
        #expect(IrisEngine.fleetJudgeBatchKinds([write, ("run_command", ["command": .string("ls")]),
                                                 (VCSTool.name, ["action": .string("push")])], cwd: "/tmp/ws").isEmpty)
        #expect(IrisEngine.fleetJudgeBatchKinds([write, ("search_web", ["query": .string("x")])], cwd: "/tmp/ws") == [.web])
    }

    @Test("the Deny survives the store: written, read back, and a garbled value reads as denied")
    func denyPersists() throws {
        let store = try ConversationStore.inMemory()
        var c = Conversation(id: UUID(), title: "loop")
        c.fleetJudgeDenied = true
        var s = ChangeSet(); s.add(.created)
        try store.apply([ConversationWrite(id: c.id, snapshot: c, changes: s)])
        #expect(try store.loadAll().conversations.first?.fleetJudgeDenied == true)
        try store.rawWrite("UPDATE conversations SET fleetJudgeDenied = 'x' WHERE id = ?", arguments: [c.id.uuidString])
        #expect(try store.loadAll().conversations.first?.fleetJudgeDenied == true, "garbled is the cautious side")
        try store.rawWrite("UPDATE conversations SET fleetJudgeDenied = NULL WHERE id = ?", arguments: [c.id.uuidString])
        #expect(try store.loadAll().conversations.first?.fleetJudgeDenied == false, "an older row: never denied")
    }
}

private extension Result {
    var failureReason: Failure? { if case .failure(let f) = self { return f } else { return nil } }
}
