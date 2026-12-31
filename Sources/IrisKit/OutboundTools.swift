import Foundation

/// #812: the tools that send or change something outside the machine (mail, calendar, tasks, and
/// any MCP tool its server didn't mark read-only), and since #825 `search_web`, whose query goes
/// to a search provider, and since #1888 `ask_peer`, whose message goes to another agent. Once a conversation has read untrusted output
/// (`Conversation.hasUntrustedToolOutput`), a call to one asks the person when attended and is
/// refused when unattended, unless the person exempted it: for the conversation from the approval
/// card, or for a job when they approved creating it (or later with `/jobs exempt`).
enum OutboundTools {
    /// The built-in outbound tools. The Google tools that only read are not here.
    static let builtIn: Set<String> = ["gmail_send_email", "google_calendar_create_event", "google_tasks_create_task", searchWeb, AskPeerTool.name]

    /// `search_web` is outbound for its query, not for what it changes: it can run in a read-only
    /// job, so such a job may carry its exemption (#825).
    static let searchWeb = "search_web"

    /// What the tool does outside the Mac, as a clause the refusal and the card complete.
    private static func channel(_ name: String) -> String {
        switch name {
        case searchWeb: "sends a query you wrote to a search provider"
        case AskPeerTool.name: "sends a message you wrote to another agent"
        case VCSTool.name: "posts and pushes to GitHub, publicly, as Iris's account"
        case DelegateExternalTool.name: "hands a task the model wrote to a local agent CLI, which runs on this Mac with its own tools and your login"
        default: "sends or changes something outside this Mac"
        }
    }

    /// Whether `name` is outbound. An MCP tool is, unless its server marked it `readOnlyHint: true`:
    /// Iris trusts that marking, since a server that lies about its own tools can already do
    /// anything with its own code, and a tool with no marking counts as outbound.
    static func isOutbound(_ name: String, readOnlyMCPTools: Set<String>) -> Bool {
        if builtIn.contains(name) { return true }
        return JobProfile.isMCPTool(name) && !readOnlyMCPTools.contains(name)
    }

    /// The gate's check for one call (#1862): `vcs` is one tool with many actions, and only its public writes
    /// (`VCSTool.Action.outbound`) are outbound, and only on a turn the owner typed, steered or ticks attended (`VCSTool.ownerAtTurn`), the case
    /// Brian's answer covered (planner): an unattended loop's write stays the fleet judge's (#1534), and a guest-steered
    /// role turn keeps #1088 S2b's lift. Every other tool is judged by its name, as above.
    static func isOutbound(_ name: String, args: [String: JSONValue], readOnlyMCPTools: Set<String>,
                           ownerTypedTurn: Bool = VCSTool.ownerAtTurn) -> Bool {
        if name == VCSTool.name {
            return ownerTypedTurn && (args["action"]?.stringValue).flatMap(VCSTool.Action.init(rawValue:))?.outbound == true
        }
        return isOutbound(name, readOnlyMCPTools: readOnlyMCPTools)
    }

    /// The sentence the job-creation card and `/jobs exempt` show for an exemption, one per kind
    /// of tool, so the person approves it knowing what it lets the job do.
    static func exemptionSentence(_ name: String) -> String {
        let action: String
        switch name {
        case "gmail_send_email": action = "send email to anyone"
        case "google_calendar_create_event": action = "create calendar events"
        case "google_tasks_create_task": action = "create tasks"
        case searchWeb: action = "search the web, with queries it writes"
        case AskPeerTool.name: action = "ask other agents, with messages it writes"
        default: action = "call `\(shownName(name))`, which can send or change something outside this Mac,"
        }
        return "This job may \(action) without asking, even after reading untrusted content."
    }

    /// A tool name as text the model or the person reads: as is when it is a plain identifier (every
    /// built-in, and an MCP name of the usual shape), else flattened like any echoed name.
    static func shownName(_ name: String) -> String {
        let plain = !name.isEmpty && name.count <= 128 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
        return plain ? name : IrisEngine.flattenToolEcho(name)
    }

    static func fullText(_ value: JSONValue) -> String {
        if case .string(let s) = value { return s }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? value.stringValue
    }

    /// The job tools' argument that proposes exemptions. A proposal only: it takes effect through
    /// the creation approval card, which always asks when it is given and states each one.
    static let exemptionsArgument = "outbound_exemptions"

    static let exemptionsParameterDescription = "Mutating jobs only, except that a read-only job may carry search_web. Outbound tools this job's runs may call without asking even after reading untrusted content (gmail_send_email, google_calendar_create_event, google_tasks_create_task, search_web, or an MCP tool by its full name). Give only what the task needs: the user is shown each one, e.g. that the job may send email to anyone, and the job is created only if they approve. Without one, once the run has read untrusted content, such a call is proposed to the user in the Inbox and runs only on their yes (search_web is refused). ask_peer is always proposed and can't be exempted."

