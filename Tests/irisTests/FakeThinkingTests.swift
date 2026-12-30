import Foundation
import Testing
@testable import IrisKit

/// #1949: `/fake-thinking` plays a fixed script into the thinking bubble on a dev build, with no model call, and a
/// release build neither lists nor runs it.
@MainActor
@Suite("/fake-thinking: a dev build's scripted thinking stream, unknown on release (#1949)", .timeLimit(.minutes(1)))
struct FakeThinkingTests {
    private func app(_ identity: BuildIdentity, pace: Duration = .zero) throws -> (AppState, UUID, CapturingLLMClient) {
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        let client = CapturingLLMClient()
        app.installEngine(IrisEngine(state: app, client: client, retryDelays: [], protectionEnabled: false, sessionPeerCount: 0))
        app.buildIdentity = identity
        app.fakeThinkingPace = pace
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        return (app, id, client)
    }

    private func messages(_ app: AppState, _ id: UUID) -> [ChatMessage] {
        app.conversations.first { $0.id == id }?.messages ?? []
    }

    @Test("the fragments join back to the script, which holds a heading, bold, inline code and a list")
    func script() {
        #expect(FakeThinking.fragments.joined() == FakeThinking.script)
        #expect(FakeThinking.fragments.count > 150, "long enough to scroll up mid-stream")
        for form in ["\n## ", "**", "`", "\n- ", "\n1. "] {
            #expect(("\n" + FakeThinking.script).contains(form), "\(form)")
        }
        #expect(FakeThinking.script.count < ThinkingNotes.bubbleLimit, "the bubble keeps all of it, so a scroll reaches the top")
    }

    @Test("a dev build streams the whole script into the bubble, in order, and ends the round; no provider call and no turn")
    func devStreams() async throws {
        let (app, id, client) = try app(.dev)
        // Under the pointer, the round's end holds the text (#1937), so what was played can be read after it.
        app.thinkingNotes.note(for: id).isHoveringBubble = true
        var steps: [Int] = []
        app.fakeThinkingStep = { steps.append($0) }
        #expect(app.sendMessage(FakeThinking.command) == true)
        #expect(app.isThinking(in: id), "a tracked round, as a model turn's")
        try await value(of: try #require(app.fakeThinkingTask), within: 30)
        #expect(!app.hasTurnInFlight(for: id), "the stream ends")
        #expect(steps == Array(FakeThinking.fragments.indices), "every fragment, in order")
        #expect(app.thinkingNotes.note(for: id).bubbleText == FakeThinking.script, "the bubble got the script, in order")
        app.thinkingNotes.note(for: id).pointerLeftBubble()
        #expect(app.thinkingNotes.note(for: id).bubbleText.isEmpty, "the held round goes when the pointer leaves")
        #expect(client.requests.isEmpty, "no provider call, so no tool declared to one")
        let roles = messages(app, id).map(\.role)
        #expect(roles == [.system], "one notice line; nothing stored as the owner's or the model's turn")
        #expect(messages(app, id).last?.content == FakeThinking.notice)
    }

    @Test("with the pointer off the bubble, the round's end clears it, as a model round's does")
    func devEndClears() async throws {
        let (app, id, _) = try app(.dev)
        #expect(app.sendMessage(FakeThinking.command) == true)
        try await value(of: try #require(app.fakeThinkingTask), within: 30)
        #expect(app.thinkingNotes.note(for: id).bubbleText.isEmpty)
    }

    @Test("words after it don't send it to the model: it plays (dev-2's review)")
    func devWithWords() async throws {
        let (app, id, client) = try app(.dev)
        #expect(app.sendMessage(FakeThinking.command + " please") == true)
        try await value(of: try #require(app.fakeThinkingTask), within: 30)
        #expect(client.requests.isEmpty)
        #expect(messages(app, id).map(\.role) == [.system])
    }

    @Test("Stop mid-stream ends it: the fragments after it never arrive, and the bubble clears")
    func stopEnds() async throws {
        let (app, id, client) = try app(.dev, pace: .milliseconds(1))
        app.fakeThinkingStep = { index in if index == 4 { app.interruptActiveConversation() } }
        #expect(app.sendMessage(FakeThinking.command) == true)
        try await value(of: try #require(app.fakeThinkingTask), within: 30)
        #expect(!app.hasTurnInFlight(for: id), "Stop ended the stream")
        #expect(app.thinkingNotes.note(for: id).bubbleText.isEmpty)
        #expect(messages(app, id).last?.content == "Interrupted.")
        #expect(client.requests.isEmpty)
    }

    @Test("a release build doesn't list it and answers it as an unknown command: no turn, no suggestion of it")
    func releaseUnknown() throws {
        #expect(!SlashCommandItem.commands(for: .release).map(\.command).contains(FakeThinking.command))
        #expect(SlashCommandItem.matches(for: "/fake", identity: .release).isEmpty)
        #expect(SlashCommandItem.matches(for: "/fake", identity: .dev).map(\.command) == [FakeThinking.command])
        let (app, id, client) = try app(.release)
        #expect(app.sendMessage(FakeThinking.command) == false)
        #expect(app.sendMessage(FakeThinking.command + " please") == false, "with words after it, too")
        #expect(!app.hasTurnInFlight(for: id))
        #expect(messages(app, id).map(\.role) == [.system, .system], "two local replies, no user message")
        #expect(messages(app, id).last?.content == "Unknown command /fake-thinking. Type / to see the commands, or put a word before it to send it as a message.")
        #expect(SlashCommandItem.unknownCommandReply(for: "/fake-thinkin", identity: .release)?.contains("Did you mean /fake-thinking") == false)
        #expect(SlashCommandItem.unknownCommandReply(for: "/fake-thinkin", identity: .dev)?.contains("Did you mean /fake-thinking?") == true)
        #expect(client.requests.isEmpty)
    }
}
