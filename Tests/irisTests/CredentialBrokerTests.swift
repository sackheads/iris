import Testing
import Foundation
@testable import IrisKit

/// #1088 S1: `vcs` spends Iris's own GitHub account. The owner's turns spend it as before; a turn on any other
/// binding may only when its binding lists the account, read from the binding and nothing else. `github_approve`
/// stays owner-only: who may approve is the owner's axis (planner's ruling).
@Suite("the credential broker: a non-owner binding spends Iris's GitHub account only when granted it (#1088 S1)")
struct CredentialBrokerTests {
    static let spenders = [VCSTool.name]
    let owner = AccessBinding(profile: .owner, principal: .main, isOwner: true)
    let bare = AccessBinding(profile: AccessProfile(), principal: .main, isOwner: false)
    let granted = AccessBinding(profile: AccessProfile(credentials: [.irisGitHub]), principal: .main, isOwner: false)

    @Test("the broker answers the owner, a binding that lists the account, and nobody else")
    func broker() {
        #expect(CredentialBroker.account(type: "github", binding: owner) == .irisGitHub)
        #expect(CredentialBroker.account(type: "github", binding: granted) == .irisGitHub)
        #expect(CredentialBroker.account(type: "github", binding: bare) == nil)
        let otherId = AccessBinding(profile: AccessProfile(credentials: [AccountRef(type: "github", id: "someone-else")]),
                                    principal: .main, isOwner: false)
        #expect(CredentialBroker.account(type: "github", binding: otherId) == nil, "only an account Iris has")
        #expect(CredentialBroker.account(type: "google", binding: owner) == nil, "no such account type: nothing, even for the owner")
    }

    @Test("a guest's binding never holds the account in S1: the guest floor caps credentials to none")
    func guestFloorHoldsNone() {
        let guest = AccessBinding(profile: AccessProfile(credentials: [.irisGitHub]), principal: .mcpGuest, isOwner: false)
            .capped(by: PrincipalFloor.floor(for: .mcpGuest))
        #expect(CredentialBroker.account(type: "github", binding: guest) == nil)
        for name in Self.spenders { #expect(!ToolClassTable.allows(name, binding: guest), Comment(rawValue: name)) }
    }

    @Test("allows and refusal follow the broker for every spending tool", arguments: CredentialBrokerTests.spenders)
    func gate(_ name: String) {
        #expect(ToolClassTable.allows(name, binding: owner) && ToolClassTable.refusal(tool: name, binding: owner) == nil)
        #expect(ToolClassTable.allows(name, binding: granted) && ToolClassTable.refusal(tool: name, binding: granted) == nil)
        #expect(!ToolClassTable.allows(name, binding: bare))
        let text = ToolClassTable.refusal(tool: name, binding: bare, profileId: "narrow")
        #expect(text?.hasPrefix(ToolClassTable.spendsLead(tool: name)) == true, "\(text ?? "nil")")
        #expect(text?.contains("in the tool class table") == true, "the ledger keeps the class first (#1309)")
        #expect(text?.contains("bound to profile `narrow`") == true)
        #expect(text?.hasSuffix("Ask Iris's owner to grant this profile the account if it should have it. It's a change to the profile's access, the owner's to make, not yours to attempt.") == true,
                "the refusal points at the owner (the minder's, dev-1's and dev-3's reviews): \(text ?? "nil")")
        #expect(text?.contains("credentials") == false && text?.contains(".json") == false, "no file or entry the model could act on")
        let guest = AccessBinding(profile: AccessProfile(), principal: .mcpGuest, isOwner: false)
        #expect(ToolClassTable.refusal(tool: name, binding: guest)?.contains("Ask Iris's owner") == false, "a guest can't ask the owner: not told to")
        #expect(!ToolClassTable.isOwnerOnly(name) && ToolClassTable.isBindingGated(name))
    }

    @Test("an owner-only tool stays refused to a binding that holds the account, github_approve among them")
    func accountGrantsNothingElse() {
        for name in ["github_approve", "set_workspace", "gmail_send_email", "srv___echo"] {
            #expect(!ToolClassTable.allows(name, binding: granted), Comment(rawValue: name))
        }
    }

    private func decl(_ name: String) -> FunctionDeclaration {
        FunctionDeclaration(name: name, description: "x", parameters: Schema(type: "OBJECT", properties: [:], required: []))
    }

    @Test("hardStrip keeps the spending tools for a granted binding, drops them for a bare one or with no binding to read, and a guest-steered turn never gets them")
    func strip() {
        let tools = Self.spenders.map(decl) + [decl("run_command"), decl("set_workspace"), decl("github_approve")]
        let keptGranted = Set(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, nonOwner: true, binding: granted).map(\.name))
        #expect(keptGranted == Set(Self.spenders + ["run_command"]))
        let keptBare = Set(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, nonOwner: true, binding: bare).map(\.name))
        #expect(keptBare == ["run_command"])
        let keptBlind = Set(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, nonOwner: true).map(\.name))
        #expect(keptBlind == ["run_command"], "no binding read: fail closed")
        // #1088 S2: a guest-steered turn keeps them when its binding (the guest's stamp) holds the account; never github_approve.
        let steered = Set(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main, guestOrigin: true, binding: granted).map(\.name))
        #expect(steered == Set(Self.spenders + ["run_command"]), "\(steered.sorted())")
        let ownerTurn = Set(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main).map(\.name))
        #expect(ownerTurn == Set(tools.map(\.name)))
    }
}

