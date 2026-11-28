import Foundation

/// #1425 slice A1 (Brian, 11-27, forks 1-6 and 8 as designed): a loop marked unattended never stops on an approval
/// dialog. Every turn in its conversation that the person didn't type (a tick, an alarm, a peer's message, an event)
/// runs with this mark set (`IrisEngine.processInput`), and the approval ladder then decides without asking anyone
/// (`AppState.requestApprovalSource`): no YOLO, the person's rules with Always-allow prefixes only while the
/// conversation hasn't read outside text, and Vibecop's read-only approve. A call that would need a person isn't run;
/// it's recorded once per call and noted in the transcript, and the model is told not to retry it or route around it.
/// Slice A2: each such call also becomes one Inbox item, and Brian's answer there runs that exact call
/// (`IrisEngine.runLoopApproval`).
enum UnattendedLoop {
    /// Set for the whole of an unattended loop's non-typed turn, its parallel tool calls included.
    @TaskLocal static var turn = false

    /// What such a turn is never offered, as a job run isn't (`IrisEngine.unattendedNeverDeclared`), but keeping the
    /// session and inbox tools a fleet needs to talk.
    static let strippedTools: Set<String> = IrisEngine.jobCreationTools.union(["set_workspace"]).union(ToolExecutor.githubProxyTools)

    static let turnedOnNotice = "This loop is now unattended: its ticks, and any turn you didn't type here, never stop on an approval dialog. A call that would need you isn't run, and is noted here instead. Your own messages here still ask as usual. `/loop unattended off` turns it back."
    static let turnedOffNotice = "This loop is attended again: its ticks ask you for approvals as usual."

    /// What the model is told for a call it may not make on such a turn.
    static func deniedToolResult(tool: String) -> String {
        "Not run: this loop runs unattended, and `\(tool)` needs the user's approval. It's in their Inbox; if they approve it, Iris runs it and the result arrives here. "
            + "Don't retry it, and don't try to reach the same result another way (another tool, a different command). "
            + "Carry on with whatever doesn't need it, then end the tick saying what was left undone."
    }

    /// The transcript line for a call that wasn't run, once per call (`AppState.recordUnattendedLoopDenial`).
    static func notice(tool: String, details: String) -> String {
        let shown = String(details.replacingOccurrences(of: "\n", with: " ").prefix(160))
        return "Not run (unattended loop): `\(tool)` \(shown) needs your approval. It's in your Inbox: run it once, run it and always allow it, or don't."
    }

    // MARK: the Inbox item (A2)

    static let runOnceOption = "run_once"
    static let alwaysOption = "always_allow"
    static let dontRunOption = "dont_run"

    static let personOnlyReason = "Only you can approve this kind of call (it writes Iris's own settings, a workspace's .iris, or a policy store), so no rule covers it."
    static let noRuleReason = "None of your rules covers it."
    static let ruleSuspendedReason = "One of your Always-allow rules covers it, but this loop has read outside text, so only exact rules count until it's cleared."
    static let ruleWontApplyWhileTainted = "The rule is saved, but it won't apply to this loop while it has read outside text: the same call would come back here."

    static func itemTitle(tool: String, details: String) -> String {
        let shown = String(details.replacingOccurrences(of: "\n", with: " ").prefix(80))
        return "Run `\(tool)` \(shown)?"
    }

    static func itemSituation(tool: String, details: String, cwd: String?, why: String, loop: String) -> String {
        "The unattended loop in \"\(loop)\" wants to run `\(tool)`:\n\n\(details)\n\n"
            + (cwd.map { "In \($0).\n\n" } ?? "")
            + "It wasn't run. \(why) If you choose to run it, Iris runs exactly this call and sends the loop the result."
    }

    /// The tool result of an approved call, delivered to the loop as its own event, never as Brian's words.
    static func resultEvent(tool: String, details: String, result: String) -> String {
        "The call you were refused earlier ran after the user approved it in their Inbox: `\(tool)` "
            + String(details.replacingOccurrences(of: "\n", with: " ").prefix(160)) + "\nIts result:\n" + result
    }
}
