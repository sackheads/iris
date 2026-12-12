import SwiftUI
import AppKit

/// The appearance an AppKit text surface hosted in SwiftUI is pinned to (#1052). SwiftUI puts a
/// platform view that sits on a material (`.background(.regularMaterial)`, which the chat composer
/// has) in the *vibrant* variant of the window's appearance: the captured runs show the composer's
/// `NSTextView` at `NSAppearanceNameVibrantDark` under a `DarkAqua` window. Vibrant variants are
/// meant for views that do vibrancy compositing (`allowsVibrancy`), and a text view does not, so
/// its adaptive colors resolved against a variant it never composites. Pinning the plain
/// appearance that matches SwiftUI's own `colorScheme` removes the variant, and also makes the
/// text surface agree with the rest of the SwiftUI tree rather than with whatever its ancestors
/// resolved at attach time.
enum HostedTextAppearance {
    /// Whether an appearance name is one of the dark ones (plain, vibrant, or Increase Contrast).
    static func isDark(_ name: NSAppearance.Name) -> Bool {
        switch name {
        case .darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark: return true
        default: return false
        }
    }

    /// Whether an appearance name is a vibrant variant (plain or Increase Contrast).
    static func isVibrant(_ name: NSAppearance.Name) -> Bool {
        switch name {
        case .vibrantDark, .vibrantLight, .accessibilityHighContrastVibrantDark, .accessibilityHighContrastVibrantLight: return true
        default: return false
        }
    }

    /// The plain appearance for a scheme.
    static func plainName(for scheme: ColorScheme) -> NSAppearance.Name { scheme == .dark ? .darkAqua : .aqua }

    /// The appearance to pin: the hosting window's own, when it agrees with SwiftUI's scheme (so
    /// whatever the system encodes there, Increase Contrast included, is kept: asking for an
    /// `accessibilityHighContrast*` name by hand returns the plain appearance on this macOS, so it
    /// cannot be rebuilt from a name), otherwise the plain appearance for the scheme, so a window
    /// that disagrees with SwiftUI does not drag the text surface along. A window's own appearance
    /// is lent only when it is not itself a vibrant variant (a HUD panel's is): lending that would
    /// reintroduce what this pin removes. Before the view has a window there is nothing to agree with.
    @MainActor
    static func pinned(for view: NSView, scheme: ColorScheme) -> NSAppearance? {
        if let windowAppearance = view.window?.effectiveAppearance, !isVibrant(windowAppearance.name),
           isDark(windowAppearance.name) == (scheme == .dark) {
            return windowAppearance
        }
        return NSAppearance(named: plainName(for: scheme))
    }

    /// Resolves `NSColor.labelColor` under `appearance` into a concrete (non-dynamic) sRGB `NSColor`
    /// (#1127). Leaving `tv.textColor` / `typingAttributes[.foregroundColor]` as a dynamic catalog
    /// color (`NSColor.textColor` or `NSColor.labelColor`) allowed AppKit / TextKit to resolve it
    /// against an ambient light `NSAppearance.currentDrawingAppearance` at attribute-fixup or layer
    /// draw time even when `effectiveAppearance` was `DarkAqua`, painting black text on dark. A
    /// concrete sRGB color has no dynamic catalog lookup left to misfire.
    @MainActor
    static func concreteTextColor(for appearance: NSAppearance, scheme: ColorScheme) -> NSColor {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            if let rgb = NSColor.labelColor.usingColorSpace(.sRGB) {
                resolved = NSColor(srgbRed: rgb.redComponent, green: rgb.greenComponent,
                                   blue: rgb.blueComponent, alpha: rgb.alphaComponent)
            }
        }
        if let resolved { return resolved }
        return scheme == .dark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    }

    /// Applies the concrete sRGB text color for `appearance`/`scheme` to `textView`'s properties,
    /// `typingAttributes`, and any existing characters in `textStorage` (#1127). Writes only when a
    /// property or storage run is missing, still holds a dynamic `.catalog` color, or differs from
    /// `color`, avoiding redundant attribute writes on unchanged `updateNSView` passes.
    @MainActor
    static func applyTextColor(to textView: NSTextView, appearance: NSAppearance, scheme: ColorScheme) {
        let color = concreteTextColor(for: appearance, scheme: scheme)
        if textView.textColor?.type == .catalog || textView.textColor != color {
            textView.textColor = color
        }
        if textView.insertionPointColor.type == .catalog || textView.insertionPointColor != color {
            textView.insertionPointColor = color
        }
        let currentTyping = textView.typingAttributes[.foregroundColor] as? NSColor
        if currentTyping?.type == .catalog || currentTyping != color {
            var attrs = textView.typingAttributes
            attrs[.foregroundColor] = color
            textView.typingAttributes = attrs
        }
        if let storage = textView.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            var effectiveRange = NSRange(location: 0, length: 0)
            let existing = storage.attribute(.foregroundColor, at: 0, effectiveRange: &effectiveRange) as? NSColor
            if effectiveRange != fullRange || existing?.type == .catalog || existing != color {
                storage.addAttribute(.foregroundColor, value: color, range: fullRange)
            }
        }
    }

    @MainActor
    static func apply(to view: NSView, scheme: ColorScheme) {
        guard let wanted = pinned(for: view, scheme: scheme) else { return }
        // Only on a change: assigning `appearance` invalidates the view's drawing.
        if view.appearance?.name != wanted.name { view.appearance = wanted }
        if let tv = (view as? NSScrollView)?.documentView as? NSTextView ?? (view as? NSTextView) {
            applyTextColor(to: tv, appearance: wanted, scheme: scheme)
        }
    }
}