@MainActor
@Suite("the credential broker through a real turn (#1088 S1)", .serialized, .timeLimit(.minutes(2)))
struct CredentialBrokerRouteTests {
    private struct World {
        let app: AppState
        let id: UUID
        let root: URL
        let paths: IrisPaths
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(profile: String?) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-broker-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        try FileManager.default.createDirectory(at: paths.profilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        try #"{"credentials":[{"type":"github","id":"iris"}]}"#.write(to: paths.profilesDir.appendingPathComponent("granted.json"), atomically: true, encoding: .utf8)
        try #"{"memoryWrite":1}"#.write(to: paths.profilesDir.appendingPathComponent("narrow.json"), atomically: true, encoding: .utf8)
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let id = app.createNewConversation(title: "role session", select: true)
        if let profile, let idx = app.conversations.firstIndex(where: { $0.id == id }) { app.conversations[idx].accessProfileId = profile }
        return World(app: app, id: id, root: root, paths: paths)
    }

    private func engine(_ w: World) -> IrisEngine {
        let e = IrisEngine(state: w.app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                           protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: w.paths),
                           accessProfileStore: AccessProfileStore(paths: w.paths))
        w.app.installEngine(e)
        return e
    }

    @Test("the dispatch gate reads the turn's binding: a profile granted the account passes, an ungranted one is refused, the owner passes",
          arguments: [VCSTool.name])
    func dispatchGate(_ name: String) async throws {
        let bare = try world(profile: "narrow"); defer { bare.tearDown() }
        let refusal = await engine(bare).toolClassGate(tool: name, conversationId: bare.id)
        #expect(refusal?.hasPrefix(ToolClassTable.spendsLead(tool: name)) == true, "\(refusal ?? "nil")")
        #expect(refusal?.contains("bound to profile `narrow`") == true)
        let granted = try world(profile: "granted"); defer { granted.tearDown() }
        #expect(await engine(granted).toolClassGate(tool: name, conversationId: granted.id) == nil)
        let owner = try world(profile: nil); defer { owner.tearDown() }
        #expect(await engine(owner).toolClassGate(tool: name, conversationId: owner.id) == nil)
    }

    private func offered(_ w: World) async -> Set<String> {
        let client = CapturingLLMClient(reply: "ok")
        let e = IrisEngine(state: w.app, tier: .medium, principal: .main, client: client, retryDelays: [], protectionEnabled: false,
                           sessionPeerCount: 1, memory: MemoryManager(paths: w.paths), githubToolsEnabled: true,
                           accessProfileStore: AccessProfileStore(paths: w.paths))
        w.app.installEngine(e)
        await e.processInput("hello", source: "UI", conversationId: w.id)
        return IrisEngine.offeredToolNames(client.requests[0])
    }

    @Test("declaration through a real turn: a role session bound to a granted profile is offered vcs, an ungranted one isn't, and neither github_approve")
    func declaration() async throws {
        let granted = try world(profile: "granted"); defer { granted.tearDown() }
        let bare = try world(profile: "narrow"); defer { bare.tearDown() }
        for w in [granted, bare] {
            if let i = w.app.conversations.firstIndex(where: { $0.id == w.id }) { w.app.conversations[i].role = "reviewer" }
        }
        let grantedOffered = await offered(granted)
        #expect(grantedOffered.contains(VCSTool.name), "\(grantedOffered.sorted())")
        #expect(!grantedOffered.contains("github_approve"))
        let bareOffered = await offered(bare)
        #expect(!bareOffered.contains(VCSTool.name))
        #expect(bareOffered.contains("run_command"), "the turn did declare tools")
    }

    @Test("a subagent or evaluator of a granted session is refused vcs at dispatch: only the turn itself spends (dev-1's review)",
          arguments: [Principal.subagent, .evaluator])
    func delegatesNeverSpend(_ principal: Principal) async throws {
        let w = try world(profile: "granted"); defer { w.tearDown() }
        let e = IrisEngine(state: w.app, tier: .medium, principal: principal, client: FakeLLMClient(responses: []), retryDelays: [],
                           protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: w.paths),
                           accessProfileStore: AccessProfileStore(paths: w.paths))
        let refusal = await e.toolClassGate(tool: VCSTool.name, conversationId: w.id)
        #expect(refusal == ToolClassTable.spendsOffMainRefusal(tool: VCSTool.name), "\(refusal ?? "nil")")
    }

    @Test("approving stays the owner's: a granted, attended, non-guest profile turn calling github_approve is refused")
    func approveStaysOwnerOnly() async throws {
        let w = try world(profile: "granted"); defer { w.tearDown() }
        let refusal = await engine(w).toolClassGate(tool: "github_approve", conversationId: w.id)
        #expect(refusal?.hasPrefix(ToolClassTable.refusalLead(tool: "github_approve")) == true, "\(refusal ?? "nil")")
        #expect(refusal?.contains("bound to profile `granted`") == true)
        let owner = try world(profile: nil); defer { owner.tearDown() }
        #expect(await engine(owner).toolClassGate(tool: "github_approve", conversationId: owner.id) == nil)
    }

    @Test("a granted profile's turn is still refused a guest-steered call: the guest floor caps the account away")
    func steeredGrantedIsRefused() async throws {
        let w = try world(profile: "granted"); defer { w.tearDown() }
        w.app.markGuestOriginTurn(w.id)
        let guest = AccessBinding(profile: AccessProfile(credentials: [.irisGitHub]), principal: .mcpGuest, isOwner: false)
            .capped(by: PrincipalFloor.floor(for: .mcpGuest))
        w.app.markGuestSteeredBinding(guest, for: w.id)
        let refusal = await engine(w).toolClassGate(tool: VCSTool.name, conversationId: w.id)
        #expect(refusal?.contains("guest-steered") == true, "\(refusal ?? "nil")")
    }
}
