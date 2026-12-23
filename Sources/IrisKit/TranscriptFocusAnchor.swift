import SwiftUI
import AppKit

/// Gives the transcript's table keyboard focus when the person clicks inside it (#703). The table
/// never took first responder from the composer on a row click: the row went grey (selected, not
/// key), Cmd-C went to the composer, which had nothing selected, and beeped. Only a click moves
/// focus here, never a selection change, so nothing the app does on its own (an append, a
/// conversation switch, a prune) can pull focus out of the composer while someone types.
/// Since #895 a bubble's text is selectable, so a click on the text goes to the text, not the table:
/// this applies to clicks beside the text.
///
/// Placed as the transcript List's background, so its frame is the List's. The table is found by
/// that frame, not by position in the view tree: SwiftUI doesn't nest a background inside the
/// List's own AppKit views, and the sidebar is a table too.
struct TranscriptFocusAnchor: NSViewRepresentable {
    /// Off for an empty conversation: there's nothing to copy, and a click on its welcome
    /// shouldn't take focus from a composer someone is about to type in.
    var enabled = true

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.enabled = enabled
        return view
    }
    func updateNSView(_ nsView: AnchorView, context: Context) { nsView.enabled = enabled }

    final class AnchorView: NSView {
        nonisolated(unsafe) private var monitor: Any?
        /// The last mouse-down in this window was inside the transcript: a click, not the end of a
        /// drag that began elsewhere (a composer text selection, the sidebar divider, the window).
        private var downInside = false
        var enabled = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            // Acted on after AppKit has handled the event: a row's button, link or menu has
            // finished its own click by then, and the event itself always goes on unchanged.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                if let self, event.window === self.window {
                    let point = event.locationInWindow
                    let isDown = event.type == .leftMouseDown
                    // Recorded here, synchronously, at the physical event: the plan's own point
                    // (§3.7 Clomp note) is that the pre-hop and post-hop ring entries land in the
                    // order the event and the hop actually occurred in, which a record made only
                    // after the DispatchQueue.main.async hop below cannot pin.
                    if isDown { DiagnosticEventRing.shared.record(.transcriptMouseDown(atWindowPoint: point)) }
                    DispatchQueue.main.async { isDown ? self.mouseWentDown(at: point) : self.focusTable(clickedAt: point) }
                }
                return event
            }
        }

        func mouseWentDown(at point: NSPoint) {
            downInside = convert(bounds, to: nil).contains(point)
        }

        /// A mouse-up at `point`: focuses the table only when the mouse-down was inside too. Only
        /// a mouse-up that actually landed on a transcript table is diagnostically interesting;
        /// every other mouse-up in the window (the composer, the sidebar, a title bar click)
        /// would otherwise log a `tookFocus: false` that has nothing to do with the transcript.
        func focusTable(clickedAt point: NSPoint) {
            defer { downInside = false }
            guard enabled, downInside, let window, let root = window.contentView,
                  convert(bounds, to: nil).contains(point),
                  let table = Self.table(containing: point, in: root) else { return }
            guard window.firstResponder !== table else {
                DiagnosticEventRing.shared.record(.transcriptFocusHop(tookFocus: false))
                return
            }
            // A control inside the transcript that took focus for itself (a text field in a row)
            // keeps it; only focus held outside it, the composer's, moves.
            if let current = window.firstResponder as? NSView, let scroll = table.enclosingScrollView,
               current.isDescendant(of: scroll) {
                DiagnosticEventRing.shared.record(.transcriptFocusHop(tookFocus: false))
                return
            }
            // makeFirstResponder's own Bool return, not an assumed success: it is false when the
            // current responder refuses to resign — #1055's exact symptom — and recording `true`
            // regardless would log a refused hop as though it had succeeded.
            let tookFocus = window.makeFirstResponder(table)
            DiagnosticEventRing.shared.record(.transcriptFocusHop(tookFocus: tookFocus))
            if tookFocus { ComposerFocusKeepers.shared.transcriptTookFocus(table) }
        }

        /// The table whose scroll view's frame, in window coordinates, contains `point`.
        static func table(containing point: NSPoint, in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, let scroll = table.enclosingScrollView,
               scroll.convert(scroll.bounds, to: nil).contains(point) {
                return table
            }
            for sub in view.subviews {
                if let found = table(containing: point, in: sub) { return found }
            }
            return nil
        }
    }
}
