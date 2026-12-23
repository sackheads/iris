import CoreGraphics

/// Whether the transcript follows to the bottom after an update (#1882). A streamed reply used to
/// pull the person back down on every token, so nobody could scroll up to read while Iris wrote.
enum TranscriptFollow {
    enum Trigger {
        /// A streamed token, or the last message's text changing.
        case streamTick
        /// A message arriving: a card, a peer's message, a tool pill.
        case messagesChanged
        /// The thinking indicator appearing.
        case thinkingStarted
        case conversationSwitched
        /// The transcript appearing on screen.
        case appeared
        /// The person's own send.
        case ownSend
        /// A sidebar search hit being revealed (#183).
        case searchReveal
    }

    /// How far above the bottom still counts as at it, so a row Iris adds just before its own scroll
    /// doesn't read as the person having scrolled away.
    static let atBottomThreshold: CGFloat = 40

    /// What the person does always moves them; what Iris does moves them only if they were already at the bottom.
    static func shouldScrollToBottom(trigger: Trigger, atBottom: Bool) -> Bool {
        switch trigger {
        case .conversationSwitched, .appeared, .ownSend, .searchReveal:
            return true
        case .streamTick, .messagesChanged, .thinkingStarted:
            return atBottom
        }
    }

    /// The part of the scroll geometry the decision reads.
    struct Probe: Equatable, Sendable {
        var offsetY: CGFloat
        var visibleMaxY: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat
    }

    /// Content growing under a still viewport isn't the person scrolling away: it's the reply
    /// arriving before the follow-scroll, and reading it as "away" would stop the follow for good.
    /// Everything else re-measures: a moved offset, a resized viewport, and content that shrank
    /// (`/clear`, a shorter chat), which may now fit (the minder's review).
    static func atBottom(previous: Bool, old: Probe, new: Probe) -> Bool {
        if new.offsetY == old.offsetY && new.containerHeight == old.containerHeight && new.contentHeight >= old.contentHeight {
            return previous
        }
        return new.visibleMaxY >= new.contentHeight - atBottomThreshold
    }

    /// One SwiftUI update's scroll (#183's coalescing), pure so a test can drive an ordering: every
    /// call in the pass asks `request`, only the first schedules the pass's one block, and that block
    /// asks `drain` whether to follow. The person's send is marked by `sent` and consumed where the
    /// count changes, never by the block: a block queued before the send can run first (#1887's review).
    /// It also holds whether the person is at the bottom: geometry moves it, and so does a pass that
    /// scrolled there, since a scroll that moves no offset (into a short chat) reports no geometry.
    struct Pass: Equatable {
        private(set) var atBottom: Bool
        private(set) var scheduled = false
        private(set) var follows = false
        private(set) var ownSendPending = false

        init(atBottom: Bool = true) { self.atBottom = atBottom }

        mutating func geometryChanged(old: Probe, new: Probe) {
            atBottom = TranscriptFollow.atBottom(previous: atBottom, old: old, new: new)
        }

        mutating func sent() { ownSendPending = true }

        /// The trigger for a change in the message count: the person's send when one is pending.
        mutating func messagesChanged() -> Trigger {
            defer { ownSendPending = false }
            return ownSendPending ? .ownSend : .messagesChanged
        }

        mutating func switched() { ownSendPending = false }

        /// Whether this call must schedule the pass's block (the first in the pass does).
        mutating func request(_ trigger: Trigger) -> Bool {
            if shouldScrollToBottom(trigger: trigger, atBottom: atBottom) { follows = true }
            guard !scheduled else { return false }
            scheduled = true
            return true
        }

        /// The block ran: whether it scrolls to the bottom, which a search reveal (`revealing`) wins over.
        /// A scroll to the bottom leaves the person at it. Ends the pass.
        mutating func drain(revealing: Bool) -> Bool {
            defer { follows = false; scheduled = false }
            let scrolls = follows && !revealing
            if scrolls { atBottom = true }
            return scrolls
        }
    }
}
