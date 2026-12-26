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
    /// `ask_peer` too (#1888, dev-1's review): an unattended tick isn't a turn the user is in, and a clean one would send unasked.
    static let strippedTools: Set<String> = IrisEngine.jobCreationTools.union(["set_workspace", AskPeerTool.name, DelegateExternalTool.name]).union(ToolExecutor.githubProxyTools)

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
        return "Not run (unattended loop): `\(tool)` \(shown) needs your approval. It's in your Inbox, with everything it would run with, for you to decide."
    }

    // MARK: the Inbox item (A2)

    static let runOnceOption = "run_once"
    static let alwaysOption = "always_allow"
    static let dontRunOption = "dont_run"

    static let personOnlyReason = "Only you can approve this kind of call (it writes Iris's own settings, a workspace's .iris, or a policy store), so no rule covers it."
    static let noRuleReason = "None of your rules covers it."
    /// #907: a write into a git dir, or into a folder that could become one, held for the person alone.
    static let gitDirReason = "This writes into a git folder, or one that could become one (its config, HEAD, hooks, objects or refs), and the next git command run there would run what it says. Only you can approve it, so no rule covers it."
    static let ruleSuspendedReason = "One of your Always-allow rules covers it, but this loop has read outside text, so only exact rules count until it's cleared."
    static let ruleWontApplyWhileTainted = "The rule is saved, but it won't apply to this loop while it has read outside text: the same call would come back here."

    static func itemTitle(tool: String, details: String) -> String {
        let shown = String(details.replacingOccurrences(of: "\n", with: " ").prefix(80))
        return "Run `\(tool)` \(shown)?"
    }

    static func itemSituation(tool: String, details: String, arguments: String, cwd: String?, why: String, loop: String,
                              runnable: Bool) -> String {
        "The unattended loop in \"\(loop)\" wants to run `\(tool)`:\n\n\(details)\n\n"
            + (arguments.isEmpty ? "" : "With:\n\n\(arguments)\n\n")
            + (cwd.map { "In \($0).\n\n" } ?? "")
            + "It wasn't run. \(why)"
            + (runnable ? " If you choose to run it, Iris runs exactly this call and sends the loop the result." : "")
    }

    /// Past this, the call's arguments aren't shown in full, so the item offers no run: Brian approves only what he read.
    static let argumentsShownLimit = 20_000
    static let tooLongToShowReason = "Its arguments are too long to show here in full, so it can't be run from the Inbox."

    /// Every argument besides the one the title already shows (`IrisEngine.approvalDetails`), in full: a file write's
    /// content, an MCP tool's input. Run it once runs exactly these (dev-1's #1462 review).
    static func argumentsText(_ call: BlockedCall) -> String {
        let shown = call.args["command"] != nil ? "command" : call.args["path"] != nil ? "path" : nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return call.args.keys.sorted().filter { $0 != shown }.compactMap { key in
            guard let value = call.args[key] else { return nil }
            switch value {
            case .object, .array:
                return "\(key):\n" + ((try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? value.stringValue)
            default:
                return "\(key):\n\(value.stringValue)"
            }
        }.joined(separator: "\n\n")
    }

    /// The tool result of an approved call, delivered to the loop as its own event, never as Brian's words.
    static func resultEvent(tool: String, details: String, result: String) -> String {
        "The call you were refused earlier ran after the user approved it in their Inbox: `\(tool)` "
            + String(details.replacingOccurrences(of: "\n", with: " ").prefix(160)) + "\nIts result:\n" + result
    }
}
