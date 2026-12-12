import Testing
import SwiftUI
@testable import IrisKit

/// The composer's text and the selection, as `ChatView` holds them, beside the rows.
@Observable @MainActor final class ComposerBox {
    var text = ""
    var selected: Set<UUID> = []
}

/// `ChatView`'s shape: the text is read in the parent's body, beside the rows.
private struct TranscriptParent: View {
    let state: AppState
    let conversationId: UUID
    var box: ComposerBox
    var body: some View {
        VStack(spacing: 0) {
            Text(box.text.isEmpty ? " " : box.text).font(.system(size: 20, weight: .heavy)).frame(height: 30)
            List {
                MessageRows(conversationId: conversationId, state: state, selectedMessageIDs: box.selected)
            }
            .listStyle(.plain)
        }
    }
}

@MainActor
@Suite("Transcript rows skip a composer keystroke but still repaint (#1472)", .serialized, .timeLimit(.minutes(1)))
struct MessageRowsTests {
    private static let rows = CGRect(x: 0, y: 0.2, width: 1, height: 0.8)

    private func app(_ texts: [String]) -> (AppState, UUID) {
        let a = AppState(store: try! .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        let id = UUID()
        a.createNewConversation(id: id)
        for (i, t) in texts.enumerated() { a.appendMessage(role: i.isMultiple(of: 2) ? .user : .agent, content: t, to: id) }
        return (a, id)
    }

    private func runs(_ id: UUID) -> Int { MessageRows.bodyRuns[id, default: 0] }

    @Test("a keystroke repaints the parent and does not re-run the rows")
    func keystrokeSkipsRows() {
        let (a, id) = app(["first question", "an answer", "second question"])
        let box = ComposerBox()
        let host = ViewHost(size: CGSize(width: 480, height: 240)) { TranscriptParent(state: a, conversationId: id, box: box) }
        let before = runs(id)
        #expect(before > 0, "the rows rendered")
        #expect(host.repaints { box.text = "h" }, "the parent saw the keystroke")
        _ = host.repaints(within: 0.3) { box.text = "he" }
        #expect(runs(id) == before, "rows re-ran \(runs(id) - before) times for two keystrokes")
    }

    @Test("control: a selection change does re-run the rows")
    func selectionRerunsRows() {
        let (a, id) = app(["first question", "an answer"])
        let box = ComposerBox()
        let host = ViewHost(size: CGSize(width: 480, height: 240)) { TranscriptParent(state: a, conversationId: id, box: box) }
        let before = runs(id)
        let mid = a.conversations.first { $0.id == id }!.messages[0].id
        _ = host.repaints(within: 0.5) { box.selected = [mid] }
        #expect(runs(id) > before)
    }

    @Test("a streamed reply repaints its row")
    func streamedReplyRepaints() {
        let (a, id) = app(["question", "AAAA"])
        let host = ViewHost(size: CGSize(width: 480, height: 240), region: Self.rows) {
            TranscriptParent(state: a, conversationId: id, box: ComposerBox())
        }
        let mid = a.conversations.first { $0.id == id }!.messages[1].id
        #expect(host.repaints { a.updateMessageContent(id: mid, content: "AAAA BBBB CCCC DDDD", in: id) })
    }

    @Test("a persisted edit repaints its row")
    func persistedEditRepaints() {
        let (a, id) = app(["question", "AAAA"])
        let host = ViewHost(size: CGSize(width: 480, height: 240), region: Self.rows) {
            TranscriptParent(state: a, conversationId: id, box: ComposerBox())
        }
        let mid = a.conversations.first { $0.id == id }!.messages[1].id
        #expect(host.repaints { a.updateMessageContent(id: mid, content: "AAAA BBBB CCCC DDDD", in: id, persist: true) })
    }

    /// The rows' one input from outside their conversation: a run card offers "View run" only while
    /// the conversation holding the run's transcript exists, read from `state.conversations`.
    @Test("a run card repaints when its transcript conversation appears")
    func transcriptAppearingRepaints() {
        let (a, id) = app(["question"])
        let transcript = UUID()
        let card = EventCard(runId: UUID(), jobId: UUID(), jobName: "sweeper", status: .completed,
                             startedAt: Date(), finishedAt: Date(), transcriptConversationId: transcript)
        a.appendMessage(role: .event, content: card.encodedContent(), to: id)
        let host = ViewHost(size: CGSize(width: 480, height: 240), region: Self.rows) {
            TranscriptParent(state: a, conversationId: id, box: ComposerBox())
        }
        #expect(host.repaints { a.createNewConversation(id: transcript) })
    }

    @Test("control: a change in another conversation does not repaint the rows")
    func otherConversationDoesNotRepaint() {
        let (a, id) = app(["question", "AAAA"])
        let other = UUID()
        a.createNewConversation(id: other)
        a.appendMessage(role: .agent, content: "elsewhere", to: other)
        let host = ViewHost(size: CGSize(width: 480, height: 240), region: Self.rows) {
            TranscriptParent(state: a, conversationId: id, box: ComposerBox())
        }
        let mid = a.conversations.first { $0.id == other }!.messages[0].id
        #expect(!host.repaints(within: 0.3) { a.updateMessageContent(id: mid, content: "elsewhere, longer now", in: other) })
    }
}
