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
}
