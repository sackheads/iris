import Foundation

/// #1897: why a call asked the person when /yolo, a saved rule or Vibecop might have let it run, for the dialog and the
/// call's pill. Fixed text, picked by the branch of the approval ladder that asked: never a model's words, Vibecop's reason
/// included. The dialog is where the owner decides, and a model reading injected text could argue its case there.
struct ApprovalAskReason: Equatable, Sendable {
    /// The raw values are `logs/approvals.jsonl`'s `reason` (#1897): renaming a case renames it there.
    enum Gate: String, Equatable, Sendable {
        // Hard lines, checked before /yolo.
        case workspaceIrisWrite, irisOwnStoreWrite, codeHostCommand, jobCreation, reservedForYou
        /// #812: a send out of a conversation that read outside content. /yolo approves it, so it asks only with /yolo off.
        case outsideSend
        /// #1851: `delegate_external` meets the same gate, on outside content or a peer's message.
        case externalDelegate
        // Asks raised outside the ladder.
        case gateScript, libraryRead, vibecopRefineWrite
        // The ladder's end, past the rules and Vibecop.
        case guestTurn, vibecopUnsure, vibecopApprovedAfterDeny, vibecopApprovalNotEnough, writableRootsDamaged, gitTooOld, noVerdict, vibecopOff
    }

    /// Why /yolo, on for the session, didn't approve a call that went on down the ladder.
    enum YoloGap: String, Equatable, Sendable {
        case gitDir, runFile, irisSettings, notYourTurn, peerMessaged
    }

    var gate: Gate
    /// For a hard line: /yolo was on, and this gate is checked before it.
    var yoloOn = false
    var yoloGap: YoloGap?

    var text: String {
        let base = switch gate {
        case .workspaceIrisWrite: "It writes into a workspace's .iris folder, which only you approve."
        // Every store `PolicyStores.commandNamesStore` names: the access policies, Iris's protected folders and its own
        // memory, skills and rules (Iris's review).
        case .irisOwnStoreWrite: "It changes Iris's own settings, access policies, memory, skills or rules, which only you approve."
        // `HostVCSCommands.needsPerson`: a code host or a credential, and a git run another way (a path, a wrapper, `-c`, a
        // GIT_ variable), which could reach either.
        case .codeHostCommand: "This command reaches GitHub or another code host, reads a stored credential, or runs git with its own config, environment or path, so it asks on your Mac."
        case .jobCreation: "Creating a job or a folder watch is yours alone to approve."
        case .reservedForYou: "This is one of the calls only you may approve."
        case .outsideSend: "This conversation has read outside content, and this tool sends data out."
        case .externalDelegate: "This conversation has read outside content or another session's message, and this tool hands a task to an agent CLI on your Mac."
        case .gateScript: "You review a job's script, or the check that decides when it runs, before the job is created."
        // Both scopes: a library set to on-device checks, and every tool result while the library list can't be read.
        case .libraryRead: "This text needs an on-device check, and none could judge it first."
        case .vibecopRefineWrite: "Saving Vibecop guidance for a workspace is yours alone to approve."
        case .guestTurn: "A guest steered this turn, so its calls ask you."
        case .vibecopUnsure: "No saved rule allows it, and Vibecop wasn't sure about it."
        case .vibecopApprovedAfterDeny: "Vibecop approved it, but a command was denied or blocked earlier in this conversation, so commands ask you."
        case .vibecopApprovalNotEnough: "Vibecop approved it, but Iris doesn't let its approval stand in for you on this call, so you decide."
        case .writableRootsDamaged: "Vibecop approved it, but Iris's list of writable folders is damaged, so you decide until it's repaired."
        case .gitTooOld: "Vibecop approved this git read, but Iris couldn't confirm this Mac's git can run it the restricted way, so you decide."
        case .noVerdict: "No saved rule allows it, and Vibecop gave no verdict (it failed or timed out)."
        case .vibecopOff: "No saved rule allows it, and Vibecop is off."
        }
        let gap: String? = switch yoloGap {
        case .gitDir: "/yolo doesn't cover a write into a .git folder."
        case .runFile: "/yolo doesn't cover a file a program on your Mac runs later."
        case .irisSettings: "/yolo doesn't cover a change to Iris's own settings or permissions."
        case .notYourTurn: "/yolo covers only your own turns."
        case .peerMessaged: "/yolo ended here when another session messaged this conversation."
        case nil: nil
        }
        let overrides = yoloOn ? " /yolo doesn't skip it." : ""
        return [gap, base + overrides].compactMap { $0 }.joined(separator: " ")
    }
}
