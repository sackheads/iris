import Foundation

/// #1429 slice 2: a turn whose agent profile names a model that can't be used is refused, never run on another model.
/// The reason is `ConfigManager.route(for:)`'s refusal, the same checks a subagent's provider gets.
enum ProfileRouteRefusal {
    static func line(profile: String, model: ModelRef, reason: String) -> String {
        "[agent profile] `\(profile)` runs on `\(model.text)`, which can't be used: \(reason) Turn it on in Settings → Models, or remove `model:` from the profile."
    }

    static func noticeTitle(model: ModelRef) -> String { "Loop paused: its model \(model.text) isn't available" }
}

extension AppState {
    /// A loop tick refused for its profile's model (the planner's ruling on #1429): the loop pauses rather than ending
    /// silently, and the Inbox says why once per loop.
    func pauseLoopForUnavailableModel(_ id: UUID, model: ModelRef, line: String, now: Date = Date()) {
        guard let c = conversations.first(where: { $0.id == id }), let loop = c.loop else { return }
        pauseLoop(for: id)
        guard loopModelNoticesRaised.insert(loop.id).inserted else { return }
        let title = ProfileRouteRefusal.noticeTitle(model: model)
        let situation = line + " The loop is paused; Resume it once the model is available."
        do {
            let ownerChain = inboxOwnerChain(for: id)
            let item = InboxItem(id: try store.inbox.newItemId(), threadId: try store.inbox.newThreadId(ownerChain: ownerChain),
                                 ownerChain: ownerChain, emitter: id, emitterLabel: Self.inboxEmitterLabel(for: c), title: title,
                                 situation: situation, options: [], responseMode: .notification, routeBack: [], notify: [],
                                 deadline: nil, vetoDefaultOptionId: nil, emitterTainted: false, state: .open,
                                 createdAt: now, lastActivityAt: now, answer: nil)
            if case .success = try store.inbox.createItem(item, question: situation) {
                bumpInboxRevision()
                noteInboxNotice(InboxNotice(itemId: item.id, title: title, tainted: false, reopened: false))
            }
        } catch {
            // The pause and the chat's line stand without it; a store that can't take an item is reported elsewhere.
            loopModelNoticesRaised.remove(loop.id)
        }
    }
}
