import Foundation

/// Delivering an event card (#187 §8.3). Two things travel together and must not be confused:
///
/// - the **card**, a `ChatRole.event` message holding the card's JSON. This is a UI artifact —
///   it is what the user sees, it is never indexed for search, and it goes in immediately so the
///   transcript shows the news at the moment it happened rather than whenever the model next
///   speaks.
/// - the **history line**, `EventCard.historyLine`, the one sentence the model is told. It is the
///   only model-legible part of a card, and it is routed by whether the destination is busy.
///
/// The rule the whole file exists for: **delivery never wakes a turn.** A job finishing is news,
/// not a request. Waking the model on every run would turn a five-minute schedule into a
/// five-minute agent loop, and a run that produced nothing worth saying would still cost a turn.
/// So the line is either appended straight to an idle conversation's history — where the next
/// turn, whenever the user starts one, reads it as context — or queued for a running turn to pick
/// up at its next model round (`AppState.takePendingEventLines`, drained by `IrisEngine` at the
/// same boundary it takes steers, and flushed by `endEngineTurn` if the turn ends first).
extension AppState {
    /// The one line a card dropped for a repair-failed destination leaves on stderr (#501).
    nonisolated static func repairFailedCardLine(_ id: UUID) -> String {
        "A card for conversation \(id.uuidString) was not saved: that conversation's repair failed at load, so it is not loaded this launch.\n"
    }

    /// The one shape an event line takes in history, spelled in one place: a plain `user` entry.
    /// Three sites build it — delivery to an idle conversation, the engine's drain at the steer
    /// boundary, and the flush when a turn ends — and they must agree, because the model reads
    /// them as one stream. `nonisolated` so the engine can build the value off the main actor and
    /// hop only for the append, as the steer path does.
    nonisolated static func eventLineContent(_ line: String) -> Content {
        Content(role: "user", parts: [Part(text: line)])
    }

    /// #1250: whether the conversation a card's text came from has had a guest's message delivered to it
    /// (`Conversation.hasGuestInput`), directly or through the session it was delegated from (the same
    /// pair `isGuestOriginTurn` reads). A reflection card's source is the conversation that reflected; a
    /// job-run card's is the conversation that CREATED the job: the model that wrote the job's prompt read
    /// the guest's text there. The run's own conversation is a fresh hidden one no guest message can reach
    /// (only role sessions take them), so it is not consulted.
    func cardSourceHasGuestInput(_ card: EventCard) -> Bool {
        func flagged(_ id: UUID?) -> Bool {
            guard let id else { return false }
            let root = delegationRoot(of: id)
            return [id, root].contains { candidate in conversations.first { $0.id == candidate }?.hasGuestInput == true }
        }
        if card.isReflection { return flagged(card.sourceConversationId) }
        let creator = (try? store.ledger.jobs())?.first { $0.id == card.jobId }?.createdInConversationId
        return flagged(creator)
    }

    /// Appends the card to `destinationId`'s transcript now and routes its history line per the
    /// in-flight rule. Starts no turn, in either branch.
    ///
    /// The line is sanitised, the card is not. The line is the part that reaches the model, and
    /// its `outcome` is a background run's own words about its own work — text no human read
    /// before it arrived. Tier 1 is the right ceiling: it is synchronous, it cannot block the
    /// line, and it gives the wrapper (`<untrusted_context source="event_card">`) that tells the
    /// model where this sentence came from. The card keeps the raw `encodedContent()`, because
    /// the wrapper is addressed to the model and would only be noise in a rendered card.
    func deliverEvent(_ card: EventCard, to destinationId: UUID) async {
        // D6 decision 16: every pause, block and failure reaches the owner through here, so the
        // status item re-reads the ledger once the card is in, on every path out.
        defer { refreshLedgerAttention() }
        guard conversations.contains(where: { $0.id == destinationId }) else {
            // Not loaded because its load repair failed (#501): say so, since the card is lost.
            if loadedRepairFailed.contains(destinationId) {
                FileHandle.standardError.write(Data(Self.repairFailedCardLine(destinationId).utf8))
            }
            return
        }
        let safeLine = await InjectionGuard.sanitize(card.historyLine,
                                                     contextTag: "event_card",
                                                     maxTier: .tier1_structural)
        // Re-checked after the await: the destination could have been deleted while the guard ran.
        guard conversations.contains(where: { $0.id == destinationId }) else { return }
        // #1250: a card whose source a guest wrote into carries that taint with it. Without this the
        // destination (usually pinned Iris) reads as CLEAN to #813's holds and #812's outbound gate right
        // after it has read text derived from a guest-touched conversation. Only the guest-input flag
        // (#1246) marks it: #813's own taint is set by any untrusted read and would taint Iris constantly.
        if cardSourceHasGuestInput(card) { markConversationReadUntrusted(destinationId, source: .outside) }
        appendMessage(role: .event, content: card.encodedContent(), to: destinationId)
        markUnread(destinationId)   // #592: a card is a reply too, e.g. a job's in the pinned Iris
        notifyForCard(card, destination: destinationId)
        if hasTurnInFlight(for: destinationId) {
            enqueueEventLine(safeLine, for: destinationId)
        } else {
            appendContentToHistory(for: destinationId, content: Self.eventLineContent(safeLine))
        }
    }
}
