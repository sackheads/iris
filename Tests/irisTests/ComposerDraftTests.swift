import Testing
import AppKit
import SwiftUI
@testable import IrisKit

/// #1723: the composer's text lives in a `ComposerDraft` that `ChatView.body` never reads, so a keystroke doesn't re-run
/// that body (which rebuilt the transcript `List` and re-diffed every row's ID). The views that show the draft still
/// follow it: the text view, the send button.
@MainActor
@Suite("A composer keystroke skips ChatView's body (#1723)", .serialized, .timeLimit(.minutes(1)))
struct ComposerDraftTests {
    private static func allSubviews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allSubviews) }

    @MainActor private final class Hosted {
        let window: NSWindow
        let host: NSHostingView<ChatView>
        init(_ view: ChatView) {
            host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
        }
        deinit { MainActor.assumeIsolated { window.close() } }

        /// Lets SwiftUI apply what a change queued, for `seconds`.
        func settle(_ seconds: Double = 0.3) {
            let deadline = TestClock.deadline(seconds)
            while TestClock.now() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
            }
        }

        var composer: NSTextView? { ComposerDraftTests.allSubviews(host).compactMap { $0 as? NSTextView }.first }
    }

    private func chat() -> (Hosted, ComposerDraft, AppState) {
        let a = AppState(store: try! .inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        let id = UUID()
        a.createNewConversation(id: id)
        for (i, t) in ["first question", "an answer", "second question"].enumerated() {
            a.appendMessage(role: i.isMultiple(of: 2) ? .user : .agent, content: t, to: id)
        }
        a.selectedConversationId = id
        let draft = ComposerDraft()
        let hosted = Hosted(ChatView(state: a, draft: draft))
        hosted.settle()
        return (hosted, draft, a)
    }

    @Test("typing reaches the text view and does not re-run ChatView's body")
    func keystrokeSkipsBody() throws {
        let (hosted, draft, _) = chat()
        let tv = try #require(hosted.composer)
        let before = ChatView.bodyRuns, builds = ChatView.transcriptBuilds
        #expect(before > 0 && builds > 0, "the chat and its transcript rendered")
        draft.text = "h"
        hosted.settle()
        draft.text = "he"
        hosted.settle()
        #expect(tv.string == "he", "the text view follows the draft")
        #expect(ChatView.bodyRuns == before, "ChatView.body re-ran \(ChatView.bodyRuns - before) times for two keystrokes")
        #expect(ChatView.transcriptBuilds == builds, "the transcript List was rebuilt \(ChatView.transcriptBuilds - builds) times for two keystrokes")
    }

    @Test("typing into the text view itself fills the draft and re-runs neither (dev-2's review)")
    func typedKeystrokeSkipsBody() throws {
        let (hosted, draft, _) = chat()
        let tv = try #require(hosted.composer)
        let before = ChatView.bodyRuns, builds = ChatView.transcriptBuilds
        tv.insertText("h", replacementRange: tv.selectedRange())
        hosted.settle()
        tv.insertText("e", replacementRange: tv.selectedRange())
        hosted.settle()
        #expect(draft.text == "he", "the draft follows the text view")
        #expect(ChatView.bodyRuns == before, "ChatView.body re-ran \(ChatView.bodyRuns - before) times for two typed keys")
        #expect(ChatView.transcriptBuilds == builds, "the transcript List was rebuilt \(ChatView.transcriptBuilds - builds) times for two typed keys")
    }

    @Test("control: a new message does re-run the body and rebuild the transcript")
    func newMessageRerunsBody() {
        let (hosted, _, a) = chat()
        let before = ChatView.bodyRuns, builds = ChatView.transcriptBuilds
        a.appendMessage(role: .user, content: "a third question", to: a.selectedConversationId!)
        hosted.settle()
        #expect(ChatView.bodyRuns > before)
        #expect(ChatView.transcriptBuilds > builds)
    }

    @Test("a draft emptied in code (a send, a stash) empties the text view")
    func clearedDraftReachesTextView() throws {
        let (hosted, draft, _) = chat()
        let tv = try #require(hosted.composer)
        draft.text = "hello"
        hosted.settle()
        #expect(tv.string == "hello")
        draft.text = ""
        hosted.settle()
        #expect(tv.string == "")
    }

    @Test("the send button follows the draft: enabled with text, not with only whitespace")
    func sendButtonFollowsDraft() {
        let draft = ComposerDraft()
        let host = ViewHost(size: CGSize(width: 40, height: 40)) {
            ComposerSendButton(draft: draft, hasAttachments: false) {}
        }
        #expect(host.inkPixels() > 0, "the button painted")
        #expect(host.repaints { draft.text = "h" }, "text enables it")
        #expect(!host.repaints(within: 0.3) { draft.text = "hi" }, "more text changes nothing")
        #expect(host.repaints { draft.text = "  \n" }, "whitespace only disables it again")
    }

    @Test("hasText ignores whitespace")
    func hasText() {
        let draft = ComposerDraft()
        #expect(!draft.hasText)
        draft.text = " \n\t"
        #expect(!draft.hasText)
        draft.text = " a "
        #expect(draft.hasText)
    }
}
