import AppKit
import SwiftUI

/// #1277: hosts a SwiftUI view offscreen, mutates the `@Observable` state it reads, and reports
/// whether the rendered pixels changed. That is the #223/#224/#988 bug class: a view that reads
/// its data inside `body` re-renders when the data changes, and one that took it as a captured
/// value freezes and never does. Nothing here touches the product: the signal is the bitmap, not
/// an instrumented body.
///
/// Nothing is shown or made key (as `HostedTextAppearanceTests`). A view that paints nothing
/// cannot be told apart before and after, so the host asserts its first render is not blank.
@MainActor
final class ViewHost<Content: View> {
    private let window: NSWindow
    private let hosting: NSHostingView<Content>

    /// The part of the view the digest covers, in unit coordinates (origin top-left). A view with
    /// its own ticking clock narrows this to the part that clock does not touch, or a freeze would
    /// still repaint and pass.
    private let region: CGRect

    init(size: CGSize = CGSize(width: 320, height: 60), region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
         @ViewBuilder _ content: () -> Content) {
        self.region = region
        hosting = NSHostingView(rootView: content())
        hosting.frame = CGRect(origin: .zero, size: size)
        window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        render()
    }

    deinit { MainActor.assumeIsolated { window.close() } }

    /// A digest of what the view paints now.
    func snapshot() -> Int {
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return 0 }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        // Read the pixels straight off the cached display rep. Going through `rep.cgImage` (and then a
        // TIFF) hashed the same before and after the row changed on the CI runner, and converting each pixel with
        // `usingColorSpace(.deviceRGB)` returned nil here, which made every digest constant.
        let x0 = Int(region.minX * CGFloat(rep.pixelsWide)), x1 = Int(region.maxX * CGFloat(rep.pixelsWide))
        let y0 = Int(region.minY * CGFloat(rep.pixelsHigh)), y1 = Int(region.maxY * CGFloat(rep.pixelsHigh))
        var hasher = Hasher()
        for y in y0..<y1 {
            for x in x0..<x1 {
                hasher.combine(rep.colorAt(x: x, y: y))
            }
        }
        return hasher.finalize()
    }

    /// How many pixels differ from the top-left corner's colour: 0 means the view painted nothing,
    /// which makes every digest constant and every "repaints" test a false red (or a false green).
    func inkPixels() -> Int {
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return -1 }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let base = rep.colorAt(x: 0, y: 0) else { return -1 }
        var n = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide where rep.colorAt(x: x, y: y) != base { n += 1 } }
        return n
    }

    /// The first `NSScrollView` in the hosted view, for a test that scrolls it as the person would (#1935).
    func scrollView() -> NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        hosting.layoutSubtreeIfNeeded()
        return find(hosting)
    }

    /// One turn of the main run loop, then a layout and display pass, so SwiftUI applies the
    /// invalidation an observed change queued.
    private func render() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
    }

    /// Runs `mutation`, then lets the view settle. True if the pixels changed within `within`
    /// seconds. A positive returns as soon as it sees the change, so its bound is generous (a CI runner
    /// repainted the row late, #1284); a view that must NOT change waits out the whole bound, so keep it small there.
    @discardableResult
    func repaints(within seconds: Double = 8.0, after mutation: () -> Void) -> Bool {
        let before = snapshot()
        mutation()
        let deadline = TestClock.deadline(seconds)
        while TestClock.now() < deadline {
            render()
            if snapshot() != before { return true }
        }
        return false
    }
}
