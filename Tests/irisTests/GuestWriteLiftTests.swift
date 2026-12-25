import Testing
import Foundation
@testable import IrisKit

/// #1088 S2b, Brian: "Lift the taint refusal for push to agent/<role>/ and draft PRs on granted guest turns; never
/// approve/merge/ready". On a role turn a guest steered with Iris's GitHub account in its grant, a push to the role's own
/// branches and a draft pull request from one pass the dispatch gate; every other write, a push or head elsewhere, a
/// non-draft request and an ungranted guest's turn still meet the taint rule.
@MainActor
@Suite("a granted guest's turn may push the role's own branches and open a draft PR, nothing more (#1088 S2b)", .serialized, .timeLimit(.minutes(1)))
struct GuestWriteLiftTests {
    private struct World {
        let app: AppState
        let id: UUID
        let root: URL
        let engine: IrisEngine
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(steered: Bool = true, accounts: Set<AccountRef> = [.irisGitHub]) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-s2b-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        try FileManager.default.createDirectory(at: paths.profilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let id = app.createNewConversation(title: "role session", select: false)
        app.conversations[app.conversations.firstIndex { $0.id == id }!].role = "builder"
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: paths),
                                accessProfileStore: AccessProfileStore(paths: paths))
        app.installEngine(engine)
        if steered {
            var profile = AccessBinding(profile: AccessProfile(peerRoles: ["builder"]), principal: .mcpGuest, isOwner: false)
                .capped(by: PrincipalFloor.floor(for: .mcpGuest)).profile
            profile.credentials = accounts
            app.markGuestOriginTurn(id)
            app.markGuestSteeredBinding(AccessBinding(profile: profile, principal: .mcpGuest, isOwner: false), for: id)
        }
        // A guest's own message taints as the guest's (#925, #1088 S2b); the unsteered control reads outside text some other way.
        app.markConversationReadUntrusted(id, source: steered ? .guest : .outside)
        return World(app: app, id: id, root: root, engine: engine)
    }

    private func call(_ action: VCSTool.Action, _ extra: [String: JSONValue] = [:]) -> FunctionCall {
        FunctionCall(name: VCSTool.name, args: ["action": .string(action.rawValue), "repo": .string("o/r")].merging(extra) { $1 }, id: "c1")
    }
    private func push(_ branch: String) -> FunctionCall { call(.push, ["branch": .string(branch)]) }
    private func prCreate(head: String = "agent/builder/fix", draft: JSONValue? = nil) -> FunctionCall {
        var extra: [String: JSONValue] = ["head": .string(head), "title": .string("t"), "body": .string("b")]
        if let draft { extra["draft"] = draft }
        return call(.prCreate, extra)
    }
    private var taint: (VCSTool.Action) -> String? { { VCSTool.taintRefusal($0, tainted: true, ownerAttended: false) } }

    @Test("lifted: a push to the role's own branch and a pull request that is a draft, asked for or by default")
    func lifted() async throws {
        let w = try world(); defer { w.tearDown() }
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == nil)
        #expect(await w.engine.vcsDispatchRefusal(prCreate(draft: .bool(true)), conversationId: w.id) == nil)
        #expect(await w.engine.vcsDispatchRefusal(prCreate(), conversationId: w.id) == nil, "vcs's draft default is true")
    }

    @Test("a comment, a ready and the issue writes stay refused by the taint rule (#1862: as pr_comment)")
    func commentAndReadyRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        let pr: [String: JSONValue] = ["pr": .int(7), "issue": .int(7), "title": .string("t"), "body": .string("lgtm")]
        for write in [VCSTool.Action.prComment, .prReady, .issueCreate, .issueComment] {
            #expect(await w.engine.vcsDispatchRefusal(call(write, pr), conversationId: w.id) == taint(write), Comment(rawValue: write.rawValue))
        }
    }

    @Test("github_approve stays refused on the granted turn")
    func approveRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        let approve = await w.engine.toolClassGate(tool: "github_approve", conversationId: w.id)
        #expect(approve?.hasPrefix(ToolClassTable.refusalLead(tool: "github_approve")) == true, "\(approve ?? "nil")")
    }

    @Test("a push or a head outside agent/<role>/ is refused, look-alike prefixes included",
          arguments: ["main", "agent/builderx/fix", "agent/reviewer/fix", "agent/builder", "agent/builder/", "feature/agent/builder/x"])
    func outsideTheRoleRefused(_ branch: String) async throws {
        let w = try world(); defer { w.tearDown() }
        let pushed = await w.engine.vcsDispatchRefusal(push(branch), conversationId: w.id)
        #expect(pushed?.contains("only to this session's own branches, under agent/builder/") == true, "\(pushed ?? "nil")")
        let opened = await w.engine.vcsDispatchRefusal(prCreate(head: branch), conversationId: w.id)
        #expect(opened?.hasPrefix("Refused:") == true, "\(opened ?? "nil")")
    }

    /// The planner's conservative default, pending Brian: a granted guest's turn doesn't force-push, even to the role's own
    /// branch, so it can't rewrite the role's own commits there.
    @Test("a force push is refused on a granted guest's turn, the role's own branch included; a plain push there still passes")
    func forcePushRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        let forced: (String) -> FunctionCall = { call(.push, ["branch": .string($0), "force": .bool(true)]) }
        let own = await w.engine.vcsDispatchRefusal(forced("agent/builder/fix"), conversationId: w.id)
        #expect(own?.contains("doesn't force-push") == true, "\(own ?? "nil")")
        #expect(await w.engine.vcsDispatchRefusal(call(.push, ["branch": .string("agent/builder/fix"), "force": .bool(false)]),
                                                  conversationId: w.id) == nil, "force false is a plain push")
        for other in ["main", "agent/reviewer/fix"] {
            #expect(await w.engine.vcsDispatchRefusal(forced(other), conversationId: w.id)?.hasPrefix("Refused:") == true, "\(other)")
        }
    }

    @Test("a push with no branch is refused")
    func pushWithoutBranch() async throws {
        let w = try world(); defer { w.tearDown() }
        #expect(await w.engine.vcsDispatchRefusal(call(.push), conversationId: w.id)?.hasPrefix("Refused:") == true)
    }

    @Test("a non-draft pull request is refused, not opened as a draft")
    func nonDraftRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        let refusal = await w.engine.vcsDispatchRefusal(prCreate(draft: .bool(false)), conversationId: w.id)
        #expect(refusal?.contains("opens only a draft pull request") == true, "\(refusal ?? "nil")")
    }

    @Test("an ungranted guest's turn keeps the taint refusal for every write")
    func ungrantedRefused() async throws {
        let w = try world(accounts: []); defer { w.tearDown() }
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == taint(.push))
        #expect(await w.engine.vcsDispatchRefusal(prCreate(draft: .bool(true)), conversationId: w.id) == taint(.prCreate))
    }

    /// Planner's ruling (dev-3's review): the lift holds only while the guest is the conversation's only untrusted source.
    @Test("anything else read on the conversation keeps the taint refusal: a fetched tool output, fleet code, a peer",
          arguments: [TaintSource.outside, .fleetCode, .local])
    func otherTaintKeepsTheRefusal(_ other: TaintSource) async throws {
        let w = try world(); defer { w.tearDown() }
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == nil, "control: guest-only taint")
        w.app.markConversationReadUntrusted(w.id, source: other)
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == VCSTool.guestLatchedRefusal(.push), "\(other)")
        #expect(await w.engine.vcsDispatchRefusal(prCreate(draft: .bool(true)), conversationId: w.id) == VCSTool.guestLatchedRefusal(.prCreate), "\(other)")
        #expect(await w.engine.vcsDispatchRefusal(push("main"), conversationId: w.id) == taint(.push),
                "a push the lift wouldn't allow anyway keeps the plain taint refusal: a fresh session wouldn't help it")
        w.app.markConversationReadUntrusted(w.id, source: .guest)
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == VCSTool.guestLatchedRefusal(.push),
                "sticky: a later guest message doesn't clear it")
    }

    /// Brian, I-116: a test run in the role's offline sandbox doesn't close the lift; one that could reach the network does.
    @Test("after an offline sandbox run the guest's push still passes; after a networked or host run it's refused")
    func offlineRunKeepsTheLift() async throws {
        let offline = try world(); defer { offline.tearDown() }
        offline.app.markConversationReadUntrusted(offline.id, source: .offlineCommand)
        #expect(await offline.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: offline.id) == nil)
        let networked = try world(); defer { networked.tearDown() }
        networked.app.markConversationReadUntrusted(networked.id, source: .local)
        let refusal = await networked.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: networked.id)
        #expect(refusal == VCSTool.guestLatchedRefusal(.push), "says why, and that a fresh session can: \(refusal ?? "nil")")
        #expect(refusal?.contains("fresh session") == true)
    }

    @Test("control: a tainted role turn no guest steered keeps the taint refusal too")
    func unsteeredKeepsTheTaint() async throws {
        let w = try world(steered: false); defer { w.tearDown() }
        #expect(await w.engine.vcsDispatchRefusal(push("agent/builder/fix"), conversationId: w.id) == taint(.push))
        #expect(await w.engine.vcsDispatchRefusal(prCreate(draft: .bool(true)), conversationId: w.id) == taint(.prCreate))
    }

    /// #1862 (planner): Brian's "every public vcs write asks once in a tainted conversation" covered turns he typed. A
    /// guest-steered turn isn't one, so S2b's lifted draft pull request still runs unasked, through a whole turn.
    @Test("a granted guest's draft pull request runs through a whole turn with no dialog: the outbound gate is for turns the owner typed (#1862)")
    func liftedDraftRunsUnasked() async throws {
        let w = try world(); defer { w.tearDown() }
        let call = prCreate(draft: .bool(true))
        let part = Part(text: nil, functionCall: call, functionResponse: nil, thought_signature: nil, thoughtSignature: nil)
        let reply = { (parts: [Part]) in GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: parts))], usageMetadata: nil) }
        let engine = IrisEngine(state: w.app, tier: .medium, principal: .main,
                                client: FakeLLMClient(responses: [reply([part]), reply([Part(text: "opened")])]), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: IrisPaths(root: w.root)),
                                githubToolsEnabled: true, accessProfileStore: AccessProfileStore(paths: IrisPaths(root: w.root)))
        let recorder = VCSVerbsTests.Recorder()
        let keychain = KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)")
        keychain.replaceSecrets(["token": "ghp_TestToken1234567890abcdef"], service: KeychainManager.githubService)
        let client = GitHubProxyClient(keychain: keychain, isRepoAllowed: { $0 == "o/r" }, transport: recorder)
        let mirror = VCSMirror(root: w.root.appendingPathComponent("mirror"), remoteURL: { _ in "/nonexistent" }, credentialConfig: [])
        let app = w.app, id = w.id
        let turn = Task {
            await VCSTool.$scoped.withValue(VCSTool.Scoped(client: client, mirror: mirror)) {
                await engine.processInput("open the draft", source: "MCP guest", conversationId: id)
            }
        }
        var asked = false
        let deadline = TestClock.deadline(5)
        while TestClock.now() < deadline {
            if let request = app.pendingApprovals.first { asked = true; app.resolveApproval(id: request.id, .deny); break }
            if app.conversations.first(where: { $0.id == id })?.history.contains(where: { $0.parts.contains { $0.functionResponse != nil } }) == true { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await value(of: turn)
        #expect(!asked, "the guest's lifted write asks nobody")
        #expect(!recorder.sent.isEmpty, "it reached GitHub")
    }
}
