import Testing
import Foundation
import AppKit
@testable import IrisKit

/// #703: Cmd-C on a selected reply beeped because the selection had been cleared under the person,
/// by an append or by another conversation's delete moving the active index.
@MainActor
@Suite("The transcript's selection survives what isn't the person's doing (#703)")
struct MessageSelectionTests {
    private let reply = ChatMessage(role: .agent, content: "the reply to copy")
    private let pill1 = ChatMessage(role: .system, content: "[TOOL_CALL] one")
    private let pill2 = ChatMessage(role: .system, content: "[TOOL_CALL] two")

    @Test("an append keeps every selected item still in the conversation, a grown group included")
    func appendKeeps() {
        let before = MessageItem.group([reply, pill1])
        let groupId = before[1].id
        let selected: Set<UUID> = [reply.id, groupId]
        let after = MessageItem.group([reply, pill1, pill2, ChatMessage(role: .agent, content: "a card")])
        #expect(MessageSelection.apply(.messagesChanged(after), to: selected) == selected)
    }

    @Test("an item no longer in the conversation is dropped, and only it")
    func goneIsDropped() {
        let selected: Set<UUID> = [reply.id, UUID()]
        #expect(MessageSelection.apply(.messagesChanged(MessageItem.group([reply])), to: selected) == [reply.id])
    }

    @Test("a copy takes the selected messages in transcript order, a group's all of them")
    func copyTakes() {
        let items = MessageItem.group([reply, pill1, pill2])
        #expect(MessageSelection.messages([items[1].id, reply.id], in: items).map(\.id) == [reply.id, pill1.id, pill2.id])
        #expect(MessageSelection.messages([], in: items).isEmpty)
    }

    @Test("switching conversations clears it")
    func switchClears() {
        #expect(MessageSelection.apply(.conversationSwitched, to: [reply.id]).isEmpty)
    }

    /// Why the view keys its clear on the conversation: deleting an earlier hidden conversation (a
    /// job's pruned transcript) moves the active index but not the selected conversation.
    @Test("deleting an earlier hidden conversation moves the index, not the selected conversation")
    func earlierDeleteKeepsTheConversation() throws {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned,
                             tier3Provisioning: .provisioned, createIfEmpty: false, emitLaunchNotices: false)
        let hidden = state.createNewConversation(isBackground: true, select: false)
        let shown = state.createNewConversation(isBackground: false, select: true)
        let indexBefore = state.activeConversationIndex
        state.deleteConversation(hidden)
        #expect(state.selectedConversationId == shown, "what the selection clear is keyed on")
        #expect(state.activeConversationIndex != indexBefore, "what it was keyed on, which fired")
    }
}

/// #703: the transcript's focus anchor finds its own table, by frame, not the sidebar's.
@MainActor
@Suite("The transcript focus anchor finds the right table (#703)")
struct TranscriptFocusAnchorTests {
    private func table(in frame: NSRect, of root: NSView) -> NSTableView {
        let scroll = NSScrollView(frame: frame)
        let table = NSTableView(frame: NSRect(origin: .zero, size: frame.size))
        table.addTableColumn(NSTableColumn(identifier: .init("c")))   // a table with none refuses focus
        scroll.documentView = table
        root.addSubview(scroll)
        return table
    }

    @Test("a click finds the table under it, and none outside every table")
    func findsByFrame() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: true)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = root
        let sidebar = table(in: NSRect(x: 0, y: 0, width: 200, height: 600), of: root)
        let transcript = table(in: NSRect(x: 200, y: 100, width: 600, height: 500), of: root)
        let find = TranscriptFocusAnchor.AnchorView.table(containing:in:)
        #expect(find(NSPoint(x: 400, y: 300), root) === transcript)
        #expect(find(NSPoint(x: 100, y: 300), root) === sidebar)
        #expect(find(NSPoint(x: 400, y: 50), root) == nil, "the composer's strip, below the transcript")
    }

    @Test("a click inside the transcript hands focus from a text view to the table; outside it, or a drag that ends inside, doesn't")
    func handsFocus() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = root
        let transcript = table(in: NSRect(x: 200, y: 100, width: 600, height: 500), of: root)
        let anchor = TranscriptFocusAnchor.AnchorView(frame: NSRect(x: 200, y: 100, width: 600, height: 500))
        root.addSubview(anchor)
        let composer = NSTextView(frame: NSRect(x: 200, y: 0, width: 600, height: 80))
        root.addSubview(composer)
        #expect(window.makeFirstResponder(composer))
        func click(_ down: NSPoint, _ up: NSPoint) { anchor.mouseWentDown(at: down); anchor.focusTable(clickedAt: up) }
        click(NSPoint(x: 400, y: 50), NSPoint(x: 400, y: 50))
        #expect(window.firstResponder === composer, "a click in the composer leaves it focused")
        click(NSPoint(x: 400, y: 50), NSPoint(x: 400, y: 300))
        #expect(window.firstResponder === composer, "a drag from the composer that ends in the transcript isn't a click there")
        anchor.enabled = false
        click(NSPoint(x: 400, y: 300), NSPoint(x: 400, y: 300))
        #expect(window.firstResponder === composer, "an empty conversation's welcome doesn't take focus")
        anchor.enabled = true
        click(NSPoint(x: 400, y: 300), NSPoint(x: 400, y: 300))
        #expect(window.firstResponder === transcript)

        // A text field inside the transcript that the click focused keeps its focus.
        let field = NSTextView(frame: NSRect(x: 10, y: 10, width: 200, height: 30))
        transcript.addSubview(field)
        #expect(window.makeFirstResponder(field))
        click(NSPoint(x: 400, y: 300), NSPoint(x: 400, y: 300))
        #expect(window.firstResponder === field, "a row's own control isn't robbed of focus")
    }
}

