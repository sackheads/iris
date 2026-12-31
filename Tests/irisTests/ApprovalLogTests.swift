import Testing
import Foundation
@testable import IrisKit

/// #1897 part 2: every gated call in a user-facing conversation writes exactly one line of `logs/approvals.jsonl`, whatever
/// its outcome, with the gate that asked and how the ask ended; a background conversation writes none, and a delegate's
/// line goes under its root. Fixed words and shapes only.
@MainActor
@Suite("The approval log records one line per gated call (#1897)", .serialized, .timeLimit(.minutes(1)))
struct ApprovalLogTests {
    private final class Sink {
        var records: [ApprovalRecord] = []
        var loop: [LoopApprovalRecord] = []
    }

    private final class Vibecop: AuxiliaryInferenceEngine, @unchecked Sendable {
        let reply: String
        init(_ decision: String) { reply = #"{"decision":"\#(decision)","reason":"model words ghp_secret"}"# }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String { reply }
    }

    /// A Vibecop still deciding: it says it started, then waits for the call's cancellation.
    private final class SlowVibecop: AuxiliaryInferenceEngine, @unchecked Sendable {
        private let lock = NSLock()
        private var began = false
        var started: Bool { lock.withLock { began } }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            lock.withLock { began = true }
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return #"{"decision":"APPROVE","reason":"late"}"#
        }
    }

    private struct World {
        let state: AppState
        let sink: Sink
        let root: URL
        let cid: UUID
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(yolo: Bool = false) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1897-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        state.hostLookupOverride = {
            ReadOnlyCommand.HostLookup(path: "/bin:/usr/bin", cwd: "/tmp", home: root.path,
                                       isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
        }
        let sink = Sink()
        state.approvalSink = { sink.records.append($0) }
        state.loopApprovalSink = { sink.loop.append($0) }
        let cid = state.createNewConversation(isBackground: false, select: true)
        state.setWorkspace(for: cid, path: root.path)
        if yolo { state.sendMessage("/yolo on") }
        return World(state: state, sink: sink, root: root, cid: cid)
    }

    /// Runs one call through the ladder, answering its dialog with `answer` when it asks (nil: don't answer, the caller ends it).
    private func call(_ w: World, _ details: String, in cid: UUID? = nil, vibecop: Vibecop? = nil, humanOnly: Bool = false,
                      answer: AppState.ApprovalResolution? = .approve) async throws -> AppState.ApprovalSource? {
        let state = w.state, id = cid ?? w.cid, root = w.root
        let task = Task { @MainActor in
            await AuxiliaryModelManager.$scopedEngines.withValue(vibecop.map { ["vibecop": $0] } ?? [:]) {
                await state.requestApprovalSource(toolName: "run_command", details: details, workspace: root.path, conversationId: id,
                                                  vibecopEnabled: vibecop != nil, humanOnly: humanOnly, isOwner: true)
            }
        }
        if let answer {
            let deadline = TestClock.deadline(5)
            while state.pendingApprovals.isEmpty, w.sink.records.isEmpty, TestClock.now() < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            if let request = state.pendingApprovals.first { state.resolveApproval(id: request.id, answer) }
        }
        return try await value(of: task)
    }

    private func waitForAsk(_ state: AppState) async throws -> ToolApprovalRequest {
        let deadline = TestClock.deadline(5)
        while state.pendingApprovals.isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        return try #require(state.pendingApprovals.first)
    }

