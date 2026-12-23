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
        var pass = F.Pass()
        let first = pass.request(.streamTick, atBottom: false)
        let second = pass.request(.conversationSwitched, atBottom: false)
        let follows = pass.drain()
        #expect(first, "the first call schedules the block")
        #expect(!second, "later calls in the pass don't")
        #expect(follows, "the switch's yes wins over the tick's no")
        let next = pass.request(.streamTick, atBottom: false)
        let nextFollows = pass.drain()
        #expect(next, "the drained pass is over; the next one schedules again")
        #expect(!nextFollows)
    }

    @Test("a send while scrolled up scrolls even when a pass queued before it drains first (#1887's review)")
    func queuedPassDoesNotEatTheSend() {
        var pass = F.Pass()
        _ = pass.request(.streamTick, atBottom: false)   // a tick's block, queued before the send
        pass.sent()
        let queuedFollows = pass.drain()
        let trigger = pass.messagesChanged()
        let scheduled = pass.request(trigger, atBottom: false)
        let follows = pass.drain()
        let after = pass.messagesChanged()
        #expect(!queuedFollows, "the queued block runs first and doesn't follow")
        #expect(trigger == .ownSend, "the send's append is the person's own")
        #expect(scheduled)
        #expect(follows, "and that pass follows")
        #expect(after == .messagesChanged, "the mark was consumed")
    }

    @Test("a switch drops a pending send's mark")
    func switchDropsTheMark() {
        var pass = F.Pass()
        pass.sent()
        pass.switched()
        let trigger = pass.messagesChanged()
        #expect(trigger == .messagesChanged)
    }
}