/// An NSTextView-backed chat composer. Replaces the SwiftUI TextField so the true
/// caret is available for emoji shortcode handling. Preserves Enter = send (steer while a turn
/// is running), Cmd+Enter = send queued for after the running turn (#1064), and Shift+Enter = newline.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var onSubmit: () -> Void
    var onQueueSubmit: () -> Void = {}
    var emoji: EmojiTokenModel
    var slash: SlashCommandModel
    var onEscape: () -> Void = {}
    var onStash: () -> Void = {}
    var onHeightChange: (CGFloat) -> Void = { _ in }
    var focusTrigger: Binding<Bool> = .constant(false)
    var onPasteAttachments: ([FileAttachment]) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tv = KeyCatchingTextView()
        // #1127: `NSTextView()` starts on TextKit 2, and `measureHeight` below bails out while
        // `bounds.width == 0`, so touching `tv.layoutManager` only after layout caused a live
        // TextKit 2 → TextKit 1 compatibility downgrade after the view attached to the window.
        // Force TextKit 1 up front before setting text, attributes, or window attachment.
        _ = tv.layoutManager
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        tv.string = text
        tv.font = .systemFont(ofSize: NSFont.systemFontSize)
        tv.isRichText = false
        tv.isEditable = true
        tv.isSelectable = true
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 4, height: 8)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        // #1722: the scroll view's document view must follow its width. Left to AppKit, a bare
        // `swift build` binary kept it 0 points wide, so everything typed was held but never drawn.
        tv.frame = NSRect(x: 0, y: 0, width: 100, height: 24)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.applyComposerSubstitutionPolicy()

        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.borderType = .noBorder
        HostedTextAppearance.apply(to: scroll, scheme: context.environment.colorScheme)
        context.coordinator.textView = tv
        context.coordinator.measureHeight(tv)
        context.coordinator.connectModel()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        let textChanged = (tv.string != text)
        if textChanged {
            tv.string = text
            let len = (text as NSString).length
            tv.setSelectedRange(NSRange(location: len, length: 0))
        }
        HostedTextAppearance.apply(to: nsView, scheme: context.environment.colorScheme)
        // Only re-measure on a real content/width change. Measuring on every update pass
        // (including the ones our own height write triggers) is an AttributeGraph cycle.
        context.coordinator.measureHeight(tv, force: textChanged)

        if focusTrigger.wrappedValue, let window = tv.window, window.isVisible {
            window.makeFirstResponder(tv)
            focusTrigger.wrappedValue = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var isEditing = false
        private var lastHeight: CGFloat = 0
        private var lastWidth: CGFloat = 0

        init(_ parent: ComposerTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !isEditing, let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
            handleTextChange(tv)
            measureHeight(tv, force: true)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isEditing, let tv = notification.object as? NSTextView else { return }
            handleSelectionChange(tv)
        }

        /// Measure the laid-out text height and report it to SwiftUI (async to avoid
        /// mutating view state mid-update). Skips until the view has a real width,
        /// otherwise text wraps to zero width and reports a bogus height.
        ///
        /// Measures only when `force` (a real text change) or the width changed (a resize).
        /// A pure height re-render — which is exactly what reporting a new height triggers —
        /// leaves both unchanged, so it no-ops. That's what breaks the AttributeGraph cycle:
        /// height writes no longer feed back into another measure.
        func measureHeight(_ tv: NSTextView, force: Bool = false) {
            guard tv.bounds.width > 0, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            let widthChanged = abs(tv.bounds.width - lastWidth) > 0.5
            guard force || widthChanged else { return }
            lastWidth = tv.bounds.width
            lm.ensureLayout(for: tc)
            let h = lm.usedRect(for: tc).height + tv.textContainerInset.height * 2
            guard abs(h - lastHeight) > 0.5 else { return }
            lastHeight = h
            let report = parent.onHeightChange
            DispatchQueue.main.async { report(h) }
        }

        func connectModel() {
            parent.emoji.performReplace = { [weak self] glyph, range in
                self?.replace(range: range, with: glyph)
            }
            parent.slash.onCommit = { [weak self] item in
                // Slash commands occupy the whole input (they only match at string start),
                // so the completion replaces the entire field.
                let inserted = item.command + (item.command.contains(" ") ? "" : " ")
                self?.replaceAll(with: inserted)
            }
        }

        func handleTextChange(_ tv: NSTextView) {
            let caret = tv.selectedRange().location
            let ns = tv.string as NSString
            if let (glyph, range) = EmojiTokenizer.completedReplacement(
                in: ns, caret: caret, catalog: .shared, defaultTone: parent.emoji.defaultTone) {
                replace(range: range, with: glyph)   // afterProgrammaticEdit refreshes both popups
                parent.emoji.clear()
                return
            }
            parent.emoji.update(text: ns, caret: caret)
            parent.slash.update(text: tv.string)
        }

        func handleSelectionChange(_ tv: NSTextView) {
            parent.emoji.update(text: tv.string as NSString, caret: tv.selectedRange().location)
            parent.slash.update(text: tv.string)
        }

        /// Replace a UTF-16 range with a string; place the caret after it.
        func replace(range: NSRange, with str: String) {
            guard let tv = textView, tv.shouldChangeText(in: range, replacementString: str) else { return }
            isEditing = true
            tv.textStorage?.replaceCharacters(in: range, with: str)
            tv.didChangeText()
            let newCaret = range.location + (str as NSString).length
            tv.setSelectedRange(NSRange(location: newCaret, length: 0))
            parent.text = tv.string
            isEditing = false
            afterProgrammaticEdit(tv)
            measureHeight(tv, force: true)
        }

        func afterProgrammaticEdit(_ tv: NSTextView) {
            parent.emoji.update(text: tv.string as NSString, caret: tv.selectedRange().location)
            parent.slash.update(text: tv.string)
        }

        /// Replace the entire field contents (used by slash-command completion).
        func replaceAll(with str: String) {
            let len = (textView?.string as NSString?)?.length ?? 0
            replace(range: NSRange(location: 0, length: len), with: str)
        }

        /// Handles non-text pasteboard items (#1065): returns true when attachments were
        /// extracted and forwarded to the composer, or false so `super.paste` inserts text.
        func handlePaste(from pasteboard: NSPasteboard) -> Bool {
            let attachments = AttachmentProcessor.attachmentsFromPasteboard(pasteboard)
            guard !attachments.isEmpty else { return false }
            parent.onPasteAttachments(attachments)
            return true
        }
    }
}

