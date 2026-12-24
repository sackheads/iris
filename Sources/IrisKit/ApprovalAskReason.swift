import Foundation

/// #1897: why a call asked the person when /yolo, a saved rule or Vibecop might have let it run, for the dialog and the
/// call's pill. Fixed text, picked by the branch of the approval ladder that asked: never a model's words, Vibecop's reason
/// included. The dialog is where the owner decides, and a model reading injected text could argue its case there.
struct ApprovalAskReason: Equatable, Sendable {
    enum Gate: Equatable, Sendable {
        // Hard lines, checked before /yolo.
        case workspaceIrisWrite, accessPolicyWrite, codeHostCommand, jobCreation, reservedForYou
        /// #812: a send out of a conversation that read outside content. /yolo approves it, so it asks only with /yolo off.
        case outsideSend
        // Asks raised outside the ladder.
        case gateScript, libraryRead, vibecopRefineWrite
        // The ladder's end, past the rules and Vibecop.
        case guestTurn, vibecopUnsure, vibecopApprovedAfterDeny, vibecopApprovalNotEnough, writableRootsDamaged, gitTooOld, noVerdict
    }

    /// Why /yolo, on for the session, didn't approve a call that went on down the ladder.
    enum YoloGap: Equatable, Sendable {
        case gitDir, runFile, irisSettings, notYourTurn
    }

    var gate: Gate
    /// For a hard line: /yolo was on, and this gate is checked before it.
    var yoloOn = false
    var yoloGap: YoloGap?

    var text: String {
        let base = switch gate {
        case .workspaceIrisWrite: "It writes into a workspace's .iris folder, which only you approve."
        case .accessPolicyWrite: "It changes an access policy (who may do what), which only you approve."
        case .codeHostCommand: "Commands that reach GitHub or another code host, or a stored credential, always ask on your Mac."
        case .jobCreation: "Creating a job or a folder watch is yours alone to approve."
        case .reservedForYou: "This is one of the calls only you may approve."
        case .outsideSend: "This conversation has read outside content, and this tool sends data out."
        case .gateScript: "A job's gate script asked for you, and only you may approve it."
        case .libraryRead: "No on-device check could read this library note first."
        case .vibecopRefineWrite: "Saving Vibecop guidance for a workspace is yours alone to approve."
        case .guestTurn: "A guest steered this turn, so its calls ask you."
        case .vibecopUnsure: "No saved rule allows it, and Vibecop wasn't sure about it."
        case .vibecopApprovedAfterDeny: "Vibecop approved it, but a command was denied or blocked earlier in this conversation, so commands ask you."
        case .vibecopApprovalNotEnough: "Vibecop approved it, but Iris doesn't let its approval stand in for you on this call, so you decide."
        case .writableRootsDamaged: "Vibecop approved it, but Iris's list of writable folders is damaged, so you decide until it's repaired."
        case .gitTooOld: "Vibecop approved this git read, but this Mac's git is too old to run it the restricted way, so you decide."
        case .noVerdict: "No saved rule allows it, and Vibecop gave no verdict (it's off, or it failed or timed out)."
        }
        let gap: String? = switch yoloGap {
        case .gitDir: "/yolo doesn't cover a write into a .git folder."
        case .runFile: "/yolo doesn't cover a file a program on your Mac runs later."
        case .irisSettings: "/yolo doesn't cover a change to Iris's own settings or permissions."
        case .notYourTurn: "/yolo covers only your own turns."
        case nil: nil
        }
        let overrides = yoloOn ? " /yolo doesn't skip it." : ""
        return [gap, base + overrides].compactMap { $0 }.joined(separator: " ")
    }
}
