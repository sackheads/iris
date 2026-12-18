import SwiftUI
import Testing
@testable import IrisKit

/// #1804: a peer's answer to `/a2a ask` is the quoted lines under the `completed` header of one system message. Collapsed
/// into the run of Iris's progress lines it showed only the header. It has to be on screen in the transcript, all of it,
/// without expanding anything or copying the message out.
@MainActor
@Suite("an a2a answer is shown in the transcript (#1804)")
struct A2AAnswerShownTests {
    /// The transcript's own shape: `MessageRows` in a `List`, as `ChatView` has it.
    private struct Transcript: View {
        let state: AppState
        let conversationId: UUID
        var body: some View {
            List { MessageRows(conversationId: conversationId, state: state, selectedMessageIDs: []) }
        }
    }

    static let peer = "iris"
    static let task = "task iris--0123456789abcdef01234567"
    static func said(_ text: String, _ state: String = "completed") -> String {
        A2ARender.header(peer: peer, ["signed, verified", task, state]) + "\n" + A2ARender.quoted(text)
    }
    static let answer = "pong\nsecond line of the answer\nLAST LINE ALPHA"
    static let changedLast = "pong\nsecond line of the answer\nLAST LINE OMEGA"

    /// `/a2a ask`'s run as `A2ACommand` pushes it: the person's command, Iris's progress lines, then `last`.
    private func transcript(last: String) -> (AppState, UUID, UUID) {
        let a = AppState(store: try! .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        let id = UUID()
        a.createNewConversation(id: id)
        a.appendMessage(role: .user, content: "/a2a ask \(Self.peer) ping", to: id)
        a.appendMessage(role: .system, content: A2ARender.header(peer: Self.peer, ["asking, signed"]), to: id)
        a.appendMessage(role: .system, content: A2ARender.header(peer: Self.peer, ["signed, verified", Self.task, "working"]), to: id)
        let lastId = UUID()
        a.appendMessage(role: .system, content: last, id: lastId, to: id)
        return (a, id, lastId)
    }

    @Test("what a peer said is recognised: a verified status or result with a quote under Iris's header, and nothing else")
    func recognisesPeerSaid() {
        #expect(A2ARender.isPeerSaid(Self.said("pong")))
        #expect(A2ARender.isPeerSaid(Self.said("still thinking", "working")))
        #expect(A2ARender.isPeerSaid(A2ARender.header(peer: Self.peer, ["signed, verified", Self.task, "result"]) + "\n" + A2ARender.quoted("42")))
        // A peer's file, whole and stored: Iris's line with its link and size, and the peer's name for it quoted (dev-1).
        let file = ArtifactSidecar(sha256: String(repeating: "a", count: 64), name: "report.pdf", mimeType: "application/pdf",
                                   size: 1024, senderSession: nil, createdAt: Date(), origin: "a2a")
        #expect(A2ARender.isPeerSaid(A2ARender.fileStored(file, peer: Self.peer, taskId: "iris--0123456789abcdef01234567")))
        #expect(!A2ARender.isPeerSaid(A2ARender.header(peer: Self.peer, ["signed, verified", Self.task, "completed"])), "nothing said")
        #expect(!A2ARender.isPeerSaid(A2ARender.header(peer: Self.peer, ["asking, signed"])))
        #expect(!A2ARender.isPeerSaid(A2ARender.hint(nil, peer: Self.peer, until: "12:00")), "the gateway's unverified word")
        #expect(!A2ARender.isPeerSaid("Running tool: x\n" + A2ARender.quoteMark + "A2A · iris · signed, verified · y"), "not Iris's A2A header")
    }

    /// Changing only the answer's last line must change the pixels: it's drawn. The run's other lines stay as they were.
    @Test("the answer's last line is drawn as the transcript lands, with nothing expanded")
    func answerShownWhole() {
        let (a, id, answer) = transcript(last: Self.said(Self.answer))
        let host = ViewHost(size: CGSize(width: 420, height: 420)) { Transcript(state: a, conversationId: id) }
        #expect(host.inkPixels() > 0, "the transcript rendered")
        #expect(host.repaints { a.updateMessageContent(id: answer, content: Self.said(Self.changedLast), in: id, persist: true) })
    }

    /// The control: the harness can see a line that isn't drawn. Iris's unverified `waiting` line still closes a collapsed
    /// run, which shows only its first line, so a change under it repaints nothing.
    @Test("control: a quote that isn't a peer's verified answer, at the end of a collapsed run, isn't drawn")
    func collapsedRunHidesItsQuote() {
        let hint = { (until: String) in A2ARender.hint(nil, peer: Self.peer, until: until) }
        let (a, id, last) = transcript(last: hint("12:00"))
        let host = ViewHost(size: CGSize(width: 420, height: 420)) { Transcript(state: a, conversationId: id) }
        #expect(host.inkPixels() > 0, "the transcript rendered")
        #expect(!host.repaints(within: 1) { a.updateMessageContent(id: last, content: hint("23:59"), in: id, persist: true) })
    }
}
