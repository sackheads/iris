import Foundation

/// #1897 part 2: one line per gated call in a user-facing conversation (a delegate's under its root), in
/// `logs/approvals.jsonl`: which layer let it run, or why it asked and how the ask ended, so an ask under /yolo or Vibecop
/// can be explained, and a Deny leaves a trace. Fixed words only: the call's shape (`LoopApprovalRecord.shape`, never its
/// arguments), the gate's name (`ApprovalAskReason.Gate`), never a model's reason. Telemetry: no decision reads it.
struct ApprovalRecord: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        /// It ran: `layer` says what approved it, `person` for a click.
        case approved
        /// The person answered Deny.
        case denied
        /// The ask ended unanswered: Stop, or the conversation or its subagent went away.
        case stopped
        /// A subagent's time ran out while its call waited on the person.
        case timedOut
        /// Refused with nobody asked: Vibecop's DENY, the fleet judge, a quiet refusal.
        case refused
        /// An unattended loop's turn held it for the person's Inbox (#1425).
        case held
    }

    var at: Date
    /// The delegation root: the conversation the person sees.
    var conversationId: UUID
    /// The delegate that made the call, when it isn't the root.
    var delegateId: UUID?
    var tool: String
    var shape: String
    /// `LoopApprovalRecord.layer`'s word.
    var layer: String
    var outcome: Outcome
    /// The gate that asked or held it (`ApprovalAskReason.Gate`'s raw value), when one did.
    var reason: String?
    /// Why /yolo, on for the session, didn't cover it (`ApprovalAskReason.YoloGap`).
    var yoloGap: String?
    /// The person had switched /yolo on for the conversation.
    var yolo: Bool
    var vibecop: Bool
    var ownerTurn: Bool
    var role: String?
    /// The fleet judge's class, for a call it judged.
    var judge: String?
    /// Seconds the call waited on the dialog.
    var waitSeconds: Double?

    /// `cancelled`: the call's task was cancelled (Stop, or its subagent torn down) before anything approved it.
    static func outcome(_ source: AppState.ApprovalSource?, probe: LoopApprovalProbe, cancelled: Bool = false) -> Outcome {
        if source != nil { return .approved }
        if probe.held { return .held }
        // Every resolver says how the ask ended; one that didn't took it off the queue unanswered.
        if probe.asked { return probe.askOutcome ?? .stopped }
        // #1930: a Stop while Vibecop was still deciding ends the call before any ask; nothing refused it.
        if cancelled, !probe.deniedByVibecop { return .stopped }
        return .refused
    }

    /// The loop log's word, except where it can't tell a Stop or a timeout from a Deny (#1930): `LoopApprovalRecord`
    /// keeps `person-denied` for every unanswered ask, which `scripts/pilot-tally.sh` reads.
    static func layer(_ source: AppState.ApprovalSource?, probe: LoopApprovalProbe, cancelled: Bool = false) -> String {
        guard source == nil, !probe.held else { return LoopApprovalRecord.layer(source, asked: probe.asked, held: probe.held) }
        if probe.asked {
            switch probe.askOutcome ?? .stopped {
            case .stopped: return "stopped"
            case .timedOut: return "timed-out"
            default: return "person-denied"
            }
        }
        if probe.deniedByVibecop { return "vibecop-denied" }
        return cancelled ? "stopped-before-ask" : "denied"
    }

    /// Set while `requestApprovalSource` records the call, so an ask raised inside it isn't recorded a second time by
    /// `enqueueUserApproval`, which records the asks raised outside the ladder (a gate script, a library read).
    @TaskLocal static var recording = false
}
