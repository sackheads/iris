import Foundation

/// #974 gap A (#1015): what a tool is, for a turn that does not run as the owner. One table, one gate,
/// replacing the hand-maintained #1195/#1199 denylist: `ToolClassTableTests` fails when a declared tool
/// has no row, so a new tool is classified before it can ship.
enum ToolClass: Equatable, Sendable {
    /// Already asks the person on a turn a guest steered (the approval ladder); the table leaves it to that.
    case approvalGated
    /// The owner's data or authority with no approval step: refused on any non-owner binding.
    case ownerOnly
    /// A memory tool: `MemoryBindingGate` decides by the binding's memory tier, which is what lets a
    /// profile-bound session with the tier still read its own facts.
    case tierGated
    /// Pure or local: reads or writes nothing of the owner's, acts as no account.
    case noCred
    /// Acts as one of Iris's own accounts of this type (#1088 S1): allowed on a non-owner binding only when the
    /// binding holds such an account (`CredentialBroker`), refused otherwise. The owner's turns spend it as before.
    case spends(String)
}

/// #1088 S1: which of Iris's accounts a turn may spend, read from its binding and nowhere else: never from the
/// call's arguments or the message. The owner spends Iris's own; any other binding only an account its profile
/// lists. One account per type for now (#966), so there is nothing to select between yet; none means refused.
enum CredentialBroker {
    static let known: [String: AccountRef] = [AccountRef.irisGitHub.type: .irisGitHub]

    static func account(type: String, binding: AccessBinding) -> AccountRef? {
        guard let account = known[type] else { return nil }
        if binding.isOwner { return account }
        return binding.profile.credentials.contains(account) ? account : nil
    }
}

enum ToolClassTable {
    /// Every declared tool (`IrisEngine.allDeclaredToolNames` plus the GitHub proxy tools).
    static let classes: [String: ToolClass] = {
        var table: [String: ToolClass] = [:]
        func put(_ names: some Sequence<String>, _ toolClass: ToolClass) { for name in names { table[name] = toolClass } }
        put(["run_command", "read_file", "write_file"], .approvalGated)
        put(ToolExecutor.googleWorkspaceTools, .ownerOnly)
        // Approving as Iris's own GitHub account stays the owner's turn alone, whatever a profile grants: who may
        // approve is the owner's axis, and #1088 S1 widens nothing there (planner's ruling).
        put(ToolExecutor.githubProxyTools, .ownerOnly)
        // The same account under `vcs`'s own policy (#1435): a non-owner binding needs it granted (#1088 S1).
        put([VCSTool.name], .spends(AccountRef.irisGitHub.type))
        put(ToolExecutor.ownerJobReadTools, .ownerOnly)
        // The roster, standing jobs, and the one tool that re-points which AGENTS.md reaches the prompt.
        // `set_alarm` schedules a future turn that runs without the guest stamp, carrying the guest's note (#1294's shape, dev-2's review of #1307).
        put(["list_sessions", "describe_session", "schedule_job", "register_directory_watcher", "set_workspace", IrisEngine.setAlarmTool], .ownerOnly)
        // The owner's own peers, signed as the owner's Iris (#1888).
        put([AskPeerTool.name], .ownerOnly)
        put([DelegateExternalTool.name], .ownerOnly)
        put(ToolExecutor.memoryTools, .tierGated)
        put(["search_conversations", "read_conversation", IrisEngine.profileMemoryTool], .tierGated)
        put(["search_web", "rename_conversation", "reflect", "goal_complete", "propose_goal_contract",
             "amend_goal_contract", "reach_checkpoint", "waive_criterion", "invoke_subagent", "delegate_milestone",
             "inbox_item", IrisEngine.resolveInboxItemTool, "submit_evaluation", "set_session_card", "close_request", "send_to_session",
             IrisEngine.scheduleNextTickTool, IrisEngine.currentTimeTool], .noCred)
        return table
    }()

