import Testing
import Foundation
@testable import IrisKit

/// Consecutive system messages collapse into one group whose header shows only the latest line.
/// An LLM error must not disappear into a collapsed run of tool-call pills, so it always forms a
/// group of its own, which the view renders expanded.
@Suite("MessageItem.group")
struct MessageGroupingTests {
    private let toolCall = "[TOOL_CALL]\n{\"name\": \"run_command\", \"args\": {\"command\": \"ls\"}}"
    private let llmError = LLMErrorMessage.encode(LLMErrorDisplay(headline: "Gemini HTTP 429", detail: nil))

    private func shape(_ items: [MessageItem]) -> [Int] {
        items.map { item in
            switch item {
            case .single: return 0
            case .systemGroup(_, let msgs): return msgs.count
            }
        }
    }

    @Test("consecutive system messages still group together")
    func systemRunsGroup() {
        let msgs = [
            ChatMessage(role: .user, content: "hi"),
            ChatMessage(role: .system, content: toolCall),
            ChatMessage(role: .system, content: toolCall),
            ChatMessage(role: .agent, content: "done"),
        ]
        #expect(shape(MessageItem.group(msgs)) == [0, 2, 0])
    }

    @Test("an LLM error splits out into its own group")
    func llmErrorIsItsOwnGroup() {
        let msgs = [
            ChatMessage(role: .user, content: "hi"),
            ChatMessage(role: .system, content: toolCall),
            ChatMessage(role: .system, content: toolCall),
            ChatMessage(role: .system, content: llmError),
            ChatMessage(role: .system, content: toolCall),
        ]
        let items = MessageItem.group(msgs)
        #expect(shape(items) == [0, 2, 1, 1])
        if case .systemGroup(_, let only) = items[2] {
            #expect(LLMErrorMessage.parse(only[0].content) != nil)
        } else {
            Issue.record("expected the error to be a system group")
        }
    }

    /// #1804: collapsed, `/a2a ask`'s run showed only the answer's header, so the answer looked empty.
    @Test("a peer's verified answer splits out into its own group; Iris's own progress lines stay in the run")
    func peerAnswerIsItsOwnGroup() throws {
        let task = "task iris--0123456789abcdef01234567"
        let answer = A2ARender.header(peer: "iris", ["signed, verified", task, "completed"]) + "\n" + A2ARender.quoted("pong")
        let msgs = [
            ChatMessage(role: .user, content: "/a2a ask iris ping"),
            ChatMessage(role: .system, content: A2ARender.header(peer: "iris", ["asking, signed"])),
            ChatMessage(role: .system, content: A2ARender.header(peer: "iris", ["signed, verified", task, "working"])),
            ChatMessage(role: .system, content: answer),
            ChatMessage(role: .system, content: toolCall),
        ]
        let items = MessageItem.group(msgs)
        // Checked before indexing, so a regrouping fails here rather than trapping and taking the run with it (dev-1).
        try #require(shape(items) == [0, 2, 1, 1])
        guard case .systemGroup(_, let only) = items[2] else { Issue.record("expected the answer to be a system group"); return }
        #expect(only[0].content == answer)
    }

    /// #1804: only how the ask ended stands alone. A peer that streams many `working` updates with text keeps them in
    /// the run, so they don't each take a row.
    @Test("a run of working updates with text stays one group; the stopped line after it stands alone")
    func workingUpdatesStayInTheRun() throws {
        let task = "task iris--0123456789abcdef01234567"
        let working = { (n: Int) in A2ARender.header(peer: "iris", ["signed, verified", task, "working"]) + "\n" + A2ARender.quoted("step \(n)") }
        let msgs = [ChatMessage(role: .user, content: "/a2a ask iris ping"),
                    ChatMessage(role: .system, content: A2ARender.header(peer: "iris", ["asking, signed"]))]
            + (1...5).map { ChatMessage(role: .system, content: working($0)) }
            + [ChatMessage(role: .system, content: A2ARender.failure(A2AStreamError.gatewayFailed(reason: "IrisOffline"), peer: "iris"))]
        try #require(shape(MessageItem.group(msgs)) == [0, 6, 1])
    }

    /// #1807: a peer's question, or Iris's notice that the task is held for its owner, is what the asker has to act on.
    @Test("an input-required with a message stands alone; one with nothing said stays in the run")
    func inputRequiredStandsAlone() throws {
        let head = A2ARender.header(peer: "iris", ["signed, verified", "task iris--0123456789abcdef01234567", "input-required"])
        let msgs = [ChatMessage(role: .system, content: A2ARender.header(peer: "iris", ["asking, signed"])),
                    ChatMessage(role: .system, content: head),
                    ChatMessage(role: .system, content: head + "\n" + A2ARender.quoted("Held for its owner's approval."))]
        try #require(shape(MessageItem.group(msgs)) == [2, 1])
    }

    @Test("group ids are stable across regrouping")
    func stableIds() {
        let msgs = [ChatMessage(role: .system, content: toolCall), ChatMessage(role: .system, content: llmError)]
        let a = MessageItem.group(msgs).map(\.id)
        let b = MessageItem.group(msgs).map(\.id)
        #expect(a == b)
        #expect(a == [msgs[0].id, msgs[1].id])
    }
}
