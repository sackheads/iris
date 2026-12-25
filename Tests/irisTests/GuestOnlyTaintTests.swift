import Testing
import Foundation
@testable import IrisKit

/// #1088 S2b (planner's ruling on dev-3's review): a conversation remembers whether anything but a guest's own message
/// tainted it, so a granted guest's write is lifted only while the guest is its only untrusted source.
@MainActor
@Suite("guest-only taint: a guest's own message is the guest's, anything else isn't (#1088 S2b)", .serialized, .timeLimit(.minutes(1)))
struct GuestOnlyTaintTests {
    private static func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]))], usageMetadata: nil)
    }
    private func envelope() -> PeerEnvelope { PeerEnvelope(msgId: "aaaa1642", contextId: "ctx", depth: 1, expectsReply: false, replyTo: nil) }
    private func flags(_ app: AppState, _ id: UUID) -> (tainted: Bool, outside: Bool, nonGuest: Bool)? {
        app.conversations.first { $0.id == id }.map { ($0.hasUntrustedToolOutput, $0.taintHasOutsideInput, $0.taintHasNonGuestInput) }
    }

    @Test("marking: a guest's taint is outside but not non-guest; any other source is non-guest, for good")
    func marking() {
        let app = AppState(store: try! ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let id = app.createNewConversation(select: false)
        app.markConversationReadUntrusted(id, source: .guest)
        #expect(flags(app, id)! == (true, true, false))
        app.markConversationReadUntrusted(id, source: .local)
        #expect(flags(app, id)! == (true, true, true))
        app.markConversationReadUntrusted(id, source: .guest)
        #expect(flags(app, id)!.nonGuest, "sticky")
        let fleet = app.createNewConversation(select: false)
        app.markConversationReadUntrusted(fleet, source: .fleetCode)
        #expect(flags(app, fleet)!.nonGuest, "fleet code isn't the guest's")
    }

    @Test("delivery: a guest's own message taints as the guest's; a peer's, and a relay of a guest-steered turn, don't")
    func delivery() async throws {
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let guest = app.createNewConversation(isGuest: true, guestClientId: "dev-1", title: "guest")
        let guestTarget = app.createNewConversation(title: "reviewer", select: false)
        let peerTarget = app.createNewConversation(title: "builder", select: false)
        let relayTarget = app.createNewConversation(title: "tester", select: false)
        let peer = app.createNewConversation(title: "peer", select: false)
        for (id, role) in [(guestTarget, "reviewer"), (peerTarget, "builder"), (relayTarget, "tester"), (peer, "lead")] {
            app.conversations[app.conversations.firstIndex { $0.id == id }!].role = role
        }
        app.guestRoleAllowlist = { $0 == "dev-1" ? ["reviewer"] : [] }
        let engine = IrisEngine(state: app, tier: .medium, client: FakeLLMClient(responses: (0..<6).map { _ in Self.reply("ok") }),
                                retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
        app.installEngine(engine)
        for id in [guestTarget, peerTarget, relayTarget] { #expect(app.claimPeerDelivery(for: id)) }   // busy: queued, no turn runs

        _ = await engine.deliverPeerMessage("run a sweep", from: guest, senderName: nil, to: guestTarget, envelope: envelope(),
                                            guestClientId: "dev-1")
        #expect(flags(app, guestTarget)! == (true, true, false), "the guest's own words")
        _ = await engine.deliverPeerMessage("hello", from: peer, senderName: nil, to: peerTarget, envelope: envelope())
        #expect(flags(app, peerTarget)! == (true, true, true), "a peer's message")
        app.markGuestOriginTurn(peer)
        app.markGuestSteeredBinding(AccessBinding(profile: AccessProfile(), principal: .mcpGuest, isOwner: false), for: peer)
        _ = await engine.deliverPeerMessage("passing it on", from: peer, senderName: nil, to: relayTarget, envelope: envelope())
        #expect(flags(app, relayTarget)!.nonGuest, "a relay carries the relaying session's words too, so it isn't guest-only")
        for id in [guestTarget, peerTarget, relayTarget] { app.releasePeerDelivery(for: id) }
    }

    /// Brian, I-116: "Networked only: Only commands that could reach the network count as outside text; file reads still count".
    @Test("a command run offline doesn't mark non-guest; a networked or host run, or any file read, does; a fetch before stays")
    func networkedOnly() {
        let app = AppState(store: try! ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        func fresh(_ sources: [TaintSource]) -> Bool {
            let id = app.createNewConversation(select: false)
            for s in sources { app.markConversationReadUntrusted(id, source: s) }
            return flags(app, id)!.nonGuest
        }
        #expect(!fresh([.guest, .offlineCommand]), "an offline sandbox run")
        #expect(fresh([.guest, .local]), "a networked sandbox run or a host run (its taint stays .local)")
        #expect(fresh([.guest, .outside, .offlineCommand]), "a fetch earlier keeps it after a later offline run")
        #expect(!fresh([.offlineCommand]) && flags(app, app.conversations.last!.id)!.tainted, "it still taints, as local")
        // A command's taint: offline only when the probe said so, and only a command's local taint is changed.
        #expect(IrisEngine.commandTaint(.local, offline: true) == .offlineCommand)
        #expect(IrisEngine.commandTaint(.local, offline: false) == .local, "networked or host")
        #expect(IrisEngine.commandTaint(.outside, offline: true) == .outside)
        #expect(IrisEngine.taintSource("read_file", args: ["path": .string("/ws/a.txt")], fleetCode: false, cwd: "/ws") == .local,
                "a file read stays .local, which marks non-guest")
    }

    @Test("the probe: a sandboxed command on the isolated network is offline; one with the network isn't")
    func probe() async {
        func offline(isOwner: Bool) async -> Bool {
            var executor = ToolExecutor()
            executor.sandboxSession = { _, _, _, _, _, _ in SandboxRun(output: "Success", failed: false) }
            executor.isOwnerTurn = { _ in isOwner }
            let probe = ToolExecutor.CommandNetworkProbe()
            _ = await ToolExecutor.$commandNetworkProbe.withValue(probe) {
                await executor.execute(name: "run_command", args: ["command": .string("swift test")], cwd: "/ws",
                                       conversationId: UUID(), useSandbox: true)
            }
            return probe.offline
        }
        #expect(await offline(isOwner: false), "a non-owner's ungranted run is isolated (S3)")
        #expect(await !offline(isOwner: true), "the owner's run has the network")
    }

    @Test("the store keeps it; an older or garbled row reads as non-guest when tainted")
    func store() throws {
        let store = try ConversationStore.inMemory()
        let app = AppState(store: store, createIfEmpty: false, emitLaunchNotices: false)
        let id = app.createNewConversation(select: false)
        app.markConversationReadUntrusted(id, source: .guest)
        app.flushSave()
        func load() throws -> Conversation? { try store.loadAll().conversations.first { $0.id == id } }
        #expect(try load()?.taintHasNonGuestInput == false)
        func row(taint: String, nonGuest: String) throws {
            try store.rawWrite("UPDATE conversations SET hasUntrustedToolOutput = \(taint), taintHasNonGuestInput = \(nonGuest) WHERE id = ?",
                               arguments: [id.uuidString])
        }
        try row(taint: "1", nonGuest: "NULL")
        #expect(try load()?.taintHasNonGuestInput == true, "an older tainted row: its source is unknown")
        try row(taint: "0", nonGuest: "NULL")
        #expect(try load()?.taintHasNonGuestInput == false, "an older clean row")
        try row(taint: "1", nonGuest: "'garbled'")
        #expect(try load()?.taintHasNonGuestInput == true)
        try row(taint: "'garbled'", nonGuest: "0")
        #expect(try load()?.taintHasNonGuestInput == true, "a garbled taint loads tainted, and not the guest's")
    }

    @Test("a conversation stored before the flag decodes as non-guest when tainted (Invariant 1)")
    func decodes() throws {
        func decode(tainted: Bool) throws -> Conversation {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Conversation(title: "old"))) as! [String: Any]
            json["taintHasNonGuestInput"] = nil
            json["hasUntrustedToolOutput"] = tainted
            return try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(try decode(tainted: true).taintHasNonGuestInput)
        #expect(try !decode(tainted: false).taintHasNonGuestInput)
    }
}
