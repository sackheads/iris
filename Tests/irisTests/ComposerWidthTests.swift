import Testing
import AppKit
import SwiftUI
@testable import IrisKit

/// #1722: the composer's text view is the scroll view's document view, and nothing widened it, so
/// in a bare `swift build` binary it stayed 0 points wide and clipped everything typed into it (the
/// text was there; none of it was drawn). The app bundles and this test process widen it anyway, so
/// the fill check below passes without the fix: it guards the shape. What pins the fix is the
/// resizing mask, which is what made the bare binary's composer 760 wide instead of 0 (read through
/// accessibility from both builds).
@MainActor
@Suite("The composer's text view fills its scroll view (#1722)", .serialized)
struct ComposerWidthTests {
    private static func allSubviews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allSubviews) }

    /// `ChatView.messageInputBar`'s shape around the composer.
    private struct Bar: View {
        var body: some View {
            HStack(alignment: .bottom, spacing: 8) {
                Image(systemName: "paperclip").padding(.bottom, 8)
                ComposerTextView(text: .constant(""), onSubmit: {}, emoji: EmojiTokenModel(), slash: SlashCommandModel())
                    .frame(height: 24)
                    .padding(6)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                Image(systemName: "paperplane.fill").padding(.bottom, 8)
            }
            .padding()
            .background(.regularMaterial)
        }
    }

    private func hosted(width: CGFloat) throws -> (NSHostingView<Bar>, NSWindow, NSTextView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: Bar())
        host.frame = window.contentView!.bounds
        host.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(host)
        host.layoutSubtreeIfNeeded()
        let tv = try #require(Self.allSubviews(host).compactMap { $0 as? NSTextView }.first)
        return (host, window, tv)
    }

    private func expectFills(_ tv: NSTextView, _ what: String) throws {
        let scroll = try #require(tv.enclosingScrollView)
        let visible = scroll.contentSize.width
        #expect(visible > 100, "\(what): the scroll view itself is \(visible) wide")
        #expect(abs(tv.frame.width - visible) < 1, "\(what): text view \(tv.frame.width) wide in a scroll view showing \(visible)")
    }

    @Test("the text view is as wide as its scroll view, at first and after a resize")
    func textViewFillsScrollView() throws {
        let (host, window, tv) = try hosted(width: 600)
        try expectFills(tv, "at 600")
        window.setContentSize(NSSize(width: 900, height: 120))
        host.layoutSubtreeIfNeeded()
        try expectFills(tv, "widened to 900")
        window.setContentSize(NSSize(width: 450, height: 120))
        host.layoutSubtreeIfNeeded()
        try expectFills(tv, "narrowed to 450")
    }

    @Test("the text view follows its scroll view's width on its own, not by AppKit's grace")
    func textViewResizesWithItsScrollView() throws {
        let (_, window, tv) = try hosted(width: 600)
        _ = window
        #expect(tv.autoresizingMask.contains(.width))
        #expect(!tv.isHorizontallyResizable, "it wraps to the width it is given rather than growing")
        #expect(tv.maxSize.width >= 10_000, "a max width this small would cap the composer: \(tv.maxSize.width)")
    }
}