extension NSTextView {
    /// Disables macOS's automatic text substitutions so the composer's text reaches the
    /// model byte for byte (#295). Left on, the system turns `--` into an em dash and
    /// straight quotes into curly ones, silently mangling shell commands, code, and JSON
    /// the user typed or pasted — `run_command` then fails on an option the user never
    /// wrote. Extracted so a test can assert each flag without standing up the composer's
    /// full NSViewRepresentable.
    func applyComposerSubstitutionPolicy() {
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
    }
}

extension NSEvent {
    /// Whether this key event is Cmd-S, the letter, with no modifier besides Command (#933 review
    /// finding 1). `keyCode` is the *physical* key, not the letter: the key at the US-layout S
    /// position types "o" on Dvorak, so matching the code made the shortcut layout-dependent, and
    /// `flags.contains(.command)` alone let Cmd-Shift-S / Cmd-Option-S / Cmd-Control-S through too.
    var isStashShortcut: Bool {
        charactersIgnoringModifiers?.lowercased() == "s"
            && modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
    }

    /// Whether this key event is Cmd-Return / Cmd-Enter with no Shift, Option, or Control modifier
    /// (#1064: submit as queued for the next turn rather than steering the running turn). Masks only
    /// `[.command, .shift, .option, .control]` so numpad Enter (`keyCode == 76`, which sets
    /// `.numericPad` inside `.deviceIndependentFlagsMask`) works with Command too.
    var isQueueSubmitShortcut: Bool {
        (keyCode == 36 || keyCode == 76)
            && modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }
}

