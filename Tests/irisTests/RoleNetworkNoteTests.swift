import Foundation
import Testing
@testable import IrisKit

/// #1885 (Brian: "this seems overly specific"): a role session whose host commands have no network this turn is told so up
/// front, in `run_command`'s description, rather than after a fetch fails. One sentence, read from the session's switch
/// alone so the declaration doesn't change between turns; nothing for a switch that's on (Invariant 6) or a non-role session.
@Suite("A role session without the network is told so up front (#1885)", .timeLimit(.minutes(1)))
struct RoleNetworkNoteTests {
    private func executor(role: Bool, mode: AgentProfile.RoleNetwork, owner: Bool = true, guest: Bool = false) -> ToolExecutor {
        var executor = ToolExecutor()
        executor.isRoleConversation = { _ in role }
        executor.roleNetworkSwitch = { _ in mode }
        executor.isOwnerTurn = { _ in owner }
        executor.isGuestOriginTurn = { _ in guest }
        return executor
    }

    @Test("switch off: the sentence, whoever's turn it is, so the declaration is the same on every turn")
    func switchOff() async {
        for (owner, guest) in [(true, false), (false, false), (true, true)] {
            #expect(await executor(role: true, mode: .off, owner: owner, guest: guest).roleNetworkNote(for: UUID())
                    == ToolExecutor.roleNetworkOffNote, "\(owner) \(guest)")
        }
    }

    @Test("switch on: no sentence on any turn, the owner's or not (Invariant 6, and a stable declaration)")
    func switchOn() async {
        for mode in [AgentProfile.RoleNetwork.network, .github] {
            for (owner, guest) in [(true, false), (false, false), (true, true)] {
                #expect(await executor(role: true, mode: mode, owner: owner, guest: guest).roleNetworkNote(for: UUID()) == nil,
                        "\(mode) \(owner) \(guest)")
            }
        }
    }

    @Test("no sentence where the session isn't a role's")
    func notARole() async {
        #expect(await executor(role: false, mode: .off).roleNetworkNote(for: UUID()) == nil, "not a role session: no box, no line")
        var unwired = ToolExecutor()
        unwired.roleNetworkSwitch = { _ in .off }
        #expect(await unwired.roleNetworkNote(for: UUID()) == nil, "no role seam: not a role session")
    }

    @Test("the sentence says no network, no ssh, what will fail, what to do, and that the switch is off")
    func wording() {
        let note = ToolExecutor.roleNetworkOffNote
        #expect(note.hasPrefix("Host commands") && note.contains("no network access") && note.contains("git has no ssh"))
        #expect(note.contains("fetches, clones and installs will fail") && note.contains("say the step needs the network"))
        #expect(note.contains("network switch is off"))
    }

    // MARK: what the model is offered

    @MainActor
    private func offeredRunCommand(network: Bool) async throws -> String {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        let id = state.createNewConversation(isBackground: false, select: false)
        let index = try #require(state.conversations.firstIndex { $0.id == id })
        state.conversations[index].role = "reviewer"
        let text = "---\nname: reviewer\nrole: reviewer\n" + (network ? "network: on\n" : "") + "---\nReview PRs.\n"
        state.conversations[index].agentProfileSnapshot = try AgentProfileStore.parse(name: "reviewer", data: Data(text.utf8)).get().snapshot
        let reply = GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))])
        let client = A2APeerTaskTests.Recorder([reply])
        let engine = IrisEngine(state: state, tier: .medium, client: client, retryDelays: [], protectionEnabled: false)
        await engine.processInput("hello", source: "User", conversationId: id)
        let request = try #require(client.requests.first)
        let run = try #require(request.tools?.flatMap(\.functionDeclarations).first { $0.name == "run_command" })
        return run.description
    }

    @Test("a role session with the switch off is offered run_command with the off sentence; with it on, without")
    func offered() async throws {
        let off = try await offeredRunCommand(network: false)
        #expect(off.hasSuffix(" " + ToolExecutor.roleNetworkOffNote), Comment(rawValue: off))
        let on = try await offeredRunCommand(network: true)
        #expect(!on.contains("no network access"), Comment(rawValue: on))
    }
}
