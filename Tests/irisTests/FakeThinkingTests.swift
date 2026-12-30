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

    private func waitUntil(_ done: () -> Bool) async throws {
        let deadline = TestClock.deadline(10)
        while !done(), TestClock.now() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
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

    @Test("a dev build streams the script into the bubble in order and ends the round, with no provider call and no turn")
    func devStreams() async throws {
        let (app, id, client) = try app(.dev, pace: .milliseconds(2))
        #expect(app.sendMessage(FakeThinking.command) == true)
        #expect(app.isThinking(in: id), "a tracked round, as a model turn's")
        var seen: [String] = []
        let deadline = TestClock.deadline(10)
        while app.hasTurnInFlight(for: id), TestClock.now() < deadline {
            let text = app.thinkingNotes.note(for: id).bubbleText
            if text != seen.last { seen.append(text) }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(!app.hasTurnInFlight(for: id), "the stream ends")
        #expect(seen.count > 5, "it was seen mid-stream: \(seen.count)")
        for (earlier, later) in zip(seen, seen.dropFirst()) where !later.isEmpty {
            #expect(later.hasPrefix(earlier), "text only grows, in order")
        }
        #expect(seen.allSatisfy { FakeThinking.script.hasPrefix($0) }, "each sample is the script so far")
        #expect(app.thinkingNotes.note(for: id).bubbleText.isEmpty, "the round's end clears the note, as a model round's does")
        #expect(client.requests.isEmpty, "no provider call, so no tool declared to one")
        let roles = messages(app, id).map(\.role)
        #expect(roles == [.system], "one notice line; nothing stored as the owner's or the model's turn")
        #expect(messages(app, id).last?.content == FakeThinking.notice)
    }

    @Test("Stop mid-stream ends it and clears the bubble")
    func stopEnds() async throws {
        let (app, id, client) = try app(.dev, pace: .milliseconds(20))
        #expect(app.sendMessage(FakeThinking.command) == true)
        try await waitUntil { !app.thinkingNotes.note(for: id).bubbleText.isEmpty }
        app.interruptActiveConversation()
        try await waitUntil { !app.hasTurnInFlight(for: id) }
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
        #expect(!app.hasTurnInFlight(for: id))
        #expect(messages(app, id).map(\.role) == [.system])
        #expect(messages(app, id).last?.content == "Unknown command /fake-thinking. Type / to see the commands, or put a word before it to send it as a message.")
        #expect(SlashCommandItem.unknownCommandReply(for: "/fake-thinkin", identity: .release)?.contains("Did you mean /fake-thinking") == false)
        #expect(SlashCommandItem.unknownCommandReply(for: "/fake-thinkin", identity: .dev)?.contains("Did you mean /fake-thinking?") == true)
        #expect(client.requests.isEmpty)
    }
}