/// The composer's `NSTextView`, tracked weakly so the MCP self-report door (#1067) can ask whether
/// it is the window's first responder and whether it is empty. Mirrors `MainWindow`'s
/// `track(_:)`/`current` shape; it holds no text and never retains the view.
@MainActor
enum ComposerFocus {
    private static weak var textView: NSTextView?
    static func track(_ textView: NSTextView?) { self.textView = textView }
    static var current: NSTextView? { textView }
}

/// NSTextView that routes Return / arrows / Tab / Escape through the coordinator.
final class KeyCatchingTextView: NSTextView {
    weak var coordinator: ComposerTextView.Coordinator?

    override func paste(_ sender: Any?) {
        if let coordinator, coordinator.handlePaste(from: .general) {
            return
        }
        super.paste(sender)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            ComposerFocus.track(self)
            ComposerFocusKeepers.shared.composerDidAttach(self)
        } else if ComposerFocus.current === self {
            ComposerFocus.track(nil)
        }
    }

    /// #1055: a click on the composer must leave it first responder. `NSTextView` takes focus
    /// inside `super.mouseDown`; if that did not stick (the holder refused to resign, or something
    /// took focus back during the click's tracking loop) ask once more and record the answer, so
    /// an attended pass can tell "the click never arrived" from "the click arrived and lost".
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard let window, window.firstResponder !== self else { return }
        let took = window.makeFirstResponder(self)
        DiagnosticEventRing.shared.record(.composerFocusReclaim(
            reason: ComposerFocusPolicy.Reason.clickedComposer.rawValue, tookFocus: took))
    }

    /// #1055: a click that also reactivates the window (e.g. click away from Iris, then click
    /// back) is AppKit's default "activating click" — consumed to bring the window forward and
    /// never delivered as a real `mouseDown`, so it can't take first responder either. The
    /// composer is the thing a person reaches for first after switching back to Iris; it should
    /// win that click rather than need a second one.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        DiagnosticEventRing.shared.record(.composerAcceptsFirstMouse(true))
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        DiagnosticEventRing.shared.record(.composerAppearanceChanged(name: effectiveAppearance.name.rawValue))
    }

    override func didChangeText() {
        let scheme: ColorScheme = HostedTextAppearance.isDark(effectiveAppearance.name) ? .dark : .light
        HostedTextAppearance.applyTextColor(to: self, appearance: effectiveAppearance, scheme: scheme)
        super.didChangeText()
    }

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { super.keyDown(with: event); return }
        if event.isStashShortcut { coordinator.parent.onStash(); return }
        let flags = event.modifierFlags
        switch event.keyCode {
        case 36, 76: // Return / Enter
            if flags.contains(.shift) {
                super.keyDown(with: event)              // Shift+Enter → newline
            } else if flags.contains(.option) || flags.contains(.control) {
                insertNewline(nil)                      // Option/Ctrl+Enter → newline (from PR #24)
            } else if coordinator.handleNavKey(.enter) {
                return                                   // popup consumed it (emoji commit)
            } else if event.isQueueSubmitShortcut {
                coordinator.parent.onQueueSubmit()      // Cmd+Enter → submit queued (#1064)
            } else {
                coordinator.parent.onSubmit()
            }
        case 48: // Tab
            if !coordinator.handleNavKey(.tab) { super.keyDown(with: event) }
        case 125: // Down arrow
            if !coordinator.handleNavKey(.down) { super.keyDown(with: event) }
        case 126: // Up arrow
            if !coordinator.handleNavKey(.up) { super.keyDown(with: event) }
        case 53: // Escape
            // Popup open → dismiss it. Otherwise hand Escape to the app-level action
            // (clear message selection / interrupt) instead of letting NSTextView eat it.
            if !coordinator.handleNavKey(.escape) { coordinator.parent.onEscape() }
        default:
            super.keyDown(with: event)
        }
    }
}

extension ComposerTextView.Coordinator {
    enum NavKey { case up, down, tab, enter, escape }

    func handleNavKey(_ key: NavKey) -> Bool {
        // The two popups are mutually exclusive; route to whichever is showing.
        let target: (any PopupNav)? = parent.emoji.isShowing ? parent.emoji
                                    : (parent.slash.isShowing ? parent.slash : nil)
        guard let target else { return false }
        switch key {
        case .up:     target.moveSelection(-1)
        case .down:   target.moveSelection(1)
        case .tab:    target.commitSelected()
        case .enter:
            // A slash completion that already equals the typed text has nothing left to
            // complete; let Return fall through to send instead of re-inserting it (#258).
            // Tab and a click on a popup row are unaffected, and emoji commits as before.
            if let slash = target as? SlashCommandModel, !slash.shouldAcceptOnReturn {
                return false
            }
            target.commitSelected()
        case .escape: target.clear()
        }
        return true
    }
}
