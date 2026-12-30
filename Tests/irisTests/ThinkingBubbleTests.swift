import AppKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import IrisKit

/// #1935: the thought bubble holds still while scrolled up, stays up under the pointer after its round ends, and
/// renders its simple Markdown.
@MainActor
@Suite("The thought bubble holds still scrolled back, stays under the pointer, and renders Markdown (#1935)",
       .serialized, .timeLimit(.minutes(1)))
struct ThinkingBubbleTests {
    @MainActor @Observable final class Phase { var thinking = true }
    /// The note the overlay is given, as `ChatView` hands it the open conversation's.
    @MainActor @Observable final class Shown {
        var note: ThinkingNotes.Note
        init(_ note: ThinkingNotes.Note) { self.note = note }
    }

    private struct Bubble: View {
        let note: ThinkingNotes.Note
        let config: ConfigManager
        let phase: Phase
        let draft: ComposerDraft
        var body: some View {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                ThinkingBubbleOverlay(note: note, config: config, isThinking: phase.thinking, draft: draft)
            }
        }
    }

    private struct SwitchingBubble: View {
        let shown: Shown
        let config: ConfigManager
        var body: some View {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                ThinkingBubbleOverlay(note: shown.note, config: config, isThinking: true, draft: ComposerDraft())
            }
        }
    }

    private func scrollToTop(_ host: ViewHost<some View>) throws -> Bool {
        let scroll = try #require(host.scrollView())
        return host.repaints {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func withConfig(_ body: (ConfigManager) throws -> Void) rethrows {
        let name = "iris-bubble-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        try body(ConfigManager(store: store))
    }

    private static func lines(_ range: Range<Int>) -> String {
        range.map { "line \($0) of what Iris is weighing" }.joined(separator: "\n")
    }

    // MARK: following only from the bottom

    @Test("scrolled up to read, new text doesn't move the bubble; at the bottom it follows (the control)")
    func holdsStillScrolledBack() throws {
        try withConfig { config in
            let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id)
            notes.append(Self.lines(0..<60), to: id)
            note.isHoveringBubble = true
            let host = ViewHost(size: CGSize(width: 600, height: 420), region: CGRect(x: 0, y: 0, width: 0.8, height: 1)) {
                Bubble(note: note, config: config, phase: Phase(), draft: ComposerDraft())
            }
            #expect(host.inkPixels() > 0, "the bubble rendered")
            // The control first: at the bottom, new text scrolls into view.
            #expect(host.repaints { notes.append("\n" + Self.lines(60..<70), to: id) }, "at the bottom it follows")
            let scroll = try #require(host.scrollView())
            #expect(host.repaints {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }, "scrolled to the top")
            #expect(note.isScrolledBack)
            #expect(!host.repaints(within: 1) { notes.append("\n" + Self.lines(70..<80), to: id) }, "scrolled back, it holds still")
        }
    }

    @Test("a bubble left scrolled up, hidden and shown again for the next round, opens following again (the minder's review)")
    func nextRoundFollows() throws {
        try withConfig { config in
            let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id)
            notes.append(Self.lines(0..<60), to: id)
            note.isHoveringBubble = true
            let host = ViewHost(size: CGSize(width: 600, height: 420), region: CGRect(x: 0, y: 0, width: 0.8, height: 1)) {
                Bubble(note: note, config: config, phase: Phase(), draft: ComposerDraft())
            }
            let scrolled = try scrollToTop(host)
            #expect(scrolled && note.isScrolledBack)
            #expect(host.repaints {
                note.pointerLeftBubble()
                notes.clear(id)
            }, "round one ends with the pointer away: hidden")
            #expect(host.repaints {
                notes.append(Self.lines(100..<160), to: id)
                note.isHoveringBubble = true
            }, "round two's bubble")
            #expect(host.repaints { notes.append("\n" + Self.lines(160..<170), to: id) }, "it follows")
            #expect(!note.isScrolledBack)
        }
    }

    @Test("another conversation's bubble opens following, though this one was left scrolled up (the minder's review)")
    func anotherNoteFollows() throws {
        try withConfig { config in
            let notes = ThinkingNotes(), a = UUID(), b = UUID()
            for (id, start) in [(a, 0), (b, 200)] {
                notes.append(Self.lines(start..<(start + 60)), to: id)
                notes.note(for: id).isHoveringBubble = true
            }
            let shown = Shown(notes.note(for: a))
            let host = ViewHost(size: CGSize(width: 600, height: 420), region: CGRect(x: 0, y: 0, width: 0.8, height: 1)) {
                SwitchingBubble(shown: shown, config: config)
            }
            let scrolled = try scrollToTop(host)
            #expect(scrolled)
            #expect(host.repaints { shown.note = notes.note(for: b) }, "the other conversation's bubble")
            #expect(host.repaints { notes.append("\n" + Self.lines(260..<270), to: b) }, "it follows")
        }
    }

    // MARK: staying up under the pointer

    @Test("a round that ends under the pointer leaves the bubble up until the pointer leaves")
    func staysUpUnderThePointer() {
        withConfig { config in
            let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id), phase = Phase()
            notes.append(Self.lines(0..<4), to: id)
            note.isHoveringBubble = true
            let host = ViewHost(size: CGSize(width: 600, height: 420)) {
                Bubble(note: note, config: config, phase: phase, draft: ComposerDraft())
            }
            #expect(host.inkPixels() > 0, "the bubble rendered")
            #expect(!host.repaints(within: 1) {
                notes.clear(id)
                phase.thinking = false
            }, "the round and the turn ended under the pointer")
            #expect(host.repaints { note.pointerLeftBubble() }, "gone once the pointer leaves")
            #expect(host.inkPixels() == 0)
        }
    }

    @Test("the control: an auto-shown bubble with no pointer on it goes when its round ends")
    func goesWithoutThePointer() {
        withConfig { config in
            config.autoShowThinkingBubble = true
            let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id), phase = Phase()
            notes.append(Self.lines(0..<4), to: id)
            let host = ViewHost(size: CGSize(width: 600, height: 420)) {
                Bubble(note: note, config: config, phase: phase, draft: ComposerDraft())
            }
            #expect(host.inkPixels() > 0, "the bubble rendered")
            #expect(host.repaints {
                notes.clear(id)
                phase.thinking = false
            })
            #expect(host.inkPixels() == 0)
        }
    }

    @Test("the note: a round ending under the pointer holds its text; the next round's text joins it; leaving clears it")
    func holdState() {
        let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id)
        notes.append("first", to: id)
        note.isHoveringBubble = true
        notes.clear(id)
        #expect(note.isHeld && note.bubbleText == "first")
        #expect(note.shouldShowBubble(isThinking: false, autoShow: false, composerHasText: false))
        notes.append(" then", to: id)
        #expect(!note.isHeld && note.bubbleText == "first then", "a new round is live again")
        note.isScrolledBack = true
        notes.clear(id)
        note.pointerLeftBubble()
        #expect(note.bubbleText.isEmpty && !note.isHeld)
        #expect(!note.isScrolledBack, "the next round's bubble starts following (the minder's review)")
        #expect(!note.shouldShowBubble(isThinking: false, autoShow: true, composerHasText: false))
    }

    @Test("a held round's reply and dismissal don't carry into the next round: it auto-shows once the pointer leaves")
    func heldRoundStateEnds() {
        let notes = ThinkingNotes(), id = UUID(), note = notes.note(for: id)
        notes.append("first", to: id)
        // The control: a round with nothing carried over auto-shows.
        #expect(note.shouldShowBubble(isThinking: true, autoShow: true, composerHasText: false))
        notes.markReplyStreaming(id)
        note.isDismissedForRound = true
        note.isHoveringBubble = true
        notes.clear(id)
        notes.append(" then", to: id)
        note.pointerLeftBubble()
        #expect(note.bubbleText == "first then")
        #expect(note.shouldShowBubble(isThinking: true, autoShow: true, composerHasText: false), "round two auto-shows")
    }

    @Test("scrolled back keeps the bubble up while thinking, past the auto-show fades")
    func scrolledBackKeepsItUp() {
        let shown = { (scrolledBack: Bool) in
            ThinkingBubbleVisibility.shouldShow(isThinking: true, bubbleText: "x", isStreamingReply: true, isHoveringLine: false,
                                                isHoveringBubble: false, autoShow: true, composerHasText: false,
                                                isDismissedForTurn: false, isScrolledBack: scrolledBack)
        }
        #expect(shown(true))
        #expect(!shown(false), "the reply streaming fades it otherwise")
    }

    // MARK: Markdown

    private func runs(_ text: AttributedString, _ intent: InlinePresentationIntent) -> [String] {
        text.runs.filter { $0.inlinePresentationIntent?.contains(intent) == true }.map { String(text[$0.range].characters) }
    }

    @Test("bold, italics and inline code render; a fenced block's lines are code and its fences aren't shown")
    func markdown() {
        let bold = ThinkingMarkdown.render("**Planning** the fix")
        #expect(runs(bold, .stronglyEmphasized) == ["Planning"] && String(bold.characters) == "Planning the fix")
        #expect(runs(ThinkingMarkdown.render("call `vcsTurn` *first*"), .code) == ["vcsTurn"])
        #expect(runs(ThinkingMarkdown.render("call `vcsTurn` *first*"), .emphasized) == ["first"])
        let fenced = ThinkingMarkdown.render("before\n```swift\nlet x = 1\n```\nafter **done**")
        #expect(runs(fenced, .code) == ["let x = 1\n"])
        #expect(runs(fenced, .stronglyEmphasized) == ["done"])
        #expect(!String(fenced.characters).contains("```"))
        #expect(String(ThinkingMarkdown.render("a\n\nb").characters) == "a\n\nb", "line breaks kept")
    }

    @Test("mid-stream text with an open span shows as written, not half-bold")
    func markdownFallback() {
        #expect(ThinkingMarkdown.render("weighing **the") == AttributedString("weighing **the"))
        #expect(ThinkingMarkdown.render("calls `vcs") == AttributedString("calls `vcs"))
        let partly = ThinkingMarkdown.render("**done** and **next")
        #expect(runs(partly, .stronglyEmphasized) == ["done"] && String(partly.characters) == "done and **next",
                "a closed span still renders before an open one")
        #expect(runs(ThinkingMarkdown.render("x\n```\nlet y"), .code) == ["let y"], "an unclosed fence: what follows is code")
    }
}
