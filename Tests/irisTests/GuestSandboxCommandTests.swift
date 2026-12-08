import Testing
import Foundation
@testable import IrisKit

/// #1088 S4 (F2 (a), Brian: "judged like the role's own turns: by its saved rules and Vibecop, in the sandbox, with network
/// off. Host and other paths still ask, and Vibecop DENY stays"). A guest-steered `run_command` kept to the role's own
/// worktree in the sandbox is judged like the role's own turn; anything else on a guest's turn asks, as #1141/#1151 made it.
@MainActor
@Suite("a guest-steered sandbox command in the role's worktree is judged like the role's own turn (#1088 S4)", .serialized,
       .timeLimit(.minutes(1)))
struct GuestSandboxCommandTests {
    private final class Judge: AuxiliaryInferenceEngine, @unchecked Sendable {
        let decision: String
        init(_ decision: String) { self.decision = decision }
        func loadModel(config: AuxiliaryModelConfig) async throws {}
        func unloadModel() async {}
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            #"{"decision":"\#(decision)","reason":"routine"}"#
        }
    }

    private struct World {
        let state: AppState
        let id: UUID
        let worktree: String
        let root: URL
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(guest: Bool = true) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-s4-\(UUID().uuidString)").resolvingSymlinksInPath()
        let paths = IrisPaths(root: root.appendingPathComponent("home"))
        try paths.ensureDirectories()
        let worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: paths)
        state.workspaceTrust = WorkspaceIrisTrust(paths: paths)
        let id = state.createNewConversation(isBackground: false, select: false)
        let i = state.conversations.firstIndex { $0.id == id }!
        state.conversations[i].role = "builder"
        state.conversations[i].workspacePath = worktree.path
        if guest { state.markGuestOriginTurn(id) }
        return World(state: state, id: id, worktree: worktree.path, root: root)
    }

    private func judged(_ w: World, tool: String = "run_command", inSandbox: Bool = true, workspace: String? = nil,
                        conversation: UUID? = nil, isOwner: Bool = false) -> Bool {
        w.state.guestSandboxCommandJudged(toolName: tool, inSandbox: inSandbox, workspace: workspace ?? w.worktree,
                                          conversationId: conversation ?? w.id, isOwner: isOwner)
    }

    @Test("all five hold: a run_command in the sandbox, in the role's worktree, nothing else mounted, no network")
    func allHold() throws {
        let w = try world(); defer { w.tearDown() }
        #expect(judged(w))
        #expect(judged(w, workspace: w.worktree + "/Sources"), "a folder inside the worktree")
    }

    @Test("each condition on its own keeps the ask")
    func eachCondition() throws {
        let w = try world(); defer { w.tearDown() }
        #expect(!judged(w, tool: "read_file"), "1: not run_command")
        #expect(!judged(w, inSandbox: false), "2: on the host")
        #expect(!judged(w, workspace: w.root.path), "3: outside the worktree")
        #expect(!judged(w, workspace: w.worktree + "-other"), "3: a sibling sharing the prefix")
        let i = w.state.conversations.firstIndex { $0.id == w.id }!
        w.state.conversations[i].additionalRoots = [w.root.appendingPathComponent("other").path]
        #expect(!judged(w), "4: an additional root in reach")
        w.state.conversations[i].additionalRoots = []
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [ContainerMount(source: w.root.appendingPathComponent("other").path)], network: false)
        #expect(!judged(w), "4: a grant's mount in reach")
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [], network: true)
        #expect(!judged(w), "5: a grant gives it the network")
        w.state.conversations[i].sandboxGrant = nil
        #expect(!judged(w, isOwner: true), "5: an owner's binding has the default network")
        #expect(judged(w), "control")
    }

    @Test("a delegate whose folder is a symlink in the worktree pointing outside asks; the root's worktree is the reach")
    func symlinkEscape() throws {
        let w = try world(); defer { w.tearDown() }
        let outside = w.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = w.worktree + "/escape"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside.path)
        let delegate = w.state.createNewConversation(isBackground: false, select: false)
        w.state.linkDelegate(delegate, of: w.id)
        #expect(!judged(w, workspace: link, conversation: delegate), "resolves outside the worktree")
        #expect(judged(w, workspace: w.worktree + "/Sources", conversation: delegate), "control: a real folder inside")
    }

    // MARK: through the approval ladder

    private func ask(_ w: World, _ command: String, inSandbox: Bool = true, vibecop: String = "APPROVE") async throws
        -> (asked: Bool, source: AppState.ApprovalSource?) {
        let state = w.state
        final class Done { var value = false }
        let done = Done()
        let task = Task { @MainActor in
            let source = await AuxiliaryModelManager.$scopedEngines.withValue(["vibecop": Judge(vibecop)]) {
                await state.requestApprovalSource(toolName: "run_command", details: command, workspace: w.worktree,
                                                  conversationId: w.id, inSandbox: inSandbox, vibecopEnabled: true, isOwner: false)
            }
            done.value = true
            return source
        }
        var asked = false
        for _ in 0..<400 where !done.value {
            if let request = state.pendingApprovals.first(where: { $0.conversationId == w.id }) {
                asked = true
                state.resolveApproval(id: request.id, .deny)
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return (asked, try await value(of: task))
    }

    @Test("Vibecop's APPROVE runs it in the role's worktree; on the host it still asks")
    func vibecopApprove() async throws {
        let w = try world(); defer { w.tearDown() }
        let sandboxed = try await ask(w, "ls -la")
        #expect(!sandboxed.asked)
        if case .vibecop? = sandboxed.source {} else { Issue.record("\(String(describing: sandboxed.source))") }
        let host = try await ask(w, "ls -la", inSandbox: false)
        #expect(host.asked, "the host still asks (#1151)")
    }

    @Test("Vibecop's DENY still refuses, without asking")
    func vibecopDeny() async throws {
        let w = try world(); defer { w.tearDown() }
        let result = try await ask(w, "ls -la", vibecop: "DENY")
        #expect(!result.asked && result.source == nil)
    }

    @Test("after a denied command in the conversation, an APPROVE asks again")
    func commandDeniedStays() async throws {
        let w = try world(); defer { w.tearDown() }
        w.state.recordGuardBlock(conversationId: w.id, realPath: nil)
        #expect(try await ask(w, "ls -la").asked)
    }

    @Test("a saved rule counts in the role's worktree, the owner's global rules too; on the host it still asks (#1141)")
    func savedRules() async throws {
        let w = try world(); defer { w.tearDown() }
        w.state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "swift test", match: .prefix)])
        let sandboxed = try await ask(w, "swift test --filter X", vibecop: "ESCALATE")
        #expect(!sandboxed.asked)
        if case .allowlist? = sandboxed.source {} else { Issue.record("\(String(describing: sandboxed.source))") }
        #expect(try await ask(w, "swift test --filter X", inSandbox: false, vibecop: "ESCALATE").asked, "the host still asks")
    }

    /// dev-1's review: S4 trusts the root's workspace as the role's worktree, so a guest-steered turn must not move it.
    /// `set_workspace` is owner-only in the tool class table (#974), so a guest-steered binding is never offered it and the
    /// dispatch gate refuses a forged call; this pins that S4 relies on it.
    @Test("a guest-steered turn can't move the role's worktree: set_workspace is stripped and refused; the owner's turn keeps it")
    func guestCannotMoveTheWorktree() async throws {
        let w = try world(); defer { w.tearDown() }
        w.state.markGuestSteeredBinding(AccessBinding(profile: AccessProfile(), principal: .mcpGuest, isOwner: false)
            .capped(by: PrincipalFloor.floor(for: .mcpGuest)), for: w.id)
        let engine = IrisEngine(state: w.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1)
        let refusal = await engine.toolClassGate(tool: "set_workspace", conversationId: w.id)
        #expect(refusal?.hasPrefix(ToolClassTable.refusalLead(tool: "set_workspace")) == true, "\(refusal ?? "nil")")
        let delegate = w.state.createNewConversation(isBackground: false, select: false)
        w.state.linkDelegate(delegate, of: w.id)
        #expect(await engine.toolClassGate(tool: "set_workspace", conversationId: delegate) != nil, "nor through a subagent of it")
        let decl = FunctionDeclaration(name: "set_workspace", description: "x", parameters: Schema(type: "OBJECT", properties: [:], required: []))
        let binding = await engine.bindingForCall(conversationId: w.id)
        #expect(IrisEngine.hardStrip([decl], isUnattended: false, principal: .main, guestOrigin: true, nonOwner: true, binding: binding).isEmpty)
        let own = try world(guest: false); defer { own.tearDown() }
        let ownEngine = IrisEngine(state: own.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                   protectionEnabled: false, sessionPeerCount: 1)
        #expect(await ownEngine.toolClassGate(tool: "set_workspace", conversationId: own.id) == nil, "control: the owner's turn")
    }

    @Test("control: the same sandboxed call on a turn no guest steered is judged as it always was")
    func ownTurnUnchanged() async throws {
        let w = try world(guest: false); defer { w.tearDown() }
        let result = try await ask(w, "ls -la")
        #expect(!result.asked)
    }
}
