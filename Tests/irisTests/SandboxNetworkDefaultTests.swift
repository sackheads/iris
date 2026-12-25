import Testing
import Foundation
@testable import IrisKit

/// #1088 S3 (#974 §E; Brian on #1599, "Spec stands"): a sandboxed command with no grant keeps the default network only on the
/// owner's own binding. A guest-steered turn or a profile-bound session gets the isolated network; a grant the owner
/// wrote decides as before.
@Suite("a sandboxed run that isn't the owner's has no network by default (#1088 S3)", .timeLimit(.minutes(1)))
struct SandboxNetworkDefaultTests {
    @Test("forRun: a grant decides; without one, the owner keeps the default network and anyone else is isolated")
    func forRun() {
        #expect(NetworkMode.forRun(grant: nil, isOwner: true) == .default)
        #expect(NetworkMode.forRun(grant: nil, isOwner: false) == .isolated)
        #expect(NetworkMode.forRun(grant: JobGrant(network: true), isOwner: false) == .default, "the owner's grant decides")
        #expect(NetworkMode.forRun(grant: JobGrant(network: false), isOwner: true) == .isolated, "the owner's grant decides")
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: NetworkMode?
        func set(_ n: NetworkMode) { lock.withLock { value = n } }
        var network: NetworkMode? { lock.withLock { value } }
    }

    /// The network a sandboxed `run_command` is given, with `isOwnerTurn` as stated (nil leaves the seam unwired).
    private func network(isOwner: Bool?, grant: JobGrant? = nil) async -> NetworkMode? {
        let seen = Seen()
        var executor = ToolExecutor()
        executor.sandboxSession = { _, _, _, _, network, _ in seen.set(network); return SandboxRun(output: "Success", failed: false) }
        if let isOwner { executor.isOwnerTurn = { _ in isOwner } }
        _ = await executor.execute(name: "run_command", args: ["command": .string("true")], cwd: "/ws",
                                   conversationId: UUID(), useSandbox: true, grant: grant)
        return seen.network
    }

    @Test("the executor: the owner's turn keeps the network, a turn that isn't is isolated, and an unwired seam fails closed")
    func executorDefault() async {
        #expect(await network(isOwner: true) == .default)
        #expect(await network(isOwner: false) == .isolated)
        #expect(await network(isOwner: nil) == .isolated, "no engine wired it: not the owner's, so no network")
        #expect(await network(isOwner: false, grant: JobGrant(network: true)) == .default, "a grant still decides")
    }
}

@MainActor
@Suite("the engine tells the executor whose turn it is (#1088 S3)", .serialized, .timeLimit(.minutes(1)))
struct SandboxNetworkEngineTests {
    @Test("a guest-steered turn and a profile-bound session aren't the owner's; an ordinary conversation is")
    func engineWiresTheSeam() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-s3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = IrisPaths(root: root)
        try FileManager.default.createDirectory(at: paths.profilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        try #"{"memoryWrite":1}"#.write(to: paths.profilesDir.appendingPathComponent("narrow.json"), atomically: true, encoding: .utf8)
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let owner = app.createNewConversation(title: "mine", select: false)
        let steered = app.createNewConversation(title: "steered", select: false)
        let bound = app.createNewConversation(title: "bound", select: false)
        app.conversations[app.conversations.firstIndex { $0.id == bound }!].accessProfileId = "narrow"
        app.markGuestOriginTurn(steered)
        app.markGuestSteeredBinding(AccessBinding(profile: AccessProfile(), principal: .mcpGuest, isOwner: false)
            .capped(by: PrincipalFloor.floor(for: .mcpGuest)), for: steered)
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                                protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: paths),
                                accessProfileStore: AccessProfileStore(paths: paths))
        let seam = try #require(await engine.executor.isOwnerTurn)
        #expect(await seam(owner))
        #expect(await !seam(steered))
        #expect(await !seam(bound))
        // dev-1's review: a subagent built as SubagentManager builds one, from the owner's own .main binding, carries its
        // delegation root's stamp (bindingForCall reads the root): the owner's delegate keeps the network, a steered one doesn't.
        let ownerBinding = AccessBinding(profile: .owner, principal: .main, isOwner: true)
        let subagent = IrisEngine(state: app, tier: .medium, principal: .subagent, client: FakeLLMClient(responses: []), retryDelays: [],
                                  protectionEnabled: false, sessionPeerCount: 1, memory: MemoryManager(paths: paths),
                                  binding: SubagentManager.childBinding(ofParent: ownerBinding, principal: .subagent),
                                  accessProfileStore: AccessProfileStore(paths: paths))
        let subSeam = try #require(await subagent.executor.isOwnerTurn)
        let ownersDelegate = app.createNewConversation(title: "owner's delegate", select: false)
        app.linkDelegate(ownersDelegate, of: owner)
        let steeredDelegate = app.createNewConversation(title: "steered delegate", select: false)
        app.linkDelegate(steeredDelegate, of: steered)
        #expect(await subSeam(ownersDelegate), "control: the owner's own subagent is the owner's, so it keeps the network")
        #expect(await !subSeam(steeredDelegate), "a subagent of a guest-steered turn isn't the owner's")
    }
}
