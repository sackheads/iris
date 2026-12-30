import CryptoKit
import Foundation
import GRDB

/// #1921 part 2: an outbound call a job run proposed instead of making. A run that has read outside content (Gmail, a
/// fetched page) never sends anything itself: each `ask_peer`, MCP write or Google write it makes is kept here, frozen
/// as it was asked, and one Inbox item per run shows them all. Brian declines any of them, then approves the rest with
/// one tap; each approved call runs as his own act, through `JobRunner.runProposal`, never by re-running the model.
struct JobProposal: Equatable, Sendable {
    enum State: String, Sendable { case pending, declined, running, ran, failed }

    let id: UUID
    let runId: UUID
    let jobId: UUID
    let jobName: String
    /// The order the run proposed them in, from 1; approval runs them in this order.
    let seq: Int
    let call: BlockedCall
    var state: State
    var outcome: String?
    var decidedAt: Date?
}

/// What one run proposed, for the Inbox item, and how many more it tried past the cap.
struct RunProposals: Equatable, Sendable {
    var calls: [BlockedCall] = []
    var refusedPastCap = 0
}

enum JobProposals {
    /// At most this many proposals a run (planner): a model told "proposed, not sent" can keep proposing.
    static let perRunCap = 20

    static func proposedResult(tool: String) -> String {
        "Proposed, not sent: \(OutboundTools.shownName(tool)) runs only if the owner approves it in the Inbox, after this run ends. Don't propose it again."
    }

    /// What a job run proposes rather than makes: an outbound call (an MCP write, a Google write, `ask_peer`). Not
    /// `search_web`, whose answer would reach nobody once the run has ended, and not `vcs`, which is outbound only on a
    /// turn the owner typed. Everything else a read-only job can't do stays a profile denial that ends its turn.
    static func isProposable(_ name: String, readOnlyMCPTools: Set<String>) -> Bool {
        name != OutboundTools.searchWeb && OutboundTools.isOutbound(name, readOnlyMCPTools: readOnlyMCPTools)
    }

    static let answerDisclosure = "Your answer goes to no session: Iris runs each call you approve itself, once, as shown, and the job doesn't resume."
    static let pickAnOptionRefusal = "Pick Approve or Decline all: a written answer alone doesn't run or decline these calls."

    static let capReachedResult = "Not sent: proposal limit reached for this run. Nothing more can be proposed until the next run."