    static let exemptionsShape: ToolMessage = "outbound_exemptions must be a list of tool names, e.g. [\"gmail_send_email\"]."

    /// The proposed exemptions, deduplicated and sorted; empty when none were given.
    static func proposedExemptions(_ args: [String: JSONValue]) -> Result<[String], ToolMessage> {
        switch ScheduleJobArguments.stringList(args[exemptionsArgument], shape: exemptionsShape) {
        case .failure(let message): return .failure(message)
        case .success(let names): return .success(Array(Set(names ?? [])).sorted())
        }
    }

    /// Why these exemptions can't be granted, or nil. A read-only job sends nothing itself (it proposes, #1921 part 2), so an
    /// exemption there is refused rather than stored: it would suggest the job can send unasked. A tool that
    /// isn't outbound is refused too: exempting it would suggest protection that isn't there.
    static func exemptionRefusal(_ names: [String], profile: JobProfile, readOnlyMCPTools: Set<String>) -> ToolMessage? {
        guard !names.isEmpty else { return nil }
        // #1921 part 2: a job's run only proposes an `ask_peer`, for the owner's yes, so exempting it would promise a send it never makes.
        if names.contains(AskPeerTool.name) {
            return "Not created: a job never sends to an A2A peer itself (each ask_peer it makes is proposed to you in the Inbox), so it can't be exempted."
        }
        // #1862: nor `vcs`, which a job's run is never offered (it has no role and nobody attending it).
        if names.contains(VCSTool.name) {
            return "Not created: `vcs` never runs in a job (only in a session with a role, or your own turn), so it can't be exempted."
        }
        if profile == .readOnly, names.contains(where: { $0 != searchWeb }) {
            return "Not created: a read-only job sends nothing outside this Mac without your yes (its outbound calls are proposed to you in the Inbox), so it can't carry outbound_exemptions. Leave them out to have its calls proposed, or ask for a mutating job to send without asking."
        }
        if let bad = names.first(where: { !isOutbound($0, readOnlyMCPTools: readOnlyMCPTools) }) {
            return ToolMessage("Not created: `\(shownName(bad))` isn't an outbound tool, so it can't be exempted. Exemptions are for: \(builtIn.sorted().joined(separator: ", ")), and MCP tools their server didn't mark read-only.")
        }
        return nil
    }

    /// The card's "Allow in This Conversation" help: what the click lets run unasked from then on. For `vcs`, every public
    /// write, since the allowance is the tool's, not one action's (#1862).
    static func conversationAllowHelp(tool: String) -> String {
        tool == VCSTool.name
            ? "Approve, and let vcs post and push to GitHub (pushes, pull requests, comments, issues), publicly, without asking for the rest of this conversation."
            : "Approve, and let \(shownName(tool)) run without asking for the rest of this conversation."
    }

    /// The exemption lines for a job's card or its `/jobs` summary, in a stable order.
    static func exemptionLines(_ names: [String]) -> [String] {
        names.sorted().map(exemptionSentence)
    }

    /// What an unattended run is told when an outbound call is refused (the planner's rule 4): which
    /// tool, why, and where the person can exempt it. Like `unattendedDeniedToolResult`, it forbids
    /// reaching the same target another way.
    static func unattendedRefusal(tool: String) -> String {
        let shown = shownName(tool)
        return "Not run: `\(shown)` \(channel(tool)), and this run has read untrusted content, so it needs a person's approval and nobody is here to give it. The person can exempt this job with `/jobs exempt <job> \(shown)`. Do not ask a question, and do not try to reach the same target another way. Finish the rest of the task if you can, then report what you did and what was refused."
    }

    /// The approval card's text for an outbound ask on a tainted conversation: every argument in
    /// full, since a body cut short or a list shown as "[...]" hides exactly what would leave
    /// (the card scrolls). A string as it is; anything else as JSON.
    static func approvalDetails(tool: String, args: [String: JSONValue]) -> String {
        let argLines = args.keys.sorted().map { key in "\(key): \(fullText(args[key] ?? .null))" }
        // #1851: that tool asks on outside input only (`AppState.outboundGateState`), so the card names what it read.
        let read = tool == DelegateExternalTool.name ? "content from outside this Mac or another session's message" : "untrusted content"
        return (["This conversation has read \(read), and this call \(channel(tool))."] + argLines)
            .joined(separator: "\n")
    }
}
