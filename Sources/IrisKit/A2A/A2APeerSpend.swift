import Foundation

/// #1575: what a verified peer's tasks may spend, per peer and UTC day. It reuses the MCP guests' ledger and its
/// `guest_spend` table (no migration), each peer under its own key: a guest's client id can't hold a `:`
/// (`ProviderTokenRegistry.isValidClientIdShape`), so the two never share a row.
enum A2APeerSpend {
    /// Tokens one peer's tasks may spend in a UTC day, the guest cap's figure. Its model turns count, and so does the
    /// fleet judge's look at each of its calls (as reported, or `judgeEstimate`).
    static let dailyTokenCap = 500_000

    /// The ledger key for `peer`. `peer` is the admitted principal, never a name from the task.
    static func key(_ peer: String) -> String { "a2a:" + peer }

    /// What one judged call is charged when its engine reported no usage (a local one, or a call that failed before any;
    /// a cloud judge's reported usage is charged as the turn's own, #1579): the prompt and the reply at 4 bytes a
    /// token, plus a flat `judgeThinkingTokens`.
    static func judgeEstimate(promptBytes: Int, replyBytes: Int) -> Int {
        (promptBytes + replyBytes + 3) / 4 + judgeThinkingTokens
    }

    /// The work replay measured about 290 thought tokens per judged call (15,442 over 53 calls, Gemini hydrogen at
    /// medium thinking) and about 460 input tokens, so a flat 1,000 for thinking is a deliberate overestimate: a
    /// guess here should spend the peer's budget, not the owner's.
    static let judgeThinkingTokens = 1_000

    /// The Settings line for a peer's day so far.
    static func todayLine(spent: Int) -> String {
        if spent >= GuestSpendLedger.spentForTheDay {
            return "Today: its spend can't be read, so its tasks are refused."
        }
        return "Today: \(grouped(spent)) of \(grouped(dailyTokenCap)) tokens."
    }

    /// `n` with comma thousands, the same on every Mac: it goes into the signed status a peer reads, not just the UI.
    static func grouped(_ n: Int) -> String { n.formatted(.number.locale(Locale(identifier: "en_US"))) }
}
