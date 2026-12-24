import Foundation
import Testing
@testable import IrisKit

private final class PromptCapture: LLMClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GeminiRequest] = []
    var system: String? { lock.withLock { recorded.first?.systemInstruction?.parts.compactMap(\.text).joined() } }
    func generateContent(request: GeminiRequest, tier: ModelTier) async throws -> GeminiResponse {
        lock.withLock { recorded.append(request) }
        return GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))], usageMetadata: nil)
    }
}

/// #1894: a session is told which build hosts it, in one system-prompt line, on every turn type the owner's own agents
/// run, and never on a guest's or a peer's.
@MainActor
@Suite("Sessions are told the build that hosts them (#1894)", .timeLimit(.minutes(1)))
struct BuildInfoTests {
    @Test("the line names version, build, flavor and commit, and says what it can't read")
    func lineFormat() {
        let release = ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "2856", BuildInfo.commitKey: "1a2b3c4d"]
        #expect(BuildInfo.line(info: release, isApp: true, identity: .release) == "Iris 0.2.0 (2856), release, commit 1a2b3c4d")
        let dirty = ["CFBundleShortVersionString": "0.3.0", "CFBundleVersion": "1", BuildInfo.commitKey: "1a2b3c4d-dirty"]
        #expect(BuildInfo.line(info: dirty, isApp: true, identity: .dev) == "Iris 0.3.0 (1), dev, commit 1a2b3c4d-dirty")
        // An app built before the stamp, or by Xcode without the script, has the key empty or missing.
        var unstamped = release
        unstamped[BuildInfo.commitKey] = ""
        #expect(BuildInfo.line(info: unstamped, isApp: true, identity: .release) == "Iris 0.2.0 (2856), release, commit unknown")
        #expect(BuildInfo.line(info: [:], isApp: true, identity: .dev) == "Iris ? (?), dev, commit unknown")
        #expect(BuildInfo.line(info: release, isApp: false, identity: .dev) == "Iris dev, unbundled, commit unknown")
        #expect(BuildInfo.promptLine("X") == "This session runs in X.")
        #expect(!BuildInfo.promptLine().contains("\n"), "one line")
    }

    /// The system prompt of `engine`'s first request on a fresh conversation.
    private func system(_ app: AppState, _ id: UUID, _ make: (PromptCapture) -> IrisEngine, source: String = "UI") async -> String {
        let client = PromptCapture()
        await make(client).processInput("hi", source: source, conversationId: id)
        return client.system ?? ""
    }

    private func app() throws -> AppState {
        AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                 createIfEmpty: false, emitLaunchNotices: false)
    }

    @Test("main attended, a role session, an unattended loop tick, a subagent and an evaluator each get the line once, just before the date")
    func everyOwnTurnType() async throws {
        let line = BuildInfo.promptLine()
        var prompts: [String: String] = [:]
        do {
            let a = try app(); let id = a.createNewConversation(select: false)
            prompts["main"] = await system(a, id) { IrisEngine(state: a, client: $0, retryDelays: [], protectionEnabled: false, sessionPeerCount: 0) }
        }
        do {
            let a = try app(); let id = a.createNewConversation(select: false, agentProfile: "reviewer")
            prompts["role"] = await system(a, id) { IrisEngine(state: a, client: $0, retryDelays: [], protectionEnabled: false, sessionPeerCount: 0) }
        }
        do {
            let a = try app(); let id = a.createNewConversation(select: false)
            if let idx = a.conversations.firstIndex(where: { $0.id == id }) {
                a.conversations[idx].loop = ConversationLoop(prompt: "hi", intervalSeconds: 600, cap: 5, unattended: true)
            }
            prompts["unattended"] = await system(a, id, { IrisEngine(state: a, client: $0, retryDelays: [], protectionEnabled: false, sessionPeerCount: 0) },
                                                 source: IrisEngine.loopSource)
        }
        do {
            let a = try app(); let id = a.createNewConversation(isSubagent: true, select: false)
            prompts["subagent"] = await system(a, id) {
                IrisEngine(state: a, principal: .subagent, roleLabel: "helper", client: $0, retryDelays: [], protectionEnabled: false)
            }
        }
        do {
            let a = try app(); let id = a.createNewConversation(isSubagent: true, select: false)
            prompts["evaluator"] = await system(a, id) { IrisEngine(state: a, principal: .evaluator, client: $0, retryDelays: [], protectionEnabled: false) }
        }
        #expect(prompts.count == 5)
        for (kind, prompt) in prompts.sorted(by: { $0.key < $1.key }) {
            #expect(prompt.components(separatedBy: line).count == 2, "\(kind): the line once")
            #expect(prompt.contains("\n\n" + line + "\n\n# Current Date\n"), "\(kind): a line of its own, just before the date")
            #expect(prompt.components(separatedBy: "\n\n").last?.hasPrefix("# Current Date") == true, "\(kind): the date stays last")
        }
    }

    @Test("a guest's and a peer's turns don't get it: a version and commit tell an outsider what to aim at")
    func outsidersDont() async throws {
        let a = try app()
        let guestId = a.createNewConversation(isGuest: true, guestClientId: "dev-1", select: false)
        let guest = await system(a, guestId) { IrisEngine.makeGuestEngine(state: a, clientId: "dev-1", client: $0, protectionEnabled: false) }
        #expect(!guest.isEmpty, "the guest turn reached the model")
        #expect(!guest.contains("This session runs in Iris"), Comment(rawValue: guest))
        let peerId = a.createNewConversation(a2aPeer: "rune", title: "task", select: false)
        let peerClient = PromptCapture()
        let peer = IrisEngine(state: a, tier: .medium, principal: .a2aPeer, client: peerClient, retryDelays: [], protectionEnabled: false,
                              sessionPeerCount: 0, a2aPeer: "rune")
        _ = a.register(a2aEngine: peer, for: peerId)
        await peer.processInput("go", source: AppState.a2aTaskSource, conversationId: peerId)
        let peerSystem = try #require(peerClient.system, "the peer turn reached the model")
        #expect(!peerSystem.contains("This session runs in Iris"), Comment(rawValue: peerSystem))
    }
}
