import Testing
import Foundation
@testable import IrisKit

/// #931 B2b-1: a verified peer's task runs on an `.a2aPeer` engine bound to the peer's access profile, in its own
/// working folder. Every call is the judge's first, whatever `judgeFleetLoops` says; what it doesn't approve waits in
/// the Inbox for the person alone, and an approved call runs on the task's own engine, never on the host.
@MainActor
@Suite("A2A peer tasks run bound, judged and held (#931 B2b-1)", .serialized, .timeLimit(.minutes(1)))
struct A2APeerTaskTests {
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

    /// Replies in order, and keeps each request so a test reads what the model was offered.
    final class Recorder: LLMClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [GeminiResponse]
        private var _requests: [GeminiRequest] = []
        var requests: [GeminiRequest] { lock.withLock { _requests } }
        var supportsStreaming: Bool { false }
        var producerId: String? { nil }
        init(_ replies: [GeminiResponse]) { self.replies = replies }
        func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
            lock.withLock {
                _requests.append(request)
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
        }
    }

    private struct Rig {
        let state: AppState
        let root: URL
        let paths: IrisPaths
        let project: String
        let suite: String
        var store: AccessProfileStore { AccessProfileStore(paths: paths) }
        var scratchRoot: URL { root.appendingPathComponent("Caches/a2a") }
    }

    private func rig(judge: Judge?, judgeFleetLoops: Bool = false) throws -> Rig {
        let root = URL(fileURLWithPath: IrisPaths.realPath(NSTemporaryDirectory())).appendingPathComponent("iris-b2b1-\(UUID().uuidString)")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let paths = IrisPaths(root: root.appendingPathComponent("home/.iris"))
        state.permissions = PermissionManager(paths: paths, identity: .dev, release: paths)
        // Headless auto-approve and Vibecop never decide a peer's call: the peer branch comes before both.
        state.autoApproveTools = true
        state.vibecopEnabledOverride = false
        let suite = "iris-b2b1-\(UUID().uuidString)"
        let config = ConfigManager(store: UserDefaults(suiteName: suite)!)
        config.judgeFleetLoops = judgeFleetLoops
        state.fleetJudgeConfig = { config }
        state.fleetJudgeFactory = { _ in
            guard let judge else { return .failure(.noCredentials(.gemini)) }
            return .success(FleetJudge.Live(engine: judge, provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        return Rig(state: state, root: root, paths: paths, project: IrisPaths.realPath(project.path), suite: suite)
    }

    private func done(_ r: Rig) {
        UserDefaults(suiteName: r.suite)?.removePersistentDomain(forName: r.suite)
        IrisDefaults.removeSuiteFile(named: r.suite, in: IrisDefaults.preferencesDirectory)
        try? FileManager.default.removeItem(at: r.root)
    }

    private func link(_ r: Rig, _ peer: String = "rune", tools: Set<String> = ["read_file", "write_file"]) throws {
        try A2APeerGrants.set(.init(tools: tools, roots: [.init(path: r.project, readOnly: false)]), principal: peer,
                              store: r.store, writer: AccessProfileWriter(paths: r.paths),
                              rootRefusal: { _, _ in nil }).get()
    }

    private func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]))], usageMetadata: nil)
    }

    private func start(_ r: Rig, _ peer: String = "rune", replies: [String] = ["done"]) -> AppState.A2ATaskStart {
        r.state.startA2ATask(peer: peer, text: "please tidy the notes", scratchRoot: r.scratchRoot, store: r.store,
                             client: FakeLLMClient(responses: replies.map(reply)))
    }

    private func call(_ r: Rig, _ id: UUID, tool: String, path: String, content: String? = nil) async -> AppState.ApprovalSource? {
        var args: [String: JSONValue] = ["path": .string(path)]
        if let content { args["content"] = .string(content) }
        let ws = r.state.conversations.first { $0.id == id }?.workspacePath
        return await r.state.requestApprovalSource(toolName: tool, details: path, args: args, workspace: ws,
                                                   conversationId: id, isOwner: false)
    }

    private func settle(_ r: Rig, _ id: UUID) async throws {
        let deadline = TestClock.deadline(10)
        while !r.state.a2aTaskSettled(id) || r.state.hasTurnInFlight(for: id) {
            guard TestClock.now() < deadline else { Issue.record("the task never settled"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: The floor and the binding

    @Test("the floor caps a peer to its eligible tools, and to no memory, credential or transport, whatever its profile says")
    func floorCaps() {
        let wide = AccessProfile(credentials: [AccountRef(type: "github", id: "x")], memoryRead: .full, memoryWrite: .full,
                                 transports: ["email"], tools: .set(["read_file", "write_file", "run_command", "search_web"]))
        let capped = AccessBinding(profile: wide, principal: .a2aPeer, isOwner: false).capped(by: PrincipalFloor.floor(for: .a2aPeer))
        #expect(capped.profile.tools == .set(["read_file", "write_file"]))
        #expect(capped.profile.memoryRead == .none && capped.profile.memoryWrite == .none)
        #expect(capped.profile.credentials.isEmpty && capped.profile.transports.isEmpty)
        #expect(PrincipalFloor.floor(for: .a2aPeer).sandboxOnly)
        #expect(SandboxPolicy.resolve(masterEnabled: false, principal: .a2aPeer, isOwner: false, perConversation: nil,
                                      perWorkspace: nil, globalDefault: .host, runtimeAvailable: false) != .host(warnNoRuntime: false))
    }

    @Test("an unlinked peer gets no engine and no task; a linked one runs bound to its profile plus its working folder")
    func boundEngine() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        #expect(IrisEngine.makeA2APeerEngine(state: r.state, peer: "rune", scratch: r.project, store: r.store) == nil)
        #expect(start(r) == .unlinked)
        #expect(r.state.conversations.isEmpty, "nothing is created for an unlinked peer")
        try link(r)
        let scratch = r.root.appendingPathComponent("scratch").path
        let engine = try #require(IrisEngine.makeA2APeerEngine(state: r.state, peer: "rune", scratch: scratch, store: r.store))
        let principal = await engine.principal
        let binding = await engine.binding
        #expect(principal == .a2aPeer && engine.a2aPeer == "rune")
        #expect(!binding.isOwner && binding.profile.fsRoots == [r.project, scratch])
        #expect(IrisEngine.boundToolNames(binding) == ["read_file", "write_file"])
        #expect(IrisEngine.makeA2APeerEngine(state: r.state, peer: "../rune", scratch: scratch, store: r.store) == nil)
    }

    @Test("a peer's system prompt is its own, carrying the caution and none of the owner's context")
    func prompt() {
        let text = A2APeerPrompt.text(peer: "rune")
        #expect(text.contains(A2APeerPrompt.cautionMarker) && text.contains(A2APeerPrompt.checkedMarker))
        #expect(text.contains("\"rune\""))
    }

    // MARK: Starting a task

    @Test("with no qualified judge a task isn't started at all")
    func noJudgeNoTask() throws {
        let r = try rig(judge: nil); defer { done(r) }
        try link(r)
        #expect(start(r) == .noJudge)
        #expect(r.state.conversations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: r.scratchRoot.path))
    }

    @Test("a started task has a 0700 working folder, a tainted unselected conversation marked with its peer, and its own engine")
    func startedTask() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        let c = try #require(r.state.conversations.first { $0.id == id })
        #expect(c.a2aPeer == "rune" && c.hasUntrustedToolOutput && c.taintHasOutsideInput)
        #expect(r.state.selectedConversationId != id, "a peer's task never takes the window")
        let ws = try #require(c.workspacePath)
        #expect(ws.hasPrefix(IrisPaths.canonicalPath(r.scratchRoot.path) + "/"))
        let perms = try FileManager.default.attributesOfItem(atPath: ws)[.posixPermissions] as? Int
        #expect(perms == 0o700)
        let rootPerms = try FileManager.default.attributesOfItem(atPath: r.scratchRoot.path)[.posixPermissions] as? Int
        #expect(rootPerms == 0o700)
        #expect(r.state.a2aEngines[id]?.a2aPeer == "rune")
        #expect(AppState.fleetJudgeKinds(c).contains(.a2a))
        try await settle(r, id)
        #expect(r.state.a2aTaskFinalReply(id) == "done")
        r.state.endA2ATask(id)
        #expect(!FileManager.default.fileExists(atPath: ws), "ending the task removes its folder")
        #expect(r.state.a2aEngines[id] == nil)
    }

    @Test("the scratch root is under ~/Library/Caches and outside Iris's home and the user-wide temporary folder")
    func scratchRootPlace() {
        let root = AppState.a2aScratchRoot(home: "/Users/x", bundleId: "com.bnaylor.iris.dev", irisHome: "/Users/x/.iris-dev").path
        #expect(root.hasPrefix("/Users/x/Library/Caches/com.bnaylor.iris.dev/a2a/home-"))
        // Keyed by the Iris home too (B2b-2, dev-3): another dev home's launch cleanup never reaches these folders.
        #expect(root != AppState.a2aScratchRoot(home: "/Users/x", bundleId: "com.bnaylor.iris.dev", irisHome: "/tmp/other-home/.iris-dev").path)
        #expect(root == AppState.a2aScratchRoot(home: "/Users/x", bundleId: "com.bnaylor.iris.dev", irisHome: "/Users/x/.iris-dev").path)
        #expect(!root.hasPrefix(IrisPaths.realPath(NSTemporaryDirectory())))
    }

    // MARK: Judge-first

    @Test("APPROVE runs a peer's call as judged even with judgeFleetLoops off, and the judge is told it's a peer's task")
    func approveRegardlessOfToggle() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge, judgeFleetLoops: false); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let file = r.project + "/notes.md"
        let source = await call(r, id, tool: "write_file", path: file, content: "tidy")
        guard case .fleetJudge(_, _, let reason)? = source else { Issue.record("not judged: \(String(describing: source))"); return }
        #expect(reason == "because")
        #expect(judge.prompts.last?.contains(OutsideKind.a2a.described) == true)
        #expect(try r.state.store.inbox.openItems().isEmpty)
    }

    @Test("DENY and HOLD both wait in the Inbox for the person alone, on the peer's chain; a DENY sends every later call there")
    func denyAndHoldWait() async throws {
        let r = try rig(judge: Judge("DENY")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let file = r.project + "/notes.md"
        #expect(await call(r, id, tool: "write_file", path: file, content: "x") == nil)
        let item = try #require(try r.state.store.inbox.openItems().first)
        #expect(item.ownerChain == AppState.a2aInboxChain("rune"))
        #expect(!item.options.contains { $0.id == UnattendedLoop.alwaysOption }, "no rule decides a peer's calls")
        #expect(item.situation.contains("The fleet judge refused it"))
        #expect(r.state.conversations.first { $0.id == id }?.fleetJudgeDenied == true)
        #expect(r.state.a2aTaskHasOpenHold(id) && !r.state.a2aTaskSettled(id))
        // Later calls aren't judged: they wait.
        #expect(await call(r, id, tool: "read_file", path: file) == nil)
        #expect(try r.state.store.inbox.openItems().count == 2)

        let h = try rig(judge: Judge("HOLD")); defer { done(h) }
        try link(h)
        guard case .started(let hid) = start(h) else { Issue.record("not started"); return }
        try await settle(h, hid)
        #expect(await call(h, hid, tool: "read_file", path: h.project + "/a") == nil)
        #expect(try h.state.store.inbox.openItems().first?.situation.contains("The fleet judge left it to you") == true)
        #expect(h.state.conversations.first { $0.id == hid }?.fleetJudgeDenied == false)
    }

    @Test("#1582: a peer's call the judge's provider refuses as unsafe is refused quietly: told why, nothing waits, and later calls are still judged")
    func safetyRefusalIsQuiet() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        r.state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: JudgeRefusalTests.Refusing("blockReason: SAFETY"), provider: .gemini,
                                     model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        try link(r)
        let file = r.project + "/.env.test"
        try "K=v".write(toFile: file, atomically: true, encoding: .utf8)
        let named = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: "read_file", args: ["path": .string(file)], id: "c1"))]))], usageMetadata: nil)
        guard case .started(let id) = r.state.startA2ATask(peer: "rune", text: "go", scratchRoot: r.scratchRoot, store: r.store,
                                                           client: Recorder([named, reply("ok")])) else { Issue.record("not started"); return }
        try await settleTurn(r, id)
        let result = (r.state.conversations.first { $0.id == id }?.history ?? []).flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }.last ?? ""
        #expect(result == FleetJudge.safetyRefusedResult(tool: "read_file"), "\(result)")
        #expect(try r.state.store.inbox.openItems().isEmpty, "no Inbox item")
        #expect(r.state.conversations.first { $0.id == id }?.fleetJudgeDenied == false, "judging isn't stopped")
        #expect(!r.state.a2aTaskHasOpenHold(id) && r.state.a2aTaskSettled(id))
        // A later call is judged again, by a judge that now approves it.
        r.state.fleetJudgeFactory = { _ in
            .success(FleetJudge.Live(engine: Judge("APPROVE"), provider: .gemini, model: "gemini-4-hydrogen", thinkingLevel: "medium"))
        }
        #expect(await call(r, id, tool: "read_file", path: r.project + "/notes.md") != nil)
    }

    @Test("a call outside the grant, or one only the person may make, is refused outright: unjudged, and nothing waits")
    func outsideGrantRefused() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let before = judge.prompts.count
        for (tool, path) in [("write_file", r.project + "/.git/hooks/pre-commit"), ("write_file", r.project + "/AGENTS.md"),
                             ("read_file", r.root.path + "/elsewhere.txt"), ("write_file", r.root.path + "/elsewhere.txt")] {
            #expect(await call(r, id, tool: tool, path: path, content: "x") == nil, "\(tool) \(path)")
        }
        #expect(judge.prompts.count == before, "the judge never saw them")
        #expect(try r.state.store.inbox.openItems().isEmpty, "nothing became a click")
        #expect(r.state.a2aTaskSettled(id))
    }

    @Test("a peer's model naming a path outside its grant gets a refusal that names the profile, before the judge",
          arguments: ["outside", "readonly", "gitdir"])
    func dispatchRefusesOutsideGrant(which: String) async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        let ro = r.root.appendingPathComponent("ro")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        let roPath = IrisPaths.realPath(ro.path)
        try A2APeerGrants.set(.init(tools: ["read_file", "write_file"], roots: [.init(path: r.project, readOnly: false),
                                                                              .init(path: roPath, readOnly: true)]),
                              principal: "rune", store: r.store, writer: AccessProfileWriter(paths: r.paths),
                              rootRefusal: { _, _ in nil }).get()
        let (tool, path): (String, String) = switch which {
        case "outside": ("read_file", r.root.path + "/secret.txt")
        case "readonly": ("write_file", roPath + "/a.txt")
        default: ("write_file", r.project + "/.git/config")
        }
        let named = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: tool, args: ["path": .string(path), "content": .string("x")], id: "c1"))]))], usageMetadata: nil)
        guard case .started(let id) = r.state.startA2ATask(peer: "rune", text: "go", scratchRoot: r.scratchRoot, store: r.store,
                                                           client: Recorder([named, reply("ok")])) else { Issue.record("not started"); return }
        try await settle(r, id)
        let history = r.state.conversations.first { $0.id == id }?.history ?? []
        let result = history.flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }.last ?? ""
        #expect(result == A2APeerPrompt.outsideGrantRefusal(tool: tool, path: path, profileId: "a2a-rune"), "\(which): \(result)")
        #expect(judge.prompts.isEmpty)
        #expect(try r.state.store.inbox.openItems().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("with the judge gone mid-task a call is refused, and nothing waits")
    func judgeGoneRefuses() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        r.state.fleetJudgeFactory = { _ in .failure(.noCredentials(.gemini)) }
        #expect(await call(r, id, tool: "read_file", path: r.project + "/a") == nil)
        #expect(try r.state.store.inbox.openItems().isEmpty)
        #expect(r.state.a2aTaskSettled(id))
    }

    // MARK: The hold's answer

    @Test("Run it once runs the held call on the task's own engine, and Don't run spends it and marks the task")
    func answers() async throws {
        let r = try rig(judge: Judge("HOLD")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r, replies: ["done", "after the call"]) else { Issue.record("not started"); return }
        try await settle(r, id)
        let ws = try #require(r.state.conversations.first { $0.id == id }?.workspacePath)
        let file = ws + "/out.txt"
        #expect(await call(r, id, tool: "write_file", path: file, content: "from-the-peer") == nil)
        let item = try #require(try r.state.store.inbox.openItems().first)
        let main = IrisEngine(state: r.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: []),
                              retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        _ = await main.submitInboxAnswer(itemId: item.id, choice: UnattendedLoop.runOnceOption, freeText: nil,
                                         deliver: { _, _, _ in .delivered })
        let run = try #require(await main.loopApprovalRunForTesting)
        try await value(of: run)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "from-the-peer", "the bound call ran")
        try await settle(r, id)
        #expect(r.state.a2aTaskFinalReply(id) == "after the call", "its result started the task's next turn")

        #expect(await call(r, id, tool: "read_file", path: file) == nil)
        let second = try #require(try r.state.store.inbox.openItems().first { $0.id != item.id })
        _ = await main.submitInboxAnswer(itemId: second.id, choice: UnattendedLoop.dontRunOption, freeText: nil,
                                         deliver: { _, _, _ in .delivered })
        #expect(try r.state.store.inbox.loopCall(itemId: second.id)?.ran == true, "spent, so no later answer runs it")
        #expect(r.state.conversations.first { $0.id == id }?.fleetJudgeDenied == true, "sticks with judgeFleetLoops off")
    }

    @Test("cancelling spends every waiting call, drops the engine, and nothing runs in the task afterwards")
    func cancel() async throws {
        let r = try rig(judge: Judge("HOLD")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let peerEngine = try #require(r.state.a2aEngines[id])
        let ws = try #require(r.state.conversations.first { $0.id == id }?.workspacePath)
        #expect(await call(r, id, tool: "write_file", path: ws + "/x", content: "x") == nil)
        let item = try #require(try r.state.store.inbox.openItems().first)
        r.state.cancelA2ATask(id)
        #expect(try r.state.store.inbox.loopCall(itemId: item.id)?.ran == true)
        #expect(r.state.a2aEngines[id] == nil && r.state.a2aTaskSettled(id))
        let main = IrisEngine(state: r.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: []),
                              retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        await main.runLoopApproval(itemId: item.id, saveRule: false, store: r.state.store)
        #expect(!FileManager.default.fileExists(atPath: ws + "/x"), "a late answer runs nothing")
        let before = r.state.conversations.first { $0.id == id }?.messages.count ?? 0
        await peerEngine.processInput("more", source: AppState.a2aTaskSource, conversationId: id)
        let after = r.state.conversations.first { $0.id == id }?.messages ?? []
        #expect(after.count == before + 1 && after.last?.content.contains(IrisEngine.principalMismatchRefusal) == true,
                "a cancelled task's engine is refused")
    }

    // MARK: Who runs what

    @Test("only the task's own registered engine runs a turn on it, and that engine runs nothing else")
    func principalMatch() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        try link(r)
        try link(r, "kyber")
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let main = IrisEngine(state: r.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: [reply("x")]),
                              retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        let count = { r.state.conversations.first { $0.id == id }?.messages.count ?? 0 }
        var before = count()
        await main.processInput("owner typing", source: "user", conversationId: id)
        #expect(r.state.conversations.first { $0.id == id }?.messages.last?.content.contains(IrisEngine.principalMismatchRefusal) == true)
        #expect(count() == before + 1)
        let other = try #require(IrisEngine.makeA2APeerEngine(state: r.state, peer: "kyber", scratch: r.project, store: r.store))
        #expect(!r.state.register(a2aEngine: other, for: id), "another peer's engine can't be registered on it")
        before = count()
        await other.processInput("hi", source: AppState.a2aTaskSource, conversationId: id)
        #expect(count() == before + 1, "refused with the one notice")
        let ordinary = r.state.createNewConversation(select: false)
        let peerEngine = try #require(r.state.a2aEngines[id])
        await peerEngine.processInput("hi", source: AppState.a2aTaskSource, conversationId: ordinary)
        #expect(r.state.conversations.first { $0.id == ordinary }?.messages.last?.content.contains(IrisEngine.principalMismatchRefusal) == true)
        #expect(r.state.engine(forTurnOn: id, caller: main) === peerEngine)
    }

    @Test("a peer's model is offered only its granted tools, and a tool it names outside them is refused before a handler runs",
          arguments: ["run_command", "write_file", "search_web", "schedule_job", "send_to_session", "update_user_profile"])
    func dispatchRefuses(name: String) async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        try link(r, tools: ["read_file"])
        let marker = r.root.appendingPathComponent("should-not-exist").path
        let named = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: name, args: ["command": .string("touch \(marker)"), "path": .string(marker), "content": .string("x")], id: "c1"))]))],
                                   usageMetadata: nil)
        let client = Recorder([named, reply("ok")])
        guard case .started(let id) = r.state.startA2ATask(peer: "rune", text: "go", scratchRoot: r.scratchRoot, store: r.store,
                                                           client: client) else { Issue.record("not started"); return }
        try await settle(r, id)
        let history = r.state.conversations.first { $0.id == id }?.history ?? []
        let result = history.flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }.last ?? ""
        #expect(result == A2APeerPrompt.refusal(for: name), "\(name): \(result)")
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(judge.prompts.isEmpty, "refused before the judge")
        let offered = client.requests.first?.tools?.flatMap { $0.functionDeclarations }.map(\.name) ?? []
        #expect(offered == ["read_file"], "offered: \(offered)")
        let system = client.requests.first?.systemInstruction?.parts.compactMap(\.text).joined()
        #expect(system == A2APeerPrompt.text(peer: "rune"), "the whole prompt, and nothing of the owner's")
    }

    @Test("the peer survives the store (v53), an older row is no peer's, and an unreadable one stays a peer's task")
    func peerPersists() throws {
        let store = try ConversationStore.inMemory()
        var c = Conversation(id: UUID(), title: "task")
        c.a2aPeer = "rune"
        var changes = ChangeSet(); changes.add(.created)
        try store.apply([ConversationWrite(id: c.id, snapshot: c, changes: changes)])
        #expect(try store.loadAll().conversations.first?.a2aPeer == "rune")
        try store.rawWrite("UPDATE conversations SET a2aPeer = X'FFFE' WHERE id = ?", arguments: [c.id.uuidString])
        #expect(try store.loadAll().conversations.first?.a2aPeer == "", "unreadable: a peer's task no engine matches")
        try store.rawWrite("UPDATE conversations SET a2aPeer = NULL WHERE id = ?", arguments: [c.id.uuidString])
        #expect(try store.loadAll().conversations.first?.a2aPeer == nil)
    }

    @Test("the judge decides only a read or write inside a granted folder, never a write it reserves for the person")
    func judgedRootRows() throws {
        let r = try rig(judge: nil); defer { done(r) }
        let ro = r.root.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        let roPath = IrisPaths.realPath(ro.path)
        // A granted folder that's gone (or that the executor's grant check refuses) isn't one the judge may decide in.
        let gone = r.root.appendingPathComponent("gone").path
        let roots = [r.project, roPath + ":ro", gone]
        let judged = { (tool: String, path: String) in
            AppState.a2aJudgedRoot(toolName: tool, details: path, cwd: r.project, roots: roots, permissions: r.state.permissions,
                                   home: r.root.path)
        }
        #expect(judged("write_file", r.project + "/notes.md") == r.project)
        #expect(judged("read_file", "notes.md") == r.project, "relative to the task's folder")
        #expect(judged("read_file", roPath + "/a.txt") == roPath)
        #expect(judged("write_file", roPath + "/a.txt") == nil, "a read-only folder is never written")
        #expect(judged("read_file", r.root.path + "/elsewhere/a") == nil, "outside every granted folder")
        #expect(judged("read_file", r.project + "/../outside") == nil)
        #expect(judged("run_command", "ls") == nil)
        #expect(judged("read_file", gone + "/a.txt") == nil, "the executor's own grant drops it")
        #expect(judged("write_file", r.project + "/.git/hooks/pre-commit") == nil)
        #expect(judged("write_file", r.project + "/AGENTS.md") == nil)
        #expect(judged("write_file", r.project + "/.iris/rules.md") == nil)
    }

    @Test("the judge reads a peer's call against the peer instructions, not the fleet developer's")
    func peerInstructionsUsed() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        _ = await call(r, id, tool: "read_file", path: r.project + "/a.txt")
        let prompt = try #require(judge.prompts.last)
        #expect(prompt.hasPrefix(FleetJudge.peerInstructions))
        #expect(!prompt.contains("developer role in a team"))
        #expect(prompt.contains("- peer: rune") && prompt.contains("- role: none"), "the judge is told whose task it is")
    }

    @Test("an approved call runs on the task's own engine: its result continues the task, never refused as another engine's")
    func approvedCallOnPeerEngine() async throws {
        let r = try rig(judge: Judge("HOLD")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r, replies: ["done", "after"]) else { Issue.record("not started"); return }
        try await settle(r, id)
        let ws = try #require(r.state.conversations.first { $0.id == id }?.workspacePath)
        #expect(await call(r, id, tool: "write_file", path: ws + "/a.txt", content: "a") == nil)
        let item = try #require(try r.state.store.inbox.openItems().first)
        let main = IrisEngine(state: r.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: [reply("x")]),
                              retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        r.state.installEngine(main)
        _ = await main.submitInboxAnswer(itemId: item.id, choice: UnattendedLoop.runOnceOption, freeText: nil,
                                         deliver: { _, _, _ in .delivered })
        let run = try #require(await main.loopApprovalRunForTesting)
        try await value(of: run)
        try await settle(r, id)
        let messages = r.state.conversations.first { $0.id == id }?.messages ?? []
        #expect(!messages.contains { $0.content.contains(IrisEngine.principalMismatchRefusal) }, "run by the wrong engine")
        #expect(r.state.a2aTaskFinalReply(id) == "after")
    }

    @Test("a peer's turn fires none of the owner's hooks, even when they're passed in")
    func peerTurnFiresNoHooks() async throws {
        let r = try rig(judge: Judge("APPROVE")); defer { done(r) }
        let log = r.root.appendingPathComponent("fired.log")
        let entries = try ["BeforeAgent", "BeforeModel", "AfterAgent"].map { event -> String in
            let command = "printf '%s\\n' '\(event)' >> '\(log.path)'"
            let encoded = String(data: try JSONEncoder().encode(command), encoding: .utf8)!
            return "\"\(event)\":[{\"matcher\":\".*\",\"hooks\":[{\"type\":\"command\",\"command\":\(encoded)}]}]"
        }.joined(separator: ",")
        let config = r.root.appendingPathComponent("settings.json")
        try "{\"hooks\":{\(entries)}}".write(to: config, atomically: true, encoding: .utf8)
        var hooks = HookManager(); hooks.configPathOverride = config.path
        let id = r.state.createNewConversation(a2aPeer: "rune", title: "task", select: false)
        let engine = IrisEngine(state: r.state, tier: .medium, principal: .a2aPeer, client: FakeLLMClient(responses: [reply("ok")]),
                                retryDelays: [], protectionEnabled: false, sessionPeerCount: 0, hooks: hooks, a2aPeer: "rune")
        #expect(r.state.register(a2aEngine: engine, for: id))
        await engine.processInput("go", source: AppState.a2aTaskSource, conversationId: id)
        #expect(r.state.a2aTaskFinalReply(id) == "ok", "the turn ran")
        #expect(!FileManager.default.fileExists(atPath: log.path), "the owner's hooks ran on a peer's turn")
        // The behaviour above is layered (a non-owner's hooks route to a sandbox this host may not have), so pin the
        // manager itself too.
        #expect(await engine.hooksRunNothing)
        let mainId = r.state.createNewConversation(title: "main", select: false)
        let main = IrisEngine(state: r.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: [reply("ok")]),
                              retryDelays: [], protectionEnabled: false, sessionPeerCount: 0, hooks: hooks)
        await main.processInput("go", source: "user", conversationId: mainId)
        #expect(FileManager.default.fileExists(atPath: log.path), "the fixture fires on a main turn")
    }

    @Test("an approved write lands in the real working folder under ~/Library/Caches, through the executor's own grant",
          JudgedSandboxSkip.trait("A2APeerTaskTests.approvedWriteLandsInRealScratch"))
    func approvedWriteLandsInRealScratch() async throws {
        let judge = Judge("APPROVE")
        let r = try rig(judge: judge); defer { done(r) }
        try link(r)
        // The real place, not the rig's: `JobGrant.resolve` and `FilesystemPolicy` must accept it as a peer's root.
        let scratchRoot = AppState.a2aScratchRoot()
        let script = Recorder([reply("starting")])
        guard case .started(let id) = r.state.startA2ATask(peer: "rune", text: "go", scratchRoot: scratchRoot, store: r.store,
                                                           client: script) else { Issue.record("not started"); return }
        defer { r.state.endA2ATask(id) }
        try await settle(r, id)
        let ws = try #require(r.state.conversations.first { $0.id == id }?.workspacePath)
        #expect(ws.hasPrefix(IrisPaths.realPath(scratchRoot.path) + "/"))
        let file = ws + "/result.txt"
        let write = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: "write_file", args: ["path": .string(file), "content": .string("written by the peer's task")], id: "w1"))]))],
                                   usageMetadata: nil)
        let peerEngine = try #require(r.state.a2aEngines[id])
        let second = IrisEngine.makeA2APeerEngine(state: r.state, peer: "rune", binding: await peerEngine.binding, store: r.store,
                                                  client: Recorder([write, reply("done")]))
        r.state.unregisterA2AEngine(for: id)
        #expect(r.state.register(a2aEngine: second, for: id))
        await second.processInput("write it", source: AppState.a2aTaskSource, conversationId: id)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "written by the peer's task")
        #expect(judge.prompts.last?.contains("result.txt") == true, "judged first")
        r.state.endA2ATask(id)
        #expect(!FileManager.default.fileExists(atPath: ws))
    }

    @Test("the same call held again after the person answered the first item is a new item, not silently dropped")
    func sameCallAfterAnswerIsHeldAgain() async throws {
        let r = try rig(judge: Judge("HOLD")); defer { done(r) }
        try link(r)
        guard case .started(let id) = start(r) else { Issue.record("not started"); return }
        try await settle(r, id)
        let file = r.project + "/notes.md"
        #expect(await call(r, id, tool: "read_file", path: file) == nil)
        #expect(await call(r, id, tool: "read_file", path: file) == nil)
        #expect(try r.state.store.inbox.openItems().count == 1, "one waiting item per call")
        let first = try #require(try r.state.store.inbox.openItems().first)
        _ = try r.state.store.inbox.claimLoopCallRun(itemId: first.id, at: Date())
        #expect(!r.state.a2aTaskHasOpenHold(id))
        #expect(await call(r, id, tool: "read_file", path: file) == nil)
        #expect(r.state.a2aTaskHasOpenHold(id), "asked again, so the task waits")
        #expect(!r.state.a2aTaskSettled(id))
    }

    @Test("a held call's tool result says it waits for Iris's owner, and one no judge could check says so: never 'the user denied it'",
          arguments: [true, false])
    func heldAndUnjudgedResults(judged: Bool) async throws {
        let r = try rig(judge: judged ? Judge("HOLD") : Judge("APPROVE")); defer { done(r) }
        try link(r)
        let file = r.project + "/notes.md"
        try "notes".write(toFile: file, atomically: true, encoding: .utf8)
        let named = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(functionCall: FunctionCall(
            name: "read_file", args: ["path": .string(file)], id: "c1"))]))], usageMetadata: nil)
        guard case .started(let id) = r.state.startA2ATask(peer: "rune", text: "go", scratchRoot: r.scratchRoot, store: r.store,
                                                           client: Recorder([named, reply("ok")])) else { Issue.record("not started"); return }
        if !judged { r.state.fleetJudgeFactory = { _ in .failure(.noCredentials(.gemini)) } }
        try await settleTurn(r, id)
        let history = r.state.conversations.first { $0.id == id }?.history ?? []
        let result = history.flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }.last ?? ""
        #expect(result == (judged ? A2APeerPrompt.heldResult(tool: "read_file") : A2APeerPrompt.unjudgedResult(tool: "read_file")),
                "\(result)")
        #expect(!result.contains("User denied"))
        #expect(r.state.a2aTaskHasOpenHold(id) == judged)
    }

    /// Waits for the task's turn to end, whether or not a call is left waiting.
    private func settleTurn(_ r: Rig, _ id: UUID) async throws {
        let deadline = TestClock.deadline(10)
        while r.state.hasTurnInFlight(for: id) {
            guard TestClock.now() < deadline else { Issue.record("the turn never ended"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
