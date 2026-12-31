import Foundation

/// The mailbox's response-area affordances (#920 Task 5), one per `InboxResponseMode`. Pure and
/// free of SwiftUI so the mapping is testable without a view, the same split `SidebarOrdering` is.
enum InboxResponseAffordance: Equatable {
    /// Options with pros/cons, plus a free-text box.
    case optionsAndFreeform
    /// A free-text box only.
    case freeformOnly
    /// An approve/veto choice with a countdown to the default.
    case timedVetoCountdown
    /// Nothing to answer; a dismiss action only.
    case dismissOnly
}

extension InboxResponseMode {
    var inboxAffordance: InboxResponseAffordance {
        switch self {
        case .optionsAndFreeform: return .optionsAndFreeform
        case .freeform: return .freeformOnly
        case .timedVeto: return .timedVetoCountdown
        case .notification: return .dismissOnly
        }
    }
}

/// What the answer area under an item's options holds (#1921 part 2): the written-answer box, and always the routing
/// disclosure and Submit. A job's proposals take only their options, so no box, but Submit stays: without it the options
/// can't be sent (the minder's review of 19b3a686).
struct InboxAnswerArea: Equatable {
    let writtenAnswer: Bool
    let submit = true

    init(proposals: Bool) { writtenAnswer = !proposals }
}

enum InboxUIModel {
    /// Whether an item should show as overdue: a `timedVeto` item, still `.open`, whose deadline
    /// has passed. Display only — it never itself resolves the item (Task 4's
    /// `evaluateInboxVetoExpiries` does that; a tainted item it deliberately leaves `.open`, which
    /// is exactly the case this exists to surface rather than let read as silently approved).
    static func isOverdue(_ item: InboxItem, now: Date) -> Bool {
        guard item.responseMode == .timedVeto, item.state == .open, let deadline = item.deadline else { return false }
        return deadline <= now
    }

    /// Words a resolved route target (the emitter's own id, or `role:<name>`) for display. Kept
    /// SwiftUI-free, the same split as the rest of this file, so the wording is testable without a
    /// view. `emitterLabel` and `roleHolderLabel` are each a card name the *session itself* chose —
    /// an untrusted field — so neither is ever run into the surrounding sentence as if it were
    /// trusted prose: both are set off in quotes, with any embedded quote flattened first so a
    /// crafted name cannot break out of them (dev-3's #943 review finding 2).
    static func routeTargetDescription(_ target: String, emitterId: UUID, emitterLabel: String,
                                       roleHolderLabel: String?, jobName: String? = nil) -> String {
        let raw = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.caseInsensitiveCompare(emitterId.uuidString) == .orderedSame {
            return "the session that raised it (named \"\(quoted(emitterLabel))\")"
        }
        // #920 slice 1b: a job's item is answered to the job, never shown as its raw `job:<id>`.
        if IrisEngine.jobChainId(raw) != nil {
            let job = jobName.map { "the job \"\(quoted($0))\"" } ?? "the job that raised it"
            return "the next run of \(job) (the pinned Iris instead if the job is deleted, paused or not due within 24 hours)"
        }
        guard raw.lowercased().hasPrefix("role:") else { return raw }
        let role = String(raw.dropFirst(5))
        if let roleHolderLabel {
            return "whoever holds the \(role) role (currently named \"\(quoted(roleHolderLabel))\")"
        }
        return "whoever holds the \(role) role"
    }

    private static func quoted(_ name: String) -> String {
        name.replacingOccurrences(of: "\"", with: "'")
    }

    /// The mailbox list's contents: open items needing attention, then stale ones (their sender gone,
    /// left for Brian to answer or archive, #920 slice 3), then awaiting-delivery ones — answered, but
    /// with no live recipient yet — then answered and closed ones Brian hasn't archived, so an answered
    /// item stays until he puts it away (dev-3's #943 review finding 3; #920 slice 2). The states are
    /// mutually exclusive by construction (`InboxStore`'s queries), so there is nothing to de-duplicate.
    static func mailboxItems(open: [InboxItem], stale: [InboxItem] = [], awaitingDelivery: [InboxItem],
                             settled: [InboxItem] = []) -> [InboxItem] {
        open + stale + awaitingDelivery + settled
    }

