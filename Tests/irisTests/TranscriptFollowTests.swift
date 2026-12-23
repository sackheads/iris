import Testing
import CoreGraphics
@testable import IrisKit

/// #1882: a streaming reply pulled the transcript to the bottom on every token, so the person
/// couldn't scroll up mid-reply.
@Suite("The transcript follows the bottom only while the person is there (#1882)")
struct TranscriptFollowTests {
    typealias F = TranscriptFollow

    @Test("scrolled up, what Iris does doesn't move the transcript")
    func scrolledUpStays() {
        for trigger in [F.Trigger.streamTick, .messagesChanged, .thinkingStarted] {
            #expect(!F.shouldScrollToBottom(trigger: trigger, atBottom: false), "\(trigger)")
        }
    }

    @Test("at the bottom, what Iris does follows")
    func atBottomFollows() {
        for trigger in [F.Trigger.streamTick, .messagesChanged, .thinkingStarted] {
            #expect(F.shouldScrollToBottom(trigger: trigger, atBottom: true), "\(trigger)")
        }
    }

    @Test("a switch, an appearance, the person's own send and a search reveal always move it")
    func personsOwnAlwaysMoves() {
        for trigger in [F.Trigger.conversationSwitched, .appeared, .ownSend, .searchReveal] {
            #expect(F.shouldScrollToBottom(trigger: trigger, atBottom: false), "\(trigger)")
            #expect(F.shouldScrollToBottom(trigger: trigger, atBottom: true), "\(trigger)")
        }
    }

    private func probe(offset: CGFloat, content: CGFloat, container: CGFloat = 500) -> F.Probe {
        F.Probe(offsetY: offset, visibleMaxY: offset + container, contentHeight: content, containerHeight: container)
    }

    @Test("content growing under a still viewport keeps the last state, however much it grew")
    func growthKeepsState() {
        let old = probe(offset: 500, content: 1000)
        let grown = probe(offset: 500, content: 1400)
        #expect(F.atBottom(previous: true, old: old, new: grown))
        #expect(!F.atBottom(previous: false, old: old, new: grown))
    }

    @Test("a moved offset re-measures: up past the threshold is away, back within it is at the bottom")
    func movedOffsetMeasures() {
        let bottom = probe(offset: 500, content: 1000)
        #expect(!F.atBottom(previous: true, old: bottom, new: probe(offset: 459, content: 1000)))
        #expect(F.atBottom(previous: true, old: bottom, new: probe(offset: 460, content: 1000)))
        #expect(F.atBottom(previous: false, old: probe(offset: 100, content: 1000), new: bottom))
    }

    @Test("a resized window re-measures, and content shorter than the window is at the bottom")
    func resizeMeasures() {
        let old = probe(offset: 0, content: 300, container: 500)
        #expect(F.atBottom(previous: false, old: old, new: probe(offset: 0, content: 300, container: 400)))
    }

    @Test("one pass schedules one block, which follows if any of its calls said so")
    func passCoalesces() {
        var pass = F.Pass(atBottom: false)
        let first = pass.request(.streamTick)
        let second = pass.request(.conversationSwitched)
        let follows = pass.drain(revealing: false)
        #expect(first, "the first call schedules the block")
        #expect(!second, "later calls in the pass don't")
        #expect(follows, "the switch's yes wins over the tick's no")
        pass.geometryChanged(old: F.Probe(offsetY: 500, visibleMaxY: 1000, contentHeight: 1000, containerHeight: 500),
                             new: F.Probe(offsetY: 100, visibleMaxY: 600, contentHeight: 1000, containerHeight: 500))
        let next = pass.request(.streamTick)
        let nextFollows = pass.drain(revealing: false)
        #expect(next, "the drained pass is over; the next one schedules again")
        #expect(!nextFollows)
    }

    @Test("a send while scrolled up scrolls even when a pass queued before it drains first (#1887's review)")
    func queuedPassDoesNotEatTheSend() {
        var pass = F.Pass(atBottom: false)
        _ = pass.request(.streamTick)   // a tick's block, queued before the send
        pass.sent()
        let queuedFollows = pass.drain(revealing: false)
        let trigger = pass.messagesChanged()
        let scheduled = pass.request(trigger)
        let follows = pass.drain(revealing: false)
        let after = pass.messagesChanged()
        #expect(!queuedFollows, "the queued block runs first and doesn't follow")
        #expect(trigger == .ownSend, "the send's append is the person's own")
        #expect(scheduled)
        #expect(follows, "and that pass follows")
        #expect(after == .messagesChanged, "the mark was consumed")
    }

    @Test("a switch drops a pending send's mark")
    func switchDropsTheMark() {
        var pass = F.Pass(atBottom: true)
        pass.sent()
        pass.switched()
        let trigger = pass.messagesChanged()
        #expect(trigger == .messagesChanged)
    }

    @Test("a pass that scrolls to the bottom leaves the person at it, even when no offset moved (the minder's switch case)")
    func scrolledToBottomIsAtBottom() {
        // Scrolled to the top of a long chat, then switched into a short one: the offset stays 0, so geometry
        // alone would keep "away" and the reply after would never be followed.
        var pass = F.Pass(atBottom: false)
        _ = pass.request(.conversationSwitched)
        let scrolls = pass.drain(revealing: false)
        #expect(scrolls)
        #expect(pass.atBottom)
        let top = F.Probe(offsetY: 0, visibleMaxY: 500, contentHeight: 200, containerHeight: 500)
        pass.geometryChanged(old: top, new: F.Probe(offsetY: 0, visibleMaxY: 500, contentHeight: 900, containerHeight: 500))
        #expect(pass.atBottom, "the reply growing under a still viewport keeps it")
        let follows = pass.request(.streamTick)
        #expect(follows)
        let tickScrolls = pass.drain(revealing: false)
        #expect(tickScrolls, "so the reply is followed")
    }

    @Test("a search reveal wins over the bottom and doesn't claim the person is at it")
    func revealIsNotAtBottom() {
        var pass = F.Pass(atBottom: false)
        _ = pass.request(.searchReveal)
        let scrolls = pass.drain(revealing: true)
        #expect(!scrolls, "the view scrolls to the hit instead")
        #expect(!pass.atBottom)
    }

    @Test("a pass that doesn't scroll leaves the at-bottom state alone")
    func noScrollKeepsState() {
        var pass = F.Pass(atBottom: false)
        _ = pass.request(.streamTick)
        let scrolls = pass.drain(revealing: false)
        #expect(!scrolls)
        #expect(!pass.atBottom)
    }

    @Test("content shrinking under a still viewport re-measures: /clear while scrolled up is at the bottom again (the minder's point 1)")
    func shrinkMeasures() {
        let readingTop = probe(offset: 0, content: 3000)
        #expect(F.atBottom(previous: false, old: readingTop, new: probe(offset: 0, content: 100)), "short content is at the bottom")
        #expect(!F.atBottom(previous: false, old: readingTop, new: probe(offset: 0, content: 2000)), "still long, still away")
    }
}