    /// The set a rendered item stands for: each proposal's id and frozen call, in order. Approve refuses a set that
    /// differs from the one shown, so a proposal added after the item was rendered is never covered by that tap.
    static func version(_ proposals: [JobProposal]) -> String {
        let canonical = proposals.sorted { $0.seq < $1.seq }.map { p -> String in
            let call = (try? JobLedger.encodeJSON(p.call)) ?? ""
            return "\(p.id.uuidString)\u{0}\(call)"
        }.joined(separator: "\u{1}")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The `job_run_proposals` rows and the Inbox item each run's set is bound to. No foreign key to `job_runs`: a pending
/// proposal outlives its run row's retention, since a proposal stays until it's answered (planner: no expiry).
final class JobProposalStore: Sendable {
    private let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) { self.writer = writer }

    /// Stores a run's proposals, numbered from `firstSeq` in the order given.
    @discardableResult
    func insert(runId: UUID, jobId: UUID, jobName: String, calls: [BlockedCall], from firstSeq: Int = 1) throws -> [JobProposal] {
        let proposals = calls.enumerated().map { index, call in
            JobProposal(id: UUID(), runId: runId, jobId: jobId, jobName: jobName, seq: firstSeq + index, call: call,
                        state: .pending, outcome: nil, decidedAt: nil)
        }
        try writer.write { db in
            for p in proposals {
                try db.execute(sql: """
                    INSERT INTO job_run_proposals (id, runId, jobId, jobName, seq, callJSON, state)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [p.id.uuidString, runId.uuidString, jobId.uuidString, jobName, p.seq,
                                     try JobLedger.encodeJSON(p.call), p.state.rawValue])
            }
        }
        return proposals
    }

    func proposals(runId: UUID) throws -> [JobProposal] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM job_run_proposals WHERE runId = ? ORDER BY seq",
                             arguments: [runId.uuidString]).compactMap(Self.decode)
        }
    }

    func proposal(id: UUID) throws -> JobProposal? {
        try writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM job_run_proposals WHERE id = ?", arguments: [id.uuidString]).flatMap(Self.decode)
        }
    }

    /// Declines one pending proposal: true exactly once. A declined call is never run, by any later answer.
    func decline(id: UUID, at: Date) throws -> Bool {
        try transition(id: id, to: .declined, at: at)
    }

    /// Claims one pending proposal's single run: true exactly once, so two taps, a race or a replay can't run it twice.
    func claim(id: UUID, at: Date) throws -> Bool {
        try transition(id: id, to: .running, at: at)
    }

    /// Records a claimed proposal's result.
    func finish(id: UUID, ran: Bool, outcome: String) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job_run_proposals SET state = ?, outcome = ? WHERE id = ? AND state = ?",
                           arguments: [(ran ? JobProposal.State.ran : .failed).rawValue, outcome, id.uuidString,
                                       JobProposal.State.running.rawValue])
        }
    }

    private func transition(id: UUID, to state: JobProposal.State, at: Date) throws -> Bool {
        try writer.write { db in
            try db.execute(sql: "UPDATE job_run_proposals SET state = ?, decidedAt = ? WHERE id = ? AND state = ?",
                           arguments: [state.rawValue, at, id.uuidString, JobProposal.State.pending.rawValue])
            return db.changesCount > 0
        }
    }

    /// Binds a run's set to the Inbox item that shows it, with the version shown.
    func bind(itemId: String, runId: UUID, version: String, refusedPastCap: Int) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT INTO inbox_job_proposals (itemId, runId, version, refusedPastCap) VALUES (?, ?, ?, ?)",
                           arguments: [itemId, runId.uuidString, version, refusedPastCap])
        }
    }

    /// The Inbox item a run's proposals were raised in, if any.
    func itemId(runId: UUID) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT itemId FROM inbox_job_proposals WHERE runId = ?", arguments: [runId.uuidString])
        }
    }

    /// The run, version and cap count bound to `itemId`, if it is a job's proposals item.
    func binding(itemId: String) throws -> (runId: UUID, version: String, refusedPastCap: Int)? {
        try writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM inbox_job_proposals WHERE itemId = ?", arguments: [itemId]),
                  let runId = UUID(uuidString: row["runId"] as String? ?? ""),
                  let version = row["version"] as String? else { return nil }
            return (runId, version, row["refusedPastCap"] as Int? ?? 0)
        }
    }

    private static func decode(_ row: Row) -> JobProposal? {
        guard let id = UUID(uuidString: row["id"] as String? ?? ""),
              let runId = UUID(uuidString: row["runId"] as String? ?? ""),
              let jobId = UUID(uuidString: row["jobId"] as String? ?? ""),
              let json = (row["callJSON"] as String?)?.data(using: .utf8),
              let call = try? JSONDecoder().decode(BlockedCall.self, from: json),
              let seq = row["seq"] as Int? else { return nil }
        // An unknown state reads as `failed`: never offered again, never run.
        let state = JobProposal.State(rawValue: row["state"] as String? ?? "") ?? .failed
        return JobProposal(id: id, runId: runId, jobId: jobId, jobName: row["jobName"] as String? ?? "", seq: seq, call: call,
                           state: state, outcome: row["outcome"] as String?, decidedAt: row["decidedAt"] as Date?)
    }
}

extension JobProposals {
    static let approveAllOption = "approve_proposals"
    static let declineAllOption = "decline_proposals"

    static func itemTitle(job: String, count: Int) -> String {
        "\"\(job)\" proposes \(count == 1 ? "1 call" : "\(count) calls") for your yes"
    }

    /// One proposal as the item shows it: the tool (or peer) and every argument, in full.
    static func proposalText(_ p: JobProposal) -> String {
        let target = p.call.toolName == AskPeerTool.name
            ? "a message to the peer \(p.call.args["peer"]?.stringValue ?? "(none)")"
            : "`\(OutboundTools.shownName(p.call.toolName))`"
        let arguments = UnattendedLoop.argumentsText(p.call)
        return "\(p.seq). \(target)\n\n" + (arguments.isEmpty ? "(no arguments)" : arguments)
    }

    static func itemSituation(job: String, proposals: [JobProposal], tooLong: [Int], refusedPastCap: Int) -> String {
        var text = "The job \"\(job)\" read outside content in its run, so nothing it wanted to send was sent. It proposed these instead. "
            + "Decline any you don't want, then approve the rest: each runs exactly as shown, as your own act, once.\n\n"
            + proposals.map(proposalText).joined(separator: "\n\n---\n\n")
        if !tooLong.isEmpty {
            text += "\n\nNot offered (too long to show here in full, so they can't be approved): "
                + tooLong.map(String.init).joined(separator: ", ") + "."
        }
        if refusedPastCap > 0 {
            text += "\n\nThe run tried \(refusedPastCap) more past the limit of \(perRunCap) a run; those weren't kept."
        }
        return text
    }
}

extension AppState {
    /// #1921 part 2: one Inbox item for a run's proposals, bound to the run and the set it shows. A proposal whose
    /// arguments are too long to show in full is declined at once: Brian approves only what he read.
    @discardableResult
    func raiseJobProposalsItem(runConversationId: UUID, runId: UUID, jobId: UUID, jobName: String,
                               proposals runProposals: RunProposals) -> String? {
        guard !runProposals.calls.isEmpty || runProposals.refusedPastCap > 0 else { return nil }
        do {
            var proposals = try store.proposals.insert(runId: runId, jobId: jobId, jobName: jobName, calls: runProposals.calls)
            var tooLong: [Int] = []
            for (index, p) in proposals.enumerated()
            where UnattendedLoop.argumentsText(p.call).count > UnattendedLoop.argumentsShownLimit {
                _ = try store.proposals.decline(id: p.id, at: Date())
                proposals[index].state = .declined
                tooLong.append(p.seq)
            }
            let shown = proposals.filter { $0.state == .pending }
            let options = shown.isEmpty ? [InboxOption(id: JobProposals.declineAllOption, label: "OK", pros: [], cons: [])]
                // No count in the label: it is frozen with the item, and a row declined since would make one wrong.
                : [InboxOption(id: JobProposals.approveAllOption, label: shown.count == 1 ? "Approve it" : "Approve the rest",
                               pros: [], cons: []),
                   InboxOption(id: JobProposals.declineAllOption, label: "Decline all", pros: [], cons: [])]
            let chain = inboxOwnerChain(for: runConversationId)
            let label = conversations.first(where: { $0.id == runConversationId }).map(Self.inboxEmitterLabel(for:)) ?? jobName
            let now = Date()
            let item = InboxItem(id: try store.inbox.newItemId(), threadId: try store.inbox.newThreadId(ownerChain: chain),
                                 ownerChain: chain, emitter: runConversationId, emitterLabel: label,
                                 title: JobProposals.itemTitle(job: jobName, count: proposals.count),
                                 situation: JobProposals.itemSituation(job: jobName, proposals: shown, tooLong: tooLong,
                                                                       refusedPastCap: runProposals.refusedPastCap),
                                 options: options, responseMode: .optionsAndFreeform, routeBack: [], notify: [],
                                 deadline: nil, vetoDefaultOptionId: nil, emitterTainted: true,
                                 state: .open, createdAt: now, lastActivityAt: now, answer: nil)
            guard case .success(let created) = try store.inbox.createItem(item, question: item.situation) else { return nil }
            try store.proposals.bind(itemId: created.id, runId: runId, version: JobProposals.version(proposals),
                                     refusedPastCap: runProposals.refusedPastCap)
            bumpInboxRevision()
            return created.id
        } catch {
            print("[Inbox] couldn't raise the proposals item for \(jobName)'s run: \(error)")
            return nil
        }
    }

    /// One line of `logs/approvals.jsonl` for the owner's answer to one proposal (#1921 part 2).
    func recordProposalDecision(_ p: JobProposal, approved: Bool) {
        approvalSink(ApprovalRecord(
            at: Date(), conversationId: p.runId, delegateId: nil, tool: p.call.toolName,
            shape: LoopApprovalRecord.shape(tool: p.call.toolName, details: OutboundTools.approvalDetails(tool: p.call.toolName, args: p.call.args)),
            layer: "inbox-proposal", outcome: approved ? .approved : .denied, reason: nil, yoloGap: nil, yolo: false,
            vibecop: false, ownerTurn: true, role: nil, judge: nil, waitSeconds: nil))
    }
}

extension AppState {
    /// #1921 part 2: the owner declines one proposal from the item, before approving the rest. Final: never run.
    @discardableResult
    func declineProposal(id: UUID) -> Bool {
        guard let proposal = (try? store.proposals.proposal(id: id)) ?? nil,
              (try? store.proposals.decline(id: id, at: Date())) == true else { return false }
        recordProposalDecision(proposal, approved: false)
        // The last one declined leaves nothing to approve: the item closes rather than go on offering an approve.
        let rest = (try? store.proposals.proposals(runId: proposal.runId)) ?? []
        if !rest.contains(where: { $0.state == .pending }), let itemId = (try? store.proposals.itemId(runId: proposal.runId)) ?? nil {
            _ = try? store.inbox.setState(itemId: itemId, .closed)
        }
        bumpInboxRevision()
        return true
    }
}