    /// What Archive says for an item that still owes something (#920 slice 2, `InboxError.notArchivable`):
    /// an open one is answered or closed first, and one awaiting delivery is left to finish.
    static let notArchivableMessage = "Not archived: this item is still waiting on you. Answer it, or close it without answering, and then archive it. One whose answer is still being delivered can be archived once it arrives."

    /// Whether the detail pane offers Archive for `item` (#920 slice 2): not archived yet, and nothing owed.
    static func canArchive(_ item: InboxItem) -> Bool {
        item.archivedAt == nil && InboxStore.archivableStates.contains(item.state)
    }

    /// The thread entries shown under the current ask: everything except the last `"question"` or
    /// `"followup"`, which is the ask itself and already on screen as the item's title and
    /// situation (a follow-up writes its own onto the item, #1024). Empty for a thread with only
    /// its opening question.
    static func history(of thread: [InboxThreadEntry]) -> [InboxThreadEntry] {
        guard let currentAsk = thread.lastIndex(where: { $0.kind == "question" || $0.kind == "followup" }) else {
            return thread
        }
        var entries = thread
        entries.remove(at: currentAsk)
        return entries
    }

    static func historyKindLabel(_ kind: String) -> String {
        switch kind {
        case "question": return "Asked"
        case "followup": return "Follow-up"
        case "answer": return "Answered"
        case "held": return "Held at deadline"
        case "stale": return "Marked stale"
        case "undelivered": return "Not delivered"
        default: return kind
        }
    }

    /// #920 slice 4b: the Approve now button's label, naming the default it approves; nil when the item isn't an
    /// open timed veto with a default (the engine refuses those too).
    static func approveNowLabel(_ item: InboxItem) -> String? {
        guard item.responseMode == .timedVeto, item.state == .open, let id = item.vetoDefaultOptionId,
              let option = item.options.first(where: { $0.id == id }) else { return nil }
        return "Approve now: \(option.label)"
    }

    /// #920 slice 4b: whether an option is the one a timed veto applies unless Brian vetoes it.
    static func isVetoDefault(_ option: InboxOption, of item: InboxItem) -> Bool {
        item.responseMode == .timedVeto && item.vetoDefaultOptionId == option.id
    }

    /// #920 slice 4: the read-only lines an answered item shows, for the detail pane (4b wires it in). Only an
    /// answer Brian gave says "You": an automatic one says nobody chose, and a veto says it was a veto.
    static func answerSummary(_ answer: InboxAnswer, item: InboxItem) -> [String] {
        let chosen = answer.chosenOptionId.flatMap { id in item.options.first(where: { $0.id == id })?.label }
        var lines: [String] = []
        if answer.automatic {
            lines.append("No answer by the deadline: " + (chosen.map { "the default, \($0), took effect automatically." }
                                                                ?? "the default took effect automatically.") + " Nobody chose it.")
            if answer.decidedWhileAway { lines.append("Decided while you were away: Iris applied it when it next ran.") }
            return lines
        }
        if answer.vetoed {
            let refused = item.vetoDefaultOptionId.flatMap { id in item.options.first(where: { $0.id == id })?.label }
            lines.append(refused.map { "You vetoed the default, \($0)." } ?? "You vetoed the default.")
        } else if let chosen {
            lines.append("You chose: \(chosen)")
        }
        if let text = answer.freeText { lines.append("You wrote: \(text)") }
        return lines
    }

    /// The first eight characters of a session's id, for when nothing better names it.
    static func shortId(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    /// What the list and detail show as "from". Items raised before #1027 stored the full UUID when
    /// the session had no card, so a stored label that is just the emitter's id is replaced by the
    /// conversation's title now (or a short id); anything else is the label as stored. Display
    /// only: it is never read back into a frame or a route.
    static func senderName(of item: InboxItem, conversationTitle: String?) -> String {
        let stored = item.emitterLabel.trimmingCharacters(in: .whitespaces)
        guard UUID(uuidString: stored) != nil else { return item.emitterLabel }
        if let title = conversationTitle, !title.isEmpty,
           title != Conversation.defaultTitle, title != Conversation.untitledTitle { return title }
        return shortId(item.emitter)
    }
}

