import Testing
import Foundation
@testable import IrisKit

/// #1088 S2 (F1, F3, F6): a role turn a guest steered may spend Iris's GitHub account through `vcs` only when the guest's
/// grant lists it, as the role and never as the guest; approving stays refused; and a write still meets the taint rule,
/// except the role's own push and a draft pull request (#1088 S2b, `GuestWriteLiftTests`).
@MainActor
@Suite("a guest-steered role turn spends Iris's GitHub account only on the guest's grant (#1088 S2)", .serialized, .timeLimit(.minutes(1)))
struct GuestSteerSpendTests {
    private struct World {
        let app: AppState
        let id: UUID
        let root: URL
        let paths: IrisPaths
        let engine: IrisEngine
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(profile: String? = nil, role: String? = "reviewer") throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-s2-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        try FileManager.default.createDirectory(at: paths.profilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        // A role profile the guest's stamp isn't comparable with: it grants the account, plus a role the stamp lacks.
        try #"{"credentials":[{"type":"github","id":"iris"}],"peerRoles":["builder"]}"#
            .write(to: paths.profilesDir.appendingPathComponent("role-wide.json"), atomically: true, encoding: .utf8)
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let id = app.createNewConversation(title: "role session", select: false)
        if let i = app.conversations.firstIndex(where: { $0.id == id }) {
            app.conversations[i].role = role
            app.conversations[i].accessProfileId = profile
        }
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: paths),
                                accessProfileStore: AccessProfileStore(paths: paths))
        app.installEngine(engine)
        return World(app: app, id: id, root: root, paths: paths, engine: engine)
    }

    /// What a guest's send stamps: its floor-capped binding, plus the Iris accounts its grant lists.
    private func steer(_ w: World, accounts: Set<AccountRef>) {
        let floor = PrincipalFloor.floor(for: .mcpGuest)
        var profile = AccessBinding(profile: AccessProfile(peerRoles: ["reviewer"]), principal: .mcpGuest, isOwner: false).capped(by: floor).profile
        profile.credentials = accounts
        w.app.markGuestOriginTurn(w.id)
        w.app.markGuestSteeredBinding(AccessBinding(profile: profile, principal: .mcpGuest, isOwner: false), for: w.id)
        // A guest's message is outside text (#925).
        w.app.markConversationReadUntrusted(w.id)
    }

    private func call(_ action: VCSTool.Action) -> FunctionCall {
        FunctionCall(name: VCSTool.name, args: ["action": .string(action.rawValue), "repo": .string("o/r"), "pr": .int(1)], id: "c1")
    }

    @Test("granted: the dispatch gate passes vcs on the steered turn; github_approve stays refused (F6)")
    func grantedPassesTheGate() async throws {
        let w = try world(); defer { w.tearDown() }
        steer(w, accounts: [.irisGitHub])
        #expect((await w.engine.bindingForCall(conversationId: w.id)).profile.credentials == [.irisGitHub])
        #expect(await w.engine.toolClassGate(tool: VCSTool.name, conversationId: w.id) == nil)
        let approve = await w.engine.toolClassGate(tool: "github_approve", conversationId: w.id)
        #expect(approve?.hasPrefix(ToolClassTable.refusalLead(tool: "github_approve")) == true, "\(approve ?? "nil")")
        #expect(approve?.contains("guest-steered") == true)
    }

    @Test("ungranted: the dispatch gate refuses vcs on the steered turn, naming the turn guest-steered and telling it no fix")
    func ungrantedIsRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        steer(w, accounts: [])
        let refusal = await w.engine.toolClassGate(tool: VCSTool.name, conversationId: w.id)
        #expect(refusal?.hasPrefix(ToolClassTable.spendsLead(tool: VCSTool.name)) == true, "\(refusal ?? "nil")")
        #expect(refusal?.contains("guest-steered") == true)
        #expect(refusal?.contains("Ask Iris's owner") == false, "a guest is never told how to grant itself")
    }

    @Test("vcs on a steered turn acts as the role, never as the guest or the owner (planner's ruling)")
    func actsAsTheRole() async throws {
        let w = try world(); defer { w.tearDown() }
        steer(w, accounts: [.irisGitHub])
        #expect((await w.engine.vcsTurn(w.id)).caller == .role("reviewer"))
        #expect(VCSTool.caller(principal: .main, guestOrigin: true, role: "reviewer", ownerAttended: true) == .role("reviewer"))
        #expect(VCSTool.caller(principal: .main, guestOrigin: true, role: nil, ownerAttended: true) == nil,
                "a steered turn with no role has no caller, even attended: never the owner's")
        #expect(VCSTool.caller(principal: .main, guestOrigin: false, role: nil, ownerAttended: true) == .owner, "control")
        #expect(VCSTool.caller(principal: .mcpGuest, guestOrigin: true, role: "reviewer", ownerAttended: false) == nil,
                "the guest's own session never calls vcs")
    }

    @Test("granted: a read runs past every gate; pr_comment and pr_ready are still refused by the taint rule (S2b lifts only push and a draft pr_create)")
    func readsYesWritesTaintRefused() async throws {
        let w = try world(); defer { w.tearDown() }
        steer(w, accounts: [.irisGitHub])
        for read in VCSTool.Action.allCases where !read.writes {
            #expect(await w.engine.vcsDispatchRefusal(call(read), conversationId: w.id) == nil, Comment(rawValue: read.rawValue))
        }
        for write in [VCSTool.Action.prComment, .prReady, .issueCreate, .issueComment] {
            let refusal = await w.engine.vcsDispatchRefusal(call(write), conversationId: w.id)
            #expect(refusal == VCSTool.taintRefusal(write, tainted: true, ownerAttended: false), Comment(rawValue: write.rawValue))
        }
    }

    @Test("hardStrip on a guest-origin turn: vcs kept for a granted stamp, dropped for an ungranted one, github_approve always dropped")
    func strip() {
        func decl(_ n: String) -> FunctionDeclaration {
            FunctionDeclaration(name: n, description: "x", parameters: Schema(type: "OBJECT", properties: [:], required: []))
        }
        let tools = [decl(VCSTool.name), decl("github_approve"), decl("run_command")]
        let granted = AccessBinding(profile: AccessProfile(credentials: [.irisGitHub]), principal: .mcpGuest, isOwner: false)
        let bare = AccessBinding(profile: AccessProfile(), principal: .mcpGuest, isOwner: false)
        #expect(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, guestOrigin: true, nonOwner: true, binding: granted)
            .map(\.name) == [VCSTool.name, "run_command"])
        #expect(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, guestOrigin: true, nonOwner: true, binding: bare)
            .map(\.name) == ["run_command"])
        #expect(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, guestOrigin: true).map(\.name) == ["run_command"],
                "no binding read: fail closed")
    }

    @Test("planner's ruling (fork 2): a profile-bound role whose profile isn't comparable with the stamp falls to the guest floor and loses the account")
    func incomparableProfileFailsClosed() async throws {
        let w = try world(profile: "role-wide"); defer { w.tearDown() }
        steer(w, accounts: [.irisGitHub])
        let binding = await w.engine.bindingForCall(conversationId: w.id)
        #expect(binding.profile.credentials.isEmpty, "the whole-profile meet falls to the floor: \(binding.profile)")
        let refusal = await w.engine.toolClassGate(tool: VCSTool.name, conversationId: w.id)
        #expect(refusal?.hasPrefix(ToolClassTable.spendsLead(tool: VCSTool.name)) == true, "\(refusal ?? "nil")")
    }
}
