import Foundation

/// What let a tool call run, kept on its pill's message (#599): which layer said yes and why, so
/// "why did this run without asking?" can be answered from the transcript afterwards. Its own
/// small type rather than `AppState.ApprovalSource`, so a case added to that enum later cannot
/// make a stored message unreadable, and a rule edited or removed later does not change what the
/// record says: the rule's text is copied in when it matched.
struct ToolApproval: Codable, Equatable, Sendable {
    enum Layer: String, Codable, Sendable {
        case person, autoApprove, allowlist, grant, graderCheck, vibecop, vibecopRestricted
        /// #1534: the fleet judge approved a loop role's call in its own workspace.
        case fleetJudge
        /// #1099: YOLO mode is on for this session, so an ordinary tool call runs without asking.
        /// `irisWrite` and `policyWrite` (#1115/#1229) still resolve through the person, and so does
        /// `humanOnly` -- except the #812 tainted-outbound-send gate, which is also `humanOnly` but
        /// keeps its own YOLO bypass (`offersConversationAllow`), same status-quo-by-design as #813's
        /// context-hold (Brian's ruling, #1230).
        case yolo
        /// #812: an outbound tool the person exempted, for the conversation or for the job.
        case exemption
        /// The tool has no approval step: nobody was asked, and nothing had to say yes.
        case ungated
        /// Read from a newer build: shown as an approval it cannot name.
        case unknown
    }

    var layer: Layer
    /// Vibecop's reason, the matched rule's details, the granted mount, or the grader's kind.
    var detail: String?
    /// For `allowlist`: `irisHome`, `global` or `project`.
    var scope: String?
    /// The command or path a BeforeTool hook rewrote the call to, before its approval (#647): what
    /// was approved and what ran, in full.
    var hookRewrite: String?
    /// For `person`: why it asked them though /yolo, a rule or Vibecop might have let it run (#1897), in Iris's fixed
    /// words, copied in when it asked. Its own field, never `detail`, which holds what an approving layer said.
    var asked: String?

    init(layer: Layer, detail: String? = nil, scope: String? = nil, asked: String? = nil) {
        self.layer = layer
        self.detail = detail
        self.scope = scope
        self.asked = asked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layer = (try? c.decodeIfPresent(Layer.self, forKey: .layer)) ?? .unknown
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        scope = try c.decodeIfPresent(String.self, forKey: .scope)
        hookRewrite = try c.decodeIfPresent(String.self, forKey: .hookRewrite)
        asked = try c.decodeIfPresent(String.self, forKey: .asked)
    }

    static let ungated = ToolApproval(layer: .ungated)

    init(_ source: AppState.ApprovalSource) {
        switch source {
        case .person(let asked):
            self.init(layer: .person, asked: asked?.text)
        case .yolo:
            self.init(layer: .yolo)
        case .autoApprove(let vibecop):
            self.init(layer: .autoApprove, detail: vibecop)
        case .allowlist(let match):
            // #1102: a prefix rule covers more than its text, so its record says so.
            let detail = match.rule.map { rule in
                rule.isPrefix
                    ? "\(rule.toolName) " + rule.details.components(separatedBy: "; ").map { $0 + " …" }.joined(separator: "; ")
                    : "\(rule.toolName) \(rule.details)"
            }
            self.init(layer: .allowlist, detail: detail, scope: match.scope.rawValue)
        case .grant(let mount):
            self.init(layer: .grant, detail: mount)
        case .graderCheck(let kind):
            self.init(layer: .graderCheck, detail: kind.rawValue)
        case .vibecop(let reason):
            self.init(layer: .vibecop, detail: reason)
        case .vibecopRestricted(_, let reason, _):
            self.init(layer: .vibecopRestricted, detail: reason)
        case .fleetJudge(_, _, let reason):
            self.init(layer: .fleetJudge, detail: reason)
        }
    }

    /// Vibecop's reason is a model's text: shown plain, and only so much of it.
    static let reasonLimit = 200

    private var shownDetail: String? {
        guard let detail, !detail.isEmpty else { return nil }
        let flat = detail.replacingOccurrences(of: "\n", with: " ")
        return flat.count > Self.reasonLimit ? String(flat.prefix(Self.reasonLimit)) + "…" : flat
    }

    /// What the pill, its tooltip and an export say. For a person's approval, why it asked them (#1897), or nil when no
    /// gate was named and no hook rewrote the call: the dialog they answered is its record.
    var line: String? {
        let rewrite = hookRewrite.map { "Your BeforeTool hook changed this call before it was approved; it ran: \($0)" }
        guard let base = layerLine else { return rewrite }
        return rewrite.map { base + " " + $0 } ?? base
    }

    private var layerLine: String? {
        switch layer {
        case .person:
            return asked.map { "Asked you: \($0)" }
        case .yolo:
            return "Approved (YOLO mode)."
        case .ungated:
            return "No approval needed for this tool (nobody was asked)."
        case .exemption:
            return detail == "job"
                ? "Exempted for this job when you approved it (or with /jobs exempt): it sends without asking."
                : "You allowed this tool in this conversation: it sends without asking."
        case .autoApprove:
            return "Auto-approve is on (headless run)." + (shownDetail.map { " Vibecop's verdict, not used: \($0)" } ?? "")
        case .allowlist:
            let place = switch scope {
            case "irisHome": "Iris's own folder"
            case "project": "this project's rules"
            default: "your global rules"
            }
            if let rule = shownDetail { return "Allowed by a rule in \(place): \(rule)" }
            return "Allowed: it is inside \(place)."
        case .grant:
            if let mount = shownDetail { return "Allowed by this job run's sandbox grant: \(mount)" }
            return "Allowed by this job run's sandbox grant: a command in the sandbox."
        case .graderCheck:
            return detail == AppState.GraderApproval.read.rawValue
                ? "A read inside the workspace you approved when you locked the goal."
                : "A check you approved when you locked the goal."
        case .vibecop:
            return "Approved by Vibecop" + (shownDetail.map { ": \($0)" } ?? ".")
        case .vibecopRestricted:
            return "Approved by Vibecop as a read-only command, run with a restricted shell"
                + (shownDetail.map { ": \($0)" } ?? ".")
        case .fleetJudge:
            return "Approved by the fleet judge (Settings: Judge fleet loops' calls)" + (shownDetail.map { ": \($0)" } ?? ".")
        case .unknown:
            return "Approved without asking (by a layer this version of Iris does not know)."
        }
    }
}