    /// The names refused on a non-owner binding: what `hardStrip` and the dispatcher read.
    static let ownerOnlyNames: Set<String> = Set(classes.filter { $0.value == .ownerOnly }.keys)

    /// A name with no row is a tool this repo does not declare: an MCP server's or a plugin's, which
    /// carry the owner's credentials and have no approval step. Closed by default.
    static func toolClass(of name: String) -> ToolClass { classes[name] ?? .ownerOnly }

    /// Whether `name` is refused on a binding that is not the owner's.
    static func isOwnerOnly(_ name: String) -> Bool { toolClass(of: name) == .ownerOnly }

    /// The account type `name` spends, if it spends one (#1088 S1).
    static func spentAccountType(_ name: String) -> String? {
        if case .spends(let type) = toolClass(of: name) { return type }
        return nil
    }

    /// Whether a non-owner binding's turn must read its binding before it is offered or runs `name`: an owner-only
    /// tool, or one that spends an account.
    static func isBindingGated(_ name: String) -> Bool { isOwnerOnly(name) || spentAccountType(name) != nil }

    /// Whether a binding that is not the owner's may be offered and run `name`.
    static func allows(_ name: String, binding: AccessBinding) -> Bool {
        if binding.isOwner { return true }
        if isOwnerOnly(name) { return false }
        if let type = spentAccountType(name) { return CredentialBroker.account(type: type, binding: binding) != nil }
        return true
    }

    /// How a refusal opens. The tool and its class come first: the ledger keeps the first 200 characters of an
    /// outcome, and whoever hits an over-block needs to read which tool and which class closed it (#1309).
    static func refusalLead(tool: String) -> String { "Not run: `\(tool)` is owner-only in the tool class table" }

    /// The same, for a tool that spends one of Iris's accounts (#1088 S1): tool and class first, as above.
    static func spendsLead(tool: String) -> String {
        let type = spentAccountType(tool) ?? "an"
        return "Not run: `\(tool)` spends Iris's own \(type == "github" ? "GitHub" : type) account in the tool class table"
    }

    /// A subagent or evaluator of a non-owner turn never spends an account, granted or not: only the turn itself does.
    static func spendsOffMainRefusal(tool: String) -> String {
        spendsLead(tool: tool) + ", and a subagent or evaluator of a turn that isn't the owner's never spends one."
    }

    /// `profileId` is the conversation's persisted profile id, named only for a session bound to one: a guest-steered
    /// turn's refusal goes back to the guest, so it says "guest-steered" and never a profile id.
    static func refusal(tool: String, binding: AccessBinding, profileId: String? = nil) -> String? {
        guard !allows(tool, binding: binding) else { return nil }
        let origin: String
        if binding.principal == .mcpGuest {
            origin = "guest-steered"
        } else if let profileId {
            origin = "bound to profile `\(profileId)`"
        } else {
            origin = "bound to a non-owner profile"
        }
        if let type = spentAccountType(tool) {
            // The ledger keeps the lead (#1309); what to do goes last, and points at the owner without a step the model
            // could take itself: the exact grant is in docs/github-identity.md, which the owner reads (dev-1's and dev-3's
            // reviews, the Overseer). A guest-steered turn gets none: it can't ask the owner for anything.
            // Not "no approval may make it": an attended host command writing `profiles/` is the owner's call and asks
            // (`writesPolicyStore`), so say whose change it is, not that it's impossible (the review-minder's review).
            let fix = binding.principal == .mcpGuest || type != AccountRef.irisGitHub.type ? "" : " Ask Iris's owner to grant "
                + "this profile the account if it should have it. It's a change to the profile's access, the owner's to "
                + "make, not yours to attempt."
            return spendsLead(tool: tool) + ", and this turn is \(origin), whose access doesn't include that account. "
                + "Only the owner, or a profile granted the account, may use it." + fix
        }
        return refusalLead(tool: tool) + ", and this turn is \(origin), not the owner's. Owner-only tools act as the user "
            + "(their Google and GitHub accounts, jobs, sessions, workspace, added MCP and plugin tools) with no approval step."
    }
}