    @Test("a saved rule's approval is one line, by shape, with its layer")
    func approvedByRule() async throws {
        let w = try world(); defer { w.tearDown() }
        w.state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "swift test", match: .prefix)])
        _ = try await call(w, "swift test --filter SecretSauce12345", answer: nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .approved && r.layer == "allowlist-prefix" && r.shape == "swift test" && r.reason == nil)
        #expect(r.conversationId == w.cid && r.delegateId == nil && r.ownerTurn && !r.yolo)
        #expect(w.sink.loop.isEmpty, "a conversation with no loop writes nothing to loop-approvals.jsonl")
        #expect(!String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains("SecretSauce"))
    }

    @Test("/yolo's approval is one line with the yolo layer")
    func approvedByYolo() async throws {
        let w = try world(yolo: true); defer { w.tearDown() }
        _ = try await call(w, "touch notes.txt", answer: nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1 && r.outcome == .approved && r.layer == "yolo" && r.yolo)
    }

    @Test("an ask /yolo doesn't skip records its gate, that /yolo was on, and the click")
    func askedUnderYolo() async throws {
        let w = try world(yolo: true); defer { w.tearDown() }
        _ = try await call(w, "gh pr merge 5", answer: .approve)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .approved && r.layer == "person" && r.reason == "codeHostCommand" && r.yolo)
        #expect((r.waitSeconds ?? -1) >= 0)
    }

    @Test("a Deny is one line: denied, with the gate that asked (F3)")
    func denied() async throws {
        let w = try world(); defer { w.tearDown() }
        #expect(try await call(w, "touch notes.txt", answer: .deny) == nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .denied && r.layer == "person-denied" && r.reason == "vibecopOff" && !r.vibecop)
    }

    @Test("a Stop while the dialog is up is one line: stopped, not denied")
    func stopped() async throws {
        let w = try world(); defer { w.tearDown() }
        let state = w.state, cid = w.cid, root = w.root
        let task = Task { @MainActor in
            await state.requestApprovalSource(toolName: "run_command", details: "touch notes.txt", workspace: root.path,
                                              conversationId: cid, vibecopEnabled: false, isOwner: true)
        }
        _ = try await waitForAsk(state)
        task.cancel()
        #expect(try await value(of: task) == nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1 && r.outcome == .stopped && r.reason == "vibecopOff")
        #expect(r.layer == "stopped", "nobody clicked Deny (#1930)")
    }

    @Test("a subagent's timeout with its call on the dialog is one line under the root: timed out")
    func delegateTimedOut() async throws {
        let w = try world(); defer { w.tearDown() }
        let child = w.state.createNewConversation(isBackground: false, select: false)
        w.state.linkDelegate(child, of: w.cid)
        let state = w.state, root = w.root
        let task = Task { @MainActor in
            await state.requestApprovalSource(toolName: "run_command", details: "touch notes.txt", workspace: root.path,
                                              conversationId: child, vibecopEnabled: false, isOwner: true)
        }
        _ = try await waitForAsk(state)
        state.denyPendingApprovals(for: child, outcome: .timedOut)
        #expect(try await value(of: task) == nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1 && r.outcome == .timedOut && r.layer == "timed-out")
        #expect(r.conversationId == w.cid && r.delegateId == child, "a delegate's call is logged under its root")
    }

    @Test("a Stop while Vibecop is still deciding is one line: stopped before the ask, not refused (#1930)")
    func stoppedBeforeAsk() async throws {
        let w = try world(); defer { w.tearDown() }
        let state = w.state, cid = w.cid, root = w.root, vibecop = SlowVibecop()
        let task = Task { @MainActor in
            await AuxiliaryModelManager.$scopedEngines.withValue(["vibecop": vibecop]) {
                await state.requestApprovalSource(toolName: "run_command", details: "touch notes.txt", workspace: root.path,
                                                  conversationId: cid, vibecopEnabled: true, isOwner: true)
            }
        }
        let deadline = TestClock.deadline(5)
        while !vibecop.started, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(vibecop.started)
        task.cancel()
        #expect(try await value(of: task) == nil)
        #expect(state.pendingApprovals.isEmpty, "nothing was asked")
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .stopped && r.layer == "stopped-before-ask" && r.waitSeconds == nil)
    }

    @Test("a Vibecop DENY on a call that was also cancelled stays refused, not stopped (#1930, dev-2's review)")
    func cancelledVibecopDenyStaysRefused() {
        let probe = LoopApprovalProbe()
        probe.noteVibecopDenied()
        #expect(ApprovalRecord.outcome(nil, probe: probe, cancelled: true) == .refused)
        #expect(ApprovalRecord.layer(nil, probe: probe, cancelled: true) == "vibecop-denied")
        let plain = LoopApprovalProbe()
        #expect(ApprovalRecord.outcome(nil, probe: plain, cancelled: true) == .stopped, "the control: nothing refused it")
    }

    @Test("a send that Allow in This Conversation lets run is one line: approved, by the exemption, with the outbound gate's reason (#1930, #1938)")
    func exemptionSend() async throws {
        let w = try world(); defer { w.tearDown() }
        let send = "testsrv___post_message", args: [String: JSONValue] = ["to": .string("someone@example.com"), "body": .string("hi")]
        w.state.markConversationReadUntrusted(w.cid)
        w.state.allowOutboundInConversation(send, conversationId: w.cid)
        let engine = IrisEngine(state: w.state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1)
        let gate = await engine.outboundGate(FunctionCall(name: send, args: args), conversationId: w.cid, workspacePath: nil,
                                             isUnattended: false)
        #expect(gate == .approved(ToolApproval(layer: .exemption, detail: "conversation")))
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .approved && r.layer == "exemption" && r.tool == send && r.shape == send && r.reason == "outsideSend")
        #expect(!String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains("someone@"))
    }

    @Test("the exemption's line names the same reason as the ask its Allow in This Conversation answered (#1938)")
    func exemptionReasonMatchesTheAsk() async throws {
        let w = try world(); defer { w.tearDown() }
        let send = "testsrv___post_message", args: [String: JSONValue] = ["to": .string("a@example.com"), "body": .string("hi")]
        w.state.markConversationReadUntrusted(w.cid)
        let engine = IrisEngine(state: w.state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1)
        let state = w.state, cid = w.cid
        let first = Task { await engine.outboundGate(FunctionCall(name: send, args: args), conversationId: cid, workspacePath: nil,
                                                     isUnattended: false) }
        let request = try await waitForAsk(state)
        state.resolveApproval(id: request.id, .allowInConversation)
        _ = try await value(of: first)
        let second = await engine.outboundGate(FunctionCall(name: send, args: args), conversationId: cid, workspacePath: nil,
                                               isUnattended: false)
        #expect(second == .approved(ToolApproval(layer: .exemption, detail: "conversation")))
        #expect(w.sink.records.count == 2, "\(w.sink.records.map(\.layer))")
        let ask = try #require(w.sink.records.first), exempt = try #require(w.sink.records.last)
        #expect(exempt.layer == "exemption" && ask.layer != "exemption")
        #expect(ask.reason == "outsideSend" && exempt.reason == ask.reason, "ask \(ask.reason ?? "nil"), exemption \(exempt.reason ?? "nil")")
    }

    @Test("the outbound ask and its exemption share one gate choice: delegate_external's own, outsideSend for the rest (#1938)")
    func outboundAskGate() {
        #expect(AppState.outboundAskGate(DelegateExternalTool.name) == .externalDelegate)
        for tool in ["testsrv___post_message", "gmail_send_email", VCSTool.name, AskPeerTool.name] {
            #expect(AppState.outboundAskGate(tool) == .outsideSend, "\(tool)")
        }
    }

    @Test("a job's exemption send writes no line: a job run is background, and approvals.jsonl is the user-facing log (#1897, #1938)")
    func jobExemptionWritesNothing() async throws {
        let w = try world(); defer { w.tearDown() }
        let send = "testsrv___post_message"
        let run = w.state.createNewConversation(isBackground: true, select: false)
        let idx = try #require(w.state.conversations.firstIndex { $0.id == run })
        w.state.conversations[idx].jobOutboundExemptions = [send]
        w.state.markConversationReadUntrusted(run)
        let engine = IrisEngine(state: w.state, tier: .medium, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1)
        let gate = await engine.outboundGate(FunctionCall(name: send, args: ["body": .string("hi")]), conversationId: run,
                                             workspacePath: nil, isUnattended: true)
        #expect(gate == .approved(ToolApproval(layer: .exemption, detail: "job")))
        #expect(w.sink.records.isEmpty)
    }

    @Test("Vibecop's DENY is one line: refused, with no ask and none of Vibecop's words")
    func refusedByVibecop() async throws {
        let w = try world(); defer { w.tearDown() }
        #expect(try await call(w, "touch notes.txt", vibecop: Vibecop("DENY"), answer: nil) == nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .refused && r.layer == "vibecop-denied" && r.reason == nil && r.vibecop && r.waitSeconds == nil)
        let line = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
        #expect(!line.contains("model words") && !line.contains("ghp_"))
    }

    @Test("an unattended loop's held call is one line in each log: held, with the gate that would have asked")
    func heldOnALoop() async throws {
        let w = try world(); defer { w.tearDown() }
        let idx = try #require(w.state.conversations.firstIndex { $0.id == w.cid })
        w.state.conversations[idx].loop = ConversationLoop(prompt: "check the board", intervalSeconds: 60, cap: 5)
        let state = w.state, cid = w.cid, root = w.root
        let source = await UnattendedLoop.$turn.withValue(true) {
            await state.requestApprovalSource(toolName: "run_command", details: "touch notes.txt", workspace: root.path,
                                              conversationId: cid, vibecopEnabled: false, isOwner: true)
        }
        #expect(source == nil)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1 && w.sink.loop.count == 1)
        #expect(r.outcome == .held && r.layer == "unattended-held" && r.reason == "vibecopOff")
        #expect(w.sink.loop.first?.layer == "unattended-held", "the loop log's line is as before")
    }

    @Test("a background conversation writes nothing, a loop on it or not")
    func backgroundWritesNothing() async throws {
        let w = try world(); defer { w.tearDown() }
        w.state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "swift build", match: .prefix)])
        let background = w.state.createNewConversation(isBackground: true, select: false)
        let idx = try #require(w.state.conversations.firstIndex { $0.id == background })
        w.state.conversations[idx].loop = ConversationLoop(prompt: "x", intervalSeconds: 60, cap: 5)
        for details in ["swift build", "touch notes.txt"] {
            _ = await w.state.requestApprovalSource(toolName: "run_command", details: details, workspace: w.root.path,
                                                    conversationId: background, vibecopEnabled: false, isOwner: true)
        }
        #expect(w.sink.records.isEmpty && w.sink.loop.isEmpty)
    }

    @Test("an ask raised outside the ladder records itself once, with its gate")
    func directAsk() async throws {
        let w = try world(); defer { w.tearDown() }
        let state = w.state, cid = w.cid
        let task = Task { @MainActor in
            await state.requestGuardBypass(conversationId: cid, path: "/tmp/lib/note.md", cause: "", scope: .allOutsideReads)
        }
        let request = try await waitForAsk(state)
        state.resolveApproval(id: request.id, .deny)
        #expect(try await value(of: task) == false)
        let r = try #require(w.sink.records.first)
        #expect(w.sink.records.count == 1)
        #expect(r.outcome == .denied && r.reason == "libraryRead" && r.tool == "read_file" && r.shape == "read_file")
    }

    /// The planner's rows: a command carrying a credential, or printing one, logs `exact`, never a prefix.
    @Test("a credential in the command logs exact", arguments: [
        "GH_TOKEN=ghp_0123456789abcdefghijklmnopqrstuvwxyzAB gh issue list",
        #"curl -H "Authorization: Bearer sk-ant-0123456789abcdefghij" https://example.com/api"#,
        "gh auth token",
        "OPENAI_API_KEY=sk-proj-0123456789abcdefghij0123456789 ./run.sh",
    ])
    func credentialShapes(details: String) {
        let shape = LoopApprovalRecord.shape(tool: "run_command", details: details)
        #expect(shape == "exact", "\(details) logged shape \(shape)")
        for marker in ["ghp_", "sk-ant", "sk-proj", "Bearer", "Authorization", "TOKEN=", "KEY=", "example.com"] {
            #expect(!shape.contains(marker), "\(details) logged shape \(shape)")
        }
    }

    @Test("the log rotates at its cap to approvals.1.jsonl, leaving loop-approvals.jsonl alone")
    func rotates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1897-rot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let record = ApprovalRecord(at: Date(), conversationId: UUID(), tool: "run_command", shape: "swift test",
                                    layer: "allowlist-prefix", outcome: .approved, yolo: false, vibecop: false, ownerTurn: true)
        for _ in 0..<3 { LoopApprovalProbe.appendToLog(record, file: "approvals", paths: IrisPaths(root: root), maxBytes: 1) }
        let logs = root.appendingPathComponent("logs")
        let current = try String(contentsOf: logs.appendingPathComponent("approvals.jsonl"), encoding: .utf8)
        let old = try String(contentsOf: logs.appendingPathComponent("approvals.1.jsonl"), encoding: .utf8)
        #expect(current.split(separator: "\n").count == 1 && old.split(separator: "\n").count == 1)
        #expect(!FileManager.default.fileExists(atPath: logs.appendingPathComponent("loop-approvals.jsonl").path))
        let decoded = try JSONDecoder.iso8601().decode(ApprovalRecord.self, from: Data(current.utf8))
        #expect(decoded.outcome == .approved)
    }
}

private extension JSONDecoder {
    static func iso8601() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
