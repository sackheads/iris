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
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown, .scrollWheel]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                // The pin is armed here, before AppKit handles the event, so it holds the rows as
                // they were before the selection the event makes (#1891).
                MainActor.assumeIsolated { self.pinBeforeSelecting(event) }
                if event.type == .leftMouseDown || event.type == .leftMouseUp {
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

        let pin = ScrollPin()

        /// A click in the transcript, or a key while its table has focus, can change the selection;
        /// a scroll means the person is moving the view themselves.
        func pinBeforeSelecting(_ event: NSEvent) {
            guard enabled, event.type != .scrollWheel, let window, let root = window.contentView else {
                pin.disarm(); return
            }
            let frame = convert(bounds, to: nil)
            let mid = NSPoint(x: frame.midX, y: frame.midY)
            // The cheap test first, so a key in the composer or a click elsewhere never walks the tree.
            switch event.type {
            case .leftMouseDown where frame.contains(event.locationInWindow):
                if let table = Self.table(containing: mid, in: root) { pin.arm(table) }
            case .keyDown:
                if let table = window.firstResponder as? NSTableView, let scroll = table.enclosingScrollView,
                   scroll.convert(scroll.bounds, to: nil).contains(mid) { pin.arm(table) }
            default: break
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

    /// Keeps the transcript's top visible row where it was across the update a selection sets off
    /// (#1891). On the first selection after a scroll, SwiftUI's List removes and re-inserts its rows;
    /// the off-screen ones fall back to their estimated height, the table shrinks under a fixed scroll
    /// origin, and the view jumps. The pin re-places that row in the table's own frame change, before
    /// anything is drawn. It is never armed in `TranscriptFollow`'s bottom band, where the transcript
    /// follows new messages, and it lasts half a second, until the next scroll, or until anything else
    /// moves the view (a key's own scroll, a follow): only a frame change under an unmoved origin is
    /// the churn it undoes.
    @MainActor final class ScrollPin {
        private(set) var row = -1
        private var offset: CGFloat = 0
        private var origin: CGFloat = 0
        private var generation = 0
        private var observer: NSObjectProtocol?

        func arm(_ table: NSTableView) {
            disarm()
            guard let clip = table.enclosingScrollView?.contentView,
                  clip.bounds.maxY < table.frame.height - TranscriptFollow.atBottomThreshold else { return }
            let top = table.rows(in: clip.bounds).location
            guard top < table.numberOfRows else { return }
            row = top
            origin = clip.bounds.minY
            offset = origin - table.rect(ofRow: top).minY
            table.postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: table, queue: nil) { [weak self, weak table] _ in
                MainActor.assumeIsolated { if let table { self?.restore(table) } }
            }
            let armed = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if self?.generation == armed { self?.disarm() }
            }
        }

        func disarm() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            row = -1
            generation += 1
        }

        func restore(_ table: NSTableView) {
            guard row >= 0, row < table.numberOfRows, let scroll = table.enclosingScrollView else { return }
            let clip = scroll.contentView
            let bottom = max(0, table.frame.height - clip.bounds.height)
            // Where the shrink alone leaves the origin: unmoved, or clamped to the new bottom.
            guard abs(clip.bounds.minY - origin) <= 0.5 || abs(clip.bounds.minY - min(origin, bottom)) <= 0.5 else {
                disarm(); return
            }
            let y = min(max(0, table.rect(ofRow: row).minY + offset), bottom)
            origin = y
            guard abs(y - clip.bounds.minY) > 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clip)
        }
    }
}