/// #1891: a selection after a scroll shrinks the rows above the view; the pin keeps the top row put.
@MainActor
@Suite("The transcript's scroll pin keeps the top row where it was (#1891)")
struct TranscriptScrollPinTests {
    private final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 100 }
    }
    private let rows = Rows()

    /// 100 rows of 20 pt in a 200 pt view, scrolled to `y`.
    private func transcript(scrolledTo y: CGFloat) -> (NSTableView, NSClipView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        table.addTableColumn(NSTableColumn(identifier: .init("c")))
        table.intercellSpacing = .zero
        table.headerView = nil
        table.style = .plain   // no inset padding: row n starts at n × its height
        table.rowHeight = 20
        table.dataSource = rows
        scroll.documentView = table
        table.noteNumberOfRowsChanged()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        return (table, scroll.contentView)
    }

    /// What a re-insert does to the rows: every one back at a smaller estimate.
    private func shrink(_ table: NSTableView) {
        table.rowHeight = 10
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<100))
        table.tile()   // headless, the frame is set lazily; the app's layout pass sets it before drawing
    }

    @Test("armed mid-transcript, the top row and its offset are where they were after the rows shrink")
    func repins() {
        let (table, clip) = transcript(scrolledTo: 530)
        #expect(table.frame.height == 2000)
        let pin = TranscriptFocusAnchor.ScrollPin()
        pin.arm(table)
        #expect(pin.row == 26)
        shrink(table)
        #expect(table.frame.height == 1000)
        #expect(clip.bounds.minY == 270, "row 26 at 260, 10 pt scrolled past its top as before")
        pin.disarm()
    }

    @Test("unarmed or disarmed, the origin stays put and the view jumps: the control")
    func control() {
        let (table, clip) = transcript(scrolledTo: 530)
        let pin = TranscriptFocusAnchor.ScrollPin()
        pin.arm(table)
        pin.disarm()
        shrink(table)
        #expect(clip.bounds.minY == 530)
    }

    @Test("a click in the transcript arms it, and so does a key while its table has focus; a key in the composer doesn't")
    func armedBySelectingEvents() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        window.contentView = root
        let (table, clip) = transcript(scrolledTo: 530)
        let scroll = try #require(table.enclosingScrollView)
        scroll.setFrameOrigin(NSPoint(x: 0, y: 100))
        root.addSubview(scroll)
        clip.scroll(to: NSPoint(x: 0, y: 530))
        let anchor = TranscriptFocusAnchor.AnchorView(frame: scroll.frame)
        root.addSubview(anchor)
        let composer = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        root.addSubview(composer)
        func key() throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
                                          charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        }
        #expect(window.makeFirstResponder(composer))
        anchor.pinBeforeSelecting(try key())
        #expect(anchor.pin.row == -1, "typing in the composer")
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 150, y: 200),
                                                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        anchor.pinBeforeSelecting(click)
        #expect(anchor.pin.row == 26)
        anchor.pin.disarm()
        #expect(window.makeFirstResponder(table))
        anchor.pinBeforeSelecting(try key())
        #expect(anchor.pin.row == 26, "an arrow key with the transcript focused")
        let source = CGEventSource(stateID: .hidSystemState)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                         wheel1: -10, wheel2: 0, wheel3: 0))
        anchor.pinBeforeSelecting(try #require(NSEvent(cgEvent: wheel)))
        #expect(anchor.pin.row == -1, "a scroll means the person is moving the view")
    }

    @Test("a view moved after arming, by a key's own scroll or anything else, isn't pulled back to the armed row")
    func movedAfterArming() {
        let (table, clip) = transcript(scrolledTo: 530)
        let pin = TranscriptFocusAnchor.ScrollPin()
        pin.arm(table)
        clip.scroll(to: NSPoint(x: 0, y: 730))
        shrink(table)
        #expect(clip.bounds.minY == 730)
        #expect(pin.row == -1)
    }

    @Test("in the bottom band, where the transcript follows new messages, it isn't armed")
    func notAtBottom() {
        let pin = TranscriptFocusAnchor.ScrollPin()
        for y: CGFloat in [1800, 1800 - TranscriptFollow.atBottomThreshold + 1] {
            let (table, clip) = transcript(scrolledTo: y)
            #expect(clip.bounds.minY == y)
            pin.arm(table)
            #expect(pin.row == -1, "\(2000 - clip.bounds.maxY) pt from the bottom, inside the follow band")
        }
        let (table, _) = transcript(scrolledTo: 1800 - TranscriptFollow.atBottomThreshold - 1)
        pin.arm(table)
        #expect(pin.row >= 0, "just above the band, it is")
        pin.disarm()
    }
}
