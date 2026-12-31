import Combine
import CryptoKit
import Foundation
import Network
import SwiftUI

enum ChatRole: String, Codable, Sendable, Equatable {
    case user
    case agent
    case system
    /// Deterministic slash-command output rendered as Markdown, not attributed to Iris.
    case command
    /// A background job run's outcome (#187), carrying an `EventCard` as JSON in its content and
    /// drawn as a one-line card. Never wakes a model turn, never indexed for search.
    case event
}

struct ChatMessage: Identifiable, Codable, Sendable, Equatable {
    var id = UUID()
    let role: ChatRole
    var content: String
    var attachments: [FileAttachment] = []
    /// On a tool call's pill message: what let it run (#599). nil on every other message, and on
    /// a call from before #599.
    var approval: ToolApproval? = nil

    enum CodingKeys: String, CodingKey {
        case id, role, content, attachments, approval
    }

    init(id: UUID = UUID(), role: ChatRole, content: String, attachments: [FileAttachment] = [],
         approval: ToolApproval? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.attachments = attachments
        self.approval = approval
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try container.decode(ChatRole.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        attachments = try container.decodeIfPresent([FileAttachment].self, forKey: .attachments) ?? []
        // Supplementary: one that does not decode leaves the message without it, not unreadable.
        approval = (try? container.decodeIfPresent(ToolApproval.self, forKey: .approval)) ?? nil
    }
}

struct TokenUsage: Codable, Equatable, Sendable {
    var promptTokenCount: Int = 0
    var candidatesTokenCount: Int = 0
    var totalTokenCount: Int = 0
    /// Cumulative cache-hit tokens across the conversation (5a). nil until a provider first
    /// reports a value: unknown is not the same as zero (spec §0.4), and a zero persisted here
    /// could never later be told apart from a real zero.
    var cacheReadTokenCount: Int? = nil
    var cacheWriteTokenCount: Int? = nil
    /// The 1-hour share of `cacheWriteTokenCount` (5c §0.6). nil until a provider reports a split.
    /// Persists inside the existing `conversations.tokenUsage` JSON column.
    var cacheWrite1hTokenCount: Int? = nil
    /// The share of `cacheReadTokenCount` a run's delegated subagents read (#370), set only by
    /// `runUsage(for:)`. Transient: left out of `CodingKeys`, so it is never persisted.
    var delegatedCacheReadTokenCount: Int = 0
    /// What a run's subagents on other models spent, per model (#239 3b), set only by
    /// `runUsage(for:)`. Transient like the field above.
    var delegatedCharges: [DelegatedCharge] = []
    /// What each model on this conversation's own rounds spent, at the rate in force when it was
    /// spent (#1057). Bounded by `maxModelBuckets`, never by conversation length. Usage recorded
    /// before this existed, or with no model to name (a guard call), sits only in the totals above.
    var byModel: [ModelUsageBucket] = []
    static let maxModelBuckets = 16
    /// The last `maxTurns` user turns, each charged to one `byModel` bucket and so priced at that
    /// bucket's stored rate (#1146). Bounded like the ledger, never by conversation length: an older
    /// turn is dropped, and its spend stays in the totals. Only rounds charged to a bucket appear.
    var turns: [TurnUsage] = []
    static let maxTurns = 200
    /// How many user turns have been numbered, so the next one is `turnCount + 1` and a number is
    /// never reused after the cap drops the oldest.
    var turnCount = 0

    /// The weighted figure a budget reads: this usage at `provider`/`model`'s weights, plus the
    /// other models' charges, already converted to the primary's weighted tokens.
    func weighted(provider: String?, model: String?) -> Int {
        CostWeights.weighted(components, provider: provider, model: model) + delegatedCharges.reduce(0) { $0 + $1.weighted }
    }

    /// #1667: the sentence a budget stop adds when another model's charge in this figure was priced at an estimated rate,
    /// so a run stopped by a stand-in rate says so; nil when every charge had a known rate.
    var estimatedRateNote: String? {
        guard let charge = delegatedCharges.first(where: \.estimated) else { return nil }
        return "The spend counts \(charge.model) at an estimated rate (\(charge.note ?? "no exact rate is known for it, so a high stand-in rate was used; set its rate in Settings for an accurate charge"))."
    }

    enum CodingKeys: String, CodingKey {
        case promptTokenCount, candidatesTokenCount, totalTokenCount, cacheReadTokenCount, cacheWriteTokenCount
        case cacheWrite1hTokenCount, byModel, turns, turnCount
    }

    init(promptTokenCount: Int = 0, candidatesTokenCount: Int = 0, totalTokenCount: Int = 0,
         cacheReadTokenCount: Int? = nil, cacheWriteTokenCount: Int? = nil, cacheWrite1hTokenCount: Int? = nil) {
        self.promptTokenCount = promptTokenCount
        self.candidatesTokenCount = candidatesTokenCount
        self.totalTokenCount = totalTokenCount
        self.cacheReadTokenCount = cacheReadTokenCount
        self.cacheWriteTokenCount = cacheWriteTokenCount
        self.cacheWrite1hTokenCount = cacheWrite1hTokenCount
    }

    /// This usage as the weight table prices it (5c §0.5). Output is `total - prompt` when that
    /// is larger than `candidates`: Gemini's total includes thinking tokens, billed as output.
    var components: UsageComponents {
        UsageComponents(prompt: promptTokenCount,
                        output: max(candidatesTokenCount, totalTokenCount - promptTokenCount),
                        cacheRead: cacheReadTokenCount ?? 0,
                        cacheWrite: cacheWriteTokenCount ?? 0,
                        cacheWrite1h: cacheWrite1hTokenCount ?? 0,
                        delegatedCacheRead: delegatedCacheReadTokenCount)
    }

    /// Lenient decoder (invariant 1): the synthesized `Decodable` ignores these defaults for
    /// non-Optional fields and throws `keyNotFound` on any absent key, which `ConversationStore`
    /// catches at the row level and skips the WHOLE conversation, not just this field (#204 --
    /// the confirmed case that motivated auditing every persisted type). The cache fields are
    /// Optional, so an absent key decodes to nil directly rather than to a `?? 0` fallback: a
    /// pre-5a conversation has never reported a cache count, and nil is what that means.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        promptTokenCount = try c.decodeIfPresent(Int.self, forKey: .promptTokenCount) ?? 0
        candidatesTokenCount = try c.decodeIfPresent(Int.self, forKey: .candidatesTokenCount) ?? 0
        totalTokenCount = try c.decodeIfPresent(Int.self, forKey: .totalTokenCount) ?? 0
        cacheReadTokenCount = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokenCount)
        cacheWriteTokenCount = try c.decodeIfPresent(Int.self, forKey: .cacheWriteTokenCount)
        cacheWrite1hTokenCount = try c.decodeIfPresent(Int.self, forKey: .cacheWrite1hTokenCount)
        byModel = try c.decodeIfPresent([ModelUsageBucket].self, forKey: .byModel) ?? []
        turns = try c.decodeIfPresent([TurnUsage].self, forKey: .turns) ?? []
        turnCount = try c.decodeIfPresent(Int.self, forKey: .turnCount) ?? 0
    }

    /// Leaves an empty ledger and turn list out, so the entries of both, which hold a `TokenUsage`
    /// of their own, do not each carry two empty arrays.
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(promptTokenCount, forKey: .promptTokenCount)
        try c.encode(candidatesTokenCount, forKey: .candidatesTokenCount)
        try c.encode(totalTokenCount, forKey: .totalTokenCount)
        try c.encodeIfPresent(cacheReadTokenCount, forKey: .cacheReadTokenCount)
        try c.encodeIfPresent(cacheWriteTokenCount, forKey: .cacheWriteTokenCount)
        try c.encodeIfPresent(cacheWrite1hTokenCount, forKey: .cacheWrite1hTokenCount)
        if !byModel.isEmpty { try c.encode(byModel, forKey: .byModel) }
        if !turns.isEmpty { try c.encode(turns, forKey: .turns) }
        if turnCount != 0 { try c.encode(turnCount, forKey: .turnCount) }
    }

    /// Adds one call's counts. Unknown is not zero (5a §0.4): a nil cache count leaves the field as it was.
    mutating func add(_ usage: UsageMetadata) {
        promptTokenCount += usage.promptTokenCount ?? 0
        candidatesTokenCount += usage.candidatesTokenCount ?? 0
        totalTokenCount += usage.totalTokenCount ?? 0
        if let read = usage.cacheReadTokens { cacheReadTokenCount = (cacheReadTokenCount ?? 0) + read }
        if let write = usage.cacheWriteTokens { cacheWriteTokenCount = (cacheWriteTokenCount ?? 0) + write }
        if let write1h = usage.cacheWrite1hTokens { cacheWrite1hTokenCount = (cacheWrite1hTokenCount ?? 0) + write1h }
    }

    /// Charges a call to the bucket for `provider`/`model` at `rate`, opening one if there is room.
    /// A call that finds no room is left in the totals alone, which is the unattributed share.
    /// `turn`: the user turn's number; the call is then also charged to that turn's entry for the
    /// bucket (#1146), which rounds of one turn on one model share.
    /// The call is priced at `rate` for its own prompt (#1607): one over a long-context threshold is charged, and
    /// bucketed, at the long-context rates, and a bucket's stored rate is always flat.
    mutating func record(_ usage: UsageMetadata, provider: String, model: String, rate: ResolvedRate, turn: Int? = nil) {
        let prompt = usage.promptTokenCount ?? 0
        let longAbove = rate.rates.longContext.flatMap { prompt > $0.above ? $0.above : nil }
        let rate = rate.forPrompt(prompt)
        let index: Int
        if let i = byModel.firstIndex(where: { $0.matches(provider: provider, model: model, rate: rate) }) {
            byModel[i].usage.add(usage)
            index = i
        } else if byModel.count < Self.maxModelBuckets {
            var bucket = ModelUsageBucket(provider: provider, model: model, rate: rate)
            bucket.longContextAbove = longAbove
            bucket.usage.add(usage)
            byModel.append(bucket)
            index = byModel.count - 1
        } else {
            return
        }
        guard let turn else { return }
        // The buckets only ever append, so an index stays the bucket it named. A turn's entries are
        // the newest ones, so only the tail is searched.
        if let i = turns.lastIndex(where: { $0.turn <= turn && $0.bucket == index }), turns[i].turn == turn {
            turns[i].usage.add(usage)
            return
        }
        var entry = TurnUsage(turn: turn, bucket: index)
        entry.usage.add(usage)
        turns.append(entry)
        if turns.count > Self.maxTurns { turns.removeFirst(turns.count - Self.maxTurns) }
    }

    /// The totals less every bucket: what no model was recorded for. Zero when the ledger covers all of it.
    var unattributed: TokenUsage {
        func rest(_ total: Int?, _ parts: [Int?]) -> Int? {
            guard let total else { return nil }
            return max(0, total - parts.reduce(0) { $0 + ($1 ?? 0) })
        }
        let usage = byModel.map(\.usage)
        return TokenUsage(promptTokenCount: rest(promptTokenCount, usage.map(\.promptTokenCount)) ?? 0,
                          candidatesTokenCount: rest(candidatesTokenCount, usage.map(\.candidatesTokenCount)) ?? 0,
                          totalTokenCount: rest(totalTokenCount, usage.map(\.totalTokenCount)) ?? 0,
                          cacheReadTokenCount: rest(cacheReadTokenCount, usage.map(\.cacheReadTokenCount)),
                          cacheWriteTokenCount: rest(cacheWriteTokenCount, usage.map(\.cacheWriteTokenCount)),
                          cacheWrite1hTokenCount: rest(cacheWrite1hTokenCount, usage.map(\.cacheWrite1hTokenCount)))
    }
}

/// One user turn's spend on one model (#1146): `bucket` indexes `TokenUsage.byModel`, whose stored
/// rate prices it. Rounds of the turn on that model are summed.
struct TurnUsage: Codable, Equatable, Sendable {
    var turn: Int
    var bucket: Int
    var at = Date()
    /// Never itself carries a ledger or a turn list.
    var usage = TokenUsage()

    init(turn: Int, bucket: Int, at: Date = Date()) {
        self.turn = turn
        self.bucket = bucket
        self.at = at
    }

    /// Lenient (invariant 1).
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turn = try c.decodeIfPresent(Int.self, forKey: .turn) ?? 0
        bucket = try c.decodeIfPresent(Int.self, forKey: .bucket) ?? 0
        at = try c.decodeIfPresent(Date.self, forKey: .at) ?? Date(timeIntervalSince1970: 0)
        usage = try c.decodeIfPresent(TokenUsage.self, forKey: .usage) ?? TokenUsage()
    }
}

/// One model's share of a conversation's usage, with the rate it was priced at when it was spent,
/// so a later price-list change or tier switch never rewrites what it cost (#1057).
struct ModelUsageBucket: Codable, Equatable, Sendable {
    var provider: String
    var model: String
    /// Never itself carries a ledger.
    var usage: TokenUsage = TokenUsage()
    var rates: TokenRates
    var rateSource: RateSource
    var rateAsOf: String?
    var rateEstimated: Bool
    var rateNote: String?
    /// The threshold this bucket's calls were each over, when they paid a long-context price (#1607); nil otherwise.
    var longContextAbove: Int?

    /// How the bucket is named wherever it's shown: a long-context one says so, so two rows for one model at two
    /// prices don't read as a double charge.
    var title: String { longContextAbove.map { "\(model) (prompts over \($0 / 1_000)K)" } ?? model }

    init(provider: String, model: String, rate: ResolvedRate) {
        self.provider = provider
        self.model = model
        rates = rate.rates
        rateSource = rate.source
        rateAsOf = rate.asOf
        rateEstimated = rate.estimated
        rateNote = rate.note
    }

    var rate: ResolvedRate {
        ResolvedRate(rates: rates, source: rateSource, asOf: rateAsOf, estimated: rateEstimated, note: rateNote)
    }

    func matches(provider: String, model: String, rate: ResolvedRate) -> Bool {
        self.provider == provider && self.model == model && rates == rate.rates && rateSource == rate.source
    }

    /// Lenient (invariant 1). A rate source this build does not know reads as the fallback.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        usage = try c.decodeIfPresent(TokenUsage.self, forKey: .usage) ?? TokenUsage()
        rates = try c.decodeIfPresent(TokenRates.self, forKey: .rates) ?? TokenRates(input: 0, output: 0, cacheRead: 0, cacheWrite: nil)
        rateSource = (try? c.decodeIfPresent(RateSource.self, forKey: .rateSource)) ?? .fallback
        rateAsOf = try c.decodeIfPresent(String.self, forKey: .rateAsOf)
        rateEstimated = try c.decodeIfPresent(Bool.self, forKey: .rateEstimated) ?? true
        rateNote = try c.decodeIfPresent(String.self, forKey: .rateNote)
        longContextAbove = try c.decodeIfPresent(Int.self, forKey: .longContextAbove)
    }
}

/// A2A 0.3 `AgentSkill` (#469 §4.4): something a role-holder will do on request.
struct AgentSkill: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var description: String
    var tags: [String] = []
    var examples: [String] = []

    init(id: String, name: String, description: String, tags: [String] = [], examples: [String] = []) {
        self.id = id; self.name = name; self.description = description
        self.tags = tags; self.examples = examples
    }

    enum CodingKeys: String, CodingKey { case id, name, description, tags, examples }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        examples = try c.decodeIfPresent([String].self, forKey: .examples) ?? []
    }
}

/// A2A-shaped identity a session advertises to its peers (#185 §4, #469 §4). Distinct from
/// `title`, which is the user's name for the chat: the card is what the agent is doing *now*.
/// `name`, `description` and `skills` are A2A 0.3 `AgentCard` fields; `lane` is iris's own.
struct SessionCard: Codable, Equatable, Sendable {
    var name: String
    var description: String
    var updatedAt: Date = Date()
    /// #469 §4.1: a worker's topical lane, free text.
    var lane: String? = nil
    /// #469 §4.4: role-holders only; the `set_session_card` handler refuses them elsewhere.
    var skills: [AgentSkill] = []
    /// #696: the topics this session subscribes to, normalised names (`Topics.normalize`).
    var topics: [String] = []
    /// #1421: turns of this session's history dropped without a summary (the hard limit), so a peer or the owner
    /// reading the card knows state was lost. Zero for nearly every session.
    var historyTurnsOmitted: Int = 0

    init(name: String, description: String, updatedAt: Date = Date(), lane: String? = nil,
         skills: [AgentSkill] = [], topics: [String] = [], historyTurnsOmitted: Int = 0) {
        self.name = name; self.description = description; self.updatedAt = updatedAt
        self.lane = lane; self.skills = skills; self.topics = topics; self.historyTurnsOmitted = historyTurnsOmitted
    }

    enum CodingKeys: String, CodingKey { case name, description, updatedAt, lane, skills, topics, historyTurnsOmitted }

    // Invariant 1: every card stored before #469 lacks lane and skills.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decode(String.self, forKey: .description)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        lane = try c.decodeIfPresent(String.self, forKey: .lane)
        skills = try c.decodeIfPresent([AgentSkill].self, forKey: .skills) ?? []
        topics = try c.decodeIfPresent([String].self, forKey: .topics) ?? []
        historyTurnsOmitted = try c.decodeIfPresent(Int.self, forKey: .historyTurnsOmitted) ?? 0
    }
}

struct Conversation: Identifiable, Codable, Hashable, Sendable {
    /// The title a conversation has before anyone names it: what `createNewConversation` gives a
    /// new one, and what the store reads back for a row with none. Only a conversation still on
    /// one of these takes its first message as its title, so a name it was given, by a rename or
    /// at creation, is never overwritten by the first send (#579).
    static let defaultTitle = "New Conversation"
    static let untitledTitle = "Untitled"
    var hasDefaultTitle: Bool { title == Self.defaultTitle || title == Self.untitledTitle }

    var id = UUID()
    var title: String
    var messages: [ChatMessage] = []
    var workspacePath: String?
    var history: [Content] = []
    var tokenUsage: TokenUsage = TokenUsage()
    var activeGoal: String?
    var messageCountSinceReflection: Int = 0
    var goalIterationCount: Int = 0
    var mainAgentSandbox: SandboxPref? = nil
    var isSubagent: Bool = false
    /// #182 — archived conversations leave the main sidebar list for a collapsed section. Durable,
    /// unlike `isSubagent`, which has no column because subagent conversations are filtered out of
    /// persistence entirely.
    var isArchived: Bool = false
    /// #187 — a conversation a scheduled job runs in: never shown in the sidebar, never selected,
    /// but persisted and searchable so a finished run's transcript can be opened from its card.
    var isBackground: Bool = false
    /// #1066 — an external MCP guest's own confined session. Ephemeral like `isSubagent` (never
    /// persisted: it is left out of `CodingKeys`, and `durableConversations` and `takeBatch` drop
    /// it), hidden from the sidebar like a background run (`isUserFacing` stays false), and
    /// addressable by another session only as the target of a reply it asked for (`isReplyTarget`).
    var isGuest: Bool = false
    /// #1066 — the registered MCP client this guest session belongs to: the provenance stamp
    /// `mcpGuest:<clientId>`. Never persisted, like `isGuest`.
    var guestClientId: String? = nil
    /// #187 — sorted to the top of the sidebar and refused by `/clear`. The "Iris" conversation
    /// event cards are delivered to is the first user of this.
    var isPinned: Bool = false
    /// #187 deliverable 3 — the profile of the job whose run this background conversation holds.
    /// Stamped by `JobRunner.openConversation`; the engine's tool-list builder narrows a
    /// `readOnly` run's declarations by it and the dispatcher fails closed on a denied call
    /// (§0.2, §4). `nil` on every conversation that is not a job run, which is the unnarrowed
    /// surface — never use it as a synonym for `readOnly`.
    var jobProfile: JobProfile?
    /// #282 — the grant of the job whose run this background conversation holds: the directories
    /// its host file tools may use unattended and its container mounts, and its network bit.
    /// Stamped by `JobRunner.openConversation`, inherited by the subagents a run delegates into,
    /// `nil` everywhere else — and `nil` is "no grant", which is the narrow answer.
    var sandboxGrant: JobGrant?
    var goalContract: GoalContract? = nil
    var lastGoalCompletionReport: JSONValue? = nil
    var lastGoalEvaluation: GoalEvaluation? = nil
    var subagentResult: SubagentResult? = nil
    /// Slice D3 — one entry per resolved checkpoint, the durable audit trail slice F renders.
    /// Lives on the CONVERSATION, not on `goalContract`: `clearGoal` nils the contract when the
    /// goal completes, is stopped, or errors, which is exactly when the record of how its
    /// checkpoints went starts to matter.
    var checkpointHistory: [CheckpointOutcome] = []

    /// #185 -- what this session advertises to peers. Nil until the session describes itself.
    var sessionCard: SessionCard?

    /// #469 §4.3 — the standing role the USER assigned (`/role`). Never set by a tool. Unique
    /// among active sessions; `SessionRoles.normalize` restores that on load.
    var role: String?

    /// #611 option c: the workspace path, canonical, that the person allowed the sandbox to mount
    /// read-write although it is home or above it, or holds startup or credential files. Set only
    /// by the person in the UI, never by a tool; a workspace moved elsewhere is not covered. Nil
    /// is no opt-in.
    var homeWritableOptIn: String?
    /// #962 — directories, beyond `workspacePath`, this conversation is scoped to: each a
    /// canonical absolute path, set only by the person in the UI ("Add Directory..."), never by a
    /// tool. Feeds the same consumers `workspacePath` does for scope (AGENTS.md pickup, sandbox
    /// mounts) — it does NOT widen what auto-approves without asking; that stays Vibecop/the
    /// dialog's call, same as any other path, until #974 turns these into part of the profile's
    /// own FS grant. Empty is no additional roots.
    var additionalRoots: [String] = []
    /// Vibecop guidance for this conversation only (#1005): what the person typed with
    /// `/vibecop tweak here`. A stored field, not a file, so no tool can write it; the user's slash
    /// command is the only setter. Composed after the global and workspace rules and never over the
    /// baseline's hard rules. nil is none.
    var vibecopGuidance: String?
    /// This conversation's `/loop`, if one is set (#190). Comes back paused after a relaunch.
    var loop: ConversationLoop?
    /// This conversation's own model tier, set by `/model` (#667). Nil: its agent profile's tier,
    /// else the engine's default.
    var modelTier: ModelTier?

    /// #465: the agent profile this conversation was started with, by name: the link, with the
    /// file (`config/agent-profiles/<name>.md`) as the source. Set only at creation from the New
    /// Conversation menu, cleared only by Clear Agent Profile; never by a tool, never on Iris.
    var agentProfile: String?
    /// #465: the last version of that profile that read cleanly, the fallback while its file is
    /// missing or broken. Written only when the profile's content hash changes.
    var agentProfileSnapshot: AgentProfileSnapshot?

    /// Sticky taint (#187 §0.5, structural ruling, renamed from `hasPeerContent` under review #340):
    /// true once this conversation has had a turn started on it by content that was NOT the owner
    /// present and typing — a peer's `send_to_session` delivery (idle, or queued behind a busy turn
    /// and later drained as its own turn or consumed as a mid-turn steer) OR a background
    /// subagent's post-back (`invoke_subagent background: true`, which reports back through
    /// `handleSystemEvent` whenever it finishes, independent of whatever the owner is doing by
    /// then). An INLINE (non-background) `invoke_subagent` result is explicitly NOT this: it
    /// returns as ordinary tool output inside the owner's own turn, so it needs no taint — the
    /// owner is already there. Never cleared once set.
    ///
    /// Set ONLY by `IrisEngine`'s genuine unattended-arrival code paths
    /// (`deliverSanitizedSystemEvent`'s idle branch — which `handleSystemEvent` and `deliverPeerMessage`
    /// both route through — and the two busy branches, `queuePeerArrival` and `handleSystemEvent`'s
    /// queue) — never by matching on message
    /// text — so it cannot be spoofed by a user or a model writing text that merely *looks* like one
    /// of these arrivals (the same framing, the same "System Event [...]" prefix): those still go
    /// through the ordinary `appendMessage(role: .user, ...)` / `appendMessage(role: .agent, ...)`
    /// paths, which never touch this flag. Replaces three rounds of per-turn `isPeer` threading
    /// (`processInput`'s `isPeer` parameter, `peerSteerInjectedThisTurn`) that each left a path
    /// open — a restart, a nested continuation, a sibling turn clearing shared per-turn state —
    /// because the taint lived in transient state instead of being derived from what persists.
    var hasUnattendedInput: Bool = false

    /// #1246 (C7): true once a guest's message (or a relay of one) has been delivered to this
    /// conversation, so the model's history holds text a guest wrote. Sticky and never cleared: the
    /// text stays in the history `/clear` leaves alone, so the automatic reflection, which consolidates
    /// that history into the owner's memory, does not run here (`sendMessage`); `/reflect`, which the
    /// owner asks for, still does. Not `hasUntrustedToolOutput`, which any untrusted read sets and so
    /// holds for most sessions. Set only by `noteGuestInput`.
    var hasGuestInput: Bool = false

    /// #1115 (Brian: "peers and guests should not get access to yolo"): true once another session's
    /// message has been delivered here (`deliverPeerMessage`, idle or queued), or an inbox answer
    /// echoing another session's item (`noteInboxPeerInput`). Sticky and never cleared, so the
    /// session is never in YOLO again (`isYoloMode`). Not a subagent post-back, or an inbox answer
    /// to the session that asked, which are the owner's own. Set only by `notePeerInput`.
    var hasPeerInput: Bool = false

    /// #813: true once a tool result, an arrival or an approved call's output that did not come
    /// from the person or from Iris's own files has been put in front of the model here. It is not
    /// `hasUnattendedInput`, which says a turn started without the owner present; this one says the
    /// model has read text someone else may have written. Sticky, never cleared. Set only by
    /// `IrisEngine` (`markReadUntrusted`), never by matching on text. A conversation whose history
    /// predates the flag reads as true: nothing says what it read.
    var hasUntrustedToolOutput: Bool = false
    /// #1420: true while every taint so far came from another fleet role's work on a collaborators-only repository
    /// (`VCSTool.FleetProbe`). It only ever relaxes `IrisEngine.fleetBuildPrefixes` on an unattended loop turn, and any
    /// other outside text clears it for good. Every other reader of `hasUntrustedToolOutput` ignores it.
    var taintIsFleetCodeOnly: Bool = false
    /// #925: true once any taint came from outside the machine (`TaintSource.outside`): the web, an MCP tool, others'
    /// words in a PR, a peer, a guest, an inbox item. Sticky like the taint. While it's set in the conversation or its
    /// delegation root, a VM command Vibecop approves runs only if `ReadOnlyCommand` passes it; anything else asks.
    var taintHasOutsideInput: Bool = false
    /// #1088 S2b (planner's ruling): true once any taint came from something other than a guest's own message
    /// (`TaintSource.guest`): a tool's output, a peer, an inbox item, fetched code. Sticky like the taint. A granted guest's
    /// write is lifted from the taint rule only while this is false, so a third party's text never rides a guest's turn.
    var taintHasNonGuestInput: Bool = false
    /// #925 F3 (Brian): the owner let Vibecop's APPROVE run any VM command in this conversation again, outside input or
    /// not. Set only from the UI (`setOutsideInputOptOut`); no tool, peer, system event or job reaches it, and the
    /// conversation shows it while it's on. Read at the delegation root, like `homeWritableOptIn`.
    var outsideInputOptOut: Bool = false
    /// #1534: a fleet judge's DENY, or the person's Don't run on any of this loop's Inbox items while the toggle is on. While set, nothing more
    /// here is judged: every call takes today's ladder until the person clears it. Persisted, so a relaunch doesn't
    /// reopen a retry-until-approved loop.
    var fleetJudgeDenied: Bool = false
    /// #931 B2b: the verified A2A peer whose task this conversation runs, by the principal its key is pinned under.
    /// Only `.a2aPeer` engines for that same peer run a turn here (`principalMismatch`). Persisted, unlike a guest's
    /// session, so the owner can read a finished task; an unreadable value loads as "", which no engine matches.
    var a2aPeer: String? = nil

    /// #931 B2b: makes this `peer`'s task, which is outside text from its first word.
    mutating func makeA2ATask(peer: String) {
        a2aPeer = peer
        hasUntrustedToolOutput = true
        taintHasOutsideInput = true
        taintHasNonGuestInput = true
    }

    /// #812: the outbound tools the person allowed in this conversation from the approval card
    /// ("Allow in This Conversation"), part of their exemption list. It covers this conversation
    /// only: a delegate never inherits it, and `/new` doesn't carry it. No tool call sets it.
    var outboundAllowedTools: [String] = []
    /// #812: a job run's exemptions, stamped from `JobPolicy.outboundExemptions` by `JobRunner`.
    /// Unlike the allow above, the run's delegates inherit these: they are the person's decision
    /// for the whole job. Empty on every conversation that is not a job run.
    var jobOutboundExemptions: [String] = []

    /// #314 decision 6: `drop_block` once a binding 400's retry succeeded, so later requests send
    /// it, across restarts, wherever the beta is taken (CAUSES:93). Never cleared. Nil is unset.
    var prefixMismatchBehavior: PrefixMismatchBehavior? = nil

    /// #185 -- surfaced from the store column of the same name (`ConversationStore.swift`), which
    /// every upsert already writes with `Date()`. Was write-only in memory before this: no
    /// property decoded it back, so it existed only as an ORDER BY clause the search path used.
    /// A later task orders the peer listing on it, hence the default rather than an optional --
    /// "no recency signal yet" isn't a state that peer ordering should have to handle.
    var updatedAt: Date = Date()

    /// #231: when the person last did something here: typed into it, opened it, gave it a role,
    /// unarchived it. Unlike `updatedAt`, no flush, card, peer message or loop tick moves it, so
    /// a session peers keep poking still ages. Wall time, since the TTL is days on a calendar.
    /// Nil until first set; the sweep stamps it from `updatedAt` once.
    var lastTouchedAt: Date?
    /// #231: set when the TTL sweep archived this conversation, cleared by any unarchive. The
    /// Archived row says so, so the person knows they didn't do it.
    var archivedAutomaticallyAt: Date?
    /// #231 (Brian: "sessions only"): true once this conversation sent or received a peer
    /// message. With a card or a role, it's what makes a conversation one the sweep may archive;
    /// a plain chat is never auto-archived. Never cleared.
    var inSessions: Bool = false

    /// #974 R2: the `AccessProfile` id this conversation resolved to, if any — the field and its
    /// store-column persistence, so a durable/named session CAN keep its identity across a
    /// reload. `nil` means "no persisted profile", which is owner ONLY for the `.main` principal
    /// (`BindingResolver`'s on-load path); it is never a shorthand for owner on its own, and a
    /// non-nil id naming a profile that no longer exists resolves to a refusal, not a silent
    /// promotion to owner (H3/C8). Never set by a tool. Read by `IrisEngine.bindingForCall` on every turn of a `.main` engine
    /// (#974 Task 12, C8): a non-nil id is resolved through `BindingResolver`'s on-load path, and a refusal is a
    /// deny-all binding, never the owner. A job run's conversation carries its job's stamp (`Job.accessProfileId`).
    /// Nothing in production yet writes a non-nil id for an interactive conversation (the drop flow is #961/Task 5's),
    /// so every existing conversation resolves as before.
    var accessProfileId: String?

    /// #960: the persistent team this conversation belongs to, or nil (ungrouped, today's
    /// behavior). Exactly one group at a time. Never set for a pinned conversation. Set only by
    /// the person (dragging into a group, or the group's "+"); never by a tool. A member is
    /// exempt from the idle auto-archive sweep (`AppState.isIdleSessionCandidate`) for as long as
    /// this is non-nil — a group never ages a member out on its own.
    var sidebarGroupId: UUID?

    init(id: UUID = UUID(), title: String, messages: [ChatMessage] = [], workspacePath: String? = nil, history: [Content] = [], tokenUsage: TokenUsage = TokenUsage(), activeGoal: String? = nil, messageCountSinceReflection: Int = 0, goalContract: GoalContract? = nil) {
        self.id = id
        self.title = title
        self.messages = messages
        self.workspacePath = workspacePath
        self.history = history
        self.tokenUsage = tokenUsage
        self.activeGoal = activeGoal
        self.messageCountSinceReflection = messageCountSinceReflection
        self.goalContract = goalContract
    }

    enum CodingKeys: String, CodingKey {
        case id, title, messages, workspacePath, history, tokenUsage, activeGoal, messageCountSinceReflection, mainAgentSandbox, isSubagent, isArchived, isBackground, isPinned, jobProfile, sandboxGrant, goalContract, lastGoalCompletionReport, lastGoalEvaluation, subagentResult, checkpointHistory, sessionCard, updatedAt, hasUnattendedInput, hasUntrustedToolOutput, outboundAllowedTools, jobOutboundExemptions, prefixMismatchBehavior, role, homeWritableOptIn, agentProfile, agentProfileSnapshot, loop, modelTier, lastTouchedAt, archivedAutomaticallyAt, inSessions, additionalRoots, vibecopGuidance, accessProfileId, hasGuestInput, hasPeerInput, sidebarGroupId, taintIsFleetCodeOnly, taintHasOutsideInput, taintHasNonGuestInput, outsideInputOptOut, fleetJudgeDenied, a2aPeer
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decode(String.self, forKey: .title)
        messages = try container.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        workspacePath = try container.decodeIfPresent(String.self, forKey: .workspacePath)
        history = try container.decodeIfPresent([Content].self, forKey: .history) ?? []
        tokenUsage = try container.decodeIfPresent(TokenUsage.self, forKey: .tokenUsage) ?? TokenUsage()
        activeGoal = try container.decodeIfPresent(String.self, forKey: .activeGoal)
        messageCountSinceReflection = try container.decodeIfPresent(Int.self, forKey: .messageCountSinceReflection) ?? 0
        mainAgentSandbox = try container.decodeIfPresent(SandboxPref.self, forKey: .mainAgentSandbox)
        isSubagent = try container.decodeIfPresent(Bool.self, forKey: .isSubagent) ?? false
        isArchived = try container.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        // Invariant 1, same as `isArchived`: every conversation persisted before #187 lacks both
        // keys, and a throw here would fail the whole decode.
        isBackground = try container.decodeIfPresent(Bool.self, forKey: .isBackground) ?? false
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        // Same invariant 1, and absent is the meaningful value: not a job run.
        jobProfile = try container.decodeIfPresent(JobProfile.self, forKey: .jobProfile)
        // The store's soft loss, for symmetry: a grant this build cannot read is no grant, and
        // the conversation around it is kept.
        sandboxGrant = (try? container.decodeIfPresent(JobGrant.self, forKey: .sandboxGrant)) ?? nil
        goalContract = try container.decodeIfPresent(GoalContract.self, forKey: .goalContract)
        lastGoalCompletionReport = try container.decodeIfPresent(JSONValue.self, forKey: .lastGoalCompletionReport)
        lastGoalEvaluation = try container.decodeIfPresent(GoalEvaluation.self, forKey: .lastGoalEvaluation)
        subagentResult = try container.decodeIfPresent(SubagentResult.self, forKey: .subagentResult)
        // Invariant 1: a conversation persisted before D3 has no such key, and a throw here fails
        // the whole [Conversation] decode and drops every conversation.
        checkpointHistory = try container.decodeIfPresent([CheckpointOutcome].self, forKey: .checkpointHistory) ?? []
        // Same invariant-1 shape as every other optional above: a legacy conversation has no
        // sessionCard key at all, and a missing key must decode as "uncarded", not throw.
        sessionCard = try container.decodeIfPresent(SessionCard.self, forKey: .sessionCard)
        // Invariant 1: absent on every conversation persisted before #469, and absent is no role.
        role = try container.decodeIfPresent(String.self, forKey: .role)
        // Invariant 1: absent on every conversation persisted before #611, and absent is no opt-in.
        homeWritableOptIn = try container.decodeIfPresent(String.self, forKey: .homeWritableOptIn)
        // Invariant 1: absent before #962, and absent is no additional roots.
        additionalRoots = try container.decodeIfPresent([String].self, forKey: .additionalRoots) ?? []
        // Invariant 1: absent before #1005, and absent is no conversation guidance.
        vibecopGuidance = try container.decodeIfPresent(String.self, forKey: .vibecopGuidance)
        // Invariant 1: absent before #465, and absent is no profile. A snapshot that does not
        // decode drops only itself; the link stays and the file is read again.
        agentProfile = try container.decodeIfPresent(String.self, forKey: .agentProfile)
        agentProfileSnapshot = (try? container.decodeIfPresent(AgentProfileSnapshot.self, forKey: .agentProfileSnapshot)) ?? nil
        // Invariant 1: absent before #190. One that does not decode drops only the loop.
        loop = (try? container.decodeIfPresent(ConversationLoop.self, forKey: .loop)) ?? nil
        // Invariant 1: absent before #667. An unknown tier name drops only the tier.
        modelTier = (try? container.decodeIfPresent(ModelTier.self, forKey: .modelTier)) ?? nil
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        // Invariant 1: all three are absent before #231. Nil and false are "never touched since",
        // "archived by the person" and "not in sessions".
        lastTouchedAt = try container.decodeIfPresent(Date.self, forKey: .lastTouchedAt)
        archivedAutomaticallyAt = try container.decodeIfPresent(Date.self, forKey: .archivedAutomaticallyAt)
        inSessions = try container.decodeIfPresent(Bool.self, forKey: .inSessions) ?? false
        // Invariant 1: absent before #974. Absent means "no persisted profile", NOT owner — the
        // resolver (not this decode) is what turns that into owner, and only for .main.
        accessProfileId = try container.decodeIfPresent(String.self, forKey: .accessProfileId)
        // Invariant 1: absent before #960. Absent means ungrouped, the correct default.
        sidebarGroupId = try container.decodeIfPresent(UUID.self, forKey: .sidebarGroupId)
        // Invariant 1: a conversation persisted before this ruling has no such key, and absent
        // means "no turn here ever started without the owner present", the correct default.
        hasUnattendedInput = try container.decodeIfPresent(Bool.self, forKey: .hasUnattendedInput) ?? false
        // Invariant 1: absent before #1246; absent means no guest message is known to have arrived.
        hasGuestInput = try container.decodeIfPresent(Bool.self, forKey: .hasGuestInput) ?? false
        // Invariant 1: absent before #1115's peer half; absent means no peer message is known to have arrived.
        hasPeerInput = try container.decodeIfPresent(Bool.self, forKey: .hasPeerInput) ?? false
        // Invariant 1, and #813's narrow direction: absent means persisted before the flag, with
        // nothing to say what the model read, so it reads as tainted.
        hasUntrustedToolOutput = try container.decodeIfPresent(Bool.self, forKey: .hasUntrustedToolOutput) ?? true
        taintIsFleetCodeOnly = try container.decodeIfPresent(Bool.self, forKey: .taintIsFleetCodeOnly) ?? false
        // Invariant 1, #925: absent means persisted before the flag, so a taint whose source is unknown reads as outside.
        taintHasOutsideInput = try container.decodeIfPresent(Bool.self, forKey: .taintHasOutsideInput)
            ?? (hasUntrustedToolOutput && !taintIsFleetCodeOnly)
        // Invariant 1, #1088 S2b: absent means persisted before the flag, so a taint of unknown source isn't a guest's.
        taintHasNonGuestInput = try container.decodeIfPresent(Bool.self, forKey: .taintHasNonGuestInput) ?? hasUntrustedToolOutput
        // Invariant 1: absent means the owner never opted out, the cautious side.
        outsideInputOptOut = try container.decodeIfPresent(Bool.self, forKey: .outsideInputOptOut) ?? false
        fleetJudgeDenied = try container.decodeIfPresent(Bool.self, forKey: .fleetJudgeDenied) ?? false
        a2aPeer = try container.decodeIfPresent(String.self, forKey: .a2aPeer)
        // Invariant 1: absent means nothing was ever allowed here, so every tainted send asks.
        outboundAllowedTools = try container.decodeIfPresent([String].self, forKey: .outboundAllowedTools) ?? []
        jobOutboundExemptions = try container.decodeIfPresent([String].self, forKey: .jobOutboundExemptions) ?? []
        // Invariant 1: absent on every conversation persisted before #314, and absent is unset.
        // Read as a string so a value this build does not know is unset too, not a failed decode.
        prefixMismatchBehavior = try container.decodeIfPresent(String.self, forKey: .prefixMismatchBehavior)
            .flatMap(PrefixMismatchBehavior.init(rawValue:))
        // Migration: a legacy conversation that had a goal (activeGoal) but no contract is
        // upgraded to a locked single-qualitative-criterion contract so in-flight goals survive.
        if goalContract == nil, let legacy = activeGoal {
            var c = GoalContract(objective: legacy,
                                 criteria: [Criterion(text: legacy, kind: .qualitative, check: nil)])
            c.lock()
            goalContract = c
        }
        if let gc = goalContract { goalContract = gc.normalizedLadder() }
    }
    
    /// #187 — a conversation the user can see in the sidebar at all: not a subagent/evaluator
    /// scratch thread, not a background job run. Archived ones still qualify; they live in the
    /// collapsed section (#182).
    ///
    /// Extracted so the "pick some conversation" sites cannot drift apart again as flags are
    /// added: every one of them (launch selection, the post-delete re-point, the two
    /// "is there anywhere left to type?" checks, and both sidebar sections) goes through this
    /// or `isSelectable` below rather than spelling the flags out.
    var isUserFacing: Bool { !isSubagent && !isBackground && !isGuest }

    /// #1066 — whether a reply may be addressed to this conversation: a user-facing session, or a
    /// guest's own (which is never user-facing and so is never reachable by a name, role, topic or id).
    /// Only the reply branch of `decidePeerSend` reads this; nothing else widens addressing.
    var isReplyTarget: Bool { isUserFacing || isGuest }

    /// A conversation the app may point the selection at unprompted: user-facing and not archived.
    var isSelectable: Bool { isUserFacing && !isArchived }

    /// #231: the Archived row's explanation, nil unless the sweep archived it.
    var autoArchiveNote: String? {
        guard let at = archivedAutomaticallyAt else { return nil }
        let days = lastTouchedAt.map { Int(at.timeIntervalSince($0) / 86_400) }
        let idle = days.map { "Untouched for \($0) days, so" } ?? "Idle, so"
        return "\(idle) Iris archived it on \(at.formatted(date: .abbreviated, time: .omitted)). Nothing was deleted; Unarchive brings it back."
    }

    // Equality is identity ON PURPOSE: selection state and `Hashable` use in sets need "is this
    // the same conversation", not "does every field currently match". Consequence: a SwiftUI view
    // must never take a `Conversation` value as its only changing input — two values comparing
    // equal by id will make SwiftUI's diffing skip re-running `body` after an in-place mutation.
    // Take `conversationId: UUID` instead and read the live value from `state` inside `body` (#223, #224).
    static func == (lhs: Conversation, rhs: Conversation) -> Bool {
        lhs.id == rhs.id
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct ToolApprovalRequest: Identifiable {
    let id: UUID
    let toolName: String
    let details: String
    let workspace: String?
    let conversationId: UUID?
    let origin: String
    /// Fix round 2 (#187): true for a `humanOnly` request (the job-creation gate) — one that
    /// bypassed the deterministic allowlist on the way in specifically so neither it nor Vibecop
    /// could stand in for a human click. Not `Codable` — `ToolApprovalRequest` holds a
    /// `CheckedContinuation` and is never persisted, only ever constructed fresh by
    /// `enqueueUserApproval` for the lifetime of one pending ask.
    let humanOnly: Bool
    /// Whether the dialog offers "Always Allow", which writes a `PermissionRule`. Off for a
    /// `humanOnly` request, whose call never reads the allowlist, for a gate script's escalation
    /// (#648): Vibecop has already ruled on that one, and a rule written from its composed text
    /// would let the same text run on the host unasked, where the person approved it for the
    /// sandbox; and for a call whose rule — what Always Allow would actually save, not necessarily
    /// the whole call (#1102's prefix generalization) — looks like it contains a credential
    /// (#1140): a saved rule would write it to plaintext `permissions.json`. Off means no button
    /// and, in `resolveApproval`, no rule.
    let offersAlwaysAllow: Bool
    /// #1102: what an Always Allow click saves, decided once when the ask is raised so the dialog
    /// shows exactly what `resolveApproval` writes. Empty when `offersAlwaysAllow` is off.
    let alwaysAllowRules: [PermissionRule]
    /// #1136: for a `read_file`, the "reads under this folder" rule the dialog may offer beside the
    /// exact one (nil when none may be: not a read, a path too broad or sensitive, or no Always Allow
    /// at all). Decided once, when the ask is raised, so the dialog shows what `resolveApproval` writes.
    let directoryRule: PermissionRule?
    /// #812: whether the dialog offers "Allow in this conversation", which adds the tool to the
    /// conversation's `outboundAllowedTools`. On only for a tainted outbound send's card.
    let offersConversationAllow: Bool
    /// #1140: set when the rule Always Allow would save looks like it contains a credential, so
    /// the dialog can tell the person why there is no Always Allow button. The call still runs
    /// now, once, as approved — only the saved rule is refused.
    let secretDetectedNote: String?
    /// #1428: set when this call is a one-off Always Allow won't save (a chain it can't generalise, or a `cd` out of
    /// the workspace), so the dialog can say why there is only Allow once.
    let alwaysAllowWithheldNote: String?
    /// #1652: on a guest-steered turn, which of #1088 S4's conditions made this ask instead of being judged.
    let guestAskNote: OwnerCardText?
    /// #1397 part 2: set on the ask to read a `local` library's note with no on-device check, naming what
    /// "until Iris restarts" covers. Its card offers that button, and `resolveApproval` records it.
    let guardBypass: GuardBypassScope?
    /// #1897: which gate made this call ask, in fixed words, when /yolo, a rule or Vibecop might have let it run.
    let askReason: ApprovalAskReason?
    /// #1897: the asking call's probe, told how the ask ended (`ApprovalRecord.Outcome`).
    let probe: LoopApprovalProbe?
    let continuation: CheckedContinuation<Bool, Never>
    /// When the ask was raised, so `list_sessions` can say how long a peer has waited (#418).
    let requestedAt: Date

    static let secretDetectedMessage = "This command looks like it contains a credential, so it won't be saved as an Always-Allow rule."

    init(id: UUID, toolName: String, details: String, workspace: String?, conversationId: UUID?, origin: String,
         humanOnly: Bool = false, offersAlwaysAllow: Bool = true, offersConversationAllow: Bool = false,
         guardBypass: GuardBypassScope? = nil, guestAskNote: OwnerCardText? = nil, askReason: ApprovalAskReason? = nil,
         probe: LoopApprovalProbe? = nil, requestedAt: Date = Date(), continuation: CheckedContinuation<Bool, Never>) {
        self.id = id
        self.probe = probe
        self.guardBypass = guardBypass
        self.askReason = askReason
        self.guestAskNote = guestAskNote
        self.requestedAt = requestedAt
        self.toolName = toolName
        self.details = details
        self.workspace = workspace
        self.conversationId = conversationId
        self.origin = origin
        self.humanOnly = humanOnly
        // #1140: checked against what Always Allow would actually SAVE, not the raw call — a
        // `run_command` usually saves only a generalized prefix (#1102), never its arguments, so a
        // secret-shaped argument that is never persisted shouldn't cost the button. An exact rule
        // (no prefix) still carries the whole text, so a real credential there is still caught.
        let offer = (offersAlwaysAllow && !humanOnly)
            ? PermissionRule.alwaysAllowOffer(toolName: toolName, details: details, workspace: workspace) : (rules: [], withheld: nil)
        let candidateRules = offer.rules
        let looksLikeSecret = candidateRules.contains { SecretLikeDetector.containsSecretLikeSubstring($0.details) }
        self.secretDetectedNote = looksLikeSecret ? Self.secretDetectedMessage : nil
        self.alwaysAllowWithheldNote = offer.withheld
        self.offersAlwaysAllow = offersAlwaysAllow && !humanOnly && !looksLikeSecret && offer.withheld == nil
        self.alwaysAllowRules = self.offersAlwaysAllow ? candidateRules : []
        self.directoryRule = self.offersAlwaysAllow ? PermissionRule.forAlwaysAllowDirectory(toolName: toolName, details: details) : nil
        self.offersConversationAllow = offersConversationAllow
        self.continuation = continuation
    }
}

/// #1397 part 2: what a "skip the check until Iris restarts" covers: one library (its root, as the library list
/// stores it), or, while that list can't be read and every tool result is held on-device, all of them.
enum GuardBypassScope: Equatable, Sendable {
    case library(root: String)
    case allOutsideReads
}

@MainActor
@Observable
class AppState {
    /// The app's one `AppState`. `ChatView` and `SubagentManager` MUST share one instance —
    /// SwiftUI evaluates a `@State`'s default expression on every view re-init, so
    /// `@State var state = AppState()` was constructing several AppStates. Referencing the
    /// singleton means the expression returns the same object every time.
    ///
    /// #463 decision 14: it traps unless this process is the app and holds its home's store lock.
    /// Everything else — `--run-job`, `--perf`, `--bench`, the seeder, every test — builds an
    /// `AppState(store:)` of its own. A second `AppState` over one store is the #463 bug.
    static var shared: AppState {
        guard ProcessRole.mayUseSharedAppState(role: ProcessRole.current,
                                               holdsStore: StoreLock.holds(IrisPaths.default.storeLockFile)) else {
            // Worded so the source scan (Review Focus 5) does not read it as a use.
            fatalError("the shared AppState was reached outside the app's own store holder (role: "
                       + "\(String(describing: ProcessRole.current))). Build an AppState(store:) instead (#463).")
        }
        return sharedInstance
    }
    private static let sharedInstance = AppState()

    var conversations: [Conversation] = [] {
        // A goal wait lives on a conversation's contract (#466). Recomputed on every change, but
        // assigned only when the marks differ, so a write that changes no wait re-renders no row.
        didSet { recomputeNeedsHuman() }
    }
    /// #960: persistent sidebar teams, lowest `position` first. Loaded once at launch alongside
    /// `conversations`; every mutation (`createSidebarGroup`, `renameSidebarGroup`,
    /// `reorderSidebarGroups`, `deleteSidebarGroup`) writes through to the store in the same call.
    var sidebarGroups: [SidebarGroup] = []
    /// The visible conversations waiting on the person, with what on (#466): see `NeedsHuman`.
    /// Assigned only when it changes, on the main actor, from `conversations`, `pendingApprovals`
    /// and `ledgerAttention`. A streamed token changes none of them (#583).
    private(set) var needsHuman: [UUID: String] = [:]
    var selectedConversationId: UUID? {
        // Opening a conversation reads its reply (#592).
        didSet {
            guard let selectedConversationId else { return }
            inboxSelected = false
            clearUnread(selectedConversationId)
            // #231: opening a conversation counts as looking at it.
            if selectedConversationId != oldValue { touch(selectedConversationId) }
        }
    }
    /// #920 Task 5: the sidebar's inbox row is selected instead of any conversation — it is not
    /// one, so it must not go through `selectedConversationId` (that would try to load it as a
    /// conversation and touch nothing real as a side effect). Exclusive with a conversation
    /// selection: picking either clears the other (see `selectedConversationId`'s own `didSet`
    /// and `selectInbox()`/`selectConversation(_:)` below).
    var inboxSelected = false
    /// The inbox item open in the mailbox detail pane, or nil for the list alone.
    var selectedInboxItemId: String?
    /// Bumped by every inbox write (`emitToInbox`, `submitInboxAnswer`, `redeliverAwaitingInbox`,
    /// the mailbox's own Dismiss, and Task 4's expiry sweep once it lands) so `@Observable` has
    /// something to track: `inboxBadgeCount`/the mailbox's item list read straight from SQLite,
    /// which carries no observation of its own, so a write from any of those paths — none of which
    /// otherwise touches `AppState` — left the badge and list stale until an unrelated re-render
    /// happened to re-run them (dev-3's #943 review finding 2). The value itself is never read for
    /// anything; reading it is what registers the dependency.
    private(set) var inboxRevision = 0
    func bumpInboxRevision() { inboxRevision += 1 }
    /// The open-item count the sidebar badge shows. Read live from the store, with `inboxRevision`
    /// read too so a write elsewhere invalidates this.
    var inboxBadgeCount: Int {
        _ = inboxRevision
        return (try? store.inbox.openItems().count) ?? 0
    }
    /// Selects the mailbox instead of a conversation (#920 Task 5): clears the conversation
    /// selection without touching any conversation (no `clearUnread`/`touch` — selecting the inbox
    /// is not "looking at" any conversation).
    func selectInbox() {
        selectedConversationId = nil
        inboxSelected = true
    }
    /// Selects a conversation, exiting inbox mode. The same effect as setting
    /// `selectedConversationId` directly (e.g. from the sidebar `List`'s own selection binding),
    /// spelled out for callers that want the inbox-exit made explicit.
    func selectConversation(_ id: UUID) {
        selectedConversationId = id
    }
    /// User-facing conversations whose reply landed while the person was not looking (#592):
    /// a blue dot on the row. Transient: no field, no column, so a relaunch clears it. Changed only
    /// at a turn's end and a card's delivery, never per streamed token, and assigned only when it
    /// changes.
    private(set) var unreadReplies: Set<UUID> = []
    /// Each running conversation's message count when its first turn began, so its end can tell
    /// whether the turn added an agent reply.
    @ObservationIgnored private var turnStartMessageCounts: [UUID: Int] = [:]
    /// Set by `reveal(hit:)` when a sidebar search hit is tapped (#183): the id of the
    /// `ChatMessage` the transcript's `ScrollViewReader` should scroll to on its next pass.
    /// `ChatView` clears it once it has acted on it, so it never re-fires on later re-renders.
    var pendingScrollTarget: UUID?
    /// Read-only for observers. Ownership is centralized through `beginThinking()`/`endThinking()`
    /// so overlapping turns (concurrent sends, subagents, auto-reprompt) can't leave it stuck.
    ///
    /// Global: true while ANY conversation (main, subagent, evaluator) has a turn running, which
    /// was exactly the bug in #234 — a subagent's turn in one conversation lit the "Iris is
    /// thinking" indicator in every window, regardless of which conversation was selected. No view
    /// reads this any more; every per-conversation surface (the composer's row, the spectrum
    /// line, the LED bar) reads `isThinking(in:)` instead, and Escape `hasInterruptibleWork(in:)`.
    ///
    /// Kept anyway — per the #438 review's "write-only" finding — because it is still a correct,
    /// cheap, synchronous probe for "does ANY turn, anywhere, currently hold the thinking
    /// reference count": `JobRetryTests` uses it to confirm an abandoned turn's indicator is given
    /// back exactly once (M1, see `TurnLifetime`'s and `JobRunner`'s comments), and
    /// `CheckpointJudgementResolutionTests` uses it as a synchronous stand-in for "did any engine
    /// turn start" (`runThinkingTask` calls `beginThinking()` before spawning its `Task`, so this
    /// cannot race the way checking `hasTurnInFlight` for a specific conversation would need to).
    /// A hypothetical future global UI surface ("is anything busy anywhere") could read it too,
    /// but that is not why it survives today.
    private(set) var isThinking = false
    /// Transient, per-instance: when set, `requestApproval` auto-approves every tool without
    /// consulting permissions/Vibecop or enqueuing an interactive prompt. Set only by headless
    /// drivers (ScenarioRunner) on their own throwaway AppState — never by the shipping app —
    /// so scenario runs are deterministic and never block on a human. Not persisted.
    var autoApproveTools = false
    /// With `autoApproveTools`, also run the Vibecop evaluation (recording its span) before
    /// approving, so a headless run pays what a real `run_command` pays. The verdict is never
    /// acted on: a benchmark measures the cost, it does not block on it (#135).
    var vibecopUnderAutoApprove = false
    /// #1099: user-facing conversations where `/yolo on` is active. Transient, per-session, and
    /// inherited by delegated subagents/evaluators through `delegationRoot(of:)`. Never set on a
    /// background job run or an MCP guest session.
    private(set) var yoloConversations: Set<UUID> = []
    /// #1099: audio synth for `/yolo on` and `/yolo off`. No-op under unit tests unless injected.
    @ObservationIgnored lazy var yoloAudio: any YoloAudioPlaying =
        NSClassFromString("XCTestCase") == nil ? YoloSynth() : NoOpYoloAudio()
    /// The deterministic allowlist every approval consults. Injectable so a test can point it at
    /// a temp `IrisPaths` instead of the machine's real `~/.iris/config/permissions.json`.
    var permissions: PermissionManager = .shared
    /// Where agent profiles are read from (#465). Injected so a test reads only its own.
    @ObservationIgnored var agentProfiles = AgentProfileStore()
    /// Which build this is, for the dev-only commands (#1949); a test sets it.
    @ObservationIgnored var buildIdentity: BuildIdentity = .current
    /// The pause between `/fake-thinking`'s fragments; a test sets it.
    @ObservationIgnored var fakeThinkingPace: Duration = FakeThinking.pace
    /// Called with each fragment's index once it is in the bubble; a test steps the play with it.
    @ObservationIgnored var fakeThinkingStep: (@MainActor (Int) -> Void)?
    /// The last play's task, for a test to await.
    @ObservationIgnored private(set) var fakeThinkingTask: Task<Void, Never>?
    /// The manager `createNewConversation` fires SessionStart through; a test injects its own.
    @ObservationIgnored var sessionStartHooks = HookManager.shared
    /// What each profiled conversation's file read last time, so a change of state is said once,
    /// not on every turn. Transient: a launch says it again.
    @ObservationIgnored private var agentProfileState: [UUID: String] = [:]
    var commandStartTimes: [UUID: Date] = [:]

    /// Agent replies still streaming in (#541): see `StreamingTexts`. A `let`, so reading the
    /// property subscribes to nothing; a view subscribes only to what it reads off it.
    let streaming = StreamingTexts()
    /// The thinking text the API returns mid-reply, for the status line (#314 PR 7). Transient.
    let thinkingNotes = ThinkingNotes()
    /// Fires with the conversation's id on each streamed update, for the transcript to follow the
    /// reply down. A subject rather than observable state: the chat window's root listens with
    /// `onReceive`, so a token never re-evaluates it.
    @ObservationIgnored let streamTicks = PassthroughSubject<UUID, Never>()

    /// What a message says right now: a streaming reply's latest text, else its content. For
    /// leaf rows and non-view readers only (copy, export, another session reading this one,
    /// persistence) — never in the chat window's root, the sidebar, the activity strip's list or
    /// the message grouping, which would then re-evaluate on every token (#541).
    func liveContent(of message: ChatMessage) -> String {
        streaming.boxes[message.id]?.text ?? message.content
    }

    /// `message` with its live content (`liveContent(of:)`), under the same rule.
    func liveMessage(_ message: ChatMessage) -> ChatMessage {
        guard let box = streaming.boxes[message.id] else { return message }
        var live = message
        live.content = box.text
        return live
    }

    /// `messages` with their live content (`liveContent(of:)`), under the same rule.
    func liveMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        streaming.boxes.isEmpty ? messages : messages.map(liveMessage)
    }

    /// Writes what is still streaming into `conversationId` into its messages and drops the boxes:
    /// for a stream that ends without its final write (a cancelled task, an archive). Persisted.
    func commitStreams(in conversationId: UUID) {
        let open = streaming.boxes(in: conversationId)
        guard !open.isEmpty else { return }
        for (messageId, box) in open {
            streaming.remove(messageId)
            updateMessageContent(id: messageId, content: box.text, in: conversationId, persist: true)
        }
    }
    var commandDurations: [UUID: TimeInterval] = [:]
    /// Subagent/evaluator sessions only — the main session is synthesised by `visibleRuns`,
    /// not stored here. A finished entry lingers (see `finishRun`) instead of disappearing so
    /// #19's "browse what a subagent just did" has something to click on right after it ends.
    var stripRuns: [ActivitySummary] = []
    /// How long a `.finished` entry lingers in `stripRuns` before the sweep drops it.
    static let runLingerWindow: TimeInterval = 60
    /// The conversation whose read-only transcript sheet is open, or nil. Transient UI state kept
    /// here — not on `Conversation`, not persisted — because there are two openers for the one
    /// sheet: an activity-strip row (#217/#19) and an event card's "View run" (#187). The `.sheet`
    /// itself stays attached to `ActivityStripView`'s outer `Group`, which is always mounted; a
    /// second `.sheet` on `MessageView` would be torn down whenever the message row it is attached
    /// to scrolls out of the lazy stack.
    var transcriptSheetConversationId: UUID?

    /// The whole blocked call an event card's "View whole" is showing (#834), or nil. Held here
    /// for the reason `transcriptSheetConversationId` is: the card is a row in a lazy list, and
    /// the `.sheet` stays on a view that is always mounted. Transient, never persisted.
    var wholeCallSheet: WholeCallSheet?

    struct WholeCallSheet: Identifiable, Equatable {
        let id = UUID()
        let jobName: String
        /// nil when the ledger no longer has the call; `message` says so.
        let whole: BlockedCallWhole?
        let message: String?
    }

    /// Job id → what of that job is in flight (D6 decision 5). Observed, so the status item
    /// redraws. Written only by `adjustRunningJob`, which `JobRunner` reaches through one hop.
    private(set) var runningJobs: [UUID: RunningJob] = [:]
    /// Test seam: every value `runningJobs` takes, in order, so a test can see an entry that came
    /// and went inside one `await`.
    @ObservationIgnored var runningJobsDidChange: (([UUID: RunningJob]) -> Void)?

    /// Counts one activity of job `id` in (`delta` 1) or out (-1). An entry at zero is removed,
    /// and a stray decrement never leaves a negative count behind.
    func adjustRunningJob(id: UUID, name: String, by delta: Int) {
        let activities = (runningJobs[id]?.activities ?? 0) + delta
        runningJobs[id] = activities > 0 ? RunningJob(name: name, activities: activities) : nil
        runningJobsDidChange?(runningJobs)
    }

    /// Moves each time `JobRunner` writes a new ledger row, so the Run Log shows a run when it
    /// starts. A run's `+1` in `runningJobs` lands before its row does. Transient, plain and
    /// observed: never a second `onJobsChanged` hook.
    private(set) var runLogRevision = 0
    /// Test seam: called after each bump.
    @ObservationIgnored var runLogRevisionDidChange: ((Int) -> Void)?

    func bumpRunLogRevision() {
        runLogRevision &+= 1
        runLogRevisionDidChange?(runLogRevision)
    }

    /// D6 decision 16: what the ledger says is waiting on the owner, cached for the status item
    /// and the run log. Assigned only by `refreshLedgerAttention`. Never polled.
    private(set) var ledgerAttention = LedgerAttention.empty {
        didSet { recomputeNeedsHuman() }   // a blocked run marks its card's conversation (#466)
    }
    /// How the snapshot is read. A seam so a test can hold one read back and count the reads a
    /// burst of refreshes costs.
    @ObservationIgnored var ledgerAttentionReader: @Sendable (JobLedger) async throws -> LedgerAttention = {
        try LedgerAttention.read($0)
    }
    /// Test seam: the most recent refresh, so a test awaits it rather than polling.
    @ObservationIgnored private(set) var ledgerAttentionRefresh: Task<Void, Never>?
    /// The newest read, started or not: the next one waits for it, so reads never overlap and
    /// land in the order they started.
    @ObservationIgnored private var ledgerAttentionTail: Task<Void, Never>?
    /// The read that has not started yet, if any. At most one exists: every request made while
    /// it waits is answered by it, since it reads after all of them.
    @ObservationIgnored private var ledgerAttentionWaiting: Task<Void, Never>?

    /// Reads the snapshot off the main actor and assigns it on it. Called at launch, after
    /// `deliverEvent`, after each acknowledge path, after `/jobs pause|resume|delete`, and from
    /// the watch layer's `onJobsChanged` closure.
    ///
    /// Single-flight, as `SyncCoalescer` is for the watch sync: at most one read runs at a time,
    /// and a burst of requests during it costs one more read, not one each. The read a request
    /// gets starts after the request, so awaiting it sees every write made before the call; and
    /// since reads run one after another, the newest always lands last.
    @discardableResult
    func refreshLedgerAttention() -> Task<Void, Never> {
        if let waiting = ledgerAttentionWaiting { return waiting }
        let previous = ledgerAttentionTail
        let ledger = store.ledger
        let read = ledgerAttentionReader
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            // From here on a request needs a read of its own: this one may already be past the
            // write that request is about.
            self.ledgerAttentionWaiting = nil
            let snapshot = await Task.detached { () -> LedgerAttention? in
                do {
                    return try await read(ledger)
                } catch {
                    // The old snapshot stays: a stale count beats a blank one.
                    print("[AppState] could not refresh the ledger attention snapshot: \(error)")
                    return nil
                }
            }.value
            // Only a changed snapshot is assigned: every reader of `ledgerAttention` re-renders on
            // an assignment, equal or not (#466).
            if let snapshot, snapshot != self.ledgerAttention { self.ledgerAttention = snapshot }
        }
        ledgerAttentionWaiting = task
        ledgerAttentionTail = task
        ledgerAttentionRefresh = task
        return task
    }

    /// How the main window is brought forward. `IrisApp` sets it to `MainWindow.raise()`; a test
    /// counts it. Nothing else may raise the window (D6 decision 4).
    @ObservationIgnored var raiseMainWindow: @MainActor () -> Void = {}
    /// How the Run Log window is opened. `IrisApp` sets it to `RunLogWindow.open()`; a test
    /// counts it.
    @ObservationIgnored var openRunLogWindow: @MainActor () -> Void = {}

    /// The status menu's "Open Run Log…" and its failed-runs row (D6 decision 15). Leaves the
    /// chat window and its selection alone: the log is a window of its own.
    func showRunLog() {
        openRunLogWindow()
    }

    /// The one way any surface raises the main window: the status item's rows and "Show Chat", a
    /// notification's Open, the run log's transcript, and the hotkey. Selects `conversationId`
    /// first when the sidebar can show it; a background run's transcript or a subagent's scratch
    /// thread is never selected (`reveal(hit:)`'s rule).
    func showMainWindow(selecting conversationId: UUID?) {
        if let conversationId, conversations.contains(where: { $0.id == conversationId && $0.isUserFacing }) {
            selectedConversationId = conversationId
        }
        raiseMainWindow()
    }

    /// Where a job's card is delivered: the job's destination while it exists unarchived,
    /// otherwise Iris, which also covers a job deleted since (nil). `JobRunner` delivers by it and
    /// `revealCard` looks by it, so the two can never disagree (R4).
    ///
    /// Falling back rather than dropping: `deliverEvent` is a no-op for an unknown id, a card in
    /// an archived conversation is one nobody sees, and a run nobody hears about is the failure
    /// mode #187 exists to fix.
    func cardDestination(for job: Job?) -> UUID {
        if let wanted = job?.destinationConversationId,
           conversations.contains(where: { $0.id == wanted && !$0.isArchived }) {
            return wanted
        }
        return activityConversationId()
    }

    /// Opens the conversation holding a job's card and scrolls to it.
    ///
    /// Where a card would go today (`cardDestination`) is only the first place to look: once Iris
    /// rotates (`/new`), every older card sits in an archived Iris, and a destination can be
    /// deleted under its cards. So the search goes on through every conversation the sidebar can
    /// show, newest first, archived included (`reveal(hit:)` selects archived ones too). A card
    /// found nowhere gets one line in Iris naming the `/jobs ack` that clears it, rather than an
    /// empty Iris and an icon that stays lit.
    ///
    /// The job read is off the main actor: one row, but on the click's path.
    func revealCard(runId: UUID, jobId: UUID) async {
        let ledger = store.ledger
        let job = await Task.detached { (try? ledger.job(id: jobId)) ?? nil }.value
        let first = cardDestination(for: job)
        let candidates = conversations.filter { $0.id == first }
            + conversations.filter { $0.id != first && $0.isUserFacing }.sorted { $0.updatedAt > $1.updatedAt }
        for conversation in candidates {
            if let message = conversation.messages.last(where: {
                $0.role == .event && EventCard.decode($0.content)?.runId == runId
            }) {
                pendingScrollTarget = message.id
                showMainWindow(selecting: conversation.id)
                return
            }
        }
        let iris = activityConversationId()
        let name = job?.name ?? ledgerAttention.blocked.first { $0.runId == runId }?.jobName ?? "a job"
        emitCommandOutput(Self.goneCardLine(jobName: name, runId: runId), format: .markdown, to: iris)
        showMainWindow(selecting: iris)
    }

    /// The run log's transcript button (D6 decision 15): the app's one transcript sheet, on the
    /// main window, raised first so the sheet has a window to appear on.
    func openTranscript(_ conversationId: UUID) {
        // The sheet lives in the detail pane, which shows nothing with no conversation selected.
        showMainWindow(selecting: selectedConversationId == nil ? activityConversationId() : nil)
        transcriptSheetConversationId = conversationId
    }

    /// Whether a run's transcript conversation is still here, or retention has pruned it.
    func transcriptExists(_ conversationId: UUID) -> Bool {
        conversations.contains { $0.id == conversationId }
    }

    /// What `revealCard` says when a blocked run's card is in no conversation any more.
    static func goneCardLine(jobName: String, runId: UUID) -> String {
        let name = IrisEngine.flattenCardField(jobName, cap: IrisEngine.cardNameCap)
        let shortId = runId.uuidString.lowercased().prefix(8)
        return "The card for \(name)'s blocked run is gone; `/jobs ack \(shortId)` clears it."
    }

    /// What clicking a status item row does. A conversation row is an ask's delegation root or a
    /// goal wait; a root archived while its ask is live is moved out of the archive, since an
    /// archived conversation means an idle one (#182 §6.2) and this one is waiting on the owner.
    func openStatusRow(_ target: StatusMenuRow.Target) async {
        switch target {
        case .conversation(let id):
            unarchiveConversation(id)
            showMainWindow(selecting: id)
        case .card(let runId, let jobId):
            await revealCard(runId: runId, jobId: jobId)
        case .iris:
            showMainWindow(selecting: activityConversationId())
        case .runLog:
            showRunLog()
        case .nowhere:
            break
        }
    }

    var subagentWriteLedger: [UUID: [String]] = [:]
    var pendingApprovals: [ToolApprovalRequest] = [] {
        // D6 decision 7: every mutation passes through here, so a new ask meets the notification
        // policy and a gone one's banner is withdrawn without any site having to remember to.
        didSet { approvalsChanged(from: oldValue); recomputeNeedsHuman() }
    }
    /// Where notifications go: nil unless `IrisApp.init` installed one in a real `.app` bundle
    /// (D6 decision 8). Never set by `init`, which every test runs.
    @ObservationIgnored var notificationSink: (any NotificationSink)?
    /// The app's state when the policy decides. `.off` until `IrisApp.init` replaces it, so a
    /// sink installed with no context still posts nothing.
    @ObservationIgnored var notificationContext: @MainActor () -> NotificationContext = { .off }
    /// #920 slice 5: inbox notices waiting for their window to close (`noteInboxNotice`).
    @ObservationIgnored var pendingInboxNotices: [InboxNotice] = []
    /// How long inbox notices gather before one banner posts.
    @ObservationIgnored var inboxNotifyWindow: TimeInterval = 3
    /// Runs the flush after the window; a test replaces it to run it by hand.
    @ObservationIgnored var scheduleInboxFlush: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
    }
    /// Fail-closed denials recorded for background (unattended) conversations (#187) — never
    /// enqueued in `pendingApprovals`, since nobody is watching to resolve them. The ledger drains
    /// this per run via `takeBackgroundDenials(for:)` to mark it `blockedOnApproval`. The whole
    /// call is kept, not just its name: a card cannot ask anyone to approve a name, and "Approve
    /// and run" re-dispatches these arguments (spec §6).
    private(set) var backgroundDenials: [UUID: [BlockedCall]] = [:]
    /// Which background run a spawned conversation belongs to. A subagent or an evaluator
    /// descended from an unattended run is unattended too, and what it was refused is the RUN's
    /// denial: the ledger row and the event card belong to the job, not to the scratch
    /// conversation the run delegated into (and which is often deleted before anyone could drain
    /// it). Entries are dropped when the run they belong to is drained.
    @ObservationIgnored private var backgroundRunAncestor: [UUID: UUID] = [:]
    /// What linked descendants have spent, per background run (#313). Accrued in
    /// `updateTokenUsage` only while the run is registered in `activeRuns`, and dropped with the
    /// run's denials. Transient: never persisted, never on a `Codable` type.
    @ObservationIgnored private var backgroundRunDelegatedUsage: [UUID: TokenUsage] = [:]
    /// #239 3b: a routed subagent's pricing, by its conversation, set when it is spawned.
    @ObservationIgnored private var delegatedPricing: [UUID: DelegatedPricing] = [:]
    /// #239 3b: what a run's routed subagents spent, by run, then by `providerId|model`. Kept as
    /// raw tokens and priced when read, so a rate refreshed mid-run applies to the whole run.
    /// Per run, per routed model and price tier: the summed usage and whether it was spent over the model's
    /// long-context threshold (#1607), decided per call as it's added, so a total never crosses one.
    @ObservationIgnored private var backgroundRunOtherModels: [UUID: [String: (DelegatedPricing, UsageComponents, Bool)]] = [:]
    /// #1667: routed guard calls on a run's own conversation, already charged in `backgroundRunOtherModels`, so the run's
    /// budget doesn't also weigh them at the run's weights.
    @ObservationIgnored private var backgroundRunRoutedGuardOnRoot: [UUID: TokenUsage] = [:]
    /// Where a routed subagent's tokens are priced. Injectable for tests.
    @ObservationIgnored var priceBook: PriceBook = .shared
    /// #1355: where the OpenAI provider sends its calls, which decides the price family a round is charged at.
    @ObservationIgnored var openAIBaseURL: () -> String = { ConfigManager.shared.openAIBaseURL }
    /// #1146: the conversation the Diagnostics window's Conversation mode shows, set by the toolbar
    /// cost popover just before it opens the window. `diagnosticsRequest` counts those asks, so asking
    /// again for the same conversation still switches the open window to that mode. Transient: never
    /// persisted, never on a `Codable` type.
    var diagnosticsConversationId: UUID?
    var diagnosticsRequest = 0
    /// What a job run in flight is held to and where its spend is written (#313), registered by
    /// `JobRunner` for the run's conversation and dropped at the drain. Every engine working for
    /// the run — the run's own and any subagent or evaluator linked to it — checks this budget and
    /// writes this sink, so a delegated round is bounded and metered like one of the run's own.
    struct RunAccounting {
        let budget: TurnBudget
        let sink: any TurnUsageSink
    }
    @ObservationIgnored private var activeRuns: [UUID: RunAccounting] = [:]
    /// Subagents whose engine may still be working, by subagent conversation, with the run each
    /// was started for and how to stop it (#323). Registered by `SubagentManager` and removed only
    /// once the subagent's work has actually ended, so an entry here is a task still alive. A run's
    /// drain stops whatever is still registered under it: no subagent outlives its run. Transient.
    /// `background`, with the parent link in `delegationParent`, lets the user's Stop reach a
    /// background subagent, which no cancellation of the parent's tasks does (#236). `settled` is
    /// set once its result is decided: a settled subagent's last turn may still be writing, and
    /// the user has nothing left to stop.
    /// `stopRequest` is the user's Stop that reached it, recorded even when settled, so the
    /// post-back is routed by what the user asked for, not by the status that won the race.
    struct LiveSubagent {
        let run: UUID
        let background: Bool
        let stop: @Sendable (String) -> Void
        var settled = false
        var stopRequest: SubagentStopKind?
    }
    @ObservationIgnored private var liveSubagentTasks: [UUID: LiveSubagent] = [:]
    /// The subagents a strip row may offer Stop for: registered, unsettled, not already stopped.
    /// Observed, unlike the registry, so the button goes away the moment it would do nothing.
    private(set) var userStoppableSubagents: Set<UUID> = []
    /// State-gated tools each conversation has declared (5c §0.1). Transient, never persisted.
    @ObservationIgnored var stickyTools = StickyTools()
    var onSubagentComplete: [UUID: @Sendable (SubagentTermination) -> Void] = [:]
    /// Tests only, nil in production: runs on the MainActor just before a subagent is settled, in
    /// the same job, so a test can land a Stop after the poll has seen the result but before the
    /// settle (#454).
    @ObservationIgnored var beforeSubagentSettle: ((UUID) -> Void)?

    /// Fired by the `submit_evaluation` handler in the EVALUATOR's own conversation; the closure
    /// (registered by GoalEvaluator) reconciles the verdict and writes it to the ORIGINATING
    /// conversation. Keyed by the evaluator conversation id. Mirrors `onSubagentComplete`.
    /// `@MainActor`-isolated so the handler can do its bookkeeping directly. It is only ever
    /// invoked from MainActor context (`submit_evaluation`), and typing it that way is what lets
    /// `GoalEvaluator` record the evaluation inline instead of hopping through a detached Task —
    /// which used to defer the write to a later runloop turn (#103).
    var onEvaluationComplete: [UUID: @MainActor @Sendable (JSONValue?) -> Void] = [:]

    /// Reference count of in-flight "thinking" work. `isThinking` is derived from this.
    private var thinkingCount = 0
    /// Fix round 1 (#217/#19), item 4: the synthesised main row used to be driven by ONE global
    /// phase/start pair keyed on `selectedConversationId` at *render* time, but `beginThinking`/
    /// `endThinking` are a single global counter shared by every engine (main, subagent,
    /// evaluator) — a background subagent's turn bumped the same counter, so the main row stuck on
    /// a stale phase while a subagent ran, and switching conversations mid-turn showed
    /// conversation A's phase next to conversation B's tokens. Keyed by conversation id instead,
    /// set in `beginEngineTurn`/`updateRunPhase` (which run per-conversation already) and read
    /// in `visibleRuns` for whichever conversation is currently selected. "Running" itself is
    /// derived from `hasTurnInFlight(for:)`, not from a phase value, so a conversation with no
    /// recorded phase yet (the brief instant between `beginEngineTurn` and the first
    /// `updateRunPhase` call) still reads as active rather than idle.
    /// Fix round 1 follow-up: pruned in `endEngineTurn` (when `engineTurnCounts` for that
    /// conversation returns to nil) and in `deleteConversation`. Without this, every conversation
    /// that ever ran a turn — including a deleted subagent/evaluator, whose id nothing will ever
    /// look up again — left one entry behind here forever. `visibleRuns` only reads this while
    /// `hasTurnInFlight` says the conversation is running, so pruning it eagerly is safe: a running
    /// row with no entry yet (the brief window between `beginThinking`/`activeTasks` registering a
    /// turn and the engine's own `beginEngineTurn` call, e.g. during attachment/vision processing)
    /// simply reads as just-started rather than showing a previous turn's stale phase.
    private var mainPhaseByConversation: [UUID: ActivitySummary.Phase] = [:]
    /// When each conversation's current run of turns began (0→1 on its own `engineTurnCounts`
    /// entry). Pruned alongside `mainPhaseByConversation` — see its comment.
    private var mainStartTimeByConversation: [UUID: Date] = [:]
    /// Tracked UI-initiated tasks so they can be cancelled (e.g. when a conversation is deleted).
    private var activeTasks: [UUID: (conversationId: UUID?, task: Task<Void, Never>)] = [:]
    /// The running `/new` rotation of Iris, if any (5b §0.4). Non-nil also refuses a second `/new`:
    /// once the pin has moved, the new Iris has no turn in flight to refuse it otherwise.
    ///
    /// Observed, not `@ObservationIgnored`, along with `rotationConversationIds` and
    /// `rotationHold` below: `isThinking(in:)` (#234) reads all three, and a view rendering it
    /// must re-render when a rotation starts holding or when this goes nil at the end of the
    /// summary phase — the rotation runs under no conversation id, so these are its only
    /// observable signals there (review on #438).
    private(set) var rotationTask: Task<Void, Never>?
    /// The clock the rotation's archived title reads. Injectable so tests get a fixed date.
    @ObservationIgnored var rotationNow: () -> Date = { Date() }
    /// The clock that stamps when a goal decision was raised (#425). Injectable for tests.
    @ObservationIgnored var decisionClock: () -> Date = { Date() }
    /// The old Iris, and the new one once created: Esc in either stops the rotation. Observed —
    /// see `rotationTask`'s comment.
    var rotationConversationIds: Set<UUID> = []
    /// The old Iris counts as busy from the `/new` handler until its reflection turn ends, so a
    /// message typed in that window queues (and steers the reflection) instead of starting a
    /// second turn beside it. Set in the same MainActor step as the refusal check. Observed —
    /// see `rotationTask`'s comment.
    var rotationHold: UUID?
    /// Test seam for the pin's meta write; nil writes through `store`.
    @ObservationIgnored var pinnedMetaWriter: ((String) throws -> Void)?

    // MARK: - Mid-turn user messages (#172, #1064)

    /// A user message sent while a turn was already running on its conversation. Text-only
    /// entries are handed to the engine at its next model round (`takePendingSteers`) unless
    /// explicitly queued (`queued == true`, #1064); a queued entry or an entry with attachments,
    /// and anything queued behind it, waits and starts a fresh turn when the running one ends.
    /// Starting a second turn instead interleaves two turns on one history, which the providers
    /// answer with empty or rejected responses.
    struct PendingUserMessage: Identifiable, Sendable {
        /// Who the entry is from, which decides the label it is read under: the consumer must never
        /// render a peer's or a subagent's words under the user's own (#185 §5).
        enum Origin: Equatable, Sendable {
            case user
            /// A peer delivery queued through `IrisEngine.deliverPeerMessage`'s busy path.
            case peer
            /// A background subagent's post-back queued by `IrisEngine.handleSystemEvent` (#478).
            case systemEvent(source: String)
        }
        let id: UUID
        let text: String
        let attachments: [FileAttachment]
        let origin: Origin
        /// The engine that queued a post-back, which runs it if it is drained into a turn of its
        /// own. nil for the rest: the composer's path and peer deliveries use `AppState.engine`.
        let engine: IrisEngine?
        var isPeer: Bool { origin == .peer }
        /// #696: the peer delivery is a topic message, so the turn that reads it may not publish.
        var isTopic = false
        /// #1119: the peer delivery came from an MCP guest, so the turn that reads it runs with
        /// YOLO off (`guestOriginTurnConversations`).
        var isGuestOrigin = false
        /// #974 Task 15: the `AccessBinding` that turn must carry if this entry starts or joins
        /// it. nil unless `isGuestOrigin`; when multiple guest entries merge into one turn
        /// (`drainPendingUserMessages`), the first non-nil one is kept — a known simplification,
        /// since every merged entry is already guest-origin and the review focus this task was
        /// built for (a guest-steered `.main` turn cannot read owner memory) does not depend on
        /// which of several guests' bindings wins.
        var guestBinding: AccessBinding? = nil
        /// #1064: true when the user chose to queue this entry for after the running turn (`⌘-Enter`
        /// or `⌘`/`⌥`-click send) instead of steering the next model round.
        var queued = false
        /// #1064: the transcript `ChatMessage.id` appended when the user submitted this message, so
        /// cancelling it from the pending strip before it is consumed removes the user bubble too.
        var messageId: UUID? = nil
        /// Whether this entry waits for `drainPendingUserMessages` at turn end rather than being
        /// consumed mid-turn by `takePendingSteers` (#1064).
        var waitsForTurnEnd: Bool { queued || !attachments.isEmpty }
        /// An arrival rather than something the user typed: it waits for a goal follow-up too.
        var isArrival: Bool { origin != .user }
        /// Single-line summary for the composer's pending-messages strip (#1064).
        var summaryLine: String {
            let singleLine = text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !singleLine.isEmpty {
                return singleLine
            }
            if attachments.count == 1 {
                return attachments[0].filename
            }
            if attachments.count > 1 {
                return "\(attachments.count) attachments"
            }
            return "(empty)"
        }
        init(id: UUID = UUID(), text: String, attachments: [FileAttachment], isPeer: Bool = false,
             queued: Bool = false, messageId: UUID? = nil) {
            self.init(id: id, text: text, attachments: attachments, origin: isPeer ? .peer : .user,
                      queued: queued, messageId: messageId)
        }
        init(id: UUID = UUID(), text: String, attachments: [FileAttachment], origin: Origin,
             engine: IrisEngine? = nil, queued: Bool = false, messageId: UUID? = nil) {
            self.id = id
            self.text = text
            self.attachments = attachments
            self.origin = origin
            self.engine = engine
            self.queued = queued
            self.messageId = messageId
        }
    }

    /// A user-submitted pending message exposed to the composer's strip (#1064), paired with its
    /// effective mode (`isQueued == false` for `"Steer"`, `true` for `"Queued"`). Because
    /// `takePendingSteers` stops at the first entry where `waitsForTurnEnd` is true so order is
    /// preserved, any entry behind a queued or attachment entry is also effectively `"Queued"`.
    struct PendingUserItem: Identifiable, Equatable, Sendable {
        let id: UUID
        let summary: String
        let isQueued: Bool
    }
    private var pendingUserMessages: [UUID: [PendingUserMessage]] = [:]

    /// Reflection turns in progress (5b §0.6), keyed by conversation: the message count at the
    /// moment the turn first took a steer or a second engine turn began beside it, or nil while
    /// neither has happened. Everything said after that point may be an answer to the user, a
    /// peer or a subagent's report, not a report of memory edits.
    /// Transient; set and removed by `runReflection`.
    @ObservationIgnored private var reflectionSteerPoints: [UUID: Int?] = [:]

    /// Turns the engine starts for itself. Arrivals — the scheduler, the watcher, subagent
    /// post-backs — call `IrisEngine.processInput` directly and never create an `activeTasks`
    /// entry, so `activeTasks` alone cannot see them and `archiveRefusal` would happily let the
    /// user archive a conversation the agent is running tools in (#182 §6.1). A count, not a
    /// flag: two turns can overlap on one conversation and the first to finish must not clear
    /// the second's.
    private var engineTurnCounts: [UUID: Int] = [:]

    /// #469 §6 — each session's hop depth: the deepest peer message that has reached it since the
    /// user last typed into it (0 once they do). A send carries the sender's depth + 1. Follows causation, not
    /// `contextId`, so a loop cannot escape by starting a new thread on every hop. In memory.
    private var peerDepths: [UUID: Int] = [:]
    var peerRateLimiter = PeerRateLimiter()
    /// #920 Task 2: a per-emitter token bucket for `inbox_item`, separate from `peerRateLimiter` —
    /// an emitter raising decisions and one messaging peers are different kinds of flood, and one
    /// must not spend the other's budget.
    var inboxEmitRateLimiter = PeerRateLimiter()

    /// Called from `IrisEngine.processInput`'s own begin/end pair, which brackets every turn the
    /// engine runs — UI-initiated ones included, so a UI turn is counted by both sources.
    /// Double-counting is harmless; `hasTurnInFlight` only asks whether either is non-zero.
    func beginEngineTurn(for conversationId: UUID) {
        if (engineTurnCounts[conversationId] ?? 0) == 0 {
            mainStartTimeByConversation[conversationId] = Date()
            turnStartMessageCounts[conversationId] = conversations.first { $0.id == conversationId }?.messages.count
            // No turn is running here, so a box left in this conversation belongs to a round
            // nothing will finish (one a watchdog abandoned outside a bracketed turn): keep what it
            // showed before this turn starts (#583 review).
            commitStreams(in: conversationId)
        }
        // #1424: a turn in a loop that resumes on launch is marked in flight until it ends (`LoopLaunchGuard`).
        if conversations.first(where: { $0.id == conversationId })?.loop?.resumeOnLaunch == true {
            loopLaunchGuard.turnStarted(conversationId)
        }
        engineTurnCounts[conversationId, default: 0] += 1
        // A second turn beside a reflection appends its own replies inside the capture window, so
        // it ends the window the way a steer does (5b §0.6). A subagent's post-back no longer
        // starts one (it queues, #478), but any turn that does is covered here.
        if (engineTurnCounts[conversationId] ?? 0) > 1 { markReflectionBoundary(for: conversationId) }
    }

    /// Ends a running reflection's capture window at the current message count, the first time
    /// anything other than the reflection may start speaking in its conversation. A no-op when
    /// no reflection is running there, or when the window is already closed.
    private func markReflectionBoundary(for conversationId: UUID) {
        guard let watched = reflectionSteerPoints[conversationId], watched == nil,
              let count = conversations.first(where: { $0.id == conversationId })?.messages.count
        else { return }
        reflectionSteerPoints[conversationId] = .some(count)
    }

    func endEngineTurn(for conversationId: UUID) {
        guard let count = engineTurnCounts[conversationId] else { return }
        // Clamped at zero rather than going negative: an unpaired end must not make the next
        // real turn invisible.
        engineTurnCounts[conversationId] = count > 1 ? count - 1 : nil
        // A stream whose turn ended without its final write (a cancelled or abandoned task) keeps
        // what it showed, and leaves no box behind (#541).
        if engineTurnCounts[conversationId] == nil {
            loopLaunchGuard.turnEnded(conversationId)
            commitStreams(in: conversationId)
            markUnreadIfReplied(conversationId)
            // #696: no turn is left that a topic message started; a drain below sets it again.
            topicTurnConversations.remove(conversationId)
            // #1119: likewise for a guest-origin turn; a drain below sets it again.
            guestOriginTurnConversations.remove(conversationId)
            // #974 Task 15: the binding stamp travels with the bool above.
            guestSteeredBindings.removeValue(forKey: conversationId)
        }
        // An arrival turn — scheduler, watcher, subagent post-back — never passes through
        // `runThinkingTask`, so without this the message a user typed while one was running is
        // enqueued by `sendMessage` and then waits for some unrelated later UI turn to end
        // (#172 + #182 §6.1). Only at zero: draining while another turn is still running on this
        // conversation starts the interleaved turn the inbox exists to prevent. A UI turn is
        // counted here *and* in `activeTasks`, so this call no-ops for it and `runThinkingTask`'s
        // completion still does the draining.
        if engineTurnCounts[conversationId] == nil {
            // Fix round 1 follow-up (#217/#19): these two dictionaries were never pruned —
            // conversations that had ever run a turn (deleted subagents/evaluators included) each
            // left one stale entry behind forever. A running row with no recorded start falls back
            // to "0s"/no elapsed (`visibleRuns`) until the NEXT `beginEngineTurn` records one,
            // which is what makes it safe to drop this eagerly rather than only on delete.
            mainStartTimeByConversation[conversationId] = nil
            mainPhaseByConversation[conversationId] = nil
            // #187 §8.3: before the drain, not after. Anything the ending turn did not read is
            // put into history here — where it costs no turn — so that if the drain does start a
            // queued user turn, that turn's request already carries the news. Appending only, on
            // purpose: an event card is never itself a reason to call the model.
            flushPendingEventLines(for: conversationId)
            drainPendingUserMessages(for: conversationId)
            armDueLoopTick(conversationId)
        }
    }

    /// #1423: a loop tick that fell due while a turn ran fires as that turn ends, once, unless the drain just started
    /// another turn (whose end comes back here).
    private func armDueLoopTick(_ id: UUID) {
        guard let due = loopDue[id], due.at <= SuspendingClock().now, !hasTurnInFlight(for: id) else { return }
        armLoopIfIdle(id)
    }

    /// Test seam only — no production caller. The timing dictionaries are private, and the tests
    /// for `endEngineTurn`/`deleteConversation` pruning need to observe that an entry is gone.
    func hasMainTimingEntry(for conversationId: UUID) -> Bool {
        mainPhaseByConversation[conversationId] != nil || mainStartTimeByConversation[conversationId] != nil
    }

    /// Test seam only — no production caller. `rotationTask` is otherwise `private(set)`,
    /// written only by the `/new` handler's full async flow; this lets a unit test simulate "a
    /// rotation is in flight" (for `isThinking(in:)`, #234/#438) without driving `rotatePinned`.
    func setRotationTaskForTesting(_ task: Task<Void, Never>?) {
        rotationTask = task
    }

    /// Both sources OR'd. `activeTasks` is what cancellation can reach; `engineTurnCounts` also
    /// covers the arrival path, which nothing tracks per conversation.
    /// Decides whether a peer message may start a turn on `conversationId` and, if so, reserves
    /// the right to — in one synchronous body, so the decision and the reservation cannot be
    /// split (#240).
    ///
    /// The reservation *is* a turn count. `hasTurnInFlight` already reads `engineTurnCounts`, so
    /// claiming through `beginEngineTurn` makes a concurrent claimant see the conversation as busy
    /// immediately, with no new state to keep in step and no lock. The delivery releases it with
    /// `releasePeerDelivery` once the turn it handed off has finished; the real turn's own
    /// begin/end nests inside, so the count never touches zero mid-turn and the #172 drain still
    /// fires exactly once, at the release.
    ///
    /// Balanced on every path: a delivery that never reaches a turn still releases, which takes
    /// the count back to nil and drains an inbox that has nothing in it.
    func claimPeerDelivery(for conversationId: UUID) -> Bool {
        guard !hasTurnInFlight(for: conversationId) else { return false }
        // Side effect worth naming: going 0→1 also stamps `mainStartTimeByConversation`, so the
        // strip's elapsed time for a peer-delivered turn starts at the claim rather than at the
        // turn. That is the handoff — microseconds — and the alternative is
        // a second start-time concept for one case.
        beginEngineTurn(for: conversationId)
        return true
    }

    /// Gives back what `claimPeerDelivery` took.
    func releasePeerDelivery(for conversationId: UUID) {
        endEngineTurn(for: conversationId)
    }

    /// Whether a turn is running on `conversationId` — **or reserved** for one.
    ///
    /// The reservation half arrived with #240: `claimPeerDelivery` takes a turn count to hold a
    /// conversation between deciding it is idle and the turn actually registering. Every reader
    /// here treats a reservation as busy, and in each case that is the answer the caller wants: a
    /// user message typed in that window takes the #172 inbox and is drained when the turn ends
    /// rather than starting a second one beside it; an event line waits for the same flush;
    /// archiving refuses; `list_sessions` reports busy (waiting, if an approval is open); the activity strip counts it as running.
    func hasTurnInFlight(for conversationId: UUID) -> Bool {
        if (engineTurnCounts[conversationId] ?? 0) > 0 { return true }
        if rotationHold == conversationId { return true }
        return activeTasks.values.contains { $0.conversationId == conversationId }
    }

    /// Whether any conversation has a turn in flight, and how many do (#1067's self-report door).
    /// The same three sources `hasTurnInFlight(for:)` reads, aggregated, and deliberately returning
    /// no conversation id: the door is diagnostic, and a conversational read (which conversation,
    /// what it is doing) is outside what it may report.
    func anyTurnInFlight() -> (any: Bool, count: Int) {
        Self.aggregateTurns(engineTurnCounts: engineTurnCounts, rotationHold: rotationHold,
                            activeTaskConversations: activeTasks.values.map(\.conversationId))
    }

    /// The counting itself, pure so the branch a private `activeTasks` entry with no conversation
    /// takes can be tested without reaching the private map. A task with no conversation counts as
    /// one turn of its own: it is a turn in flight even though no conversation owns it.
    nonisolated static func aggregateTurns(engineTurnCounts: [UUID: Int], rotationHold: UUID?,
                               activeTaskConversations: [UUID?]) -> (any: Bool, count: Int) {
        var busy = Set(engineTurnCounts.filter { $0.value > 0 }.keys)
        if let rotationHold { busy.insert(rotationHold) }
        var unowned = 0
        for conversation in activeTaskConversations {
            if let conversation { busy.insert(conversation) } else { unowned += 1 }
        }
        let count = busy.count + unowned
        return (count > 0, count)
    }

    /// The subagent or evaluator conversation → the conversation that delegated it (#418), so an
    /// approval a delegate raises is charged to the session whose work is blocked on it. Transient:
    /// a delegate lives for one process at most, and nothing about it is persisted. It is also the
    /// only parent link the live-subagent registry walks for Stop (#236): one map, so the session
    /// an ask is charged to and the session whose Stop reaches a subagent cannot drift apart.
    @ObservationIgnored private var delegationParent: [UUID: UUID] = [:]
    /// How `deleteConversation` closes a sandbox session for good. A seam so a test can see the
    /// closes without the shared manager (invariant 7).
    @ObservationIgnored var closeSandboxSession: @Sendable (UUID) async -> Void = {
        await SandboxSessionManager.shared.closeSession($0)
    }
    /// How a withdrawn #611 opt-in ends the containers created under it; the conversation may
    /// start a new one, which the executor then judges without the opt-in. A seam, as above.
    @ObservationIgnored var endSandboxSession: @Sendable (UUID) async -> Void = {
        await SandboxSessionManager.shared.endSession($0)
    }
    /// The delegates that are goal evaluators, so their asks are labelled as such (#426).
    @ObservationIgnored private var evaluatorDelegates: Set<UUID> = []

    enum DelegateKind { case subagent, evaluator }

    /// The session `child` was delegated from, if it is a live delegate.
    func delegationParent(of child: UUID) -> UUID? { delegationParent[child] }

    func linkDelegate(_ child: UUID, of parent: UUID, kind: DelegateKind = .subagent) {
        delegationParent[child] = parent
        if kind == .evaluator { evaluatorDelegates.insert(child) } else { evaluatorDelegates.remove(child) }
    }

    /// Removes `child` from the tree and splices its delegates onto its own parent, so a
    /// background grandchild still working after its foreground parent ended stays under the
    /// session it works for: its asks are still charged there and that session's Stop still
    /// reaches it (#236).
    func unlinkDelegate(_ child: UUID) {
        let grandparent = delegationParent.removeValue(forKey: child)
        for (id, parent) in delegationParent where parent == child {
            delegationParent[id] = grandparent
        }
        evaluatorDelegates.remove(child)
    }

    /// Every delegate under `conversationId`, at any depth (#291). One read of the map, so take it
    /// before anything unlinks: `unlinkDelegate` splices a node's children onto its parent, and a
    /// walk interleaved with that could step past a grandchild.
    func delegationDescendants(of conversationId: UUID) -> [UUID] {
        delegationParent.keys.filter { $0 != conversationId && isDelegated($0, under: conversationId) }
    }

    /// Stops every live subagent under `conversationId`, through the same `stop` the run drain
    /// uses, and returns all its delegates — evaluators too — for the caller to deny and close
    /// (#291). Stopped before their sandbox sessions are closed, so no turn is left running into
    /// a closed session; the close's mark refuses any that does.
    @discardableResult
    func stopDelegates(under conversationId: UUID, reason: String) -> [UUID] {
        var descendants = delegationDescendants(of: conversationId)
        // Plus any the run's drain stopped (#563): one of those can exit, and unlink itself, before
        // this walk, and is still its run's to close.
        for id in drainedDelegates.removeValue(forKey: conversationId) ?? [] where !descendants.contains(id) {
            descendants.append(id)
        }
        for id in descendants { liveSubagentTasks[id]?.stop(reason) }
        return descendants
    }

    /// What a run's drain stopped, kept for that run's close (#563). Taken before the stop, because
    /// a stopped delegate unlinks as it exits and the close's walk would no longer find it.
    @ObservationIgnored private var drainedDelegates: [UUID: [UUID]] = [:]

    /// Whether `ancestor` is `id` or delegated it, directly or through other delegates. Bounded
    /// like `delegationRoot`.
    func isDelegated(_ id: UUID, under ancestor: UUID) -> Bool {
        var current = id
        for _ in 0..<16 {
            if current == ancestor { return true }
            guard let parent = delegationParent[current] else { return false }
            current = parent
        }
        return false
    }

    /// The session `id` works for: itself unless it is a delegate. Bounded, so a cycle written by
    /// a future caller degrades to a wrong attribution rather than a hang.
    func delegationRoot(of id: UUID) -> UUID {
        var current = id
        for _ in 0..<16 {
            guard let parent = delegationParent[current] else { return current }
            current = parent
        }
        return current
    }

    /// What `list_sessions` reports for `conversation` (#418), derived from state the harness
    /// owns — the approval queue, the turn counts and the goal contract — never from anything the
    /// session wrote about itself (#419 point 2). An approval outranks a running turn: the turn is
    /// parked on the dialog, so "busy" would say it is working when it is waiting on the user. A
    /// goal decision ranks below a running turn, since a turn in flight is not waiting on anyone.
    /// Recomputes `needsHuman` and assigns it only if it changed (#466). Main actor, from the three
    /// inputs' observers. The pinned conversation is found by a plain lookup, never through
    /// `activityConversationId()`, which can unpin or create one.
    func recomputeNeedsHuman() {
        let asks = pendingApprovals.map {
            NeedsHuman.Ask(root: $0.conversationId.map { delegationRoot(of: $0) }, toolName: $0.toolName)
        }
        let pinned = conversations.first { $0.isPinned && !$0.isArchived }?.id
        let marks = NeedsHuman.derive(asks: asks, conversations: conversations,
                                      blocked: ledgerAttention.blocked, pinnedId: pinned)
        if marks != needsHuman { needsHuman = marks }
    }

    // MARK: Unread replies (#592)

    /// Whether the person is looking at `conversationId` now: the app active, the chat window on
    /// screen and this conversation selected. The notification policy's own context, so a banner
    /// and the dot agree on what "looking" means.
    func isLooking(at conversationId: UUID) -> Bool {
        let context = notificationContext()
        return context.appActive && context.mainWindowVisible && context.selectedConversationId == conversationId
    }

    /// Marks a visible conversation unread unless the person is looking at it.
    func markUnread(_ conversationId: UUID) {
        guard let c = conversations.first(where: { $0.id == conversationId }), c.isUserFacing, !c.isArchived,
              !isLooking(at: conversationId), !unreadReplies.contains(conversationId) else { return }
        unreadReplies.insert(conversationId)
    }

    func clearUnread(_ conversationId: UUID) {
        if unreadReplies.contains(conversationId) { unreadReplies.remove(conversationId) }
    }

    /// The app became active or the window key: the selected conversation is read if it is looked at.
    func clearUnreadIfLooking() {
        if let selected = selectedConversationId, isLooking(at: selected) { clearUnread(selected) }
    }

    /// At a conversation's last turn end: unread if that turn added an agent reply.
    private func markUnreadIfReplied(_ conversationId: UUID) {
        let start = turnStartMessageCounts.removeValue(forKey: conversationId) ?? 0
        guard let messages = conversations.first(where: { $0.id == conversationId })?.messages,
              messages.count > start, messages[start...].contains(where: { $0.role == .agent }) else { return }
        markUnread(conversationId)
    }

    func sessionStatus(for conversation: Conversation) -> SessionStatus {
        let asks = pendingApprovals.filter {
            guard let owner = $0.conversationId else { return false }
            return delegationRoot(of: owner) == conversation.id
        }
        if let first = asks.first {
            // A tool name is not always ours (an MCP server chooses its own), and this phrase sits
            // in the listing's unquoted, harness-owned slot — so it is flattened like a card field.
            var phrase = "approval: " + IrisEngine.flattenCardField(first.toolName, cap: IrisEngine.cardNameCap)
            if let owner = first.conversationId, owner != conversation.id {
                phrase += evaluatorDelegates.contains(owner) ? " (evaluator)" : " (subagent)"
            }
            if asks.count > 1 { phrase += ", +\(asks.count - 1) more" }
            return .waiting(on: phrase, since: first.requestedAt)
        }
        if hasTurnInFlight(for: conversation.id) { return .busy }
        if let contract = conversation.goalContract, let wait = NeedsHuman.goalWait(contract) {
            // When the decision was raised (#425), not the last write: a peer's message or an event
            // card moves `updatedAt`. A contract from before the stamp falls back to it.
            return .waiting(on: wait, since: contract.waitingSince ?? conversation.updatedAt)
        }
        return .idle
    }

    /// Whether `conversationId` itself has a turn running — the per-conversation counterpart to
    /// the global `isThinking` (#234). `nil` (no selection) is never thinking. Every UI surface
    /// that shows status for ONE conversation — the composer's "Iris is thinking..." row, the
    /// spectrum line, the LED bar; Escape via `hasInterruptibleWork(in:)` — must call this with
    /// `selectedConversationId`/the conversation it is rendering, not read `isThinking` directly,
    /// or a subagent/evaluator turn (or any other conversation's turn) lights up a conversation
    /// that is actually idle. Built on `hasTurnInFlight` rather than a parallel flag, per #234's
    /// instructions: `AppState` already tracks per-conversation activity for `list_sessions`
    /// (#418/#423) and there is no reason for a second source of truth.
    ///
    /// Also true for either side of an in-flight `/new` rotation (`rotationConversationIds`).
    /// `hasTurnInFlight` alone goes false for the new conversation the moment the pin moves —
    /// `rotationHold` is released right after the reflection turn, before the summary call, and
    /// the summary itself runs outside any per-conversation turn — but the rotation is still a
    /// real, visible, user-started operation on that specific (old, new) pair, and Esc must still
    /// reach it there (`ConversationRotationTests.stopDuringSummaryFinishesWithoutIt`). This stays
    /// narrow: it only ever covers the two conversations one rotation names, never "anything else
    /// in the app is busy" the way the old global-flag guard accidentally did.
    func isThinking(in conversationId: UUID?) -> Bool {
        guard let conversationId else { return false }
        if hasTurnInFlight(for: conversationId) { return true }
        // Belt and braces: `&&` would be correct too, since every rotation transition also flips
        // `rotationTask`, which is always read and tracked. Reading both keeps each field a
        // dependency on its own, which `rotationFieldsAreObservedByIsThinking` pins (#438 review).
        let rotating = rotationTask != nil
        let inRotation = rotationConversationIds.contains(conversationId)
        return rotating && inRotation
    }

    /// Whether Esc/Stop has anything to reach in `conversationId`: its own turn or rotation, a
    /// follow-up turn still waiting to start, or a background subagent working for it while it is idle (#236), settled ones included: a Stop
    /// while one is being graded must still record `.parent` so its result does not wake the
    /// parent (`stopBackgroundSubagents`). Wider than `isThinking(in:)` on
    /// purpose; the indicator stays scoped to the conversation's own turn. Both Esc guards
    /// (`ChatView.handleEscape`, `interruptActiveConversation`) go through this one predicate.
    func hasInterruptibleWork(in conversationId: UUID?) -> Bool {
        guard let conversationId else { return false }
        return isThinking(in: conversationId)
            || !backgroundSubagents(under: conversationId, stoppableOnly: false).isEmpty
            // A follow-up turn waiting out its delay (a reprompt, the goal-complete skill check):
            // nothing is in flight yet, but Esc must still be able to cancel it (#474).
            || engine?.goalLoopIsLive(for: conversationId) == true
    }

    func enqueuePendingUserMessage(text: String, attachments: [FileAttachment], for conversationId: UUID, isPeer: Bool = false,
                                   isTopic: Bool = false, isGuestOrigin: Bool = false, guestBinding: AccessBinding? = nil,
                                   queued: Bool = false, messageId: UUID? = nil) {
        var entry = PendingUserMessage(text: text, attachments: attachments, isPeer: isPeer,
                                       queued: queued, messageId: messageId)
        entry.isTopic = isTopic
        entry.isGuestOrigin = isGuestOrigin
        entry.guestBinding = guestBinding
        pendingUserMessages[conversationId, default: []].append(entry)
    }

    /// User-submitted pending messages in arrival order with their effective mode (#1064).
    /// Anything behind a queued or attachment entry waits for turn end (`isQueued == true`) so
    /// arrival order is preserved; if the blocking entry ahead of it is cancelled, a steer behind
    /// it flips back to `isQueued == false`.
    func pendingUserItems(for conversationId: UUID) -> [PendingUserItem] {
        guard let queue = pendingUserMessages[conversationId], !queue.isEmpty else { return [] }
        var blockedByQueued = false
        var items: [PendingUserItem] = []
        for entry in queue {
            if entry.waitsForTurnEnd {
                blockedByQueued = true
            }
            guard entry.origin == .user else { continue }
            items.append(PendingUserItem(
                id: entry.id,
                summary: entry.summaryLine,
                isQueued: blockedByQueued
            ))
        }
        return items
    }

    /// Cancels an unconsumed user message from the pending inbox and removes its transcript bubble
    /// from the conversation (#1064). Returns `false` if the entry was already consumed by the
    /// engine or does not belong to the user.
    @discardableResult
    func cancelPendingUserMessage(id: UUID, in conversationId: UUID) -> Bool {
        guard var queue = pendingUserMessages[conversationId],
              let idx = queue.firstIndex(where: { $0.id == id && $0.origin == .user }) else {
            return false
        }
        let removed = queue.remove(at: idx)
        pendingUserMessages[conversationId] = queue.isEmpty ? nil : queue
        if let messageId = removed.messageId,
           let convIdx = conversations.firstIndex(where: { $0.id == conversationId }),
           let msgIdx = conversations[convIdx].messages.firstIndex(where: { $0.id == messageId }) {
            conversations[convIdx].messages.remove(at: msgIdx)
            markChanged(conversationId, .messagesReplaced)
        }
        return true
    }

    /// A background subagent's post-back, already sanitised, held for the turn in flight or the
    /// goal follow-up waiting to run (#478).
    func enqueuePendingSystemEvent(_ text: String, source: String, for conversationId: UUID, engine: IrisEngine) {
        pendingUserMessages[conversationId, default: []].append(
            PendingUserMessage(text: text, attachments: [], origin: .systemEvent(source: source), engine: engine))
    }

    func pendingUserMessageCount(for conversationId: UUID) -> Int {
        pendingUserMessages[conversationId]?.count ?? 0
    }

    /// The leading steer entries, removed from the inbox, in arrival order, paired with whether
    /// each is a peer delivery (#185 §5) rather than something the user typed — the engine must
    /// not present a peer entry under the user's own label. Stops at the first entry that waits
    /// for turn end (`queued` or has attachments, #1064) so order is preserved. The engine calls
    /// this at every model round.
    func takePendingSteers(for conversationId: UUID) -> [PendingUserMessage] {
        var queue = pendingUserMessages[conversationId] ?? []
        var taken: [PendingUserMessage] = []
        while let first = queue.first, !first.waitsForTurnEnd {
            taken.append(first)
            queue.removeFirst()
        }
        pendingUserMessages[conversationId] = queue.isEmpty ? nil : queue
        if !taken.isEmpty { markReflectionBoundary(for: conversationId) }
        if taken.contains(where: \.isTopic) { topicTurnConversations.insert(conversationId) }
        if taken.contains(where: \.isGuestOrigin) { guestOriginTurnConversations.insert(conversationId) }
        // dev-3 review of #1212, finding 1: fold ALL guest bindings in this batch via the meet,
        // not just the first one — a narrower guest's entry ahead of a wider guest's in the same
        // steer must still end up narrower, never whichever happened to be first.
        let folded = taken.compactMap(\.guestBinding).reduce(nil as AccessBinding?, { accumulated, next in
            guard let accumulated else { return next }
            return AccessBinding.meetGuestBindings(accumulated, next)
        })
        if let folded { markGuestSteeredBinding(folded, for: conversationId) }
        return taken
    }

    /// Whatever a finished turn did not consume becomes the next turn: the leading text entries
    /// joined as one message, or the first attachment entry on its own. Runs when a tracked task
    /// completes and when the last engine turn on the conversation ends; the `hasTurnInFlight`
    /// guard is what keeps the new turn from overlapping a still-running one, since both sources
    /// can fire for the same turn. The entries are removed from the inbox *before* `startTurn`,
    /// and `startTurn` only schedules a `Task`, so a re-entrant call cannot replay them.
    ///
    /// Round 3 (#185 §7): the join stops at an origin change, not just at the first attachment —
    /// a peer entry must never merge into one turn with a user entry, since the merged turn would
    /// need to carry one `isPeer` value for text that is not homogeneously one or the other.
    ///
    /// #478: an arrival at the head of the inbox also waits while a goal follow-up is pending,
    /// because that follow-up's turn reads it as a steer before its first model call. When the
    /// follow-up ends without running a turn, its task calls this again.
    func drainPendingUserMessages(for conversationId: UUID) {
        guard !hasTurnInFlight(for: conversationId),
              var queue = pendingUserMessages[conversationId], !queue.isEmpty else { return }
        let lead = queue[0].origin
        // #1066: routed by the target conversation; the stored engine is the SENDER's.
        let owner = engine(forTurnOn: conversationId, caller: queue[0].engine)
        // A pending follow-up, not `goalLoopIsLive`: an ordinary turn is still counted live there
        // while this drain runs at its end, and holding then left the entry with no drain to come.
        if queue[0].isArrival, owner?.goalFollowUpPending(for: conversationId) == true { return }
        if case .systemEvent = lead, owner == nil { return }
        var texts: [String] = []
        var anyTopic = false
        var anyGuest = false
        var joinedGuestBinding: AccessBinding? = nil
        while let first = queue.first, first.attachments.isEmpty, first.origin == lead {
            texts.append(first.text)
            anyTopic = anyTopic || first.isTopic
            anyGuest = anyGuest || first.isGuestOrigin
            // dev-3 review of #1212, finding 1: meet across every joined entry, not first-wins —
            // a narrower guest's entry anywhere in the batch must still end up narrower.
            if let binding = first.guestBinding {
                joinedGuestBinding = joinedGuestBinding.map { AccessBinding.meetGuestBindings($0, binding) } ?? binding
            }
            queue.removeFirst()
        }
        var next = texts.isEmpty
            ? queue.removeFirst()
            : PendingUserMessage(text: texts.joined(separator: "\n\n"), attachments: [], origin: lead, engine: owner)
        // A joined turn is a topic turn if any of its parts was (#696): the stricter reading.
        if anyTopic { next.isTopic = true }
        if next.isTopic { topicTurnConversations.insert(conversationId) }
        // Same stricter reading for a guest part (#1119).
        if anyGuest { next.isGuestOrigin = true }
        if next.isGuestOrigin { guestOriginTurnConversations.insert(conversationId) }
        // #974 Task 15: carries the binding alongside the bool, folded via the meet above.
        if texts.isEmpty { joinedGuestBinding = next.guestBinding }
        if let joinedGuestBinding { markGuestSteeredBinding(joinedGuestBinding, for: conversationId) }
        pendingUserMessages[conversationId] = queue.isEmpty ? nil : queue
        if case .systemEvent(let source) = next.origin {
            // Not `startTurn`: that is the composer's path, which runs as a "UI" turn. Reserved
            // here, synchronously, so a second drain or a user's send sees the conversation busy.
            let engine = owner!
            beginEngineTurn(for: conversationId)
            Task { [weak self] in
                await engine.processInput(next.text, source: source, conversationId: conversationId)
                self?.endEngineTurn(for: conversationId)
            }
            return
        }
        startTurn(text: next.text, attachments: next.attachments, in: conversationId, isPeer: next.isPeer)
    }

    // MARK: - Pending event lines (#187 §8.3)

    /// The model-facing lines of event cards (`EventCard.historyLine`, already sanitised) that
    /// were delivered while their destination had a turn in flight, waiting for that turn to read
    /// them. Deliberately NOT `pendingUserMessages`: that inbox is drained by
    /// `drainPendingUserMessages`, which *starts a turn* for whatever is left in it, and an event
    /// card must never wake the model — a job finishing is news, not a request. This queue is
    /// drained by the engine at the same model-round boundary it takes steers, and anything still
    /// in it when the turn ends is appended straight to history by `endEngineTurn`.
    private var pendingEventLines: [UUID: [String]] = [:]

    func enqueueEventLine(_ text: String, for conversationId: UUID) {
        pendingEventLines[conversationId, default: []].append(text)
    }

    /// Everything queued, in arrival order, removed from the queue. The engine calls this at
    /// every model round (after `takePendingSteers`, so a steer the user typed is read before
    /// harness news that landed in the same window) and `endEngineTurn` calls it once more.
    func takePendingEventLines(for conversationId: UUID) -> [String] {
        let lines = pendingEventLines[conversationId] ?? []
        pendingEventLines[conversationId] = nil
        return lines
    }

    /// Appends each queued line to history as its own `user` entry. Used at turn end, where there
    /// is no round left to read them: they sit in history so the *next* turn — whenever the user
    /// or some arrival starts one — sees what happened while it was away.
    private func flushPendingEventLines(for conversationId: UUID) {
        for line in takePendingEventLines(for: conversationId) {
            appendContentToHistory(for: conversationId, content: Self.eventLineContent(line))
        }
    }

    /// Empties the inbox and returns how many messages were dropped (Stop, /stop, deletion).
    @discardableResult
    private func discardPendingUserMessages(for conversationId: UUID) -> Int {
        let count = pendingUserMessages[conversationId]?.count ?? 0
        pendingUserMessages[conversationId] = nil
        return count
    }

    /// Ends `rotationHold` and starts whatever was queued behind it, as the end of a turn would.
    func releaseRotationHold() {
        guard let held = rotationHold else { return }
        rotationHold = nil
        drainPendingUserMessages(for: held)
    }

    /// Test seam: drive `sendMessage` through an engine with a scripted client.
    func installEngine(_ engine: IrisEngine) {
        self.engine = engine
    }

    private(set) var engine: IrisEngine!

    /// #1066: each live guest session's own engine, keyed by its conversation. Registered by the
    /// guest-session registry when it creates a session and dropped with the conversation.
    @ObservationIgnored private(set) var guestEngines: [UUID: IrisEngine] = [:]

    /// Refused (false) unless `conversationId` is a guest conversation of the same client as the
    /// engine (#1124): an engine is never routable to another client's session.
    @discardableResult
    func register(guestEngine: IrisEngine, for conversationId: UUID) -> Bool {
        guard let conversation = conversations.first(where: { $0.id == conversationId }), conversation.isGuest,
              let clientId = conversation.guestClientId, guestEngine.guestClientId == clientId else { return false }
        guestEngines[conversationId] = guestEngine
        return true
    }

    func unregisterGuestEngine(for conversationId: UUID) {
        guestEngines[conversationId] = nil
    }

    /// #931 B2b: the `.a2aPeer` engine of each live peer task, keyed by its conversation.
    @ObservationIgnored private(set) var a2aEngines: [UUID: IrisEngine] = [:]

    /// Registers `peerEngine` for `conversationId` only when the conversation is that same peer's task.
    @discardableResult
    func register(a2aEngine peerEngine: IrisEngine, for conversationId: UUID) -> Bool {
        guard peerEngine.principal == .a2aPeer, let peer = peerEngine.a2aPeer, !peer.isEmpty,
              conversations.first(where: { $0.id == conversationId })?.a2aPeer == peer else { return false }
        a2aEngines[conversationId] = peerEngine
        return true
    }

    func unregisterA2AEngine(for conversationId: UUID) {
        a2aEngines[conversationId] = nil
    }

    /// #1575: what peers' tasks have spent today, each peer under `A2APeerSpend.key`, kept in `guest_spend` so a restart
    /// doesn't refill a day's budget. Replaceable so a test reads its own clock and store.
    @ObservationIgnored lazy var a2aSpend = GuestSpendLedger(persistence: StoreGuestSpendPersistence(store: store))

    enum A2ASpendCheck: Equatable {
        case within
        /// The peer has spent `A2APeerSpend.dailyTokenCap` or more today.
        case over
        /// The ledger can't be read, so no budget can be checked (re-read on the next check).
        case unreadable(String)
    }

    /// Whether `peer` may spend more today. A task is checked before it starts and on every tick while it runs.
    func a2aSpendCheck(peer: String) async -> A2ASpendCheck {
        if let reason = await a2aSpend.unreadable() { return .unreadable(reason) }
        return await a2aSpend.todayTotal(for: A2APeerSpend.key(peer)) >= A2APeerSpend.dailyTokenCap ? .over : .within
    }

    enum A2ATaskStart: Equatable {
        case started(UUID)
        /// The peer has no readable access profile, so its task can run nothing.
        case unlinked
        /// No qualified judge: every call would be refused, so the task isn't started.
        case noJudge
        case failed(String)
    }

    /// Where peer tasks' working folders live: outside Iris's home (a non-owner reads nothing there) and outside the
    /// user-wide temporary folder (a fleet role's judged command may write that; it may not write here).
    /// Keyed by Iris's home too (B2b-2, dev-3): two dev processes on different `IRIS_DEV_HOME`s share a bundle id, and
    /// one's launch cleanup must never empty the other's live task folders.
    nonisolated static func a2aScratchRoot(home: String = NSHomeDirectory(), bundleId: String = IrisDefaults.appDomain,
                                           irisHome: String = IrisPaths.default.root.path) -> URL {
        let digest = SHA256.hash(data: Data(IrisPaths.realPath(irisHome).utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Caches").appendingPathComponent(bundleId)
            .appendingPathComponent("a2a").appendingPathComponent("home-" + digest)
    }

    /// Starts a verified peer's task: its own 0700 working folder, a conversation that only an `.a2aPeer` engine for
    /// that peer may run, and its first turn on `text`. Nothing is created when the peer is unlinked or no judge
    /// qualifies. `peer` must be the principal `PeerSignatureVerifier` admitted, never a name from the task's body.
    func startA2ATask(peer: String, text: String, skippedParts: Int = 0, scratchRoot: URL = AppState.a2aScratchRoot(),
                      store: AccessProfileStore = AccessProfileStore(paths: .default),
                      client: any LLMClientProtocol = LLMClient()) -> A2ATaskStart {
        guard IdentityKey.a2aPeer(principal: peer) != nil else { return .unlinked }
        guard case .success = fleetJudgeFactory(fleetJudgeConfig()) else { return .noJudge }
        let scratch = scratchRoot.appendingPathComponent(UUID().uuidString)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: scratchRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scratchRoot.path)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failed("its working folder couldn't be made: \(error.localizedDescription)")
        }
        let path = IrisPaths.canonicalPath(scratch.path)
        guard let binding = IrisEngine.a2aPeerBinding(peer: peer, scratch: path, store: store) else {
            try? FileManager.default.removeItem(at: scratch)
            return .unlinked
        }
        let peerEngine = IrisEngine.makeA2APeerEngine(state: self, peer: peer, binding: binding, store: store, client: client,
                                                     skippedParts: skippedParts, spend: a2aSpend)
        let id = createNewConversation(a2aPeer: peer, title: "A2A task from \(peer)", select: false)
        if let idx = conversations.firstIndex(where: { $0.id == id }) {
            conversations[idx].workspacePath = path
            markChanged(id, .metadata)
        }
        a2aScratch[id] = scratch
        a2aRoots[id] = Array(binding.profile.fsRoots)
        guard register(a2aEngine: peerEngine, for: id) else {
            endA2ATask(id)
            return .failed("its session couldn't be started")
        }
        runThinkingTask(conversationId: id) {
            await peerEngine.processInput(text, source: Self.a2aTaskSource, conversationId: id)
        }
        return .started(id)
    }

    nonisolated static let a2aTaskSource = "a2a"

    /// True once nothing more can happen in the task on its own: no turn running, no approved call running, and no
    /// held call waiting for the person. A task whose engine is gone (ended or cancelled) is settled.
    func a2aTaskSettled(_ id: UUID) -> Bool {
        guard a2aEngines[id] != nil else { return true }
        if hasTurnInFlight(for: id) || (a2aApprovedCallsRunning[id] ?? 0) > 0 { return false }
        return !a2aTaskHasOpenHold(id)
    }

    /// Whether a call of the task waits in the Inbox (A2A's input-required).
    func a2aTaskHasOpenHold(_ id: UUID) -> Bool {
        (a2aHeldCalls[id] ?? []).map(\.itemId).contains { itemId in
            guard let bound = (try? store.inbox.loopCall(itemId: itemId)) ?? nil else { return false }
            return !bound.ran
        }
    }

    /// The task's last reply, the text B2b-2 sends back as its result.
    func a2aTaskFinalReply(_ id: UUID) -> String? {
        conversations.first(where: { $0.id == id })?.messages.last(where: { $0.role == .agent })?.content
    }

    /// Stops the task: its turns are cancelled, every call still waiting in the Inbox is spent so no later answer runs
    /// it, and its engine is dropped, so nothing more runs in it. The conversation stays for the owner to read.
    func cancelA2ATask(_ id: UUID) {
        guard let peerEngine = a2aEngines[id] else { return }
        cancelTasks(for: id)
        Task { await peerEngine.cancelReprompt(for: id) }
        for held in a2aHeldCalls[id] ?? [] { _ = try? store.inbox.claimLoopCallRun(itemId: held.itemId, at: Date()) }
        unregisterA2AEngine(for: id)
    }

    /// Ends the task: cancelled if it isn't already, and its working folder removed.
    func endA2ATask(_ id: UUID) {
        cancelA2ATask(id)
        if let scratch = a2aScratch.removeValue(forKey: id) { try? FileManager.default.removeItem(at: scratch) }
        a2aHeldCalls[id] = nil
        a2aRoots[id] = nil
        a2aApprovedCallsRunning[id] = nil
    }

    /// Counted, not a flag: two of the task's held calls approved together each hold it busy until their own result's
    /// turn is over (B2b-2).
    func noteA2AApprovedCall(_ id: UUID, running: Bool) {
        if running {
            guard a2aEngines[id] != nil else { return }
            a2aApprovedCallsRunning[id, default: 0] += 1
        } else if let count = a2aApprovedCallsRunning[id] {
            a2aApprovedCallsRunning[id] = count > 1 ? count - 1 : nil
        }
    }

    @ObservationIgnored private var a2aScratch: [UUID: URL] = [:]
    /// The folders each live task's binding grants, its working folder included: what the judge's hard line checks.
    @ObservationIgnored private var a2aRoots: [UUID: [String]] = [:]
    @ObservationIgnored private var a2aApprovedCallsRunning: [UUID: Int] = [:]

    /// #1066: the engine that runs a turn on `conversationId`, chosen by the TARGET and not by
    /// whoever started the delivery. A peer message used to run on the sender's engine; with a
    /// second engine kind that would run a role's reply to a guest under `.main` (a floor escape)
    /// and a guest's message under a role's principal. Everything that is not a guest on either
    /// side is returned exactly as before: the caller's own engine, or `AppState.engine` when
    /// there is none. A guest target with no registered engine gets nil: no turn, never a fallback.
    func engine(forTurnOn conversationId: UUID, caller: IrisEngine?) -> IrisEngine? {
        if conversations.first(where: { $0.id == conversationId })?.isGuest == true {
            return guestEngines[conversationId]
        }
        // #931 B2b: a peer's task runs only on its own engine; with none registered (after a relaunch), no turn.
        if conversations.first(where: { $0.id == conversationId })?.a2aPeer != nil {
            return a2aEngines[conversationId]
        }
        if let caller, caller.principal == .mcpGuest || caller.principal == .a2aPeer { return engine }
        return caller ?? engine
    }
    /// #813: standing-context writes held from a conversation that has read untrusted output,
    /// in every state (the report and Settings read decided ones too). Loaded with the store.
    var pendingContextWrites: [PendingContextWrite] = []
    /// Durable conversation persistence (#163). Injected so tests get an in-memory database.
    let store: ConversationStore
    /// Rows `loadConversations()` could not decode on the most recent load (#163). Internal for
    /// the one-time system-line notice below and for tests.
    private(set) var loadedSkippedRows: [SkippedRow] = []
    /// Conversations whose quarantine or ordinal-gap repair failed to write on the most recent
    /// load (#189, #501).
    /// Internal for the launch-notice below and for tests.
    private(set) var loadedRepairFailed: [UUID] = []

    /// Test seams for the launch notice below: nil means compute the real answer from
    /// `IrisPaths.default.modelsDir` at launch, which is what production always does. Injectable
    /// so tests can pin `.provisioned`/`.unprovisioned`: under test the models directory is the
    /// empty per-process home's (#304), so only a seam can make a tier read as provisioned. `tier2Provisioning` mirrors
    /// `tier3Provisioning` (#202) for the tier-2 CoreML model (#210).
    ///
    /// `ensuresIris` (#746) makes sure the pinned Iris exists at launch, creating it only when the store has none; it only
    /// applies with `createIfEmpty`, so a headless caller never creates one.
    ///
    /// `createIfEmpty` and `emitLaunchNotices` are both things a *window* needs and a headless
    /// caller must not do to somebody's store: `iris --run-job` (#187 §8) opens the real database,
    /// fires one job and flushes, so without these it would commit an empty "New Conversation" and
    /// a guard-provisioning notice on every measurement. Neither affects a run, its row, its card
    /// or its approvals; only the app passes true.
    init(store: ConversationStore = .makeDefault(),
         tier2Provisioning: InjectionGuard.Tier2Provisioning? = nil,
         tier3Provisioning: InjectionGuard.Tier3Provisioning? = nil,
         createIfEmpty: Bool = true,
         emitLaunchNotices: Bool = true,
         guardedConfig: ConfigManager = .shared,
         writableRoots: WritableRootsRecord = WritableRootsRecord(),
         runsGateUpgrade: Bool = NSClassFromString("XCTestCase") == nil,
         ensuresIris: Bool = NSClassFromString("XCTestCase") == nil) {
        self.store = store
        self.scriptKeychain = guardedConfig.guardedKeychain
        // Before the launch reconcile and seed below, which write into it.
        self.writableRoots = writableRoots
        self.engine = IrisEngine(state: self)
        loadConversations()
        // Before the retitle, which reads `isPinned`.
        repairPinnedConversation()
        retitleLegacyPinnedConversation()
        // #746: Iris is there from the first launch, not from whatever first needs it. Before the
        // blank conversation below, so on an empty store that one stays last and is what the next
        // launch reopens. A store that already had conversations gets Iris last, so its next
        // launch opens on Iris, as the first lazily created Iris always did.
        // Off under test unless asked for: an extra conversation at load would move every test's
        // counts and indices.
        if createIfEmpty, ensuresIris { _ = activityConversationId() }
        // `selectedConversationId == nil` covers more than an empty store: #187's background job
        // conversations are loaded but never selected, so a store holding nothing else still has
        // to open in a fresh conversation.
        if createIfEmpty, conversations.isEmpty || selectedConversationId == nil {
            createNewConversation()
        }
        // Where a launch notice goes, or nowhere. One expression rather than a condition on each
        // of the six below, so a notice added later cannot miss the switch.
        let noticeTarget = emitLaunchNotices ? selectedConversationId : nil
        launchResumesLoops = emitLaunchNotices
        // #678: what the guarded settings' launch found (an upgrade reset, a defaults write that
        // was ignored, a missing or unreadable item).
        if let target = noticeTarget { postGuardedNotices(guardedConfig.takeGuardedNotices(), to: target) }
        // #1478: a dev build on an IRIS_DEV_HOME override says so, so a stray variable can't fork state unseen.
        if let target = noticeTarget, let notice = DevHomeOverride.launchNotice { appendLaunchNotice(notice, to: target) }
        // #717: the file's roots merged into the guarded record first, then what's live now.
        if writableRoots.reconcile(), let target = noticeTarget {
            appendLaunchNotice(Self.writableRootsChangedNotice(writableRoots.url.path), to: target)
        }
        seedWritableRoots()
        if emitLaunchNotices { _ = writableRootsDamaged() }
        // #687: once, the gate scripts that just lost the network. Only here, inside the notice
        // branch, so a process that announces nothing (`--run-job`) never takes the marker.
        // Off under test unless asked for: the process-global defaults would let the first state a
        // test builds over a store with a gate pause it, and take the marker for every other test.
        if let target = noticeTarget, runsGateUpgrade {
            let ledger = store.ledger
            if let notice = Self.gateNetworkNotice(jobs: (try? ledger.jobs()) ?? [], defaults: guardedConfig.store,
                                                   pause: { id in _ = try? ledger.pauseUnlessOwnerPaused(jobId: id, reason: Self.gateNeedsReviewReason) }) {
                appendLaunchNotice(notice, to: target)
            }
        }
        // Every launch notice below goes through `appendLaunchNotice`, which persists it like any
        // other system message but skips it when the same wording is already in the conversation.
        // Several of these conditions recur on every launch until a human intervenes, so dedup by
        // content is what keeps them from stacking up.
        if !loadedSkippedRows.isEmpty, let target = noticeTarget {
            // Two different things end up in `skipped`, and they need different wording. A bad
            // message/history row belonging to a conversation that still loaded was moved to
            // `quarantine` and the conversation came back without it. Rows belonging to a
            // conversation that is NOT in the load — an unreadable metadata column, a table whose
            // every row failed to decode — were deliberately left untouched on disk, and will be
            // reported again on every launch until someone fixes them.
            let loadedIds = Set(conversations.map(\.id))
            // A conversation whose repair failed (#189) is also absent from `loadedIds` — its own
            // notice below covers it, and without this exclusion its skipped rows would fall into
            // `leftInPlace`'s catch-all and also claim it "could not be read", which isn't true:
            // it was read fine, the *repair* failed, and it will be retried, not left in place.
            let repairFailedIds = Set(loadedRepairFailed)
            let quarantined = loadedSkippedRows.filter { row in
                guard let id = row.conversationId, loadedIds.contains(id) else { return false }
                return (row.table == "messages" || row.table == "history") && row.ordinal != nil
            }
            // A kept row is a conversation that loaded fine and lost one saved detail (#233). It
            // belongs in neither bucket below: it was read, so "could not be read" is false, and
            // it is not left in place either — the next metadata write rewrites the whole row, so
            // the corrupt bytes are gone within a turn rather than waiting on disk for recovery.
            let keptLosses = loadedSkippedRows.filter { $0.kept }
            let leftInPlace = loadedSkippedRows.filter { row in
                if row.kept { return false }
                if let id = row.conversationId, repairFailedIds.contains(id) { return false }
                guard let id = row.conversationId, loadedIds.contains(id) else { return true }
                return !((row.table == "messages" || row.table == "history") && row.ordinal != nil)
            }
            if !keptLosses.isEmpty {
                let convs = Set(keptLosses.compactMap(\.conversationId)).count
                let one = keptLosses.count == 1
                appendLaunchNotice("\(keptLosses.count) saved detail\(one ? "" : "s") (an audit trail or a summary) in \(convs) conversation\(convs == 1 ? "" : "s") could not be read and \(one ? "was" : "were") dropped; the conversation\(convs == 1 ? "" : "s") loaded normally. The unreadable value is replaced on the next save. See the console for details.",
                                   to: target)
            }
            if !quarantined.isEmpty {
                let convs = Set(quarantined.compactMap(\.conversationId)).count
                let one = quarantined.count == 1
                appendLaunchNotice("\(quarantined.count) unreadable saved entr\(one ? "y" : "ies") in \(convs) conversation\(convs == 1 ? "" : "s") \(one ? "was" : "were") moved to the quarantine table in \(IrisPaths.default.conversationsDB.lastPathComponent).",
                                   to: target)
            }
            if !leftInPlace.isEmpty {
                // One conversation can contribute more than one row (both its tables unreadable).
                let n = Set(leftInPlace.compactMap(\.conversationId)).count + leftInPlace.filter { $0.conversationId == nil }.count
                appendLaunchNotice("\(n) saved conversation\(n == 1 ? "" : "s") could not be read and \(n == 1 ? "was" : "were") left in place; see the console for details.",
                                   to: target)
            }
        }
        // The legacy UserDefaults blob existed but couldn't be decoded (spec §6): the backup key
        // is already set and the live key already removed (LegacyConversationBlob does both), so
        // this fires exactly once — say so in the app, not just the console log.
        if legacyBlobUndecodable, let target = noticeTarget {
            // #184: the copy is moved to a file at once when the store loaded; the notice below names it.
            appendLaunchNotice(legacyRetirement.moved.isEmpty
                               ? "The saved conversations from an earlier version could not be read. A copy was kept in the app settings under a key beginning iris_conversations_backup_."
                               : "The saved conversations from an earlier version could not be read. A copy was kept.",
                               to: target)
        }
        if let moved = LegacyBlobRetirement.notice(legacyRetirement), let target = noticeTarget {
            appendLaunchNotice(moved, to: target)
        }
        // The blob decoded fine but the write into the store failed: the live key is left in
        // place by `LegacyConversationBlob` for a retry, so say that instead of "could not be read".
        if legacyBlobImportFailed, let target = noticeTarget {
            appendLaunchNotice("The saved conversations from an earlier version could not be imported; they will be retried at the next launch.",
                               to: target)
        }
        // The on-disk store would not open and `makeDefault` fell back to memory: everything
        // still works, and none of it is saved. Say so where the user is looking.
        if let failure = store.openFailure, let target = noticeTarget {
            appendLaunchNotice("The conversation store could not be opened: \(failure); changes will not be saved.",
                               to: target)
        }
        // `store.loadAll()` itself threw (not a per-row skip): logged in `loadConversations()`;
        // say so here too so the loss is visible, not only in the console log.
        if let headline = loadFailureHeadline, let target = noticeTarget {
            appendLaunchNotice("Saved conversations could not be loaded (\(headline)). Starting with an empty list; the database was left untouched.",
                               to: target)
        }
        // #202, extended to tier 2 by #210: a fresh install has protection on by default but
        // neither guard model downloaded, and the guard silently skips the model-backed tiers
        // rather than blocking — say so once, visibly, naming whichever tier(s) are missing,
        // instead of leaving that only to the P2/P3 LEDs' tooltips.
        if let target = noticeTarget {
            let resolvedTier2Provisioning = tier2Provisioning ?? InjectionGuard.tier2Provisioning(
                modelName: ConfigManager.shared.promptGuardCoreMLModel,
                modelsDir: IrisPaths.default.modelsDir)
            let resolvedTier3Provisioning = tier3Provisioning ?? InjectionGuard.tier3Provisioning(
                engine: ConfigManager.shared.promptGuardEngine,
                modelName: ConfigManager.shared.promptGuardModel,
                modelsDir: IrisPaths.default.modelsDir)
            if let notice = InjectionGuard.unprovisionedGuardNotice(
                protectionEnabled: ConfigManager.shared.enableAdvancedPromptInjectionProtection,
                tier2: resolvedTier2Provisioning, tier3: resolvedTier3Provisioning) {
                appendLaunchNotice(notice, to: target)
            }
        }
        // A quarantine or gap repair had rows to write but the write itself failed (#189, #501,
        // e.g. a read-only database): the conversation is left out of this load entirely,
        // untouched on disk, rather than returned with its in-memory array compacted past
        // ordinals the disk still has gaps in.
        if !loadedRepairFailed.isEmpty, let target = noticeTarget {
            appendLaunchNotice(Self.repairFailedNotice(count: loadedRepairFailed.count), to: target)
        }
    }

    /// The launch notice for `loadedRepairFailed`; the `--run-job` CLI prints it to stderr too.
    static func repairFailedNotice(count n: Int) -> String {
        "\(n) conversation\(n == 1 ? "" : "s") need\(n == 1 ? "s" : "") a repair that could not be written to \(IrisPaths.default.conversationsDB.lastPathComponent); \(n == 1 ? "it was" : "they were") left untouched and will be retried at the next launch."
    }

    /// The id the meta key names for Iris, when that conversation's load repair failed (#501). It
    /// is absent from `conversations` but still on disk, and comes back at the next launch whose
    /// repair succeeds, so nothing may move the pin off it or create a second Iris meanwhile.
    var repairFailedIrisId: UUID? {
        guard !loadedRepairFailed.isEmpty,
              let raw = (try? store.metaValue(forKey: Self.activityConversationMetaKey)) ?? nil,
              let id = UUID(uuidString: raw), loadedRepairFailed.contains(id) else { return nil }
        return id
    }

    var activeConversationIndex: Int? {
        conversations.firstIndex(where: { $0.id == selectedConversationId })
    }

    /// A sidebar search hit was tapped (#183): select its conversation, then point
    /// `pendingScrollTarget` at the message the hit came from so the transcript's
    /// `ScrollViewReader` can scroll to it. `hit.ordinal` indexes straight into `messages`
    /// because the store's FTS index is keyed by that same ordinal; if the conversation's
    /// messages are not loaded or have since been trimmed and the ordinal no longer resolves,
    /// still select the conversation but leave the target nil rather than scrolling to the
    /// wrong row.
    ///
    /// The lookup happens *before* touching `selectedConversationId`: the FTS index can outlive
    /// the in-memory list (a conversation the load left untouched on disk, or a stale legacy
    /// subagent row `sanitizeLoaded`/`durableConversations` stripped), and assigning first would
    /// select an id with no backing conversation — same hazard as `deleteConversation`'s #167
    /// note above. A miss leaves the current selection exactly as it was.
    func reveal(hit: ConversationHit) {
        guard let conversation = conversations.first(where: { $0.id == hit.conversationId }) else {
            pendingScrollTarget = nil
            return
        }
        // A background run's transcript is out of the sidebar, read-only, and refuses anything
        // sent to it (#187); selecting one would put that dead end in the main pane. The
        // read-only sheet the activity strip already owns is the right surface for it — same for a
        // subagent log, hence `isUserFacing` and not `isBackground`. Archived is deliberately not
        // part of this: an archived hit selects like any other (#182 §11).
        guard conversation.isUserFacing else {
            pendingScrollTarget = nil
            transcriptSheetConversationId = hit.conversationId
            return
        }
        selectedConversationId = hit.conversationId
        guard hit.ordinal >= 0, hit.ordinal < conversation.messages.count else {
            pendingScrollTarget = nil
            return
        }
        pendingScrollTarget = conversation.messages[hit.ordinal].id
    }

    // MARK: - Thinking state

    /// Acquire one unit of "thinking". Balanced by `endThinking()`.
    ///
    /// Fix round 1 (#217/#19), item 4: this used to also record the activity strip's main-row start
    /// time and phase, but `thinkingCount` is one global counter shared by every engine (main,
    /// subagent, evaluator all call this), so a background subagent's turn corrupted the main
    /// row's timing. That bookkeeping moved to `beginEngineTurn`/`endEngineTurn` and
    /// `updateRunPhase`, which are already per-conversation — this stays a plain reference
    /// count for `isThinking`.
    func beginThinking() {
        thinkingCount += 1
        isThinking = true
    }

    /// Release one unit of "thinking".
    func endThinking() {
        thinkingCount = max(0, thinkingCount - 1)
        isThinking = thinkingCount > 0
    }

    /// Runs UI-initiated engine work while holding the thinking indicator and tracking the
    /// task so it can be cancelled. The `work` closure must not touch `isThinking` directly.
    @discardableResult
    private func runThinkingTask(conversationId: UUID?, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        // #182 §6.2: this is where a turn starts, so this is where "archived means idle" is
        // enforced for user-initiated work. Stated per command or per call site it goes stale on
        // the next one added — four already returned above `sendMessage`'s tail (`/goal`,
        // `/reflect`, `/vibecop init`, `/rename`), and the goal kickoff and every resume start a
        // turn without passing through `sendMessage` at all. Deterministic commands like `/tokens`
        // never reach here, which is exactly why they still leave the archive alone.
        if let conversationId { unarchiveConversation(conversationId) }
        let id = UUID()
        beginThinking()
        let task = Task { @MainActor [weak self] in
            await work()
            guard let self else { return }
            self.activeTasks[id] = nil
            self.endThinking()
            // Both queues, in the same order as `endEngineTurn` (#187 §8.3, fix round 1). This is
            // the OTHER end of a turn: `hasTurnInFlight` is true while a tracked task is alive,
            // engine turn or not, so a card delivered after the task's engine turn already ended
            // — or during a task that never started one — is queued here and had nothing left to
            // flush it. Event lines first, so a turn the drain starts carries the news.
            if let conversationId {
                self.flushPendingEventLines(for: conversationId)
                self.drainPendingUserMessages(for: conversationId)
                self.armDueLoopTick(conversationId)
            }
        }
        activeTasks[id] = (conversationId, task)
        return task
    }

    /// Cancels any tracked tasks associated with a conversation and asks the engine to stop
    /// its auto-reprompt loop for it.
    private func cancelTasks(for conversationId: UUID) {
        // Before the cancelled tasks complete and would drain the inbox into a new turn.
        discardPendingUserMessages(for: conversationId)
        for (_, entry) in activeTasks where entry.conversationId == conversationId {
            entry.task.cancel()
        }
        // #190: Stop keeps a loop but cancels its pending tick, so the chip offers Resume.
        loopNextTick[conversationId] = nil
        let engine = self.engine
        Task { await engine?.cancelReprompt(for: conversationId) }
    }

    /// User-initiated interrupt of in-flight work for the active conversation. Bound to the
    /// Esc key / Stop button in the UI. Inert when nothing is running. Cancellation lands at
    /// the engine's next turn boundary (see `IrisEngine.processInput`), which then clears the
    /// thinking indicator via the tracked task's completion.
    func interruptActiveConversation() {
        // Scoped to the selected conversation, not the global `isThinking`: Esc on an idle
        // conversation while a DIFFERENT one was busy used to append a stray "Interrupted." (#234).
        // Still reaches a background subagent working while its parent is idle (#236) and a
        // rotation mid-summary on the new conversation (see `isThinking(in:)`).
        guard let convId = selectedConversationId, hasInterruptibleWork(in: convId) else { return }
        // Its subagents run in their own tasks, which `cancelTasks` does not reach (#236).
        let stopped = stopBackgroundSubagents(under: convId)
        // A rotation runs under no conversation id, so `cancelTasks` cannot reach it. It reports
        // its own outcome ("Rotation stopped; …"), so no "Interrupted." unless more was running.
        if let rotation = rotationTask, rotationConversationIds.contains(convId) {
            rotation.cancel()
            guard stopped > 0 || activeTasks.values.contains(where: { $0.conversationId == convId }) else { return }
        }
        let dropped = pendingUserMessageCount(for: convId)
        cancelTasks(for: convId)
        let notice = dropped == 0 ? "Interrupted."
            : "Interrupted. \(dropped) queued message\(dropped == 1 ? "" : "s") dropped."
        appendMessage(role: .system, content: notice + Self.stoppedSubagentsSuffix(stopped), to: convId)
    }
    
    /// `select` nil means the default rule — select the new conversation unless it is a subagent
    /// scratch thread or a background job run (#187), neither of which the user is looking at.
    /// Pass `false` explicitly to create a conversation without disturbing the selection.
    @discardableResult
    func createNewConversation(id: UUID = UUID(), isSubagent: Bool = false, isBackground: Bool = false,
                               isGuest: Bool = false, guestClientId: String? = nil, a2aPeer: String? = nil,
                               title: String? = nil, select: Bool? = nil, agentProfile: String? = nil) -> UUID {
        var newConv = Conversation(id: id, title: title ?? Conversation.defaultTitle)
        newConv.isSubagent = isSubagent
        newConv.isBackground = isBackground
        newConv.isGuest = isGuest
        newConv.guestClientId = isGuest ? guestClientId : nil
        // #931 B2b: a peer's task is outside text from its first word.
        if let a2aPeer, !isGuest { newConv.makeA2ATask(peer: a2aPeer) }
        conversations.append(newConv)
        if select ?? (!isSubagent && !isBackground && !isGuest && a2aPeer == nil) {
            selectedConversationId = newConv.id
        }
        markChanged(newConv.id, .created)
        // #465: only the person's New Conversation menu passes a profile, and only for a session
        // of their own: never a subagent's thread or a job run.
        if let agentProfile, !isSubagent, !isBackground, !isGuest, a2aPeer == nil { applyAgentProfile(agentProfile, to: newConv.id) }

        // #1066: not for a guest, whose session is not the owner's to hook; nor a peer's task (#931 B2b).
        if !isGuest, a2aPeer == nil {
            let hooks = sessionStartHooks
            Task {
                _ = await hooks.fireSessionStart(conversationId: newConv.id)
            }
        }
        return newConv.id
    }

    // MARK: Agent profiles (#465)

    /// Starts `id` on the profile named `name`: the link, its first good read as the fallback,
    /// and its role, or the next free numbered one when another active session holds it (Fork A: never moved from its
    /// holder; #1856).
    /// What a profile's lists can name, as last gathered (#465). Nil until the first refresh: the
    /// picker then lists nothing as unknown rather than guessing.
    var knownCapabilities: KnownCapabilities?

    /// Gathers the tool, MCP and skill names a profile may use. Run when the sidebar appears and
    /// after a profile starts a conversation, so a newly installed skill or server is counted.
    func refreshKnownCapabilities() async {
        let skills = await SkillManager().listSkills()
        let servers = await MCPManager.shared.configuredServerNames()
        let connected = await MCPManager.shared.serverStatuses().compactMap { name, status -> String? in
            if case .running = status { return name } else { return nil }
        }
        let mcpTools = await MCPManager.shared.getGeminiTools().map(\.name)
        knownCapabilities = KnownCapabilities(
            tools: IrisEngine.allDeclaredToolNames.union(mcpTools),
            mcpServers: Set(servers), connectedServers: Set(connected),
            skills: Set(skills.flatMap { [$0.name.lowercased(), $0.folderName.lowercased()] }))
    }

    /// The person's Apply Agent Profile (#670): `name` replaces whatever profile `id` ran on, from
    /// its next turn. The history stays as it is, and a turn already running finishes on the
    /// profile it started with (each turn resolves its own). Only the conversation menu calls it:
    /// never a tool, slash command, system event or job (#611's rule). Never Iris, a subagent's
    /// thread or a job run, as at creation.
    func applyAgentProfile(_ name: String, toExisting id: UUID) {
        guard let conv = conversations.first(where: { $0.id == id }), !conv.isPinned, conv.isUserFacing,
              conv.agentProfile != name else { return }
        applyAgentProfile(name, to: id, existing: true)
    }

    private func applyAgentProfile(_ name: String, to id: UUID, existing: Bool = false) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].isPinned else { return }
        let previous = conversations[idx].agentProfile
        let load = agentProfiles.load(name)
        guard case .loaded(let profile) = load else {
            if existing {
                let why = if case .unreadable(let reason) = load { "couldn't be read (\(reason))" } else { "isn't there" }
                let kept = previous.map { "; this conversation keeps `\($0)`" } ?? "; this conversation keeps running without a profile"
                appendMessage(role: .system, content: "[agent profile] `\(name)` \(why), so nothing changed" + kept + ".", to: id)
            } else {
                appendMessage(role: .system, content: "[agent profile] `\(name)` couldn't be read, so this conversation started without it.", to: id)
            }
            return
        }
        conversations[idx].agentProfile = name
        conversations[idx].agentProfileSnapshot = profile.snapshot
        agentProfileState[id] = profile.contentHash
        // #231: the person changed this session from its row's menu, which doesn't open it, so
        // the idle clock is reset here rather than by the selection.
        if existing { touch(id) }
        // A role already set (by /role or the profile before) is kept: roles are addresses, and
        // peers may be talking to this session under it.
        let keptRole = existing ? conversations[idx].role : nil
        if existing {
            let applied = previous.map { "`\(name)` replaced `\($0)`" } ?? "`\(name)` applied"
            let role = keptRole.map { " This conversation keeps its role `\($0)`; `/role` changes it." } ?? ""
            appendMessage(role: .system, content: "[agent profile] \(applied); it takes effect from the next turn." + role, to: id)
        }
        if keptRole == nil, let role = profile.role, SessionRoles.mayHoldRole(conversations[idx]) {
            // #1856: a second session on the profile gets the next numbered role, so it's a role session too (boxed,
            // with the profile's switches), not a session with none.
            if let free = SessionRoles.firstFree(role, for: id, in: conversations) {
                conversations[idx].role = free
                // With #1829: a session the profile gives a role is named after it, wherever it has no name yet. The
                // sidebar shows the title, and peers address the card's name (`name:`). A name already given stays.
                if conversations[idx].hasDefaultTitle { conversations[idx].title = free }
                if conversations[idx].sessionCard == nil,
                   SessionRoles.sessions(named: free, in: conversations, excluding: id).isEmpty {
                    conversations[idx].sessionCard = SessionCard(name: free, description: "")
                }
                if free != role {
                    appendMessage(role: .system, content: "[agent profile] The role `\(role)` is taken, so this conversation is `\(free)`.", to: id)
                }
            } else {
                appendMessage(role: .system, content: "[agent profile] The role `\(role)` and its numbered forms are all taken, so this conversation has no role. `/role` sets one.", to: id)
            }
        }
        if let line = knownCapabilities?.unknownLine(for: profile) {
            appendMessage(role: .system, content: "[agent profile] `\(name)` " + line.prefix(1).lowercased() + line.dropFirst(), to: id)
        }
        markChanged(id, .metadata)
    }

    /// The profile `id` runs with this turn, or nil. The file wins whenever it reads; while it
    /// does not, the last good read stands in, so a narrowed chat never widens silently. Each
    /// change of state is said once in the chat. Never for Iris.
    func resolveAgentProfile(for id: UUID) -> AgentProfile? {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].isPinned,
              let name = conversations[idx].agentProfile else { return nil }
        let snapshot = conversations[idx].agentProfileSnapshot
        let why: String
        switch agentProfiles.load(name) {
        case .missing: why = "isn't there any more"
        case .unreadable(let reason): why = "couldn't be read (\(reason))"
        case .loaded(let profile):
            if snapshot?.contentHash != profile.contentHash {
                conversations[idx].agentProfileSnapshot = profile.snapshot
                markChanged(id, .metadata)
            }
            // Against what this launch saw, or, first thing after a launch, against the kept copy:
            // a file edited while Iris was closed is said too.
            if let seen = agentProfileState[id] ?? snapshot?.contentHash, seen != profile.contentHash {
                appendMessage(role: .system, content: "[agent profile] `\(name)` changed; this turn uses the new version.", to: id)
            }
            agentProfileState[id] = profile.contentHash
            return profile
        }
        let state = "unreadable:" + why
        if agentProfileState[id] != state {
            agentProfileState[id] = state
            appendMessage(role: .system, content: snapshot == nil
                ? "[agent profile] `\(name)` \(why), and no earlier version was kept, so this conversation runs without it. Clear Agent Profile in the sidebar menu removes the link."
                : "[agent profile] `\(name)` \(why); this conversation keeps using the last version it read. Clear Agent Profile in the sidebar menu drops the profile.", to: id)
        }
        return snapshot?.profile
    }

    /// The profile of the conversation `id` works for, when `id` is a delegate (a subagent, at any
    /// depth): its tools are narrowed by that profile too, so delegation cannot go around it
    /// (#465 part 2). Read quietly: the file if it reads, else the kept copy; the notices belong
    /// to the root's own turns.
    func delegatedAgentProfile(for id: UUID) -> AgentProfile? {
        let root = delegationRoot(of: id)
        guard root != id, let conv = conversations.first(where: { $0.id == root }), !conv.isPinned,
              let name = conv.agentProfile else { return nil }
        if case .loaded(let profile) = agentProfiles.load(name) { return profile }
        return conv.agentProfileSnapshot?.profile
    }

    /// Whether `id`'s profile file read last time: for the sidebar label.
    func agentProfileFileReads(_ id: UUID) -> Bool {
        !(agentProfileState[id]?.hasPrefix("unreadable:") ?? false)
    }

    /// The person's Clear Agent Profile: the link and the last good read both go, so the
    /// conversation widens back to an ordinary one only by this explicit act.
    func clearAgentProfile(for id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), conversations[idx].agentProfile != nil else { return }
        let name = conversations[idx].agentProfile ?? ""
        conversations[idx].agentProfile = nil
        conversations[idx].agentProfileSnapshot = nil
        agentProfileState[id] = nil
        markChanged(id, .metadata)
        touch(id)   // #231: as applying one does
        appendMessage(role: .system, content: "[agent profile] `\(name)` was cleared; this conversation runs without a profile from its next turn.", to: id)
    }

    /// #187/5b — the pinned conversation: the owner's main conversation, where event cards are
    /// delivered.
    static let activityConversationTitle = "Iris"
    /// 5b's prior default (#187's original "Activity log"). A pinned conversation still titled
    /// exactly this is retitled once on launch; one the owner renamed keeps its name (spec §0.1).
    static let legacyActivityConversationTitle = "Iris Activity"
    /// The `meta` key its id is recorded under, so it survives a relaunch and is never created
    /// twice. Deliberately not "the conversation titled Iris": Iris is exempt from rename (spec
    /// §0.2, `RenameRefusal.pinned`) now, but a title match would still miss a conversation
    /// mid-retitle from the legacy name, or a future conversation that merely happens to share the
    /// title — the id recorded here is unambiguous where a title lookup is not.
    static let activityConversationMetaKey = "activity_conversation_id"

    /// The automatic reflection pass, shared by the 30-message trigger and `/new`'s rotation of
    /// Iris (5b §0.4). `/reflect` asks for more (an OKF grooming pass) and keeps its own text.
    static let reflectionPrompt = IrisPaths.standard.agentFacing("System Event [Reflection Trigger]: It's time to consolidate your memories. Reflect on the recent conversation. Have you learned any new user preferences, project structures, or recurring workflows? If so, use `update_soul` to evolve your persona, `update_user_profile` to update the user profile, `update_memory` to consolidate durable facts, and `create_skill`/`update_skill` for procedural skills. When you learn something durable — a lesson, recipe, decision, or reusable artifact — archive it to your permanent library at `~/.iris/memory/library/` (see your Library Management skill). Output a transparent summary of the gist of the updates for the user. If nothing needs updating, just reply 'No memory consolidation needed at this time.'")

    /// The tools the reflection prompts name, which a profile's `tools:` list never takes from a
    /// reflection turn (#465 part 2). Kept beside the prompts; a test checks the two agree.
    nonisolated static let reflectionTools: Set<String> = [
        "update_soul", "update_user_profile", "update_memory", "create_skill", "update_skill",
    ]

    /// `/reflect`'s prompt: the automatic one's request plus an OKF grooming pass.
    static let manualReflectionPrompt = IrisPaths.standard.agentFacing("""
    System Event [Reflection Trigger]: It's time to consolidate your memories. Reflect on the recent conversation. Have you learned any new user preferences, project structures, or recurring workflows? If so, use `update_soul` to evolve your persona, `update_user_profile` to update the user profile, `update_memory` to consolidate durable facts, and `create_skill`/`update_skill` for procedural skills. When you learn something durable — a lesson, recipe, decision, or reusable artifact — archive it to your permanent library at `~/.iris/memory/library/` (see your Library Management skill).

    Additionally, perform a grooming pass on your Markdown memory library. Ensure ALL memory files (`~/.iris/memory/skills/*`, `~/.iris/memory/USER.md`, `~/.iris/memory/SOUL.md`) use the Open Knowledge Format (OKF). This means each file MUST start with a YAML frontmatter block containing at least:
    ---
    type: [skill|profile|core|etc]
    title: ...
    description: ...
    tags: [..., ...]
    timestamp: ...
    ---
    For a skill, set `title`/`tags` with `update_skill`'s own `title`/`tags` parameters — not `write_file` — and only pass the field that's actually missing or stale; omitting the other leaves it as it was. Verify that your cross-links between files are still valid, and reorganize or fix any broken links. Output a transparent summary of the gist of the updates and grooming performed for the user. If nothing needs updating, just reply 'No memory consolidation needed at this time.'
    """)

    /// What a reflection says when it changed nothing (both prompts ask for exactly this). Matched
    /// as a prefix of the trimmed reply; such a reflection posts no card.
    static let noConsolidationReply = "No memory consolidation needed at this time."

    /// What an automatic reflection outside Iris leaves in the chat in place of its report.
    static let reflectionReportedNotice = "Memory reflection ran; its report is in Iris."

    /// Runs one reflection turn in `convId` and, outside Iris, posts its report to Iris as a card
    /// (5b §0.6). `processInput` returns nothing, so the report is the `.agent` messages the turn
    /// appended. `moveReplyToIris` swaps them in the source chat for one pointer line — in
    /// `messages` only: the model keeps its own reply in history. Iris's reflections stay in
    /// place with no card; so does any whose report is the no-consolidation reply.
    ///
    /// A user or peer message that arrives meanwhile steers this same turn, and the model may
    /// answer it here. The capture window therefore ends where the turn first *took* a steer — not
    /// where the arrival bubble sits, which is appended on arrival and can land before the
    /// reflection's own reply in the same round. A background subagent's post-back is queued and
    /// taken the same way (#478), and any second engine turn that begins on the conversation
    /// meanwhile ends the window too.
    /// If either happened, the card is built from the part before it and the source chat is left
    /// exactly as it is, so the answer stays visible.
    func runReflection(_ prompt: String, in convId: UUID, moveReplyToIris: Bool) async {
        // #974 Task 11 (C7): checked here too, so no caller can reach the turn or the upward card.
        guard await reflectionMayRun(in: convId) else { return }
        let before = conversations.first { $0.id == convId }?.messages.count ?? 0
        reflectionSteerPoints[convId] = .some(nil)
        // #1482: what compactions saved since the last reflection, taken now and put back if this turn is cancelled.
        let notes = await engine.takeCompactionNotes(route: .owner, conversationId: convId)
        // #465 part 2: marks this turn alone as a reflection, for a profile's tool narrowing.
        await IrisEngine.$isReflectionTurn.withValue(true) {
            await engine.processInput(prompt + notes.section, source: "System", conversationId: convId)
        }
        if Task.isCancelled { await engine.returnCompactionNotes(route: .owner, notes: notes.taken) }
        let steerPoint = reflectionSteerPoints.removeValue(forKey: convId) ?? nil
        // Stopped mid-turn: whatever it said so far is not a report of what it changed.
        guard !Task.isCancelled,
              let idx = conversations.firstIndex(where: { $0.id == convId }),
              !conversations[idx].isPinned else { return }
        let irisId = activityConversationId()
        let count = conversations[idx].messages.count
        guard irisId != convId,
              // Fewer messages than before means the chat was cleared mid-turn: nothing to take.
              before <= count else { return }
        let end = min(max(steerPoint ?? count, before), count)
        let replies = conversations[idx].messages[before..<end].filter { $0.role == .agent }
        // The no-op line is judged on the last reply alone, so narration before it is not a report.
        guard let last = replies.last,
              !last.content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.noConsolidationReply)
        else { return }
        let summary = replies.map(\.content).joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return }

        if moveReplyToIris, steerPoint == nil { replaceReflectionReply(in: convId, since: before) }
        let card = EventCard.reflection(summary: summary, sourceId: convId,
                                        sourceTitle: conversations[idx].title, at: Date())
        await deliverEvent(card, to: irisId)
    }

    /// #974 Task 11 (C7): a reflection writes the OWNER's memory (SOUL, USER, memory, skills) and reports
    /// into pinned Iris, so only a turn whose binding is the owner's runs one. The binding that decides is
    /// the turn's (`bindingForCall`), which already fails closed: a conversation bound to a profile, or one
    /// whose persisted profile no longer resolves, is not the owner. The narrowed local form the spec allows
    /// (a bound session reflecting into its own `profiles/<id>/memory.md`) needs a per-profile memory store
    /// that did not exist yet; #1245 adds it, as `ReflectionRoute.profile`.
    func reflectionMayRun(in convId: UUID) async -> Bool {
        await engine.bindingForCall(conversationId: convId).isOwner
    }

    /// Where a conversation's reflection may write (#1245). `.owner`: the owner's stores, as always.
    /// `.profile(id)`: a session bound to a live profile whose `memoryWrite` reaches
    /// `ProfileMemoryStore.minimumWriteTier` reflects into that profile's own memory file and nothing else.
    /// `.none`: everything else, including a binding with no persisted profile id (a guest-steered stamp)
    /// and a profile too narrow to write.
    enum ReflectionRoute: Equatable { case owner, profile(String), none }

    func reflectionRoute(in convId: UUID) async -> ReflectionRoute {
        let binding = await engine.bindingForCall(conversationId: convId)
        if binding.isOwner { return .owner }
        guard let id = persistedAccessProfileId(for: convId),
              binding.profile.memoryWrite >= ProfileMemoryStore.minimumWriteTier,
              AccessProfileStore.isValidProfileId(id) else { return .none }
        return .profile(id)
    }

    /// #1245: a bound session's reflection turn. Its tool list is the profile-memory writer alone, and no
    /// card goes to Iris: whatever the reply says stays in this conversation.
    static let profileReflectionPrompt = "System Event [Reflection Trigger]: It's time to consolidate what is worth keeping from this conversation. If you learned something durable, rewrite your profile memory file with `update_profile_memory` (the complete, condensed notes). If nothing needs updating, just reply 'No memory consolidation needed at this time.'"

    /// #1286 (folded into #1263/#1289, the write side of the same guest/profile-memory boundary):
    /// mirrors the OWNER automatic trigger's `!hasGuestInput` half -- a turn a guest's message
    /// steered is not reflected into the profile's own memory, so that memory can never become a
    /// vehicle for guest-planted content (#1263 then reads it back into the SAME profile's later
    /// turns, which is exactly what makes stored guest content reachable rather than inert).
    /// Checked here, not only upstream: the automatic trigger's own `shouldReflect` already has
    /// `!hasGuestInput` before it ever calls this, but `/reflect` (asked for, and deliberately NOT
    /// gated on `hasGuestInput` for the OWNER's own path, since the owner's ask runs regardless)
    /// had no such check for the profile path -- a live gap this closes without touching that
    /// owner-path behavior at all. Deliberately not `!isGuest` -- unlike the owner's reflection,
    /// this one exists FOR bound sessions; excluding `isGuest` would disable it outright.
    func runProfileReflection(profileId: String, in convId: UUID) async {
        guard await reflectionRoute(in: convId) == .profile(profileId),
              conversations.first(where: { $0.id == convId })?.hasGuestInput != true else { return }
        let notes = await engine.takeCompactionNotes(route: .profile(profileId), conversationId: convId)
        await IrisEngine.$profileReflectionId.withValue(profileId) {
            await engine.processInput(Self.profileReflectionPrompt + notes.section, source: "System", conversationId: convId)
        }
        if Task.isCancelled { await engine.returnCompactionNotes(route: .profile(profileId), notes: notes.taken) }
    }

    static let reflectionNotRunForGuestInput = "Memory reflection was not run: a guest's message is in this conversation's history, and a conversation a guest has written into is not reflected into this profile's memory."

    static let reflectionNotRunForBoundSession = "Memory reflection was not run: this session is bound to an access profile that may not write memory, and a reflection writes the owner's memory and reports into Iris."

    /// Swaps the `.agent` messages at or after `before` for one `reflectionReportedNotice` line,
    /// placed where the first of them was. `messages` only; history is untouched.
    func replaceReflectionReply(in convId: UUID, since before: Int) {
        guard let idx = conversations.firstIndex(where: { $0.id == convId }),
              before <= conversations[idx].messages.count else { return }
        var messages = conversations[idx].messages
        guard let first = messages[before...].firstIndex(where: { $0.role == .agent }) else { return }
        let replyIds = Set(messages[before...].filter { $0.role == .agent }.map(\.id))
        messages[first] = ChatMessage(role: .system, content: Self.reflectionReportedNotice)
        messages.removeAll { replyIds.contains($0.id) }
        conversations[idx].messages = messages
        // A role change, not an append: the store must rewrite the rows it already holds.
        markChanged(convId, .messagesReplaced)
    }

    /// Returns Iris's (the pinned conversation's) id, creating it (pinned, unselected) and recording it
    /// in `meta` on first use. Stable across calls and across launches; if the recorded id names a
    /// conversation that no longer exists (deleted by hand) or one that is archived, a fresh one is
    /// created and recorded, and any other pin is cleared so the flags still agree with the key.
    ///
    /// One exception (#501): when Iris's own load repair failed, its recorded id is returned
    /// although it is not loaded, and nothing is created or unpinned. Everything that writes to
    /// that id (`appendMessage`, `deliverEvent`) is a no-op for an unloaded conversation, so for
    /// this launch Iris's lines and cards are dropped rather than persisted somewhere else.
    func activityConversationId() -> UUID {
        if let failed = repairFailedIrisId { return failed }
        if let raw = try? store.metaValue(forKey: Self.activityConversationMetaKey),
           let existing = UUID(uuidString: raw),
           conversations.contains(where: { $0.id == existing && !$0.isArchived }) {
            return existing
        }
        for idx in conversations.indices where conversations[idx].isPinned {
            conversations[idx].isPinned = false
            markChanged(conversations[idx].id, .metadata)
        }
        let id = createNewConversation(title: Self.activityConversationTitle, select: false)
        if let idx = conversations.firstIndex(where: { $0.id == id }) {
            conversations[idx].isPinned = true
            markChanged(id, .metadata)
        }
        try? store.setMetaValue(id.uuidString, forKey: Self.activityConversationMetaKey)
        return id
    }

    /// Launch repair (5b §0.4): makes the meta key and the `isPinned` flags agree in both
    /// directions and takes the pinned conversation out of the archive. `PinRepair.decide` says
    /// what to change and why.
    ///
    /// Touches nothing when Iris's load repair failed (#501): it is on disk, just not loaded, and
    /// "the meta key names a missing conversation" would otherwise move the pin to another one.
    func repairPinnedConversation() {
        guard repairFailedIrisId == nil else { return }
        let raw = (try? store.metaValue(forKey: Self.activityConversationMetaKey)) ?? nil
        let repair = PinRepair.decide(metaValue: raw, rows: conversations.map {
            PinRepair.Row(id: $0.id, isPinned: $0.isPinned, isArchived: $0.isArchived, updatedAt: $0.updatedAt)
        })
        guard !repair.isEmpty else { return }
        if let id = repair.newMetaId {
            try? store.setMetaValue(id.uuidString, forKey: Self.activityConversationMetaKey)
        }
        for idx in conversations.indices {
            let id = conversations[idx].id
            var changed = false
            if repair.unpin.contains(id) { conversations[idx].isPinned = false; changed = true }
            if repair.pin.contains(id) { conversations[idx].isPinned = true; changed = true }
            if repair.unarchive.contains(id) { conversations[idx].isArchived = false; changed = true }
            if changed { markChanged(id, .metadata) }
        }
    }

    /// 5b: the pinned conversation became the main one and took Iris's name. Only the exact old
    /// default is changed; a title the owner chose is theirs.
    func retitleLegacyPinnedConversation() {
        for idx in conversations.indices where conversations[idx].isPinned
            && conversations[idx].title == Self.legacyActivityConversationTitle {
            conversations[idx].title = Self.activityConversationTitle
            markChanged(conversations[idx].id, .metadata)
        }
    }

    /// Why `/clear` will not empty a conversation. nil means it may (#187).
    enum ClearRefusal: Equatable {
        case pinned

        var reason: String {
            switch self {
            case .pinned: return "This conversation is pinned and cannot be cleared."
            }
        }
    }

    func clearRefusal(for conversationId: UUID) -> ClearRefusal? {
        guard let conv = conversations.first(where: { $0.id == conversationId }) else { return nil }
        return conv.isPinned ? .pinned : nil
    }
    
    func updateConversationTitle(id: UUID, title: String) {
        if let idx = conversations.firstIndex(where: { $0.id == id }) {
            conversations[idx].title = title
            markChanged(id, .metadata)
        }
    }
    
    /// `kind` defaults to `.subagent`; `GoalEvaluator` passes `.evaluator` and `JobRunner` passes
    /// `.job` (#187), so the strip and the toolbar badge can tell an independent grader run, a
    /// background job run and a delegated unit of work apart. `owner` (#986) is the spawning
    /// conversation for a subagent/evaluator, `nil` for a job — it is what `visibleRuns` and
    /// `ChatView`'s badge count scope to the focused session.
    func registerSubagent(id: UUID, role: String, kind: ActivitySummary.Kind = .subagent, owner: UUID? = nil) {
        stripRuns.append(ActivitySummary(id: id, kind: kind, role: role, owner: owner, startTime: Date(),
                                        phase: .thinking, lastActivity: nil))
    }

    /// A subagent/evaluator/job run ended: mark it `.finished` rather than removing it outright, so
    /// the strip's transcript sheet still has a row to click on right after the run ends. It
    /// lingers for `runLingerWindow` — a sweep dropped after that always clears it even if
    /// nothing else touches `stripRuns` in the meantime. The write ledger is cleared unconditionally
    /// here (as `removeSubagent` used to), independent of whether the session is still tracked.
    func finishRun(id: UUID, status: String) {
        if let idx = stripRuns.firstIndex(where: { $0.id == id }) {
            // Fix round 1 (#217/#19), item 6: an evaluator's conversation is deleted by
            // `GoalEvaluator` immediately after this call — there is no transcript left for the
            // 60s linger to give a "browse it" row for, so a lingering evaluator entry was dead
            // weight (and a stale badge count) with nothing behind it. Only a subagent lingers.
            if stripRuns[idx].kind == .evaluator {
                stripRuns.remove(at: idx)
            } else {
                stripRuns[idx].phase = .finished(status: status, at: Date())
                scheduleSessionSweep()
            }
        }
        subagentWriteLedger[id] = nil
    }

    /// Drops `stripRuns` entries in one pass; scheduled once per `finishRun` call rather than on
    /// a repeating timer, since nothing else needs the strip to update on a clock when idle.
    private func scheduleSessionSweep() {
        let window = Self.runLingerWindow
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
            await MainActor.run {
                guard let self else { return }
                self.stripRuns = ActivitySummary.sweep(self.stripRuns, now: Date(), lingerWindow: Self.runLingerWindow)
            }
        }
    }

    /// The strip's data source: the synthesised row for the conversation you have open first, then
    /// every subagent/evaluator run *it* spawned (#986 — Brian's decision B: per-session scope, not
    /// every run process-wide). A background job's `owner` is `nil`, so it never matches a real
    /// selection and never appears here; it belongs to the global #988 view only. `stripRuns` only
    /// ever holds non-main kinds (`registerSubagent` is the sole writer and takes a non-main
    /// `kind`); the kind filter is belt-and-braces. The synthesised row's id can't collide with one
    /// of them either: `createNewConversation` never selects a subagent or background conversation,
    /// so `selectedConversationId` is never one.
    var visibleRuns: [ActivitySummary] {
        // A stable fallback id, not a fresh `UUID()`, so the synthesised row's identity doesn't
        // change on every access (breaking `ForEach` diffing) on the practically-never-hit path
        // where nothing is selected.
        let mainId = selectedConversationId ?? Self.noSelectionSessionId
        // Fix round 1, item 4: "running" comes from `hasTurnInFlight`, not from whether a phase
        // happens to be recorded — so the brief window between `beginEngineTurn` and the first
        // `updateRunPhase` call still reads as active (defaulting to `.thinking`) instead of
        // idle, and a conversation that finished its last turn reads `.idle` even if its last
        // recorded phase was never explicitly cleared.
        let isRunning = selectedConversationId.map(hasTurnInFlight(for:)) ?? false
        let phase: ActivitySummary.Phase = isRunning ? (mainPhaseByConversation[mainId] ?? .thinking) : .idle
        let main = ActivitySummary(id: mainId, kind: .main, role: "main", owner: nil,
                                   startTime: mainStartTimeByConversation[mainId] ?? Date(),
                                   phase: phase, lastActivity: nil)
        // #986: scoped to the focused session's own runs — a background job (owner nil) never
        // matches a real selection, and nothing shows when nothing is selected.
        let focusedId = selectedConversationId
        return [main] + stripRuns.filter { $0.kind != .main && focusedId != nil && $0.owner == focusedId }
    }
    private static let noSelectionSessionId = UUID()

    /// Records a successful write_file path for a subagent conversation (deduped). No-op for the
    /// main agent so its writes don't accumulate. Drained into SubagentResult.filesWritten at
    /// termination (spec §5).
    func recordSubagentWrite(conversationId: UUID, path: String) {
        guard conversations.first(where: { $0.id == conversationId })?.isSubagent == true else { return }
        var list = subagentWriteLedger[conversationId] ?? []
        if !list.contains(path) { list.append(path) }
        subagentWriteLedger[conversationId] = list
    }

    /// Returns the recorded writes for a conversation and clears the entry.
    func drainSubagentWrites(for conversationId: UUID) -> [String] {
        let list = subagentWriteLedger[conversationId] ?? []
        subagentWriteLedger[conversationId] = nil
        return list
    }

    /// Persists a subagent's structured result on its conversation for the UI and later slices.
    func setSubagentResult(for conversationId: UUID, _ result: SubagentResult) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].subagentResult = result
        markChanged(conversationId, .metadata)
    }

    /// The engine calls this for every conversation it runs a turn on — the main conversation
    /// included, which is why this also updates `mainPhaseByConversation` rather than only looking
    /// in `stripRuns`. Setting `.executing` also records `lastActivity` on `stripRuns` entries, so a
    /// test (or a future UI) can see what a subagent/evaluator last ran without racing the phase
    /// moving on to `.thinking`/`.responding`/`.finished`.
    func updateRunPhase(_ id: UUID, _ phase: ActivitySummary.Phase) {
        if let idx = stripRuns.firstIndex(where: { $0.id == id }) {
            // Fix round 1 (#217/#19): `goal_complete` fires `onSubagentComplete` from inside the
            // tool handler, `SubagentManager`'s poller sees it and calls `finishRun` within
            // ~100ms — but the SAME engine turn that called `goal_complete` keeps running (its
            // next model round, producing a closing text reply), and that round's own
            // `.responding` update lands afterward and would silently resurrect a finished
            // session. Once `.finished`, nothing may move it off that phase; only a fresh
            // `registerSubagent`/`finishRun` may.
            if case .finished = stripRuns[idx].phase { return }
            stripRuns[idx].phase = phase
            if case .executing(let tool, let detail) = phase {
                stripRuns[idx].lastActivity = ActivitySummary.LastActivity(tool: tool, detail: detail)
            }
        } else if conversations.first(where: { $0.id == id })?.isSubagent == false {
            // Record it by conversation id regardless of whether this happens to be the SELECTED
            // conversation right now (fix round 1, item 4) — `visibleRuns` looks this up for
            // whichever conversation is selected AT READ TIME, so a background turn's phase is
            // preserved even while the user is looking at a different conversation, and
            // reselecting it later shows the right thing.
            //
            // Fix round 1 follow-up: gated on `isSubagent == false` (not just "absent from
            // `sessions`") — an evaluator's `finishRun` removes it from `sessions` immediately
            // (no linger), but its SAME engine turn keeps running and reaches this call afterward
            // with its trailing `.responding` update. Without this guard that update fell through
            // to here and leaked a permanent entry for a conversation nothing ever reads back (an
            // evaluator conversation is never `selectedConversationId`) and that `deleteConversation`
            // had, by then, usually already removed from `conversations` — in which case the lookup
            // above returns `nil` and this branch is skipped anyway.
            mainPhaseByConversation[id] = phase
        }
    }
    
    /// #611: the person allows (a path) or withdraws (nil) the sandbox writing this conversation's
    /// workspace although `HomeMount` would refuse it. Called only from the UI, after its
    /// confirmation; no tool, system event or job reaches it (a source scan pins that).
    ///
    /// Withdrawing it, or moving it to another folder, ends the session containers of the
    /// conversation and every delegate under it: a container made under the opt-in keeps its
    /// read-write mount for as long as it runs, and anything left running in it keeps writing.
    @discardableResult
    func setHomeWritableOptIn(for conversationId: UUID, path: String?) -> Task<Void, Never>? {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return nil }
        let old = conversations[idx].homeWritableOptIn
        let new = path.map { IrisPaths.canonicalPath(IrisEngine.expandTilde($0)) }
        if let new { writableRoots.record([new]) }   // #616
        conversations[idx].homeWritableOptIn = new
        markChanged(conversationId, .metadata)
        guard let old, old != new else { return nil }
        let ids = [conversationId] + delegationParent.keys.filter { $0 != conversationId && delegationRoot(of: $0) == conversationId }
        let end = endSandboxSession
        return Task { for id in ids { await end(id) } }
    }

    /// #925 F3: the owner turns the outside-input ask off (true) or back on (false) for this conversation and its
    /// delegates. Called only from the UI, after its confirmation; no tool, peer, system event or job reaches it (a
    /// source scan pins that).
    func setOutsideInputOptOut(for conversationId: UUID, _ on: Bool) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].outsideInputOptOut != on else { return }
        conversations[idx].outsideInputOptOut = on
        markChanged(conversationId, .metadata)
    }

    /// #925: whether a VM command Vibecop approves must pass `ReadOnlyCommand` because of outside input. Yes when this
    /// conversation or its delegation root read outside text (unknown reads as yes), the root's owner hasn't opted out
    /// (F3), and the VM has a network (F4: with none, the egress path isn't there; docs/vibecop.md says what's left).
    /// The whole delegation chain is read, as the outbound gate reads it (dev-3), so a middle delegate that reads outside
    /// text after its own delegate spawned counts too.
    /// #1630: the VM's network is decided as the executor decides it (`NetworkMode.forRun`), so a run that isn't the
    /// owner's, which has the isolated network without a grant since #1088 S3, approves as a VM with its network off does.
    /// #1896: whether `conversationId` is a role's session, or a delegate of one. Unknown reads as one, the strict side.
    func inRoleSession(_ conversationId: UUID?) -> Bool {
        guard let conversationId else { return true }
        for id in [conversationId, delegationRoot(of: conversationId)] {
            guard let conversation = conversations.first(where: { $0.id == id }) else { return true }
            if conversation.role != nil { return true }
        }
        return false
    }

    /// #1851: whether outside input (`taintHasOutsideInput`) reached this conversation or any up its delegation chain. A
    /// conversation that can't be found reads as tainted.
    func outsideInputThroughDelegation(_ conversationId: UUID) -> Bool {
        var current: UUID? = conversationId
        for _ in 0..<16 {
            guard let id = current else { return false }
            guard let conversation = conversations.first(where: { $0.id == id }) else { return true }
            if conversation.taintHasOutsideInput { return true }
            current = delegationParent[id]
        }
        return true
    }

    /// #1851: whether `delegate_external` asks first: outside input, or another session's message on this conversation or
    /// its delegation root (the planner): a peer's words still in the context could steer the owner's next typed turn.
    /// A peer's (or a guest's) message has reached this conversation or the one it was delegated from, ever.
    func peerMessaged(_ conversationId: UUID) -> Bool {
        [conversationId, delegationRoot(of: conversationId)].contains { id in conversations.first { $0.id == id }?.hasPeerInput ?? true }
    }

    func delegationAsks(_ conversationId: UUID) -> Bool {
        if outsideInputThroughDelegation(conversationId) { return true }
        return [conversationId, delegationRoot(of: conversationId)].contains { id in
            conversations.first { $0.id == id }?.hasPeerInput ?? true
        }
    }

    func outsideInputAsks(_ conversationId: UUID?, isOwner: Bool) -> Bool {
        guard let conversationId else { return true }
        var outside = false
        var current: UUID? = conversationId
        for _ in 0..<16 {
            guard let id = current else { break }
            guard let c = conversations.first(where: { $0.id == id }) else { outside = true; break }
            if c.taintHasOutsideInput { outside = true; break }
            current = delegationParent[id]
        }
        guard outside else { return false }
        let root = delegationRoot(of: conversationId)
        if conversations.first(where: { $0.id == root })?.outsideInputOptOut == true { return false }
        let grant = conversations.first { $0.id == conversationId }?.sandboxGrant
        return NetworkMode.forRun(grant: grant, isOwner: isOwner) == .default
    }

    /// #611: whether this call's sandbox writes a folder `HomeMount` guards, by its delegation
    /// root's opt-in. Only then is the VM treated like the host for Vibecop's APPROVE.
    /// #1088 S4 (F2 (a), Brian: "judged like the role's own turns: by its saved rules and Vibecop, in the sandbox, with
    /// network off. Host and other paths still ask, and Vibecop DENY stays"). True only for a `run_command` in the sandbox
    /// whose working directory, symlinks resolved, is inside the role's own worktree (the delegation root's workspace),
    /// with nothing else in the VM's reach (no additional roots, no grant mounts, no home mount) and the network off as
    /// the executor decides it, for the conversation and its root alike. Anything unknown fails closed: it asks.
    func guestSandboxCommandJudged(toolName: String, inSandbox: Bool, workspace: String?, conversationId: UUID?,
                                   isOwner: Bool) -> Bool {
        guestSandboxCommandMiss(toolName: toolName, inSandbox: inSandbox, workspace: workspace, conversationId: conversationId,
                                isOwner: isOwner) == nil
    }

    /// #1652: which of S4's conditions a guest-steered call failed, so the card can say why it asks. nil when all hold.
    enum GuestSandboxMiss: Equatable, Sendable {
        case notRunCommand, onHost, outsideWorktree, extraMounts, networked

        /// What the owner's approval card says: the first condition the call missed, in Iris's own words (the minder's
        /// wording). Where to change it, when the owner can, is `guestSandboxFix` (#1673).
        var cardNote: String {
            switch self {
            case .notRunCommand: return "A guest steered this turn. Only commands in the role's sandbox are judged by its rules; this is a different tool."
            case .onHost: return "A guest steered this turn, and this would run on your Mac, not in the role's sandbox."
            case .outsideWorktree: return "A guest steered this turn, and this would run outside the role's worktree."
            case .extraMounts: return "A guest steered this turn, and the role's sandbox can reach more than its worktree (an added folder, a grant's folder, or a writable home folder)."
            case .networked: return "A guest steered this turn, and the role's sandbox has internet access for this run."
            }
        }
    }

    /// The first of S4's conditions this call fails, in the order they're checked; nil when it's judged like the role's
    /// own turn. The one predicate `guestSandboxCommandJudged` and the card's note both read.
    func guestSandboxCommandMiss(toolName: String, inSandbox: Bool, workspace: String?, conversationId: UUID?,
                                 isOwner: Bool) -> GuestSandboxMiss? {
        guard toolName == "run_command" else { return .notRunCommand }
        guard inSandbox else { return .onHost }
        guard let conversationId, let workspace else { return .outsideWorktree }
        let chain = [conversationId, delegationRoot(of: conversationId)].compactMap { id in conversations.first { $0.id == id } }
        guard chain.count == 2, let worktree = chain[1].workspacePath, Self.resolvedPath(workspace, isInside: worktree) else {
            return .outsideWorktree
        }
        guard chain.allSatisfy({ $0.additionalRoots.isEmpty && ($0.sandboxGrant?.mounts.isEmpty ?? true) }),
              !homeWritable(conversationId, workspace: workspace) else { return .extraMounts }
        guard chain.allSatisfy({ NetworkMode.forRun(grant: $0.sandboxGrant, isOwner: isOwner) == .isolated }) else { return .networked }
        return nil
    }

    /// The menu items the card's fix lines name, as `ChatView` spells them; a test pins that each one still exists.
    static let guestFixControls = ["Manage Directories...", "Stop Letting the Sandbox Write This Folder", "/jobs delete"]

    /// #1673: where the owner changes what made a guest-steered call miss `extraMounts` or `networked`, one line per
    /// cause; nil for the other misses, which have nothing to change. Owner-only: it goes on the approval card, never
    /// into what the model is told, which is the ladder's refusal alone. It names only controls that exist, and says so
    /// when a cause has none.
    func guestSandboxFix(_ miss: GuestSandboxMiss, workspace: String?, conversationId: UUID?, isOwner: Bool) -> String? {
        guard let conversationId else { return nil }
        // Each conversation once: an undelegated one is its own root.
        let root = delegationRoot(of: conversationId)
        let chain = ([conversationId] + (root == conversationId ? [] : [root])).compactMap { id in conversations.first { $0.id == id } }
        // The minder's #1682 pass: say which conversation, since the cause can sit on the role's or the one it was
        // delegated from. Its title helps find it, but a guest's first message can be that title (auto-titling), so it's
        // quoted, one line and short, beside where the conversation sits.
        func named(_ c: Conversation) -> String {
            // Controls and every line break (U+2028/U+2029 aren't controls), so a guest's title can't start a new line
            // of the owner's card (dev-1, the Overseer, #1682).
            let hidden = CharacterSet.controlCharacters.union(.newlines)
            let title = String(String.UnicodeScalarView(c.title.unicodeScalars.filter { !hidden.contains($0) })
                .prefix(40)).trimmingCharacters(in: .whitespaces)
            let which = c.id == conversationId ? "this role's conversation" : "the conversation it was delegated from"
            return "\(which) (\u{201C}\(title)\u{201D} in the sidebar)"
        }
        let job = "it comes from the job that ran this conversation, and a job's grant has no edit screen: ask Iris to "
            + "create the job again without it, or remove the job with /jobs delete."
        var fixes: [String] = []
        switch miss {
        case .extraMounts:
            for c in chain where !c.additionalRoots.isEmpty {
                fixes.append("To remove an added folder, right-click \(named(c)) and use Manage Directories...")
            }
            if chain.contains(where: { !($0.sandboxGrant?.mounts.isEmpty ?? true) }) { fixes.append("A grant's folder: " + job) }
            // The opt-in lives on the root, and its menu shows the item only for a conversation that isn't a subagent,
            // whose own workspace is the opted-in folder (the minder's #1682 pass). Elsewhere there's no item to name.
            if homeWritable(conversationId, workspace: workspace), let root = chain.last, !root.isSubagent,
               let wp = root.workspacePath, HomeMount.reason(for: wp) != nil, HomeMount.isCovered(wp, by: root.homeWritableOptIn) {
                fixes.append("To stop the home folder being writable, right-click \(named(root)) and choose Stop Letting the Sandbox Write This Folder.")
            }
        case .networked:
            if chain.contains(where: { $0.sandboxGrant?.network == true }) {
                fixes.append("The internet access: " + job)
            } else if isOwner {
                fixes.append("This role runs with your own network access, so it has the internet; there's no per-run switch.")
            }
        case .notRunCommand, .onHost, .outsideWorktree:
            return nil
        }
        return fixes.isEmpty ? nil : fixes.joined(separator: " ")
    }

    /// Whether `path` is `root` or inside it once both have their symlinks resolved.
    static func resolvedPath(_ path: String, isInside root: String) -> Bool {
        let resolved = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path }
        let (p, r) = (resolved(path), resolved(root))
        return p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    func homeWritable(_ conversationId: UUID?, workspace: String?) -> Bool {
        guard let conversationId, let workspace, HomeMount.reason(for: workspace) != nil else { return false }
        let root = delegationRoot(of: conversationId)
        return HomeMount.isCovered(workspace, by: conversations.first { $0.id == root }?.homeWritableOptIn)
    }

    func setWorkspace(for conversationId: UUID, path: String) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            writableRoots.record([path])   // #616: a sandbox in this conversation can write it
            conversations[idx].workspacePath = path
            markChanged(conversationId, .metadata)
            // #625: rules Iris did not write are not in effect; say so where the person can act.
            let files = untrustedWorkspaceRules(for: path).map(\.file)
            if !files.isEmpty {
                appendMessage(role: .system, content: Self.untrustedRulesNote(files), to: conversationId)
            }
        }
    }

    /// #962 — "Add Directory...": appends a directory to this conversation's `additionalRoots`,
    /// the same kind of thing `workspacePath` already is (feeds AGENTS.md pickup and, when
    /// sandboxed, the mount list), never a second, parallel allow-list. A no-op (returns nil, not
    /// a refusal) if the canonical path is already the workspace or already in the list — set-like
    /// append, not a growing log. Does NOT widen what auto-approves without asking: that stays
    /// Vibecop/the dialog's call until #974 turns these into part of the profile's own FS grant.
    ///
    /// Returns the refusal reason, or nil on success/no-op. Two refusals, both #962 review
    /// (dev-2): (1) a path #611's `HomeMount.reason` guards — unlike the workspace, an additional
    /// root has no opt-in route at all, so this is refused outright rather than silently mounted
    /// read-write with no warning. (2) a path containing `:` or `,` — the mount-entry string
    /// format (`source[:target][:ro]`, comma-delimited directives) would misparse it, e.g. a
    /// directory literally named `.../x:ro` is read back as a read-only mount of `.../x`.
    @discardableResult
    func addAdditionalRoot(for conversationId: UUID, path: String) -> String? {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return nil }
        let canonical = IrisPaths.canonicalPath(IrisEngine.expandTilde(path))
        let canonicalWorkspace = conversations[idx].workspacePath
            .map { IrisPaths.canonicalPath(IrisEngine.expandTilde($0)) }
        guard canonical != canonicalWorkspace, !conversations[idx].additionalRoots.contains(canonical) else { return nil }
        if canonical.contains(":") || canonical.contains(",") {
            return "Not added: \(canonical) contains a \(canonical.contains(":") ? "colon" : "comma"), which the sandbox's mount format can't spell safely."
        }
        if let reason = HomeMount.reason(for: canonical) {
            return HomeMount.additionalRootRefusal(path: canonical, reason: reason)
        }
        writableRoots.record([canonical])   // #616: a sandbox in this conversation can write it, same as setWorkspace
        conversations[idx].additionalRoots.append(canonical)
        markChanged(conversationId, .metadata)
        return nil
    }

    /// #962 — "Manage Directories...": drops exactly `path` (already canonical, as stored) from
    /// this conversation's `additionalRoots`. No effect on `workspacePath`, which has no remove
    /// today; a no-op if `path` isn't in the list.
    func removeAdditionalRoot(for conversationId: UUID, path: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].additionalRoots.removeAll { $0 == path }
        markChanged(conversationId, .metadata)
    }

    /// Who decides which workspace `.iris/` rules Iris acts on (#625). Injectable for tests.
    @ObservationIgnored var workspaceTrust = WorkspaceIrisTrust()

    /// The workspace's rule files that are not in effect, for review.
    func untrustedWorkspaceRules(for workspace: String) -> [(file: String, data: Data)] {
        workspaceTrust.untrusted(workspace: workspace)
    }

    /// The person's "Trust These Rules" from "Review Workspace Rules…", for exactly the files the
    /// sheet showed. False when one changed since; the sheet then shows them again. Called only
    /// from the UI; no tool, system event or job reaches it (a source scan pins that).
    @discardableResult
    func trustWorkspaceRules(for workspace: String, reviewed: [(file: String, data: Data)]) -> Bool {
        workspaceTrust.trustReviewed(reviewed, workspace: workspace)
    }

    static func untrustedRulesNote(_ files: [String]) -> String {
        let names = files.map { "`.iris/\($0)`" }.joined(separator: ", ")
        return "This workspace's \(names) \(files.count == 1 ? "isn't" : "aren't") trusted yet (it came with the folder, changed outside Iris, or the agent wrote it), so \(files.count == 1 ? "its rules aren't" : "their rules aren't") in effect. To use them, right-click the conversation in the sidebar and choose Review Workspace Rules…"
    }

    /// Stamps the profile of the job whose run this conversation holds (#187 §4). Persisted, so a
    /// transcript reopened after a relaunch still says what the run was allowed to do.
    /// #920 slice 1b: which job a run's hidden conversation belongs to, and whether a filesystem watch
    /// fired it. In memory only: it matters while the run is live (the inbox tools' gate and the
    /// `job:<id>` chain an item is raised under), and a restart ends a run anyway.
    struct JobRunStamp: Equatable, Sendable {
        let jobId: UUID
        let isWatch: Bool
    }
    private(set) var jobRunStamps: [UUID: JobRunStamp] = [:]
    func setJobRunStamp(for conversationId: UUID, _ stamp: JobRunStamp?) { jobRunStamps[conversationId] = stamp }

    /// The chain an inbox item raised from `conversationId` belongs to: `job:<id>` for a job run (so the
    /// job's next run, not the ended run, owns it), else the session's role, else its own id. One
    /// derivation for emit, follow-up, resolve and the tools' gate.
    func inboxOwnerChain(for conversationId: UUID) -> String {
        if let stamp = jobRunStamps[conversationId] { return "job:" + stamp.jobId.uuidString }
        let c = conversations.first(where: { $0.id == conversationId })
        // #1417: a guest's chain is its client, not its conversation, which is reaped with its session.
        if let c, c.isGuest, let clientId = c.guestClientId { return Self.guestInboxChain(clientId) }
        // #931 B2b: a peer task's items share its peer's chain, which no session has, so no model reads them.
        if let peer = c?.a2aPeer { return Self.a2aInboxChain(peer) }
        return c?.role ?? conversationId.uuidString
    }

    /// #1417: the inbox chain of an MCP guest, `guest:<clientId>`.
    nonisolated static func guestInboxChain(_ clientId: String) -> String { "guest:" + clientId }

    /// The guest client an inbox chain names, or nil when it isn't a guest's.
    nonisolated static func guestClientId(ofInboxChain chain: String) -> String? {
        guard chain.hasPrefix("guest:") else { return nil }
        let id = String(chain.dropFirst("guest:".count))
        return id.isEmpty ? nil : id
    }

    /// The key an emit's rate token is taken under: a job's, so a schedule's runs share one budget; a guest's
    /// client, so its sessions do and one guest can't spend another's (#1417); else the conversation.
    private func inboxRateKey(_ sender: UUID) -> UUID {
        if let jobId = jobRunStamps[sender]?.jobId { return jobId }
        if let c = conversations.first(where: { $0.id == sender }), c.isGuest, let clientId = c.guestClientId {
            return Self.stableKey("guest-inbox:" + clientId)
        }
        return sender
    }

    /// A UUID derived from `text`, the same every launch.
    nonisolated static func stableKey(_ text: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Whether a run's conversation may use the inbox tools though nobody is watching it: a scheduled
    /// or polled job's run (Brian, 2026-11-23: "goal/job runs"), not a filesystem watch's.
    func isInboxEmittingJobRun(_ conversationId: UUID) -> Bool {
        jobRunStamps[conversationId].map { !$0.isWatch } ?? false
    }

    func setJobProfile(for conversationId: UUID, _ profile: JobProfile?) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].jobProfile = profile
            markChanged(conversationId, .metadata)
        }
    }

    /// Stamps a run's grant on its conversation (#282). Persisted, so a transcript reopened after
    /// a relaunch still says what the run was allowed to touch.
    func setSandboxGrant(for conversationId: UUID, _ grant: JobGrant?) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            writableRoots.record(grant?.mounts.filter { !$0.readOnly }.map(\.source) ?? [])   // #616
            conversations[idx].sandboxGrant = grant
            markChanged(conversationId, .metadata)
        }
    }

    /// #185 §6.3 — a session's self-description to its peers, written by `set_session_card`.
    /// Advertised, not authoritative: `sessionStatus(for:)` never reads it.
    ///
    /// Deliberately a plain setter. The length bound lives at the `set_session_card` handler
    /// (#246) and at render, not here: the listing's hardening tests plant hostile values through
    /// this method, so capping here would leave them green while proving nothing about the render
    /// path. `directlyWrittenCardIsStillCappedAtRender` pins that.
    func setSessionCard(for conversationId: UUID, _ card: SessionCard) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].sessionCard = card
        markChanged(conversationId, .metadata)
    }

    /// #480 review item 1. All sessions share one `IrisEngine` actor, so a `set_session_card`
    /// handler that checked the name clash in one `MainActor.run` and wrote the card in a second
    /// could have another session's turn interleave at the `await` between them: two sessions
    /// could both pass the clash check for the same name, or a `/role` could move in between the
    /// read of this session's role and the write, so the skills gated on that read land on a
    /// session that no longer holds the role. The fix is this method existing at all — the clash
    /// check, the read of the existing card and role, the role gate on `skills`, and the write
    /// are a single synchronous call with no suspension point inside, so the handler reaches it
    /// through one `await` and nothing else can run on the actor in between.
    enum SetSessionCardOutcome {
        /// The conversation no longer exists (e.g. deleted mid-turn). Nothing was written.
        case gone
        /// `name` collides with an active session's card. The clashing session's own name comes
        /// first, then up to 19 other active names, so the refusal is useful even when several
        /// sessions share the name.
        case nameTaken([String])
        /// Written. `laneTruncated`/`skillsTruncated` report whether `lane` or any `skills` field
        /// was cut to its cap — the caller already knows whether `name`/`description` were.
        /// `skillsDroppedNoRole`: `skills` was non-empty but this session holds no role, so
        /// `name`/`description`/`lane`/`topics` are still written and `skills` keeps whatever it
        /// already held (#953) — a non-role-holder cannot lose skills it never has either.
        case stored(SessionCard, laneTruncated: Bool, skillsTruncated: Bool, skillsDroppedNoRole: Bool,
                    newTopics: [String], topicsDropped: Bool)
    }

    /// `boundedName`/`boundedDescription` arrive already capped (#246) — that bound does not
    /// depend on any other session's state, so the caller applies it before this call. `rawLane`
    /// and `rawSkills` are the tool call's raw, uncapped arguments; this method does the capping
    /// that DOES depend on current state (the role gate on `skills`) atomically with the rest.
    /// The role gate only drops the attempted `skills` change (#953) — a missing role never
    /// blocks `name`/`description`/`lane`/`topics`, which this call still writes.
    @discardableResult
    func setSessionCard(for conversationId: UUID, boundedName: String, boundedDescription: String,
                         rawLane: String?, rawSkills: [JSONValue]?, rawTopics: [JSONValue]? = nil) -> SetSessionCardOutcome {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return .gone }
        let clash = SessionRoles.sessions(named: boundedName, in: conversations, excluding: conversationId)
        if !clash.isEmpty {
            let clashNames = clash.compactMap { id in conversations.first { $0.id == id }?.sessionCard?.name }
            let others = conversations
                .filter { $0.id != conversationId && !$0.isArchived && $0.isUserFacing && !clash.contains($0.id) }
                .compactMap { $0.sessionCard?.name }
            return .nameTaken(Array((clashNames + others).prefix(20)))
        }
        let existing = conversations[idx].sessionCard
        let role = conversations[idx].role

        var lane = existing?.lane
        var laneTruncated = false
        if let raw = rawLane {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let capped = IrisEngine.capCardField(trimmed, cap: IrisEngine.cardLaneCap)
            laneTruncated = !trimmed.isEmpty && capped != trimmed
            lane = trimmed.isEmpty ? nil : capped
        }
        var skills = existing?.skills ?? []
        var skillsTruncated = false
        var skillsDroppedNoRole = false
        if let items = rawSkills {
            if role == nil, !items.isEmpty {
                // #953: the rest of the call (name/description/lane/topics) still applies — only
                // the attempted skills change is refused, and `skills` is left exactly as it was
                // (empty for a non-role-holder, per #469 §4.4's clearing on role loss).
                skillsDroppedNoRole = true
            } else {
                // Drop malformed items first, then cap the count — so up to `skillsMax` VALID
                // skills survive even when an earlier item in the model's array was malformed,
                // rather than a bad item at position 2 silently costing a good one at position 6.
                let validSkills = items.compactMap(IrisEngine.boundedSkill)
                let parsed = validSkills.prefix(IrisEngine.skillsMax)
                skills = parsed.map(\.0)
                skillsTruncated = parsed.contains { $0.1 } || validSkills.count > IrisEngine.skillsMax
            }
        }
        // #696: omitted keeps what was subscribed; an array replaces it (an empty one unsubscribes).
        var topics = existing?.topics ?? []
        var topicsDropped = false
        if let items = rawTopics {
            let parsed = Topics.parse(items)
            topics = parsed.names
            topicsDropped = parsed.dropped
        }
        let newTopics = topics.filter { !(existing?.topics.contains($0) ?? false) }
        let card = SessionCard(name: boundedName, description: boundedDescription, lane: lane, skills: skills, topics: topics)
        conversations[idx].sessionCard = card
        markChanged(conversationId, .metadata)
        return .stored(card, laneTruncated: laneTruncated, skillsTruncated: skillsTruncated,
                       skillsDroppedNoRole: skillsDroppedNoRole, newTopics: newTopics, topicsDropped: topicsDropped)
    }

    enum RoleAssignment: Equatable {
        case assigned(role: String, movedFrom: UUID?)
        case refused(String)
    }

    /// #469 §4.4: skills never survive a role change, in either direction. Every mutator that
    /// touches `role` goes through this so the clearing is not something each caller has to
    /// remember — the previous holder of a moved role, the target when its OWN role changes from
    /// one value to another, and `clearRole`'s release all go through it.
    private func setRole(_ role: String?, at idx: Int) {
        guard conversations[idx].role != role else { return }
        conversations[idx].role = role
        conversations[idx].sessionCard?.skills = []
        markChanged(conversations[idx].id, .metadata)
    }

    /// #469 §4.3. The user's `/role`; no tool reaches this.
    func assignRole(_ raw: String, to id: UUID) -> RoleAssignment {
        guard let role = SessionRoles.normalizedName(raw) else {
            return .refused("Role names are 1–\(SessionRoles.maxLength) characters of a-z, 0-9 and -, not `iris` or `clear`.")
        }
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else {
            return .refused("That conversation no longer exists.")
        }
        guard SessionRoles.mayHoldRole(conversations[idx]) else {
            return .refused(conversations[idx].isPinned ? "Iris can't hold a role." : "Only an active session can hold a role.")
        }
        if conversations[idx].role == role { return .assigned(role: role, movedFrom: nil) }
        let previous = SessionRoles.holder(of: role, in: conversations)
        if let previous, let p = conversations.firstIndex(where: { $0.id == previous }) {
            setRole(nil, at: p)
            let newName = conversations[idx].sessionCard?.name ?? conversations[idx].title
            // Routed the way `closeRequestsToGone`/`deliverEvent` route an event line (see their
            // doc comments): appended to the previous holder's transcript now, then joined to
            // history immediately if it is idle, or queued for its own running turn otherwise.
            let safeLine = "[Event] Role `\(role)` moved to session \(id.uuidString) (\"\(IrisEngine.flattenCardField(newName, cap: IrisEngine.cardNameCap))\"); you no longer hold it, and your skills were cleared."
            appendMessage(role: .system, content: safeLine, to: previous)
            if hasTurnInFlight(for: previous) {
                enqueueEventLine(safeLine, for: previous)
            } else {
                appendContentToHistory(for: previous, content: Self.eventLineContent(safeLine))
            }
        }
        setRole(role, at: idx)
        // #920 Task 3: an answer waiting for a holder of this role can go out now.
        redeliverInboxAnswers()
        return .assigned(role: role, movedFrom: previous)
    }

    /// Retries inbox answers stored but not yet delivered (at launch, and when a role gains a
    /// holder). Fire-and-forget; the engine guards against two runs on one item.
    @discardableResult
    func redeliverInboxAnswers() -> Task<Void, Never> {
        Task { [weak self] in await self?.engine?.redeliverAwaitingInbox() }
    }

    /// The sweep `loadConversations` starts at launch, kept so a test can let it finish before it
    /// raises an item: it runs on `engine`, a different engine from a test's own, so a late one
    /// would deliver the test's half-delivered item behind its back (#947).
    private(set) var launchInboxRedeliver: Task<Void, Never>?

    /// Releases this session's role, returning it; nil when it held none.
    @discardableResult
    func clearRole(for id: UUID) -> String? {
        guard let idx = conversations.firstIndex(where: { $0.id == id }),
              let role = conversations[idx].role else { return nil }
        setRole(nil, at: idx)
        return role
    }

    /// Bind a contracted goal's workspace at lock (#68), creating it when it does not exist.
    ///
    /// Returns the bound path, or nil when nothing could be bound — creation failing is not fatal:
    /// the goal proceeds unbound, which is exactly today's behaviour and therefore not worse. A
    /// background conversation is nil too, by rule rather than by failure (#282 §0.10).
    /// `paths` is injected so tests run against a temp root rather than the real ~/.iris.
    @discardableResult
    func bindGoalWorkspace(for conversationId: UUID, contract: GoalContract,
                           paths: IrisPaths = .default) -> String? {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return nil }
        // §0.10: a background run cannot change its workspace by any path — the tool is refused,
        // and a goal locked in such a conversation binds nothing. The grant is the boundary.
        guard !conversations[idx].isBackground else { return nil }
        let fm = FileManager.default
        let workspacesRoot = paths.workspacesDir.path

        let resolution = GoalWorkspace.resolve(
            proposed: contract.workspace,
            objective: contract.objective,
            existingBinding: conversations[idx].workspacePath,
            workspacesRoot: workspacesRoot,
            directoryExists: { path in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            })

        switch resolution {
        case .keptExisting(let path):
            return path
        case .existing(let path):
            setWorkspace(for: conversationId, path: path)
            return path
        case .created(let path):
            do {
                try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            } catch {
                appendMessage(role: .system,
                              content: "Could not create a workspace at \(path) (\(error.localizedDescription)). The goal will run in the current directory.",
                              to: conversationId)
                return nil
            }
            setWorkspace(for: conversationId, path: path)
            appendMessage(role: .system, content: "Goal workspace: \(path)", to: conversationId)
            return path
        }
    }

    /// Deletes a goal workspace listed by `WorkspaceInventory.scan` (#126, Settings → Advanced).
    ///
    /// Refuses while the owning conversation's goal is still active (ruling 3: the goal is using
    /// it). This is a LIVE re-check, not the entry's snapshot: `entry.ownerConversationId` and
    /// `.ownerHasActiveGoal` reflect whenever the caller last scanned, and a goal can start — or a
    /// different conversation can adopt the same workspace path — between that scan and this call
    /// (review finding, round 1). Both the refusal and the bookkeeping below therefore look up the
    /// CURRENT owner by matching `workspacePath` against `entry.url`, never trusting the snapshot's
    /// owner fields for anything but what the UI displays before the user acts.
    ///
    /// Also refuses anything whose parent directory is not exactly `workspacesRoot`: a hand-built
    /// or stale `WorkspaceEntry` must never be able to trash a path outside the eligibility
    /// boundary, regardless of what fields it carries.
    ///
    /// Otherwise the directory is moved to the Trash, never `removeItem`d, so a mistake is
    /// recoverable; the live owning conversation (if any) has its `workspacePath` cleared and gets
    /// a system line, so nothing is left pointing at a directory that is gone.
    ///
    /// `trash` is injectable so a test whose sandbox can't reach the real Trash can substitute a
    /// plain move; `workspacesRoot` is injectable so a test can use a temp root.
    @discardableResult
    func deleteWorkspace(
        _ entry: WorkspaceEntry,
        workspacesRoot: URL = IrisPaths.default.workspacesDir,
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0) }
    ) throws -> WorkspaceDeletion {
        guard entry.url.deletingLastPathComponent().standardizedFileURL == workspacesRoot.standardizedFileURL else {
            return .refusedOutsideRoot
        }

        let entryPath = WorkspaceInventory.standardizedPath(entry.url.path)
        let liveOwnerIdx = conversations.firstIndex(where: { conv in
            guard let path = conv.workspacePath, !path.isEmpty else { return false }
            return WorkspaceInventory.standardizedPath(path) == entryPath
        })

        if let idx = liveOwnerIdx, conversations[idx].activeGoal != nil {
            return .refusedActiveGoal(title: conversations[idx].title)
        }

        try trash(entry.url)

        if let idx = liveOwnerIdx {
            let ownerId = conversations[idx].id
            conversations[idx].workspacePath = nil
            markChanged(ownerId, .metadata)
            appendMessage(role: .system, content: "Workspace \(entry.url.path) was deleted from Settings", to: ownerId)
        }
        pruneSandboxGit()
        return .trashed(entry.url)
    }

    /// Removes the sandbox's git dir copy of each repository no conversation's workspace or grant
    /// mounts any more (#658). Off the main actor: it walks folders. A copy holds nothing that is
    /// not on the host already, since each VM commit is fetched when it is made.
    func pruneSandboxGit() {
        let inUse = conversations.compactMap { $0.workspacePath.map(IrisEngine.expandTilde) }
            + conversations.flatMap { ($0.sandboxGrant?.mounts ?? []).filter { !$0.readOnly }.map(\.source) }
        Task.detached(priority: .utility) { SandboxGit.prune(inUse: inUse) }
    }

    func setMainAgentSandbox(for conversationId: UUID, pref: SandboxPref?) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].mainAgentSandbox = pref
            markChanged(conversationId, .metadata)
        }
    }

    /// The resolved main-agent sandbox state for a conversation, used by the sidebar toggle's
    /// checkmark. Subagent conversations are not user-togglable, so this is only meaningful for
    /// main conversations.
    func effectiveMainSandboxed(_ conv: Conversation) -> Bool {
        let decision = SandboxPolicy.resolve(
            masterEnabled: ConfigManager.shared.enableSandboxing,
            principal: .main,
            isOwner: true,
            perConversation: conv.mainAgentSandbox,
            perWorkspace: SandboxPolicy.perWorkspaceOverride(workspace: conv.workspacePath),
            globalDefault: ConfigManager.shared.mainAgentSandboxDefault,
            runtimeAvailable: SandboxingManager.shared.isContainerInstalled)
        return decision == .sandboxed
    }

    private func handleSandboxCommand(_ trimmed: String, convId: UUID) {
        guard let conv = conversations.first(where: { $0.id == convId }) else { return }
        let args = trimmed.dropFirst("/sandbox".count).trimmingCharacters(in: .whitespaces)

        // Sub-command: /sandbox workspace <host|sandboxed|clear>
        if args.hasPrefix("workspace") {
            let value = args.dropFirst("workspace".count).trimmingCharacters(in: .whitespaces).lowercased()
            guard let ws = conv.workspacePath else {
                emitCommandOutput("No workspace is linked to this conversation. Link one first (right-click → Link to Workspace…).", format: .markdown, to: convId)
                return
            }
            let success: Bool
            switch value {
            case "host": success = SandboxPolicy.setWorkspaceOverride(.host, for: ws)
            case "sandboxed": success = SandboxPolicy.setWorkspaceOverride(.sandboxed, for: ws)
            case "clear": success = SandboxPolicy.setWorkspaceOverride(nil, for: ws)
            default:
                emitCommandOutput("Usage: `/sandbox workspace host|sandboxed|clear`", format: .markdown, to: convId)
                return
            }
            guard success else {
                emitCommandOutput("Failed to write the per-workspace sandbox setting to `\(ws)` (check permissions).", format: .markdown, to: convId)
                return
            }
            if value == "clear" {
                emitCommandOutput("Cleared the per-workspace main-agent sandbox override for `\(ws)`.", format: .markdown, to: convId)
            } else {
                emitCommandOutput("Per-workspace main-agent sandbox set to **\(value)** for `\(ws)`.", format: .markdown, to: convId)
            }
            return
        }

        // No arg (or anything else): report status.
        let master = ConfigManager.shared.enableSandboxing
        let runtime = SandboxingManager.shared.isContainerInstalled
        let effective = effectiveMainSandboxed(conv)
        let source: String
        if conv.mainAgentSandbox != nil { source = "this conversation" }
        else if SandboxPolicy.perWorkspaceOverride(workspace: conv.workspacePath) != nil { source = "workspace `.iris/sandbox.json`" }
        else { source = "global default" }

        let body = """
        **Sandbox policy**

        - Feature master switch: **\(master ? "on" : "off")**
        - Container runtime installed: **\(runtime ? "yes" : "no")**
        - Main agent (this conversation): **\(effective ? "sandboxed" : "host")** — from \(source)
        - Global default: **\(ConfigManager.shared.mainAgentSandboxDefault.rawValue)**
        - Subagents: **always sandboxed** when the master switch is on and a runtime is present

        Set a per-workspace default with `/sandbox workspace host|sandboxed|clear`.
        """
        emitCommandOutput(body, format: .markdown, to: convId)
    }

    /// Drops the pill-timer entries for a set of messages.
    ///
    /// `commandStartTimes` / `commandDurations` are keyed by message id and are transient (never
    /// persisted), but nothing removed from them — so every `run_command` in a session left an entry
    /// behind that outlived the message it described. Bounded by a single session, and small, but it
    /// grows fastest exactly where sessions run longest: an autonomous goal loop (#100).
    private func purgeCommandTimings(forMessagesIn conversationId: UUID) {
        guard let conv = conversations.first(where: { $0.id == conversationId }) else { return }
        for message in conv.messages {
            commandStartTimes.removeValue(forKey: message.id)
            commandDurations.removeValue(forKey: message.id)
        }
    }

    func peerDepth(for id: UUID) -> Int { peerDepths[id] ?? 0 }

    /// The conversations whose running turn was started, or has been steered, by a topic message
    /// (#696). Such a turn may not publish to a topic, so one broadcast cannot fan out into a
    /// storm: the hop limit bounds depth, this bounds breadth. Cleared when the last turn on the
    /// conversation ends; transient, on no `Codable` type (Invariants 1 and 5).
    @ObservationIgnored private var topicTurnConversations: Set<UUID> = []

    func markTopicTurn(_ id: UUID) { topicTurnConversations.insert(id) }

    /// The conversations whose running turn was started, or steered, by a message from an MCP
    /// guest (#1119). A turn that reads a guest's text runs with YOLO off, even in a `/yolo`
    /// session: the guest is an outside party and its text is not the owner's instruction, so
    /// every tool call that turn makes takes the ordinary approval path. Cleared when the last turn
    /// on the conversation ends. Transient, on no `Codable` type (Invariants 1 and 5).
    @ObservationIgnored private var guestOriginTurnConversations: Set<UUID> = []

    /// #974 Task 15 (F3b): the `AccessBinding` a guest-steered turn carries, keyed by the
    /// conversation it runs on — the COMPLETE fix the #1119 bool above only bounds (YOLO off is
    /// not a tool/memory gate). Stamped by `IrisEngine.deliverPeerMessage` alongside
    /// `guestOriginTurnConversations` and read by `IrisEngine.bindingForCall` in place of the
    /// engine's own (owner-shaped, for `.main`) binding. Cleared with the bool, when the last
    /// turn on the conversation ends. Transient, on no `Codable` type (Invariants 1 and 5).
    @ObservationIgnored private var guestSteeredBindings: [UUID: AccessBinding] = [:]

    func markGuestOriginTurn(_ id: UUID) { guestOriginTurnConversations.insert(id) }

    /// #1246: a guest's text has entered `id`'s history; see `Conversation.hasGuestInput`.
    func noteGuestInput(_ id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].hasGuestInput else { return }
        conversations[idx].hasGuestInput = true
        markChanged(id, .metadata)
    }
    func isGuestOriginTurn(_ id: UUID) -> Bool { guestOriginTurnConversations.contains(id) }

    /// #1115: another session's message has reached `id`; see `Conversation.hasPeerInput`.
    func notePeerInput(_ id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].hasPeerInput else { return }
        conversations[idx].hasPeerInput = true
        markChanged(id, .metadata)
    }
    /// dev-3 review of #1212, finding 1: meets with any existing stamp rather than overwriting —
    /// a wider guest's send arriving while a narrower guest's turn is still running (or a relay
    /// that inherits a narrower binding than whatever this conversation already carries) must
    /// never widen what the conversation is gated by. See `AccessBinding.meetGuestBindings`.
    func markGuestSteeredBinding(_ binding: AccessBinding, for id: UUID) {
        guestSteeredBindings[id] = guestSteeredBindings[id].map { AccessBinding.meetGuestBindings($0, binding) } ?? binding
    }
    func guestSteeredBinding(for id: UUID) -> AccessBinding? { guestSteeredBindings[id] }

    /// #974 Task 12 (C8): the access-profile id a conversation was bound to: its own, else its
    /// delegation root's (a subagent or grader under a bound run inherits it). nil is "no persisted
    /// profile", which is the owner for the `.main` principal only (`BindingResolver`).
    func persistedAccessProfileId(for id: UUID?) -> String? {
        guard let id else { return nil }
        if let own = conversations.first(where: { $0.id == id })?.accessProfileId { return own }
        let root = delegationRoot(of: id)
        return root == id ? nil : conversations.first(where: { $0.id == root })?.accessProfileId
    }
    func isTopicTurn(_ id: UUID) -> Bool { topicTurnConversations.contains(id) }

    func notePeerArrival(depth: Int, at id: UUID) {
        peerDepths[id] = max(peerDepths[id] ?? 0, depth)
    }

    func resetPeerDepth(for id: UUID) { peerDepths[id] = nil }

    enum PeerSendDecision: Equatable {
        case allowed(target: UUID, depth: Int)
        case refused(String)
    }

    enum TopicPublishDecision: Equatable {
        case allowed(targets: [UUID], depth: Int)
        case refused(String)
    }

    /// Returns the tokens `decideTopicPublish` took for a publish that then reached nobody (#696).
    func refundTopicPublish(from sender: UUID, subscribers: Int) {
        peerRateLimiter.refund(for: sender, count: subscribers)
    }

    /// One synchronous decision for a publish to `topic` (#696): the sender must be subscribed and
    /// must not be in a turn a topic message started; the subscribers (the sender excluded) are
    /// found now, at delivery time; the hop depth is checked as for any send; and the rate limit
    /// takes one token per subscriber, all or none (a publish is shorthand for that many sends).
    func decideTopicPublish(topic: String, from sender: UUID) -> TopicPublishDecision {
        guard Topics.isSubscribed(sender, to: topic, in: conversations) else {
            return .refused("Not sent: you are not subscribed to topic \"\(topic)\". Add it to `topics` with set_session_card first, so the others can see you are a member.")
        }
        guard !isTopicTurn(sender) else {
            return .refused("Not sent: this turn was started by a topic message, and a turn like that does not publish to a topic. Answer the publisher with in_reply_to, or message a session directly.")
        }
        let targets = Topics.subscribers(of: topic, in: conversations, excluding: sender)
        guard !targets.isEmpty else { return .refused("Not sent: nobody else is subscribed to topic \"\(topic)\".") }
        guard targets.count <= Topics.maxSubscribers else {
            return .refused("Not sent: topic \"\(topic)\" has \(targets.count) subscribers; a publish reaches at most \(Topics.maxSubscribers).")
        }
        let depth = peerDepth(for: sender) + 1
        let limit = ConfigManager.shared.maxSessionCascade
        guard depth <= limit else {
            return .refused("Not sent: this chain of session messages is \(limit) hops deep, the limit. It resets when the user types into this session.")
        }
        if let wait = peerRateLimiter.take(for: sender, count: targets.count) {
            return .refused("Not sent: rate limit — a publish to \(targets.count) subscribers spends \(targets.count) of this session's \(PeerRateLimiter.capacity) quick sends, and they are not all available yet. The next publish this size is allowed in about \(Int(wait.rounded(.up))) s.")
        }
        return .allowed(targets: targets, depth: depth)
    }

    /// One synchronous decision for a send: resolve the target, check depth, take a token. One
    /// MainActor step, because every main session shares one engine actor and an `await` between
    /// a check and its act would let another session's turn run in between (#480 review).
    /// `senderIsGuest` is the calling engine's own principal (`.mcpGuest`), not a lookup: a guest
    /// whose conversation was reaped mid-call must still be a guest here, never a sender the
    /// generic resolve below would serve.
    func decidePeerSend(to: String, from sender: UUID, replyTarget: UUID?, senderIsGuest: Bool = false) -> PeerSendDecision {
        let target: UUID
        // #1066: a guest addresses only what its client was granted, and never through the generic
        // resolve below, which would let it name `iris`, a session id, a name or a topic.
        let senderConversation = conversations.first(where: { $0.id == sender })
        if senderIsGuest || senderConversation?.isGuest == true {
            guard let guest = senderConversation, guest.isGuest else { return .refused(GuestAddressRefusal.text) }
            switch guestTarget(to: to, guest: guest, replyTarget: replyTarget) {
            case .failure(let refusal): return .refused(refusal.text)
            case .success(let id): target = id
            }
        } else if let replyTarget {
            guard let c = conversations.first(where: { $0.id == replyTarget }), c.isReplyTarget
            else { return .refused("The session that sent that message is no longer active.") }
            if c.isArchived { return .refused(SessionAddressError.archived.message) }
            if c.isGuest {
                // A guest is hidden and has no address: the reply goes to it by `in_reply_to` alone.
                guard to.isEmpty else { return .refused("A reply goes to the session that sent the original message; omit `to`.") }
            } else if !to.isEmpty {
                switch SessionDirectory.resolve(to, in: conversations, excluding: sender) {
                case .success(let id) where id == replyTarget: break
                case .success: return .refused("A reply goes to the session that sent the original message; omit `to` or name that session.")
                case .failure(let e): return .refused(e.message)
                }
            }
            target = replyTarget
        } else {
            switch SessionDirectory.resolve(to, in: conversations, excluding: sender) {
            case .success(let id): target = id
            case .failure(let e): return .refused(e.message)
            }
        }
        // (the guest branch above set `target` itself)
        // #1066: a guest's own hop is not counted: a first message arrives at depth 1, and +1 per
        // message would walk a role session's depth up until a local planner-to-reviewer send hit
        // the limit. A reply to the guest raises the guest's depth, and its next send carries it,
        // so a guest/role ping-pong still climbs one per round and meets the cascade limit.
        let isGuestSender = senderIsGuest || senderConversation?.isGuest == true
        let depth = isGuestSender ? max(1, peerDepth(for: sender)) : peerDepth(for: sender) + 1
        let limit = ConfigManager.shared.maxSessionCascade
        guard depth <= limit else {
            return .refused("Not sent: this chain of session messages is \(limit) hops deep, the limit. It resets when the user types into this session.")
        }
        if let wait = peerRateLimiter.take(for: sender) {
            return .refused("Not sent: rate limit — this session has sent \(PeerRateLimiter.capacity) messages in quick succession. The next is allowed in about \(Int(wait.rounded(.up)))s.")
        }
        return .allowed(target: target, depth: depth)
    }

    /// The roles each guest client may address, by client id. Injected so `AppState` imports no
    /// provider type (`MCPProviderRuntime.start` wires it to `ProviderTokenRegistry.guestRoles`, which reads
    /// the access-profile store alone, #974 Task 16, #1088 S0). The default is
    /// empty, so a guest with no provider behind it can reach nobody. Read on every call and only for a
    /// guest: an owner-bound session never consults it.
    @ObservationIgnored var guestRoleAllowlist: (String) -> Set<String> = { _ in [] }

    /// One refusal for every address a guest may not use, so its text says nothing about whether
    /// the session it named exists, is vacant, or is a guest.
    struct GuestAddressRefusal: Error, Equatable {
        static let text = "That address is not available to you. You can message only the roles list_sessions shows you, as role:<name>."
        var text: String { Self.text }
    }

    /// The conversation a guest's send reaches: the holder of a `role:<name>` its client was
    /// granted, or, for a reply, the sender of the original message when that sender is such a
    /// holder. Anything else is the one refusal above.
    func guestTarget(to: String, guest: Conversation, replyTarget: UUID?) -> Result<UUID, GuestAddressRefusal> {
        let refused = Result<UUID, GuestAddressRefusal>.failure(GuestAddressRefusal())
        let allowed = guest.guestClientId.map(guestRoleAllowlist) ?? []
        guard !allowed.isEmpty else { return refused }
        // `role:<name>` only. No prefix match and no fallback: a granted role is matched whole,
        // after the same normalisation a role is stored under.
        func grantedHolder(_ address: String) -> UUID? {
            let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.lowercased().hasPrefix("role:"),
                  let role = SessionRoles.normalizedName(String(raw.dropFirst(5))),
                  allowed.contains(role) else { return nil }
            return SessionRoles.holder(of: role, in: conversations)
        }
        if let replyTarget {
            guard let c = conversations.first(where: { $0.id == replyTarget }), SessionRoles.mayHoldRole(c),
                  let role = c.role, allowed.contains(role) else { return refused }
            if !to.isEmpty, grantedHolder(to) != replyTarget { return refused }
            return .success(replyTarget)
        }
        guard let holder = grantedHolder(to) else { return refused }
        return .success(holder)
    }

    enum InboxEmitDecision: Equatable {
        /// `ownerChain` is `role`, else the session's own id — never `sessionCard?.name` (dev-3's
        /// #929 review finding 1): a card name is the model's own claim through
        /// `set_session_card`, whose clash check excludes archived sessions, so a roleless
        /// session's name is free for another to take once it archives. Keying ownership on it
        /// let a session that claimed a dead emitter's old name append to and reopen its threads.
        /// `emitterLabel` is the card name when there is one (else a role, title or short id, see
        /// `inboxEmitterLabel`) — a display label only, read
        /// here, on this one hop, never taken from the tool's own arguments: a caller-supplied
        /// chain would let any emitter claim another's threads (dev-2's #924 review of the same
        /// hazard in `InboxStore`, carried forward to this caller).
        case allowed(ownerChain: String, emitterLabel: String?, tainted: Bool)
        case refused(String)
    }

    /// One synchronous decision for `inbox_item` (#920 Task 2): resolve the emitter's own identity
    /// and taint, and take one rate token, on one hop — mirrors `decideTopicPublish`/
    /// `decidePeerSend`, so nothing can be read here and acted on there after another session's
    /// turn ran in between.
    func decideInboxEmit(from sender: UUID) -> InboxEmitDecision {
        guard let c = conversations.first(where: { $0.id == sender }) else {
            return .refused("That conversation no longer exists.")
        }
        // #920 slice 1b: a job's runs share one budget, keyed by the job, so a per-minute schedule
        // cannot raise a fresh 20 items every fire.
        if let wait = inboxEmitRateLimiter.take(for: inboxRateKey(sender)) {
            return .refused("Not raised: rate limit — this session has raised \(PeerRateLimiter.capacity) inbox items in quick succession. The next is allowed in about \(Int(wait.rounded(.up)))s.")
        }
        let ownerChain = inboxOwnerChain(for: sender)
        // #1417: a guest's item is always tainted, so its timed veto holds at the deadline (#813) and taint flows
        // to whoever reads the answer.
        return .allowed(ownerChain: ownerChain, emitterLabel: Self.inboxEmitterLabel(for: c), tainted: c.isGuest || c.hasUntrustedToolOutput)
    }

    /// The name an inbox item is raised under (#1027): the session's card name, else its role, else
    /// its conversation title once it has one, else a short id. Never the full UUID, which read as
    /// noise in the list. Each is something the session or its user chose, so it is still only a
    /// display label (the caller flattens and caps it), never an identity.
    static func inboxEmitterLabel(for c: Conversation) -> String {
        // #1417: a guest-raised item shows the guest as its source, never a label the guest's model chose.
        if c.isGuest, let clientId = c.guestClientId { return guestInboxChain(clientId) }
        if let name = c.sessionCard?.name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        if let role = c.role, !role.isEmpty { return role }
        if !c.hasDefaultTitle { return c.title }
        return InboxUIModel.shortId(c.id)
    }

    /// Gives back the token `decideInboxEmit` took for an emit the guard then withheld, or that
    /// could not be recorded — it reached nobody, so it must not cost the sender its budget
    /// (dev-2's #924 "guard-block refund path" review focus, carried into Task 2).
    func refundInboxEmit(from sender: UUID) {
        inboxEmitRateLimiter.refund(for: inboxRateKey(sender), count: 1)
    }

    /// #469 §7.5: removes artifacts no conversation has referenced for the grace period. At launch,
    /// and daily through the maintenance hook.
    func sweepArtifacts(now: Date = Date()) {
        guard let referenced = try? store.artifacts.referencedHashes() else { return }
        // The directory walk and removals are file I/O: off the main actor (#708 review).
        let paths = IrisPaths.default
        Task.detached(priority: .utility) { ArtifactStore(paths: paths).sweep(referenced: referenced, now: now) }
    }

    func deleteConversation(_ id: UUID) {
        unregisterGuestEngine(for: id)
        for (messageId, _) in streaming.boxes(in: id) { streaming.remove(messageId) }   // #541
        clearUnread(id)   // #592
        cancelTasks(for: id)
        resetPeerDepth(for: id)   // a deleted conversation carries no hop depth
        // #469 §5.3: must run before `conversations.removeAll` below — it reads this
        // conversation's name for the event line it sends to each sender it closes out.
        closeRequestsToGone(id, verb: "deleted")
        try? store.peers.deleteMessages(involving: id)
        // #469 §7.5: a deleted conversation no longer keeps its artifacts; the sweep frees them.
        try? store.artifacts.deleteRefs(involving: id)

        // Its delegates go with it (#291): a background subagent is reached by no cancellation of
        // this conversation's tasks, and would go on working, asking and holding its container.
        // Read before `unlinkDelegate` below re-parents them out of reach.
        let delegates = stopDelegates(under: id, reason: SubagentManager.parentDeletedReason)
        for delegate in delegates { denyPendingApprovals(for: delegate) }
        let close = closeSandboxSession
        Task { for session in [id] + delegates { await close(session) } }   // never coming back (#292)
        purgeCommandTimings(forMessagesIn: id)   // before the messages go — they are the keys
        // Fix round 1 follow-up (#217/#19): mirrors `endEngineTurn`'s cleanup — a deleted
        // conversation (a subagent/evaluator whose engine turn is still trailing off) must not
        // leave a stale entry behind forever.
        mainStartTimeByConversation[id] = nil
        mainPhaseByConversation[id] = nil
        stickyTools.forget(id)   // archive keeps it (the conversation can come back); delete cannot
        yoloConversations.remove(id)
        // An ask still queued for a deleted conversation is a dialog nobody's work waits on, and
        // with the delegate link gone below, `list_sessions` would read its parent idle while it
        // still shows (#426). Deny it so its waiter resumes and the dialog goes.
        denyPendingApprovals(for: id)
        unlinkDelegate(id)
        // Same reasoning for the event queue (#187 §8.3): a card delivered to a conversation that
        // is then deleted has nowhere to land, and its line must not sit in the dictionary
        // forever waiting for a turn that can never run.
        _ = takePendingEventLines(for: id)
        conversations.removeAll { $0.id == id }
        pruneSandboxGit()   // #658
        // Re-point at what the sidebar actually renders (`ChatView` lists non-subagent
        // conversations). Picking `conversations.last` could land the selection on a subagent or
        // evaluator scratch conversation the user cannot see or navigate away from — and
        // `sendMessage` routes by `selectedConversationId`, so the next message would go into a
        // restricted, soon-to-be-deleted conversation (#167).
        if selectedConversationId == id {
            selectedConversationId = conversations.last(where: { $0.isSelectable })?.id
        }
        markChanged(id, .deleted)
        // Counts active only: deleting your last active conversation puts the user in a new empty
        // one, not in the archive. There is deliberately no archived fallback above — this check
        // would immediately supersede it (#182 §5).
        if !conversations.contains(where: { $0.isSelectable }) {
            createNewConversation()
        }
    }

    /// Why a conversation may not be archived. Archiving is list management, not control: it must
    /// not quietly stop an agent, and a goal loop running inside a collapsed section is work
    /// happening where nobody is looking (#182 §6.1).
    enum ArchiveRefusal: Equatable {
        /// A stale id — deleted, or never loaded. Distinguished from `nil` so `archiveConversation`
        /// cannot report success for an archive it did not perform.
        case noSuchConversation
        case turnInFlight
        case goalActive
        /// #469 §4.3 — a role-holder cannot be archived out from under its role; release it with
        /// `/role clear` first (or let another assignment move it, which clears it the same way).
        case holdsRole(String)
        /// 5b: the pinned conversation may never be archived directly (spec §0.2, §0.4); `/new`
        /// rotates it instead (`rotatePinned`), unpinning it before it archives it. Checked last —
        /// a pinned conversation mid-turn must still report `.turnInFlight`, which
        /// `rotationRefusal` relies on to refuse a rotation while a turn is running.
        case pinned

        var reason: String {
            switch self {
            case .noSuchConversation: return "that conversation no longer exists"
            case .turnInFlight: return "a turn is still running"
            case .goalActive: return "a goal is active — /stop it first"
            case .holdsRole(let role): return "it holds role `\(role)` — release it with /role clear first"
            case .pinned: return "Iris can't be archived directly; /new archives it and starts a fresh Iris from a summary."
            }
        }
    }

    /// nil means the conversation may be archived. The sidebar calls this to disable its menu item
    /// with the reason, since a context-menu click has no channel for a system message.
    func archiveRefusal(for conversationId: UUID) -> ArchiveRefusal? {
        guard let conv = conversations.first(where: { $0.id == conversationId }) else {
            return .noSuchConversation
        }
        if hasTurnInFlight(for: conversationId) { return .turnInFlight }
        if conv.activeGoal != nil { return .goalActive }
        if let role = conv.role { return .holdsRole(role) }
        if conv.isPinned { return .pinned }
        return nil
    }

    @discardableResult
    func archiveConversation(_ conversationId: UUID) -> ArchiveRefusal? {
        if let refusal = archiveRefusal(for: conversationId) { return refusal }
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              !conversations[idx].isArchived else { return nil }
        commitStreams(in: conversationId)   // #541: what was streaming is kept, not left in a box
        clearUnread(conversationId)   // #592: an archived conversation has no row in the list
        conversations[idx].isArchived = true
        markChanged(conversationId, .metadata)
        closeRequestsToGone(conversationId, verb: "archived")   // #469 §5.3

        // Archiving your only active conversation would leave nowhere to type. §6.1's refusal is
        // what makes this safe: the replacement can never inherit a running goal, because a
        // conversation with one cannot be archived at all.
        if !conversations.contains(where: { $0.isSelectable }) {
            createNewConversation()   // selects itself
        }
        return nil
    }

    /// True when this call is what moved the conversation out of the archive. Callers that need to
    /// report the move — `handleSystemEvent`'s arrival notice (#182 §6.2) — use it to stay silent
    /// about conversations that were never archived.
    @discardableResult
    func unarchiveConversation(_ conversationId: UUID) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].isArchived else { return false }
        conversations[idx].isArchived = false
        // #231: an unarchive restarts the clock, so the next sweep doesn't take it straight back.
        conversations[idx].archivedAutomaticallyAt = nil
        conversations[idx].lastTouchedAt = Date()
        markChanged(conversationId, .metadata)
        return true
    }

    /// #231: the person did something in this conversation. Only their own actions call this,
    /// never a flush, a card, a peer's message or a loop tick, which is why `updatedAt` won't do.
    func touch(_ conversationId: UUID, at now: Date = Date()) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].lastTouchedAt = now
        markChanged(conversationId, .metadata, stamp: false)
    }

    /// #231: both ends of a peer message are sessions from now on, so the sweep may apply to them.
    func markInSessions(_ ids: [UUID]) {
        for id in ids {
            guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].inSessions else { continue }
            conversations[idx].inSessions = true
            markChanged(id, .metadata, stamp: false)
        }
    }

    /// #231 (Brian: "Sessions only, on, 14d"): archives each session nobody has touched for
    /// `days`. A session is a conversation with a card or a role, or that has sent or received a
    /// peer message; a plain chat is never archived this way. On top of every manual refusal
    /// (`archiveRefusal`: a turn running, a goal, including one paused at a checkpoint, a role,
    /// Iris) it skips a loop, an enabled job delivering to or made in it, a request either way
    /// still awaiting its reply (archiving would close it on the peer), and the open
    /// conversation. Posts one line in Iris naming what it archived, and nothing when it archived
    /// nothing. Runs at launch and daily from `applyRetention`, so only in the app. Returns the
    /// archived ids.
    @discardableResult
    func sweepIdleSessions(days: Int, now: Date = Date()) -> [UUID] {
        guard days > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        // The ledger is pruned, so a conversation it names is marked for good while it still can.
        let involved = (try? store.peers.sessionsInvolved()) ?? []
        markInSessions(conversations.map(\.id).filter(involved.contains))
        let inExchange = (try? store.peers.sessionsInOpenExchanges()) ?? []
        let jobs = ((try? store.ledger.jobs()) ?? []).filter(\.enabled)
        let jobBound = Set(jobs.flatMap { [$0.destinationConversationId, $0.createdInConversationId].compactMap { $0 } })
        var archived: [UUID] = []
        for c in conversations where c.isUserFacing && !c.isArchived {
            let touched = c.lastTouchedAt ?? c.updatedAt
            if c.lastTouchedAt == nil, let idx = conversations.firstIndex(where: { $0.id == c.id }) {
                // Upgrade: the clock starts from the last change, once; later changes don't move it.
                conversations[idx].lastTouchedAt = touched
                markChanged(c.id, .metadata, stamp: false)
            }
            guard touched <= cutoff, Self.isIdleSessionCandidate(c),
                  archiveIdle(c.id, now: now, inExchange: inExchange, jobBound: jobBound) else { continue }
            archived.append(c.id)
        }
        if !archived.isEmpty {
            let names = archived.compactMap { id in conversations.first { $0.id == id } }
                .map { "\"\($0.sessionCard?.name ?? $0.title)\"" }
            let noun = archived.count == 1 ? "session" : "sessions"
            appendMessage(role: .system, content: "Archived \(archived.count) idle \(noun) untouched for \(days) days: \(names.joined(separator: ", ")). They're under Archived, with nothing deleted; Unarchive (right-click it, or type /unarchive in it) brings one back. Settings → General sets how long, or Never.", to: activityConversationId())
        }
        return archived
    }

    /// A session at all, and nothing about it that makes the sweep's archiving its business.
    /// #960: a team's member never ages out on its own — `sidebarGroupId` is set only by the
    /// person, and a group persists until explicitly retired (archiving a member) or deleted
    /// (which ungroups the rest, making them sweep candidates again); the sweep itself must never
    /// be the thing that moves a member out of its team.
    private static func isIdleSessionCandidate(_ c: Conversation) -> Bool {
        (c.inSessions || c.sessionCard != nil || c.role != nil) && c.loop == nil && c.sidebarGroupId == nil
    }

    private func archiveIdle(_ id: UUID, now: Date, inExchange: Set<UUID>, jobBound: Set<UUID>) -> Bool {
        guard id != selectedConversationId, !inExchange.contains(id), !jobBound.contains(id),
              archiveRefusal(for: id) == nil, archiveConversation(id) == nil,
              let idx = conversations.firstIndex(where: { $0.id == id }), conversations[idx].isArchived
        else { return false }
        conversations[idx].archivedAutomaticallyAt = now
        markChanged(id, .metadata)
        return true
    }

    // MARK: Sidebar teams (#960)

    /// Creates a persistent team at the end of the group list and returns its id. An empty or
    /// all-whitespace name creates nothing.
    @discardableResult
    func createSidebarGroup(name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let position = (sidebarGroups.map(\.position).max() ?? -1) + 1
        let group = SidebarGroup(id: UUID(), name: trimmed, position: position)
        sidebarGroups.append(group)
        try? store.upsertSidebarGroup(group)
        return group.id
    }

    /// An empty or all-whitespace name leaves the group's name unchanged.
    func renameSidebarGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = sidebarGroups.firstIndex(where: { $0.id == id }) else { return }
        sidebarGroups[idx].name = trimmed
        try? store.upsertSidebarGroup(sidebarGroups[idx])
    }

    /// "Delete the team" (#960, Brian's wording): non-destructive. Ungroups every member back to
    /// the flat sidebar list — never deletes a conversation or a session — and they become idle
    /// auto-archive candidates again from this point on, the same as any other ungrouped session.
    func deleteSidebarGroup(_ id: UUID) {
        guard sidebarGroups.contains(where: { $0.id == id }) else { return }
        for idx in conversations.indices where conversations[idx].sidebarGroupId == id {
            conversations[idx].sidebarGroupId = nil
            markChanged(conversations[idx].id, .metadata)
        }
        sidebarGroups.removeAll { $0.id == id }
        try? store.deleteSidebarGroup(id: id)
    }

    /// Drag-reorders the teams themselves (Brian's override of the original proposal: "everyone
    /// expects this"). `order` is the complete new ordering of every group's id; any id this
    /// build doesn't recognize is ignored, and any group missing from `order` keeps its prior
    /// relative position, appended at the end — defensive, since the UI is expected to always
    /// pass the whole list.
    func reorderSidebarGroups(_ order: [UUID]) {
        var byId = Dictionary(uniqueKeysWithValues: sidebarGroups.map { ($0.id, $0) })
        var reordered: [SidebarGroup] = []
        for id in order {
            if let group = byId.removeValue(forKey: id) { reordered.append(group) }
        }
        reordered.append(contentsOf: sidebarGroups.filter { byId[$0.id] != nil })
        for index in reordered.indices { reordered[index].position = index }
        sidebarGroups = reordered
        for group in reordered { try? store.upsertSidebarGroup(group) }
    }

    /// Moves a conversation into a team (the drag target, or a group's "+" flow passing the new
    /// conversation's id), or back out to the flat ungrouped list (`groupId: nil`). A pinned
    /// conversation is never grouped — it stays always-first, as today.
    func moveConversation(_ id: UUID, toGroup groupId: UUID?) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].isPinned else { return }
        if let groupId {
            guard sidebarGroups.contains(where: { $0.id == groupId }) else { return }
        }
        conversations[idx].sidebarGroupId = groupId
        markChanged(id, .metadata)
    }

    /// Drag-reorders conversations within one sidebar bucket (a team, or the ungrouped list —
    /// `groupId: nil`). `order` must be exactly that bucket's current members (any id outside the
    /// bucket, or a partial list, is refused outright rather than guessed at). Reinserts the whole
    /// reordered run at the position its first member held, so everything outside the bucket keeps
    /// its own relative order.
    func reorderConversations(_ order: [UUID], within groupId: UUID?) {
        let bucket = conversations.filter { $0.sidebarGroupId == groupId && !$0.isPinned }
        guard Set(order) == Set(bucket.map(\.id)), order.count == bucket.count else { return }
        let byId = Dictionary(uniqueKeysWithValues: bucket.map { ($0.id, $0) })
        let reordered = order.compactMap { byId[$0] }
        let targetIds = Set(order)
        var result: [Conversation] = []
        var spliced = false
        for c in conversations {
            if targetIds.contains(c.id) {
                if !spliced { result.append(contentsOf: reordered); spliced = true }
            } else {
                result.append(c)
            }
        }
        conversations = result
        try? store.reorderConversations(order)
    }

    func start() {
        engineStarted = true
        launchEngine(engine)
        if launchResumesLoops { resumeLoopsAfterLaunch() }
    }
    
    /// Returns false only when the message was not sent and should stay in the composer: an
    /// unknown command (#1808).
    @discardableResult
    func sendMessage(_ text: String, attachments: [FileAttachment] = [], queue: Bool = false) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || !attachments.isEmpty), let convId = selectedConversationId else { return true }
        touch(convId)   // #231
        
        let messageContent = trimmed
        if trimmed == "/loop" || trimmed.hasPrefix("/loop ") {
            handleLoopCommand(String(trimmed.dropFirst(5)), convId: convId)
            return true
        } else if trimmed.hasPrefix("/goal") {
            if let refusal = goalRefusalForLoop(convId) {
                appendMessage(role: .system, content: refusal, to: convId)
                return true
            }
            let goalText = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            if goalText.isEmpty {
                appendMessage(role: .system, content: "Please specify a goal, e.g., `/goal Build a snake game in Python`", to: convId)
                return true
            }
            appendMessage(role: .system, content: "Drafting goal contract for: \(goalText)", to: convId)
            let draftPrompt = """
            System Event [Goal Contract Draft]: The user wants to start a goal loop with this goal: "\(goalText)".

            Before starting the loop, use the `propose_goal_contract` tool to draft a structured contract. Produce a concrete, honest definition of "done". Follow the honesty rules in the tool description — do not invent executable checks you cannot actually run. This is a DRAFT for the user to review and edit; the loop does not start until they approve.
            """
            runThinkingTask(conversationId: convId) { [self] in
                await engine.processInput(draftPrompt, source: "System", conversationId: convId)
            }
            return true
        } else if trimmed.hasPrefix("/stop") {
            // #190: `/stop` ends a loop as it ends a goal.
            let hadLoop = clearLoop(for: convId)
            let hadGoal = conversations.first { $0.id == convId }?.activeGoal != nil
            clearGoal(for: convId)
            let stopped = stopBackgroundSubagents(under: convId)
            cancelTasks(for: convId)
            let said = hadLoop && !hadGoal ? "Loop stopped." : (hadLoop ? "Loop stopped. " : "") + "Goal mode cancelled."
            appendMessage(role: .system, content: said + Self.stoppedSubagentsSuffix(stopped), to: convId)
            return true
        } else if trimmed == "/skills" || trimmed.hasPrefix("/skills ") {
            handleSkillsCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/bundle" || trimmed.hasPrefix("/bundle ") {
            handleBundleCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/jobs" || trimmed.hasPrefix("/jobs ") {
            handleJobsCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/journey" {
            handleJourneyCommand(convId: convId)
            return true
        } else if trimmed == "/rules" || trimmed.hasPrefix("/rules ") {
            handleRulesCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/model" || trimmed.hasPrefix("/model ") {
            handleModelCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/mcp" || trimmed.hasPrefix("/mcp ") {
            handleMcpCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/facts" || trimmed.hasPrefix("/facts ") {
            handleFactsCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/search" || trimmed.hasPrefix("/search ") {
            handleSearchCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/tokens" || trimmed == "/stats" {
            handleTokensCommand(convId: convId)
            return true
        } else if trimmed == "/new" {
            // 5b §0.4: in Iris, `/new` rotates it rather than opening a tab beside it.
            // Read without `activityConversationId()`, which would create an Iris if none existed.
            let pinnedRaw = (try? store.metaValue(forKey: Self.activityConversationMetaKey)) ?? nil
            guard conversations.first(where: { $0.id == convId })?.isPinned == true,
                  pinnedRaw.flatMap(UUID.init(uuidString:)) == convId else {
                createNewConversation()
                return true
            }
            // Synchronous, before any task starts: a refused rotation moves nothing.
            if let refusal = rotationRefusal() {
                appendMessage(role: .system, content: refusal, to: convId)
                return true
            }
            // Not the old conversation's own task: `archiveRefusal` would see it as a turn in
            // flight and refuse the rotation's final archive.
            let engine = self.engine!
            rotationHold = convId
            rotationConversationIds = [convId]
            rotationTask = runThinkingTask(conversationId: nil) { [self] in
                await rotatePinned(engine: engine)
                // Every exit, cancellation included: `rotatePinned` returns on all of them.
                releaseRotationHold()
                rotationConversationIds = []
                rotationTask = nil
            }
            return true
        } else if trimmed == "/clear" {
            handleClearCommand(convId: convId)
            return true
        } else if trimmed == "/update" {
            handleUpdateCommand(convId: convId)
            return true
        } else if trimmed == "/sandbox" || trimmed.hasPrefix("/sandbox ") {
            handleSandboxCommand(trimmed, convId: convId)
            return true
        } else if trimmed.hasPrefix("/reflect") {
            // Asked for here, so the reply stays here; outside Iris a card goes to Iris too (5b §0.6).
            // #974 Task 11 (C7): a session not bound to the owner is told why nothing ran, not "Triggering".
            runThinkingTask(conversationId: convId) { [self] in
                if case .profile(let profileId) = await reflectionRoute(in: convId) {
                    // #1290: said here, before "Triggering"; `runProfileReflection` keeps its own check (#1286).
                    if conversations.first(where: { $0.id == convId })?.hasGuestInput == true {
                        appendMessage(role: .system, content: Self.reflectionNotRunForGuestInput, to: convId)
                        return
                    }
                    appendMessage(role: .system, content: "Triggering manual memory reflection into this profile's own memory...", to: convId)
                    await runProfileReflection(profileId: profileId, in: convId)
                    return
                }
                guard await reflectionMayRun(in: convId) else {
                    appendMessage(role: .system, content: Self.reflectionNotRunForBoundSession, to: convId)
                    return
                }
                appendMessage(role: .system, content: "Triggering manual memory reflection...", to: convId)
                await runReflection(Self.manualReflectionPrompt, in: convId, moveReplyToIris: false)
            }
            return true
        } else if trimmed == "/yolo" || trimmed.hasPrefix("/yolo ") {
            handleYoloCommand(trimmed, convId: convId)
            return true
        } else if trimmed == FakeThinking.command || trimmed.hasPrefix(FakeThinking.command + " "), buildIdentity == .dev {
            playFakeThinking(in: convId)
            return true
        } else if trimmed == "/a2a" || trimmed.hasPrefix("/a2a ") {
            handleA2ACommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/vibecop" || trimmed.hasPrefix("/vibecop ") {
            handleVibecopCommand(trimmed, convId: convId)
            return true
        } else if trimmed == "/guard" || trimmed.hasPrefix("/guard ") {
            handleGuardCommand(trimmed, convId: convId)
            return true
        } else if trimmed.hasPrefix("/rename") {
            // 5b: the pinned conversation is exempt from all four rename paths (spec §0.2); this
            // is the `/rename` one. No model call — there is nothing to decide.
            if conversations.first(where: { $0.id == convId })?.isPinned == true {
                appendMessage(role: .command, content: "Iris keeps its name.", to: convId)
                return true
            }
            appendMessage(role: .system, content: "Triggering automatic conversation rename...", to: convId)
            let renamePrompt = "System Event [Rename Trigger]: Evaluate the conversation history and use the `rename_conversation` tool to assign a short, descriptive title (1-4 words) that captures the true gist of this conversation."
            runThinkingTask(conversationId: convId) { [self] in
                await engine.processInput(renamePrompt, source: "System", conversationId: convId)
            }
            return true
        } else if trimmed == "/archive" {
            // Read before the call: a successful archive and an already-archived no-op both
            // return nil, and a command that does nothing silently reads as a command that was
            // not understood.
            let alreadyArchived = conversations.first { $0.id == convId }?.isArchived == true
            if let refusal = archiveConversation(convId) {
                // `.pinned`'s sentence is a complete, standalone refusal (it names `/new` as the
                // way out) rather than a clause for "Cannot archive: …" (spec §0.2).
                let line = refusal == .pinned ? refusal.reason : "Cannot archive: \(refusal.reason)."
                appendMessage(role: .system, content: line, to: convId)
            } else if alreadyArchived {
                appendMessage(role: .system, content: "Already archived.", to: convId)
            }
            return true
        } else if trimmed == "/unarchive" {
            if !unarchiveConversation(convId) {
                appendMessage(role: .system, content: "Not archived.", to: convId)
            }
            return true
        } else if trimmed == "/role" || trimmed.hasPrefix("/role ") {
            // #469 §4.3: roles are the user's to assign; no tool sets one.
            let arg = trimmed.dropFirst("/role".count).trimmingCharacters(in: .whitespaces)
            if arg.isEmpty {
                let role = conversations.first { $0.id == convId }?.role
                appendMessage(role: .system, content: role.map { "This session holds role `\($0)`." }
                              ?? "No role. Assign one with /role <name>; /role clear releases it.", to: convId)
            } else if arg.lowercased() == "clear" {
                let released = clearRole(for: convId)
                appendMessage(role: .system, content: released.map { "Released role `\($0)`." } ?? "No role to release.", to: convId)
            } else {
                switch assignRole(arg, to: convId) {
                case .assigned(let role, let movedFrom):
                    let from = movedFrom.map { id in
                        " (moved from \(conversations.first { $0.id == id }?.title ?? id.uuidString))"
                    } ?? ""
                    appendMessage(role: .system, content: "Role `\(role)` assigned\(from).", to: convId)
                case .refused(let reason):
                    appendMessage(role: .system, content: reason, to: convId)
                }
            }
            return true
        }

        // Every command above has run: a first word still shaped like one is a mistyped command,
        // answered here and never sent (#1808).
        if let reply = SlashCommandItem.unknownCommandReply(for: trimmed, identity: buildIdentity) {
            emitCommandOutput(reply, format: .system, to: convId)
            return false
        }

        // #182 §6.2's un-archive is not here: `runThinkingTask` carries it for every turn-starting
        // path, this one included (via `startTurn`).
        let messageId = UUID()
        appendMessage(role: .user, content: messageContent, attachments: attachments, id: messageId, to: convId)

        // A turn is already running on this conversation: the message steers it (text) or
        // follows it (`queue == true` or attachments, #1064) instead of starting a second,
        // interleaved turn (#172).
        if hasTurnInFlight(for: convId) {
            enqueuePendingUserMessage(text: messageContent, attachments: attachments, for: convId,
                                      queued: queue, messageId: messageId)
            return true
        }
        startTurn(text: messageContent, attachments: attachments, in: convId)
        return true
    }

    /// Runs one user message as a turn: attachment processing, the engine call, and the
    /// reflection/rename triggers. The user bubble is already in the chat.
    ///
    /// `isPeer` (round 3, #185 §7): true only when `drainPendingUserMessages` is starting a
    /// drained PEER entry, not a person typing. The comment on `resetPeerDepth` below is "a person
    /// typing resets depth" — a drained peer entry is not that, and resetting here unconditionally
    /// was a hop-depth bypass by timing: queue a peer message behind a busy target, let the
    /// target's turn end, and the drain used to hand the target a depth of zero regardless of how
    /// deep the chain already was.
    private func startTurn(text: String, attachments: [FileAttachment], in convId: UUID, isPeer: Bool = false) {
        // #1066: the engine for THIS conversation. A guest target with no engine runs no turn.
        guard let turnEngine = engine(forTurnOn: convId, caller: nil) else {
            appendMessage(role: .system, content: "[blocked] \(IrisEngine.noEngineRefusal)", to: convId)
            return
        }
        // #469 §6: a person typing resets this session's hop depth. Deliberately here and not in
        // `runThinkingTask`, which also carries the `/goal` draft kickoff and every goal resume —
        // machine-initiated continuations that would hand a running chain a fresh depth on each
        // resume.
        if !isPeer {
            resetPeerDepth(for: convId)
        }

        if let idx = conversations.firstIndex(where: { $0.id == convId }) {
            conversations[idx].messageCountSinceReflection += 1
            markChanged(convId, .metadata)

            let userMessagesCount = conversations[idx].messages.filter { $0.role == .user }.count
            // 5b: the pinned conversation is exempt from the 3-message auto-rename trigger
            // (spec §0.2) — it keeps the name "Iris".
            // #1856: nor a session named after its role, which keeps that name in the sidebar; `/rename` still renames it.
            let namedAfterRole = conversations[idx].role.map { $0 == conversations[idx].title } ?? false
            // #1829: nor a session the person named, which keeps its name; `/rename` still renames it.
            let named = !conversations[idx].hasDefaultTitle && conversations[idx].sessionCard?.name == conversations[idx].title
            let shouldRename = !conversations[idx].isPinned && !conversations[idx].isGuest && !namedAfterRole && !named
                && userMessagesCount == 3 && conversations[idx].messageCountSinceReflection == 3
            // #1246: not after a guest's text has entered this history (`hasGuestInput`): the automatic reflection
            // would consolidate it into the owner's memory. `/reflect` is the owner's own ask and still runs.
            let shouldReflect = !conversations[idx].isGuest && !conversations[idx].hasGuestInput
                && conversations[idx].messageCountSinceReflection >= 30
            if shouldReflect {
                conversations[idx].messageCountSinceReflection = 0
                markChanged(convId, .metadata)
            }

            let attachmentsToProcess = attachments
            // Round 3: a drained peer entry must keep the same non-user label the mid-turn steer
            // path uses (#185 §5.0, round 2) — reusing `IrisEngine.peerMidTaskLabel` rather than a
            // third, parallel wording for the same "not user-authored" claim. `text` here already
            // carries the peer framing and was already sanitised when it was enqueued
            // (`deliverPeerMessage`'s busy branch); this only adds the outer label.
            let rawContent = isPeer ? "\(IrisEngine.peerMidTaskLabel): \(text)" : text

            runThinkingTask(conversationId: convId) { [self] in
                var promptForEngine = rawContent
                var inlineParts: [Part] = []

                if !attachmentsToProcess.isEmpty {
                    // #1429 slice 4 (d): the model this turn runs on, its profile's when one decides, else the tier's. An
                    // image a model can't read is described (`VisionRouter`), never sent raw to it.
                    let primarySupportsVision = runModelSupportsVision(for: convId)
                    let processed = (try? await AttachmentProcessor.process(attachments: attachmentsToProcess, primarySupportsVision: primarySupportsVision)) ?? AttachmentProcessingResult()

                    for warning in processed.warnings {
                        appendMessage(role: .system, content: "⚠️ \(warning)", to: convId)
                    }

                    var textParts: [String] = []
                    if !rawContent.isEmpty {
                        textParts.append(rawContent)
                    }
                    if !processed.extractedPromptText.isEmpty {
                        textParts.append(processed.extractedPromptText)
                    }

                    if !primarySupportsVision {
                        let visionResult = await VisionRouter.processTextOnlyImages(attachments: attachmentsToProcess)
                        if !visionResult.descriptionText.isEmpty {
                            textParts.append(visionResult.descriptionText)
                        }
                        for warning in visionResult.warnings {
                            appendMessage(role: .system, content: "⚠️ \(warning)", to: convId)
                        }
                    }

                    promptForEngine = textParts.joined(separator: "\n\n")
                    inlineParts = processed.inlineParts
                }

                await turnEngine.processInput(promptForEngine, source: "UI", conversationId: convId, inlineParts: inlineParts)

                if shouldReflect {
                    if let idx = conversations.firstIndex(where: { $0.id == convId }) {
                        conversations[idx].messageCountSinceReflection = 0
                        markChanged(convId, .metadata)
                    }
                    // #974 Task 11 (C7): silent for a session bound to a profile (the counter is already reset).
                    switch await reflectionRoute(in: convId) {
                    case .owner:
                        appendMessage(role: .system, content: "Triggering automatic memory reflection...", to: convId)
                        await runReflection(Self.reflectionPrompt, in: convId, moveReplyToIris: true)
                    case .profile(let profileId):
                        appendMessage(role: .system, content: "Triggering automatic memory reflection into this profile's own memory...", to: convId)
                        await runProfileReflection(profileId: profileId, in: convId)
                    case .none:
                        break
                    }
                } else if shouldRename {
                    let renamePrompt = "System Event [Rename Trigger]: Evaluate the conversation history and use the `rename_conversation` tool to assign a short, descriptive title (1-4 words) that captures the true gist of this conversation."
                    appendMessage(role: .system, content: "Triggering automatic conversation rename...", to: convId)
                    await turnEngine.processInput(renamePrompt, source: "System", conversationId: convId)
                }

                // 5b §0, decision 4 (last paragraph): the pinned conversation gets a one-line
                // suggestion to run `/new`, once per crossing, never while a rotation is already
                // running. Re-fetch the index rather than reuse the outer `idx` — the turn above
                // (and any reflect/rename follow-up) may have changed the conversations array.
                // One pass over history per turn, not per message.
                if rotationTask == nil,
                   let idx = conversations.firstIndex(where: { $0.id == convId }),
                   conversations[idx].isPinned,
                   RotationSuggestion.estimatedTokens(conversations[idx].history) > RotationSuggestion.threshold,
                   !conversations[idx].messages.contains(where: { $0.role == .command && $0.content == RotationSuggestion.text }) {
                    appendMessage(role: .command, content: RotationSuggestion.text, to: convId)
                }
            }
        } else {
            runThinkingTask(conversationId: convId) {
                await turnEngine.processInput(text, source: "UI", conversationId: convId)
            }
        }
    }
    
    /// How a slash command's direct output is rendered. All command output is display-only —
    /// it is never added to the LLM `history` the agent sees on later turns.
    enum CommandOutputFormat {
        /// Monospaced "System Event" styling (plain text, no Markdown).
        case system
        /// Rendered Markdown, not attributed to Iris.
        case markdown
    }

    /// Emit deterministic slash-command output into the conversation for display only.
    /// This is the sugar slash-command handlers use instead of reaching for `appendMessage`
    /// directly, so each command just declares how its output should look.
    func emitCommandOutput(_ text: String, format: CommandOutputFormat, to conversationId: UUID) {
        let role: ChatRole = format == .markdown ? .command : .system
        appendMessage(role: role, content: text, to: conversationId)
    }

    /// Every message appended here is recorded for persistence, with no opt-out: the store keys
    /// message rows by their index in this array, so a message held in memory without a row shifts
    /// every ordinal after it. On the next launch it is absent, the indices shift back, and the
    /// first append `INSERT OR REPLACE`s the previous session's last message (review finding, #163
    /// round 3 — a `persist: false` launch notice did exactly this). Anything that must not
    /// accumulate is de-duplicated at the point of appending; see `appendLaunchNotice`.
    func appendMessage(role: ChatRole, content: String, attachments: [FileAttachment] = [], id: UUID = UUID(), to conversationId: UUID) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].messages.append(ChatMessage(id: id, role: role, content: content, attachments: attachments))

            // Auto-title generation based on first message. 5b: not for the pinned conversation —
            // it keeps the name "Iris" even right after a rotation's fresh first message (spec §0.2).
            // Nor for one that already has a name of its own (#579).
            if role == .user && !conversations[idx].isPinned && conversations[idx].hasDefaultTitle
                && conversations[idx].messages.filter({ $0.role == .user }).count == 1 {
                let displayTitle = content.isEmpty ? (attachments.first?.filename ?? "Attachment") : content
                conversations[idx].title = String(displayTitle.prefix(30)) + (displayTitle.count > 30 ? "..." : "")
                markChanged(conversationId, .metadata)
            }
            markChanged(conversationId, .messagesAppended(from: conversations[idx].messages.count - 1))
        }
    }

    /// #187 §0.5 structural ruling (renamed under review #340 — the principle is "content that
    /// starts a turn without the owner present", not only "peer"): marks `conversationId` with the
    /// sticky taint `executeFunctionCall`'s job-creation gate reads. Called ONLY from `IrisEngine`'s
    /// genuine unattended-arrival code paths — `deliverSanitizedSystemEvent`'s idle branch (which
    /// both `handleSystemEvent`'s background-subagent post-back and `deliverPeerMessage`'s idle
    /// delivery route through), `queuePeerArrival`'s busy branch, and `handleSystemEvent`'s queue
    /// (#478) (both busy branches cover a later drain into its own turn and consumption as a
    /// mid-turn steer) — never from anything that matches on
    /// message text, so a user or a model writing something that merely looks like one of these
    /// arrivals never sets this. A no-op once already set: the taint never clears.
    func markConversationTouchedByUnattendedInput(_ conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              !conversations[idx].hasUnattendedInput else { return }
        conversations[idx].hasUnattendedInput = true
        markChanged(conversationId, .metadata)
    }

    /// #813: marks `conversationId` as having read untrusted output. Called only from `IrisEngine`
    /// (`markReadUntrusted`); the flag never clears. #1420: `.fleetCode` makes a clean conversation fleet-code-only,
    /// and keeps one that already is; anything else ends fleet-code-only for good. #925: `.outside`, the default,
    /// sets `taintHasOutsideInput` for good; `.local` and `.fleetCode` leave it as it is.
    func markConversationReadUntrusted(_ conversationId: UUID, source: TaintSource = .outside) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        let c = conversations[idx]
        let fleetOnly = source == .fleetCode ? (!c.hasUntrustedToolOutput || c.taintIsFleetCodeOnly) : false
        let outside = c.taintHasOutsideInput || source == .outside || source == .guest
        let nonGuest = c.taintHasNonGuestInput || !(source == .guest || source == .offlineCommand)
        guard !c.hasUntrustedToolOutput || c.taintIsFleetCodeOnly != fleetOnly || c.taintHasOutsideInput != outside
                || c.taintHasNonGuestInput != nonGuest else { return }
        conversations[idx].hasUntrustedToolOutput = true
        conversations[idx].taintIsFleetCodeOnly = fleetOnly
        conversations[idx].taintHasOutsideInput = outside
        conversations[idx].taintHasNonGuestInput = nonGuest
        markChanged(conversationId, .metadata)
    }

    /// #925: the taint a delegate or a grader starts with, nil when its origin is clean. Outside input carries over; any
    /// other taint is full taint (`.local`), as before #925: a delegate was never fleet-code-only. An origin the app
    /// doesn't know is tainted from outside.
    func inheritedTaint(from originId: UUID) -> TaintSource? {
        guard let origin = conversations.first(where: { $0.id == originId }) else { return .outside }
        guard origin.hasUntrustedToolOutput else { return nil }
        return origin.taintHasOutsideInput ? .outside : .local
    }

    /// #1420: whether the lapsed collaborators-only notice is still due in `conversationId` (true once per launch).
    func noteLapsedCollaboratorsOnly(_ conversationId: UUID) -> Bool {
        lapsedCollaboratorsOnlyNoted.insert(conversationId).inserted
    }
    @ObservationIgnored private var lapsedCollaboratorsOnlyNoted: Set<UUID> = []

    /// Which part of the person's exemption list let an outbound call through, for its pill.
    enum OutboundExemption: String, Equatable, Sendable { case conversation, job }

    /// #812: whether an outbound call in `conversationId` meets the gate, and what lets `tool`
    /// through there. Tainted if the conversation or any session it was delegated from has read
    /// untrusted output, checked now rather than copied at spawn, since a parent can be tainted
    /// after its delegate was made (and the task text it hands a delegate was written from that
    /// context); a conversation the app doesn't know is tainted. Allowed by the conversation's own
    /// "Allow in This Conversation" only, never an ancestor's, or by a job's exemptions on it or on
    /// any ancestor (a job run's delegates inherit those).
    func outboundGateState(_ conversationId: UUID, tool: String,
                           ownerAtTurn: Bool = VCSTool.ownerAtTurn) -> (tainted: Bool, exemption: OutboundExemption?) {
        // Taint as #813's context holds read it, so the two gates never disagree on a chain. `delegate_external` asks on
        // outside input or a peer's message only (#1851 ruling 3, `delegationAsks`): a local file or command's output
        // doesn't, or every coding conversation would.
        // `vcs` asks after a peer's message as after any outside text on the owner's typed or steered turn, or attended tick (#1929, #1926), as
        // `vcsTurn` reads it; anywhere else it reads the tool taint alone.
        let tainted = tool == DelegateExternalTool.name ? delegationAsks(conversationId)
            : tool == VCSTool.name ? readUntrustedThroughDelegation(conversationId) || (ownerAtTurn && peerMessaged(conversationId))
            : readUntrustedThroughDelegation(conversationId)
        var exemption: OutboundExemption?
        var current: UUID? = conversationId
        for _ in 0..<16 {
            guard let id = current, let conversation = conversations.first(where: { $0.id == id }) else { break }
            if id == conversationId, conversation.outboundAllowedTools.contains(tool) { exemption = .conversation }
            if exemption == nil, conversation.jobOutboundExemptions.contains(tool) { exemption = .job }
            current = delegationParent[id]
        }
        return (tainted, exemption)
    }

    /// #812: the card's "Allow in This Conversation", on the conversation that asked: a delegate's
    /// card allows the delegate, and the session it works for still asks for itself.
    func allowOutboundInConversation(_ tool: String, conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              !conversations[idx].outboundAllowedTools.contains(tool) else { return }
        conversations[idx].outboundAllowedTools.append(tool)
        conversations[idx].outboundAllowedTools.sort()
        markChanged(conversationId, .metadata)
    }

    /// #812: stamps a job run's conversation with its job's outbound exemptions (`JobRunner`).
    func setJobOutboundExemptions(for conversationId: UUID, _ tools: [String]) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].jobOutboundExemptions = tools.sorted()
        markChanged(conversationId, .metadata)
    }

    /// #314 decision 6: the conversation sends `drop_block` from now on, where the beta is taken.
    /// Called only once a retry succeeded. A no-op once set.
    func recordPrefixMismatchFallback(_ conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].prefixMismatchBehavior != .dropBlock else { return }
        conversations[idx].prefixMismatchBehavior = .dropBlock
        markChanged(conversationId, .metadata)
    }

    /// A launch-time system line, persisted like any other message but written at most once per
    /// distinct wording. Several of the conditions that raise one recur on every launch until a
    /// human intervenes (an unreadable metadata column, a table whose every row failed to decode,
    /// a legacy import that keeps failing), and an unconditional append would stack one copy per
    /// launch. The text is the dedup key on purpose: a changed count is a genuinely different
    /// report and earns its own line.
    /// Points `GuardTierHealth` at this `AppState`, so a tier that is installed but failing says
    /// so once in whichever conversation the user is looking at (#218).
    ///
    /// Called by `IrisApp`, not by `init`: `init` runs for every `AppState` a test builds — 79
    /// files construct one — and each would overwrite the sink on the process-global health box.
    /// `InjectionGuardTests` and `GuardTestIsolationTests` deliberately drive both tiers into
    /// `.error`, so an installed sink would have them persisting a system message into whichever
    /// suite's store happened to own the live `AppState`. That is the #237 shape exactly, and the
    /// app has one `AppState` while the suite has hundreds — so the app installs it explicitly.
    func installGuardHealthSink() {
        GuardTierHealth.shared.announce = { [weak self] text in
            guard let self else { return false }
            // The selected conversation when there is one; otherwise Iris, which is where
            // background runs already put their user-facing lines. A headless `--run-job` selects
            // nothing, and "no selection" must not mean "swallow the warning".
            let target = self.selectedConversationId ?? self.activityConversationId()
            self.appendLaunchNotice(text, to: target)
            return true
        }
    }

    /// Marks that #687's one-time notice has been considered, whether or not it named anything.
    nonisolated static let gateNetworkNoticeKey = "GATE_NETWORK_OFF_NOTICE_V1"

    /// The pause reason an existing gate job gets at #687's upgrade. Only a re-schedule lifts it.
    nonisolated static let gateNeedsReviewReason = "gate script needs your review"
    /// The pauses only a re-schedule lifts, since that is what shows the person the script: #693's
    /// upgrade pause, and #330's "script changed since review".
    nonisolated static let reviewPauseReasons: Set<String> = [gateNeedsReviewReason, ScriptJobs.changedSinceReview,
                                                               ScriptJobs.needsReview]

    /// What `/jobs resume` and `/jobs pause` say about a job waiting for that review.
    nonisolated static func gateNeedsReviewResume(_ name: String) -> String {
        "**\(name)** is paused until you review its script. Ask Iris to schedule it again (with gate_network: true if it needs the internet); that shows you the script once to approve. `/jobs resume` can't lift this pause."
    }

    /// #687, ruled (a): every script gate is network-off from this version (a stored gate with no
    /// `network` key decodes as off), and every existing script-gate job is **paused**, since it
    /// may have been created on Vibecop's APPROVE alone and nothing recorded which: an unreviewed
    /// script doesn't run (the planner's ruling, the principle of #330's fingerprint). The person
    /// is told once which jobs and how to resume them. Nil when it was said before, or there is no
    /// script gate. `pause` is the ledger's `pauseUnlessOwnerPaused`, so an owner's own pause stays.
    nonisolated static func gateNetworkNotice(jobs: [Job], defaults: UserDefaults,
                                              pause: (UUID) -> Void) -> String? {
        guard !defaults.bool(forKey: gateNetworkNoticeKey) else { return nil }
        defaults.set(true, forKey: gateNetworkNoticeKey)
        let gated = jobs.filter { if case .script = $0.trigger.gate { true } else { false } }
            .sorted { $0.name < $1.name }
        guard !gated.isEmpty else { return nil }
        gated.forEach { pause($0.id) }
        return "These jobs' gate scripts are paused: \(gated.map(\.name).joined(separator: ", ")). They may have been created on Vibecop's review alone, before gate scripts needed yours, and Iris can't tell which (#687). Gate scripts now also have no internet unless they ask for it; off still reaches services on this Mac. To resume one, schedule it again (add gate_network: true if it needs the internet): that shows you the script once to approve."
    }

    /// #678's launch notices. The upgrade notice is never deduplicated: a replayed upgrade posts
    /// the same text into a conversation that may already hold it, and that repeat is the signal.
    func postGuardedNotices(_ notices: [String], to conversationId: UUID) {
        for notice in notices {
            if notice.hasPrefix(GuardedSettings.upgradeNotice) {
                appendMessage(role: .system, content: notice, to: conversationId)
            } else {
                appendLaunchNotice(notice, to: conversationId)
            }
        }
    }

    func appendLaunchNotice(_ text: String, to conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        guard !conversations[idx].messages.contains(where: { $0.role == .system && $0.content == text }) else { return }
        appendMessage(role: .system, content: text, to: conversationId)
    }
    
    /// Replaces one message's content in place (a streamed reply growing). No title generation;
    /// the caller asks for a save only when the message is final.
    /// `persist: false` is a streamed reply's update (#541): it goes to the message's box in
    /// `streaming`, which only that row reads, not to `conversations`. `persist: true` is a final
    /// write: `conversations` gets the text, the box goes, and the change is saved.
    ///
    /// `sequence` (the streamer's numbering) drops a partial that is out of order or arrives after
    /// the final write, which closes the message (#583 review).
    func updateMessageContent(id: UUID, content: String, in conversationId: UUID, persist: Bool = false,
                              sequence: Int? = nil) {
        guard let c = conversations.firstIndex(where: { $0.id == conversationId }),
              let m = conversations[c].messages.firstIndex(where: { $0.id == id }) else {
            streaming.remove(id)
            return
        }
        guard persist else {
            guard streaming.accepts(id, sequence: sequence) else { return }
            streaming.set(id, in: conversationId, text: content)
            streamTicks.send(conversationId)
            return
        }
        streaming.close(id)
        conversations[c].messages[m].content = content
        markChanged(conversationId, .messageUpdated(id: id))
    }

    /// Records on a tool call's pill message what let the call run (#599). The first record
    /// stands: a call the person approved and that then reaches an ungated branch (the watcher
    /// tool runs through the executor's generic path) keeps the person's. A message that is gone
    /// (cleared, or the conversation deleted) is left alone: there is nothing to annotate.
    func setToolApproval(messageId: UUID, in conversationId: UUID, _ approval: ToolApproval) {
        guard let c = conversations.firstIndex(where: { $0.id == conversationId }),
              let m = conversations[c].messages.firstIndex(where: { $0.id == messageId }),
              conversations[c].messages[m].approval == nil else { return }
        conversations[c].messages[m].approval = approval
        markChanged(conversationId, .messageUpdated(id: messageId))
    }

    func updateHistory(for conversationId: UUID, history: [Content]) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].history = history
            markChanged(conversationId, .historyReplaced)
        }
    }
    
    func appendContentToHistory(for conversationId: UUID, content: Content) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].history.append(content)
            markChanged(conversationId, .historyAppended(from: conversations[idx].history.count - 1))
        }
    }

    /// Strips binary Base64 inlineData from all history entries in a conversation to prevent
    /// token multiplication and disk inflation on subsequent turns.
    func stripInlineDataFromHistory(for conversationId: UUID) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            var updatedHistory = conversations[idx].history
            var modified = false
            for i in 0..<updatedHistory.count {
                for j in 0..<updatedHistory[i].parts.count {
                    if updatedHistory[i].parts[j].inlineData != nil {
                        updatedHistory[i].parts[j].inlineData = nil
                        modified = true
                    }
                }
            }
            if modified {
                conversations[idx].history = updatedHistory
                markChanged(conversationId, .historyReplaced)
            }
        }
    }
    
    /// #1421: replaces `history[..<cut]` with `head`, if the history still starts as it did when the compaction was
    /// planned (`expected` entries, the first `cut` unchanged). Only appends happen at a turn's start, so it nearly
    /// always does; anything else and nothing is replaced. True when it was. `omitted` turns are counted on the card.
    @discardableResult
    func applyHistoryCompaction(for conversationId: UUID, cut: Int, head: Content, expected: [Content], omitted: Int = 0) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return false }
        let history = conversations[idx].history
        guard history.count >= expected.count, cut <= expected.count,
              Self.sameEntries(history[..<cut], expected[..<cut]) else { return false }
        conversations[idx].history = [head] + history[cut...]
        markChanged(conversationId, .historyReplaced)
        if omitted > 0, var card = conversations[idx].sessionCard {
            card.historyTurnsOmitted += omitted
            conversations[idx].sessionCard = card
            markChanged(conversationId, .metadata)
        }
        return true
    }

    /// The same entries by role, shape and words: not by encoding, whose dictionary key order isn't stable.
    private static func sameEntries(_ a: ArraySlice<Content>, _ b: ArraySlice<Content>) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { x, y in
            x.role == y.role && x.parts.count == y.parts.count
                && x.parts.map(\.text) == y.parts.map(\.text)
                && x.parts.map { $0.functionCall?.name } == y.parts.map { $0.functionCall?.name }
                && x.parts.map { $0.functionResponse?.name } == y.parts.map { $0.functionResponse?.name }
        }
    }

    func appendContentsToHistory(for conversationId: UUID, contents: [Content]) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].history.append(contentsOf: contents)
            markChanged(conversationId, .historyAppended(from: conversations[idx].history.count - contents.count))
        }
    }
    
    /// The user turn each conversation last charged a round to, so the next round of it joins the
    /// same numbered turn. Transient; one entry per conversation that spent.
    @ObservationIgnored private var openUsageTurn: [UUID: UUID] = [:]

    /// `onPrimary`: the call ran on the primary's provider whatever the conversation's own model,
    /// as a guard call does (#689), so it is never priced at a routed subagent's rate (#705 review).
    /// `model`: the provider and model the call ran on, when the caller knows them; the call is then
    /// also charged to that model's bucket at its rate now (#1057). A call that names none lands in
    /// the totals only. `turn`: the user turn the round belongs to, one id per `processInput` (#1146).
    /// `route`: a profile's routed turn (#1429 slice 3). Its rounds are recorded under the route's own provider id and
    /// model, at the route's rate (`PriceBook.routedRate`), as a routed subagent's calls are priced, in place of `model`.
    func updateTokenUsage(for conversationId: UUID, usage: UsageMetadata, onPrimary: Bool = false,
                          model: (provider: String, model: String)? = nil, turn: UUID? = nil, route: DelegatedPricing? = nil,
                          chargesRun: Bool = true) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].tokenUsage.add(usage)
            // A built-in route is named by its family (`"Anthropic"`), as an unrouted turn is, so `CostWeights` and #1470's
            // spend cap weigh it as that provider; an endpoint by its own id, whose weights are honestly unknown.
            let model = route.map { pricing in
                (provider: LLMProvider.allCases.first { ProviderSlug.id(of: $0) == pricing.providerId }?.rawValue ?? pricing.providerId,
                 model: pricing.model)
            } ?? model
            if let model {
                let rate = route.map(priceBook.routedRate)
                    ?? priceBook.resolve(family: PriceFamily.of(providerName: model.provider, openAIBaseURL: openAIBaseURL()),
                                         model: model.model, side: .primary)
                var number: Int?
                if let turn {
                    // A user turn is numbered when its first round is charged (#1146).
                    if openUsageTurn[conversationId] != turn {
                        openUsageTurn[conversationId] = turn
                        conversations[idx].tokenUsage.turnCount += 1
                    }
                    number = conversations[idx].tokenUsage.turnCount
                }
                conversations[idx].tokenUsage.record(usage, provider: model.provider, model: model.model, rate: rate, turn: number)
            }
            markChanged(conversationId, .metadata)
        }
        // #1425 B: a delegate's spend during its root's counted loop turn counts toward that loop's cap, at its own model.
        // A routed subagent's rounds name none here, so they weigh at the primary's provider, never at unweighted output
        // (dev-1's #1470 review).
        let root = delegationRoot(of: conversationId)
        if root != conversationId, let counted = loopDelegatedSpend[root] {
            let spent = UsageComponents(prompt: usage.promptTokenCount ?? 0,
                                        output: max(usage.candidatesTokenCount ?? 0, (usage.totalTokenCount ?? 0) - (usage.promptTokenCount ?? 0)),
                                        cacheRead: usage.cacheReadTokens ?? 0, cacheWrite: usage.cacheWriteTokens ?? 0,
                                        cacheWrite1h: usage.cacheWrite1hTokens ?? 0)
            loopDelegatedSpend[root] = counted + CostWeights.weighted(spent, provider: model?.provider ?? ConfigManager.shared.primaryProvider,
                                                                     model: model?.model)
        }
        // A descendant of an active background run is also charged to that run (#313). Keyed by
        // the run, never by the descendant, so each token lands on exactly one run row.
        // Only into a registered run: a subagent orphaned by a drain can still link a child of
        // its own, under a root nothing will ever drain.
        guard chargesRun else { return }
        if let run = backgroundRunAncestor[conversationId], activeRuns[run] != nil, !onPrimary,
           let pricing = delegatedPricing[conversationId] {
            // #239 3b: a subagent on another model is priced at its own rate, per model, not at the
            // run's weights.
            addOtherModelSpend(usage, pricing: pricing, to: run)
        } else if let run = backgroundRunAncestor[conversationId], activeRuns[run] != nil {
            var delegated = backgroundRunDelegatedUsage[run] ?? TokenUsage()
            delegated.promptTokenCount += usage.promptTokenCount ?? 0
            delegated.candidatesTokenCount += usage.candidatesTokenCount ?? 0
            delegated.totalTokenCount += usage.totalTokenCount ?? 0
            if let read = usage.cacheReadTokens { delegated.cacheReadTokenCount = (delegated.cacheReadTokenCount ?? 0) + read }
            if let write = usage.cacheWriteTokens { delegated.cacheWriteTokenCount = (delegated.cacheWriteTokenCount ?? 0) + write }
            if let write1h = usage.cacheWrite1hTokens { delegated.cacheWrite1hTokenCount = (delegated.cacheWrite1hTokenCount ?? 0) + write1h }
            backgroundRunDelegatedUsage[run] = delegated
        }
    }
    
    /// `usage` on another model than the run's, charged to `run` at that model's rate (#239 3b). A call over the model's
    /// long-context threshold is summed apart and charged at that price (#1607).
    private func addOtherModelSpend(_ usage: UsageMetadata, pricing: DelegatedPricing, to run: UUID) {
        let long = priceBook.routedRate(pricing).rates.longContext.map { (usage.promptTokenCount ?? 0) > $0.above } ?? false
        let key = pricing.providerId + "|" + pricing.model + (long ? "|long" : "")
        var (_, spent, _) = backgroundRunOtherModels[run]?[key] ?? (pricing, UsageComponents(), long)
        spent.prompt += usage.promptTokenCount ?? 0
        spent.output += max(usage.candidatesTokenCount ?? 0, (usage.totalTokenCount ?? 0) - (usage.promptTokenCount ?? 0))
        spent.cacheRead += usage.cacheReadTokens ?? 0
        spent.cacheWrite += usage.cacheWriteTokens ?? 0
        backgroundRunOtherModels[run, default: [:]][key] = (pricing, spent, long)
    }

    /// #1667: a cloud guard call's tokens. One on the primary is charged as before, at the run's weights. One routed to
    /// a provider of its own (`pricing`) is priced at that provider's rate in the conversation's per-model cost and, in
    /// an active run, in the run's budget, as a routed subagent's rounds are. On the run's own conversation its tokens
    /// are also in the totals the budget weighs at the run's weights, so `runUsage` takes them back out there.
    func chargeGuardUsage(for conversationId: UUID, usage: UsageMetadata, pricing: DelegatedPricing?) {
        guard let pricing else {
            updateTokenUsage(for: conversationId, usage: usage, onPrimary: true)
            return
        }
        updateTokenUsage(for: conversationId, usage: usage, onPrimary: true, route: pricing, chargesRun: false)
        let run = backgroundRunAncestor[conversationId] ?? conversationId
        guard activeRuns[run] != nil else { return }
        addOtherModelSpend(usage, pricing: pricing, to: run)
        if run == conversationId { backgroundRunRoutedGuardOnRoot[run, default: TokenUsage()].add(usage) }
    }

    func clearGoal(for conversationId: UUID) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            // #191: captured before the contract is nilled below. Do not leave a stopped pause's
            // inputs behind to be mistaken for a completion report — but an ORDINARY completion
            // (the terminal gate's finishGatedGoal → clearGoal, with no pause open) must keep both
            // fields exactly as before, so the completion-report chip and `dismissCompletionReport`
            // still have something to show and dismiss. A restart is already covered without this:
            // `sanitizeLoaded`'s no-contract → clear rule drops them on load regardless (spec §9.1).
            let pausedOnUser = conversations[idx].goalContract.map {
                $0.checkpointStatus == .pausedForReview || $0.awaitingHumanJudgement
            } ?? false
            conversations[idx].activeGoal = nil
            conversations[idx].goalContract = nil
            conversations[idx].goalIterationCount = 0
            // The run's carried facts (#415); a later kickoff replaces them anyway.
            if let engine { Task { await engine.clearGoalRunFacts(for: conversationId) } }
            if pausedOnUser {
                conversations[idx].lastGoalEvaluation = nil
                conversations[idx].lastGoalCompletionReport = nil
            }
            markChanged(conversationId, .metadata)
        }
    }

    /// Records the optional per-criterion self-report from a `goal_complete` call.
    /// Must be called BEFORE `clearGoal` so the contract is still present for context.
    func recordCompletionSelfReport(for conversationId: UUID, statusJSON: JSONValue?) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].lastGoalCompletionReport = statusJSON
        markChanged(conversationId, .metadata)
    }

    /// Dismisses the completion self-report chip (the ✕). Independent of `clearGoal` so the
    /// report survives a goal_complete but the user can still put it away without starting a
    /// new goal.
    ///
    /// Refuses while the goal is awaiting judgement: `lastGoalEvaluation` is the ONLY thing the
    /// Accept/Reject buttons act on, and it is also what makes the chip render at all. Dropping it
    /// mid-pause leaves `awaitingHumanJudgement == true` with `activeGoal` set, no chip, no resume
    /// guard that wakes the loop, and no way back in — a goal reachable only through `/stop`. The
    /// guard lives here rather than only in the view so no future caller can re-open the hole; the
    /// chip also hides the ✕ in that state so it is never a visibly dead button.
    func dismissCompletionReport(for conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].goalContract?.awaitingHumanJudgement != true else { return }
        conversations[idx].lastGoalCompletionReport = nil
        conversations[idx].lastGoalEvaluation = nil
        markChanged(conversationId, .metadata)
    }

    /// Captures the locked contract's criteria as a fresh `.verifying` evaluation BEFORE the goal
    /// is cleared, so the async grader has a snapshot to grade against (spec §3.2). Returns the
    /// snapshot contract for the grader.
    @discardableResult
    func beginGoalEvaluation(for conversationId: UUID, contract: GoalContract) -> GoalContract {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return contract }
        let pending = GoalEvaluation(
            status: .verifying,
            criteria: contract.criteria.map {
                CriterionVerdict(criterionId: $0.id, criterionText: $0.text, kind: $0.kind,
                                 verdict: $0.kind == .humanJudged ? .humanPending : .cannotVerify,
                                 evidence: "", method: $0.kind == .executable ? .check : ($0.kind == .qualitative ? .judge : .human))
            },
            startedAt: Date(), completedAt: nil)
        conversations[idx].lastGoalEvaluation = pending
        markChanged(conversationId, .metadata)
        return contract
    }

    /// Writes a finished evaluation onto the originating conversation (marks it graded/failed).
    func recordEvaluation(for conversationId: UUID, _ evaluation: GoalEvaluation) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        conversations[idx].lastGoalEvaluation = evaluation
        // #883: the gate's grade and a checkpoint's both come through here. Only a real grade counts:
        // a failed or stopped one carries placeholder verdicts.
        if evaluation.status == .graded {
            for verdict in evaluation.criteria where verdict.verdict == .notMet { noteNotMet(verdict.criterionId, at: idx) }
        }
        markChanged(conversationId, .metadata)
    }

    /// Remembers that a criterion was found not met (#883); a criterion the contract does not have is not.
    private func noteNotMet(_ criterionId: UUID, at idx: Int) {
        guard var c = conversations[idx].goalContract, c.criteria.contains(where: { $0.id == criterionId }),
              !c.everNotMet.contains(criterionId) else { return }
        c.everNotMet.append(criterionId)
        conversations[idx].goalContract = c
    }

    /// The learnings note this conversation's goal would leave if it passed its gate now (#883), read
    /// while the contract is still there: `clearGoal` nils it.
    func goalLearningsNote(for conversationId: UUID, outcome: GateOutcome) -> String? {
        guard let conv = conversations.first(where: { $0.id == conversationId }), let contract = conv.goalContract else { return nil }
        return GoalLearnings.note(contract: contract, final: conv.lastGoalEvaluation, outcome: outcome)
    }

    /// The gate refused completion: bump the attempt count and leave everything else alone. The
    /// goal stays active on purpose, so the existing auto-reprompt carries the agent back to work —
    /// that is the entire retry loop (spec §6).
    func recordGateRefusal(for conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var c = conversations[idx].goalContract else { return }
        c.gateAttempts += 1
        conversations[idx].goalContract = c
        markChanged(conversationId, .metadata)
    }

    /// Record the agent's `n/a — <reason>` waiver for one criterion. Returns false when the waiver
    /// is not allowed: no locked contract, no failed grade yet (the agent must try before declaring
    /// something inapplicable), an unknown criterion, or a blank reason — the stated reason is the
    /// entire point, since it is what the user sees.
    @discardableResult
    func waiveCriterion(for conversationId: UUID, criterionId: UUID, reason: String) -> Bool {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var c = conversations[idx].goalContract,
              c.gateAttempts > 0,
              c.criteria.contains(where: { $0.id == criterionId })
        else { return false }
        c.waivers[criterionId] = trimmed
        conversations[idx].goalContract = c
        markChanged(conversationId, .metadata)
        return true
    }

    /// Stamp the gate's verdict onto the recorded evaluation before the goal is cleared.
    /// `clearGoal` nils `goalContract`, so the waiver map has to be copied here or it disappears
    /// exactly when the completion report needs it (spec §5.1).
    func finishGatedGoal(for conversationId: UUID, outcome: GateOutcome, waivers: [UUID: String]) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var eval = conversations[idx].lastGoalEvaluation else { return }
        eval.gateOutcome = outcome
        eval.waivers = waivers
        conversations[idx].lastGoalEvaluation = eval
        markChanged(conversationId, .metadata)
    }

    /// Record the user's verdict on one `humanJudged` criterion (spec §6).
    ///
    /// Returns false when the judgement does not apply: the goal is not awaiting judgement (a
    /// stale click after `/stop` or completion), the criterion is unknown, or it is not actually
    /// `human_pending` — a second click must not flip a verdict already given.
    ///
    /// `method` stays `.human`, so the row can render "met — your judgement" and never be mistaken
    /// for grader-verified evidence.
    @discardableResult
    func recordHumanJudgement(for conversationId: UUID, criterionId: UUID, accepted: Bool) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].goalContract?.awaitingHumanJudgement == true,
              var eval = conversations[idx].lastGoalEvaluation,
              let vIdx = eval.criteria.firstIndex(where: {
                  $0.criterionId == criterionId && $0.verdict == .humanPending
              })
        else { return false }

        eval.criteria[vIdx].verdict = accepted ? .met : .notMet
        eval.criteria[vIdx].method = .human
        conversations[idx].lastGoalEvaluation = eval
        if !accepted { noteNotMet(criterionId, at: idx) }   // #883
        // D3: also record it on the contract. `lastGoalEvaluation` is transient — the next
        // `beginGoalEvaluation` overwrites it, and `sanitizeLoaded` clears it on load except while a
        // pause is open on the user (#191) — so a checkpoint re-grade, or a restart once the pause
        // has actually closed, would otherwise reset this criterion to `human_pending` and ask the
        // user for a verdict they already gave (spec §5.1). The judgement must live on the contract
        // for exactly the cases `lastGoalEvaluation` does not cover.
        var contract = conversations[idx].goalContract
        contract?.judgements[criterionId] = accepted
        conversations[idx].goalContract = contract
        markChanged(conversationId, .metadata)
        resolveJudgementIfComplete(for: conversationId)
        return true
    }

    /// Once nothing is `human_pending`, act on what the user decided (spec §7).
    ///
    /// The grader is deliberately NOT re-run: its verdicts are already in hand, and a second run
    /// would spend minutes re-deriving them AND overwrite the user's judgement with a fresh
    /// `human_pending`.
    private func resolveJudgementIfComplete(for conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].goalContract?.awaitingHumanJudgement == true,
              let eval = conversations[idx].lastGoalEvaluation,
              !eval.criteria.contains(where: { $0.verdict == .humanPending })
        else { return }

        conversations[idx].goalContract?.awaitingHumanJudgement = false

        // A CHECKPOINT judgement pause is not terminal. Everything below this point finishes or
        // rejects a whole goal: the accept path calls `finishGatedGoal` and `clearGoal`, which
        // nils the contract. Reaching it from a mid-ladder pause would end the user's goal because
        // they answered a question about one milestone. The human is already here and the
        // checkpoint chip's Approve/Send-back controls are the next step, so judging is all that
        // resolves here — approving the milestone stays a separate decision.
        //
        // Reachable since #191: `performCheckpoint` opens a judgement pause when the graded
        // evaluation carries a `.humanPending` row, and this branch is its resolution — judge, stay
        // `.pausedForReview`, and leave Approve/Send-back as the next decision.
        if conversations[idx].goalContract?.checkpointStatus == .pausedForReview {
            markChanged(conversationId, .metadata)
            return
        }

        // What the USER rejected — not every `not_met` on the evaluation. A `not_met` the agent
        // waived is excluded from `blockingCriteria`, which is precisely why the pause could fire
        // with one still sitting in `eval.criteria`; counting it here would resume the agent and
        // tell it "you did not meet this, in the user's judgement" about a verdict the user never
        // gave, then pause again on the next `goal_complete` — looping a full grader run per turn
        // until the iteration cap soft-stopped the goal. A third predicate, deliberately not
        // `blockingCriteria` and not `pendingJudgement`: it asks who decided, not what blocks.
        let rejected = eval.criteria.filter { $0.verdict == .notMet && $0.method == .human }

        if rejected.isEmpty {
            // Everything the user was asked about passed, and nothing else was blocking when we
            // paused — so the gate is satisfied.
            let waivers = conversations[idx].goalContract?.waivers ?? [:]
            // Captured before `clearGoal` nils the contract it lives on.
            let summary = conversations[idx].goalContract?.pendingCompletionSummary ?? ""
            let learnings = goalLearningsNote(for: conversationId, outcome: .passed)   // #883, before the contract goes
            finishGatedGoal(for: conversationId, outcome: .passed, waivers: waivers)
            clearGoal(for: conversationId)
            if let learnings, let engine { Task { await engine.writeGoalLearnings(learnings, conversationId: conversationId) } }
            appendMessage(role: .system, content: "Goal complete — your judgement resolved the last criteria.",
                          to: conversationId)
            // Spec §7: the goal "completes exactly as D1 completes it". The `goal_complete` handler
            // returned at the pause, before it could push the summary or run the skill-check
            // reflection, so both happen here instead.
            if !summary.isEmpty {
                appendMessage(role: .agent, content: summary, to: conversationId)
            }
            runThinkingTask(conversationId: conversationId) { [self] in
                await engine.processInput(IrisEngine.goalCompletionSkillCheck, source: "System",
                                          conversationId: conversationId)
            }
        } else {
            // A rejection is something the agent CAN act on. Hand it back with the reasons named.
            // Save here: the flag flip above must land WITH the verdict `recordHumanJudgement`
            // already saved. Skipping this and waiting on `resumeGoalLoop`'s eventual reply would
            // leave a crash/quit window where the disk has the verdict but still says
            // `awaitingHumanJudgement == true` with no human_pending criterion left — a goal no
            // resume guard will wake and no button will render for. That is the exact trapped-goal
            // failure this gate exists to prevent.
            let names = rejected.map { "- \($0.criterionText)" }.joined(separator: "\n")
            // Consume the rejection. `judgements` is durable, so leaving it in place would
            // reconcile the criterion to `.notMet` at every later grade, keep it in
            // `blockingCriteria`, and refuse the gate on every remaining attempt — burning the
            // whole retry cap (a full grader run each time) on a verdict only the user can lift
            // and the agent can never earn. The rework being triggered here is what spends it; the
            // user is asked again once the work has actually changed. Acceptances still persist.
            for v in rejected { conversations[idx].goalContract?.judgements[v.criterionId] = nil }
            // Reset the iteration budget as the checkpoint resumes do: the agent is being sent
            // back to work on something new, and a rejection that lands late in a long run would
            // otherwise soft-stop after a single turn.
            conversations[idx].goalIterationCount = 0
            markChanged(conversationId, .metadata)
            resumeGoalLoop(for: conversationId, framing: .judgementRejection,
                           steer: "You did not meet these, in the user's judgement:\n\(names)")
        }
    }

    /// Park the goal until the user judges its `humanJudged` criteria (spec §4). Deliberately does
    /// NOT touch `gateAttempts`: the agent cannot satisfy these by working, so spending a retry on
    /// them would burn the cap on an outcome it provably cannot change.
    ///
    /// `summary` is the `goal_complete` summary the handler was carrying when it paused. It is
    /// parked on the contract so an accept can push it, since the handler returns here and never
    /// reaches its own push (spec §7).
    func beginJudgementPause(for conversationId: UUID, summary: String = "") {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var c = conversations[idx].goalContract else { return }
        // Opened inside a checkpoint pause, the user has owed a decision since that pause.
        if !c.isPaused { c.waitingSince = decisionClock() }
        c.awaitingHumanJudgement = true
        c.pendingCompletionSummary = summary
        conversations[idx].goalContract = c
        markChanged(conversationId, .metadata)
    }

    /// Stores a draft contract on the conversation without locking or touching `activeGoal`.
    /// Called by the `propose_goal_contract` tool handler so the user can review before approval.
    func setDraftContract(for conversationId: UUID, _ draft: GoalContract) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        // Never replace a locked contract with a fresh draft — locked criteria change ONLY
        // through amend_goal_contract (with a rationale). A stray propose_goal_contract during
        // a running goal is ignored.
        if conversations[idx].goalContract?.isLocked == true { return }
        // Starting a new goal clears any prior completion report and evaluation so they don't linger.
        conversations[idx].lastGoalCompletionReport = nil
        conversations[idx].lastGoalEvaluation = nil
        var stamped = draft
        stamped.waitingSince = decisionClock()
        conversations[idx].goalContract = stamped
        markChanged(conversationId, .metadata)
    }

    /// Locks a drafted contract onto the conversation and mirrors its objective into `activeGoal`
    /// so the existing loop gate (activeGoal != nil) and #16's machinery keep working unchanged.
    func setGoalContract(for conversationId: UUID, _ contract: GoalContract) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        var locked = contract.normalizedLadder()
        locked.lock()
        conversations[idx].goalContract = locked
        conversations[idx].activeGoal = locked.objective
        conversations[idx].goalIterationCount = 0
        markChanged(conversationId, .metadata)
    }

    /// The panel's Approve: the human's click (#334). Binds the goal's workspace first, so the
    /// kickoff turn already runs there (#68), then records the checks on screen as approved for
    /// that directory — the one the grader will run them in — and locks.
    func approveGoalContract(for conversationId: UUID, _ draft: GoalContract, paths: IrisPaths = .default) {
        guard conversations.contains(where: { $0.id == conversationId }) else { return }
        // #190: a goal and a loop never run in one conversation at once.
        if let refusal = goalRefusalForLoop(conversationId) {
            appendMessage(role: .system, content: refusal, to: conversationId)
            return
        }
        bindGoalWorkspace(for: conversationId, contract: draft, paths: paths)
        // The directory the grader will run in, by the grader's own rule.
        let workspace = GoalEvaluator.gradingDirectory(
            conversations.first(where: { $0.id == conversationId })?.workspacePath)
        setGoalContract(for: conversationId, draft.humanApproved(workspace: workspace))
    }

    /// The only sanctioned edit path for a LOCKED contract. Returns false if rejected
    /// (blank rationale) or no contract. `action` is "add" | "remove" | "update".
    @discardableResult
    func amendGoalContract(for conversationId: UUID, action: String, criterionText: String,
                           kind: String, check: String?, rationale: String) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var contract = conversations[idx].goalContract else { return false }
        let ck = CriterionKind(rawValue: kind) ?? .qualitative
        let ok = contract.applyCriteriaEdit(rationale: rationale) { criteria in
            switch action {
            case "remove": criteria.removeAll { $0.text == criterionText }
            case "update":
                if let i = criteria.firstIndex(where: { $0.text == criterionText }) {
                    criteria[i].kind = ck; criteria[i].check = ck == .executable ? check : nil
                }
            default: // "add"
                criteria.append(Criterion(text: criterionText, kind: ck, check: ck == .executable ? check : nil))
            }
        }
        if ok {
            conversations[idx].goalContract = contract
            markChanged(conversationId, .metadata)
        }
        return ok
    }

    /// Marks the goal as paused at a checkpoint. Leaves `activeGoal` set so the loop gate is intact;
    /// the engine's auto-reprompt reads `checkpointStatus` and stays quiet (spec §6, §10).
    func setCheckpointPaused(for conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              var c = conversations[idx].goalContract else { return }
        if c.checkpointStatus != .pausedForReview { c.waitingSince = decisionClock() }
        c.checkpointStatus = .pausedForReview
        conversations[idx].goalContract = c
        markChanged(conversationId, .metadata)
    }

    /// Appends one entry to the conversation's checkpoint history. All three resolutions are
    /// recorded, so slice F inherits a complete ladder record rather than only the skipped
    /// checkpoints. Caller must already hold a valid index. It marks the history changed (#205),
    /// which is the one change that writes its column.
    ///
    /// A nil evaluation is stored as nil. `lastGoalEvaluation` is persisted while a pause is open on
    /// the user (#191, `sanitizeLoaded`), so the entry still carries the grade after a relaunch;
    /// fabricating a `.failed` one for the rare case it is genuinely absent would put a grader
    /// verdict nobody produced into the audit trail.
    private func recordCheckpointOutcome(at idx: Int, _ resolution: CheckpointOutcome.Resolution,
                                         evaluation: GoalEvaluation?) {
        guard let c = conversations[idx].goalContract, c.hasLadder,
              c.currentMilestone < c.milestones.count else { return }
        conversations[idx].checkpointHistory.append(CheckpointOutcome(
            milestoneIndex: c.currentMilestone,
            milestoneTitle: c.milestones[c.currentMilestone].title,
            evaluation: evaluation,
            resolution: resolution,
            contractId: c.id))
        // The one write of the column (#205); the callers' own `.metadata` doesn't touch it.
        markChanged(conversations[idx].id, .checkpointHistory)
    }

    /// Slice D3 — the grader passed this checkpoint cleanly, so advance without stopping the human.
    ///
    /// Deliberately NOT `advanceCheckpoint`: that one ends in `resumeGoalLoop`, which is right for
    /// a human clicking "Approve & continue" after the turn has ended and wrong here. This runs
    /// inside a live `reach_checkpoint` tool call, so re-arming the reprompt would start a second
    /// loop alongside the turn in flight. The agent is carried forward by the ordinary
    /// auto-reprompt: the engine ends the turn when the batch contained `reach_checkpoint`, and
    /// the reprompt fires because this leaves `checkpointStatus == .running`.
    ///
    /// `decidedAt` is the milestone the caller graded and decided on, and a mismatch is a no-op.
    /// A turn's tool calls run concurrently (AGENTS.md invariant 3), so two `reach_checkpoint`
    /// calls in one batch can both read milestone 0, both grade it clean, and both advance —
    /// landing on 2 with milestone 1 never worked, never graded, and nobody stopped. It also
    /// closes the stale-read window between `performCheckpoint`'s contract re-read and this write.
    ///
    /// Returns whether it actually advanced, so the losing call can stay silent: its transcript
    /// message and tool result are both built from the pre-grade snapshot, and announcing them
    /// after a refused advance printed two byte-identical "auto-advanced" notices for one
    /// checkpoint while the audit trail recorded one.
    @discardableResult
    func autoAdvanceCheckpoint(for conversationId: UUID, decidedAt milestoneIndex: Int,
                               evaluation: GoalEvaluation?) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              let existing = conversations[idx].goalContract, existing.hasLadder,
              existing.currentMilestone == milestoneIndex else { return false }
        recordCheckpointOutcome(at: idx, .autoAdvanced, evaluation: evaluation)
        guard var c = conversations[idx].goalContract else { return false }
        c.currentMilestone = min(c.currentMilestone + 1, c.milestones.count - 1)
        c.checkpointStatus = .running
        conversations[idx].goalContract = c
        conversations[idx].goalIterationCount = 0
        markChanged(conversationId, .metadata)
        return true
    }

    /// Human approved the checkpoint: advance to the next milestone and resume the loop.
    func advanceCheckpoint(for conversationId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }),
              conversations[idx].goalContract?.hasLadder == true else { return }
        recordCheckpointOutcome(at: idx, .humanApproved,
                                evaluation: conversations[idx].lastGoalEvaluation)
        guard var c = conversations[idx].goalContract else { return }
        c.currentMilestone = min(c.currentMilestone + 1, c.milestones.count - 1)
        c.checkpointStatus = .running
        // Clearing `checkpointStatus` alone would flip the discriminator `resolveJudgementIfComplete`
        // reads without ending the judgement pause, so a later Accept/Reject would take the TERMINAL
        // branch and complete + clear the whole goal at milestone 2 of 5. Reachable since #191
        // (`performCheckpoint` opens a checkpoint judgement pause), so this clear is load-bearing,
        // not defensive; pinned by `testAdvanceCheckpointClearsJudgementFlag`.
        c.awaitingHumanJudgement = false
        conversations[idx].goalContract = c
        conversations[idx].goalIterationCount = 0
        markChanged(conversationId, .metadata)
        resumeGoalLoop(for: conversationId, steer: nil)
    }

    /// Human sent the agent back to keep working the current milestone (no advance).
    func holdCheckpoint(for conversationId: UUID, feedback: String?) {
        guard let idx = conversations.firstIndex(where: { $0.id == conversationId }) else { return }
        recordCheckpointOutcome(at: idx, .humanSentBack,
                                evaluation: conversations[idx].lastGoalEvaluation)
        guard var c = conversations[idx].goalContract else { return }
        // Consume the rejections this send-back is the rework for, exactly as the terminal gate's
        // rejection branch does (spec §6.1). `judgements` is durable, so a `false` left in place
        // reconciles the criterion to `.notMet` at every later grade, blocks `canAutoAdvance` for
        // the rest of the ladder, and refuses the terminal gate on a verdict the agent can never
        // earn. Send-back IS the rework trigger at a checkpoint, the way resume is at the terminal
        // gate; the user is asked again once the work has actually changed. Acceptances persist.
        // Guarded on `hasLadder` to match `recordCheckpointOutcome` above: `currentMilestoneCriteria()`
        // falls back to ALL criteria on a ladder-less contract, so without this guard a send-back
        // on a plain (non-laddered) goal would clear every rejection in the contract, not just the
        // one this rework is for.
        if c.hasLadder {
            for id in c.currentMilestoneCriteria().map(\.id) where c.judgements[id] == false {
                c.judgements[id] = nil
            }
        }
        c.checkpointStatus = .running
        // Same reason as `advanceCheckpoint`: leaving the flag set while the checkpoint goes back to
        // `.running` turns a later judgement into a terminal goal completion mid-ladder.
        c.awaitingHumanJudgement = false
        conversations[idx].goalContract = c
        conversations[idx].goalIterationCount = 0
        markChanged(conversationId, .metadata)
        resumeGoalLoop(for: conversationId, steer: feedback)
    }

    /// Why the loop is being re-armed. The two callers are not the same event, and the checkpoint
    /// wording is wrong for the other one: a terminal judgement rejection is not feedback "at this
    /// checkpoint", and the goal it lands on often has no ladder at all.
    enum GoalResumeFraming {
        case checkpoint
        case judgementRejection

        /// How to introduce the human's note.
        var steerHeading: String {
            switch self {
            case .checkpoint:         return "Human feedback at this checkpoint"
            case .judgementRejection: return "The user judged your completion"
            }
        }

        /// What to tell the agent to do next.
        var closingLine: String {
            switch self {
            case .checkpoint:
                return "Continue toward the current checkpoint. What is your next step?"
            case .judgementRejection:
                return "Address that and call `goal_complete` again once it holds. What is your next step?"
            }
        }
    }

    /// Re-arms the goal loop by sending a fresh oracle reprompt — after a checkpoint resume, or
    /// after the user rejected a human-judged criterion at the terminal gate.
    private func resumeGoalLoop(for conversationId: UUID, framing: GoalResumeFraming = .checkpoint,
                                steer: String?) {
        guard let conv = conversations.first(where: { $0.id == conversationId }),
              let contract = conv.goalContract else { return }
        let steerLine = (steer?.isEmpty == false) ? "\n\n\(framing.steerHeading): \(steer!)" : ""
        let reprompt = "\(contract.oracleText())\(steerLine)\n\n\(framing.closingLine)"
        runThinkingTask(conversationId: conversationId) { [self] in
            let goalFacts: IrisEngine.GoalFacts = (steer?.isEmpty == false) ? .steer(steer!) : .carry
            await engine.processInput(reprompt, source: "System", conversationId: conversationId, goalFacts: goalFacts)
        }
    }

    /// Sends the goal-loop kickoff message for a conversation whose contract is already locked.
    /// Called by `GoalContractPanel` after the user approves the draft.
    func sendGoalKickoff(for conversationId: UUID) {
        guard let conv = conversations.first(where: { $0.id == conversationId }),
              let contract = conv.goalContract else { return }
        let objective = contract.objective
        let kickoff = "GOAL MODE ACTIVATED. Your goal is: \(objective). You must continually use tools to achieve this goal. If you need to stop and think or plan, use the `reflect` tool or just output text. When the goal is COMPLETELY FINISHED, use the `goal_complete` tool."
        runThinkingTask(conversationId: conversationId) { [self] in
            await engine.processInput(kickoff, source: "System", conversationId: conversationId,
                                      goalFacts: .start(objective: objective))
        }
    }

    func setGoal(for conversationId: UUID, goal: String) {
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].activeGoal = goal
            conversations[idx].goalIterationCount = 0
            markChanged(conversationId, .metadata)
        }
    }
    
    /// What an Always Allow click saves (#1137): the rules proposed when the ask was raised, the
    /// person's narrowed text for each prefix rule, or the exact command. Validated again in
    /// `resolveApproval` (`ToolApprovalRequest.alwaysAllowRules(for:)`), never trusted from the dialog.
    enum AlwaysAllowChoice: Equatable, Sendable {
        case proposed
        case edited([String])
        case exactCommand
    }

    enum ApprovalResolution {
        case approve
        case deny
        case alwaysAllowGlobal
        case alwaysAllowProject
        /// #1136: approve, and save a "reads under this folder" rule (`ToolApprovalRequest.directoryRule`)
        /// in the global allowlist. Offered for a `read_file` only.
        case alwaysAllowDirectory
        /// #812: approve, and let this outbound tool run without asking for the rest of the
        /// conversation. Offered only on the tainted-send card.
        case allowInConversation
        /// #1397 part 2: approve, and skip the on-device check for the card's `guardBypass` scope until Iris
        /// restarts. Offered only on that card.
        case bypassGuardUntilRestart
    }
    
    /// `args` is what the model sent for this call, carried only so a background denial can record
    /// the whole call rather than its name (spec §6); nothing on the approval path reads it.
    /// `humanOnly` (5b §0.5 fix, #187): skips the deterministic allowlist and goes straight to the
    /// user prompt, checked before it. The allowlist is a standing "yes" from some earlier,
    /// different call — exactly the kind of stand-in-for-a-human answer a tool meant to always ask
    /// should never get to use. (`#336` separately fixed Vibecop's disabled state to mean "no
    /// verdict" rather than an outright `APPROVE`, so an ordinary, non-`humanOnly` call with
    /// Vibecop off now reaches the same user prompt too — `humanOnly`'s remaining job is the
    /// allowlist, which Vibecop's state never touched either way.) Checked after the background
    /// fail-closed block (unattended stays fail-closed, not promoted to a prompt nobody is there to
    /// answer) and after `autoApproveTools` (set only by `ScenarioRunner` for a headless or scenario
    /// run, never by a person — there is no human in that run to ask, so a human-only gate cannot be
    /// a stronger claim than the switch already means).
    /// Which layer approved a call, or nil when it is not to run (#612, and #599's data). Only
    /// `.vibecopRestricted` changes how the call runs; every other source runs it as usual.
    /// Each carries why, for the call's pill (#599, `ToolApproval`).
    enum ApprovalSource: Equatable, Sendable {
        /// The person approved it in the dialog; `asked` is why it asked them (#1897), nil for an ask raised elsewhere.
        case person(_ asked: ApprovalAskReason?)
        /// #1099: `/yolo on` is active for this session.
        case yolo
        /// `vibecop` is the verdict `vibecopUnderAutoApprove` asked for and did not use.
        case autoApprove(vibecop: String?)
        case allowlist(AllowMatch)
        /// A job run's grant: the granted mount a file tool is inside, or nil for a command it
        /// runs because it is sandboxed.
        case grant(mount: String?)
        case graderCheck(GraderApproval)
        /// A Vibecop APPROVE that runs the call as usual: in the VM, or a file read.
        case vibecop(reason: String)
        /// A Vibecop APPROVE of a host read: it runs only as `ReadOnlyCommand` judged it,
        /// `zsh -f` with this `PATH` and nothing else from the environment.
        case vibecopRestricted(path: [String], reason: String)
        /// #1534: the fleet judge's APPROVE of a loop role's call in its own workspace. A host command runs as judged:
        /// `zsh -f`, this `PATH`, and an allowlisted environment, with `workspace` (a real path) for the S4 sandbox.
        case fleetJudge(path: [String], workspace: String, reason: String)
    }

    /// What a grader's pre-approval was for: a check the person approved, or a read inside the
    /// workspace they approved it in.
    enum GraderApproval: String, Equatable, Sendable { case check, read }

    /// `requestApprovalSource`, for callers that only need yes or no.
    func requestApproval(toolName: String, details: String, args: [String: JSONValue] = [:],
                         workspace: String? = nil,
                         conversationId: UUID? = nil, origin: String = "Main agent",
                         inSandbox: Bool = false, callerRole: VibecopCallerRole = .agent,
                         allowedCommands: [String] = [], vibecopEnabled: Bool? = nil,
                         grantedMount: ContainerMount? = nil, humanOnly: Bool = false,
                         graderReadWalked: Bool = false, isOwner: Bool) async -> Bool {
        await requestApprovalSource(toolName: toolName, details: details, args: args, workspace: workspace,
                                    conversationId: conversationId, origin: origin, inSandbox: inSandbox,
                                    callerRole: callerRole, allowedCommands: allowedCommands,
                                    vibecopEnabled: vibecopEnabled, grantedMount: grantedMount,
                                    humanOnly: humanOnly, graderReadWalked: graderReadWalked, isOwner: isOwner) != nil
    }

    func requestApprovalSource(toolName: String, details: String, args: [String: JSONValue] = [:],
                         workspace: String? = nil,
                         conversationId: UUID? = nil, origin: String = "Main agent",
                         inSandbox: Bool = false, callerRole: VibecopCallerRole = .agent,
                         allowedCommands: [String] = [], vibecopEnabled: Bool? = nil,
                         grantedMount: ContainerMount? = nil, humanOnly: Bool = false,
                         graderReadWalked: Bool = false, offersAlwaysAllow: Bool = true,
                         offersConversationAllow: Bool = false,
                         beforeToolFired: Bool = false,
                         isOwner: Bool) async -> ApprovalSource? {
        let decide = {
            await self.decideApprovalSource(toolName: toolName, details: details, args: args, workspace: workspace,
                                            conversationId: conversationId, origin: origin, inSandbox: inSandbox,
                                            callerRole: callerRole, allowedCommands: allowedCommands,
                                            vibecopEnabled: vibecopEnabled, grantedMount: grantedMount, humanOnly: humanOnly,
                                            graderReadWalked: graderReadWalked, offersAlwaysAllow: offersAlwaysAllow,
                                            offersConversationAllow: offersConversationAllow,
                                            beforeToolFired: beforeToolFired, isOwner: isOwner)
        }
        // #1425 step 0: a call in a looping, user-facing conversation is recorded in logs/loop-approvals.jsonl. #1897: every
        // call in a conversation whose root is user-facing is recorded in logs/approvals.jsonl. Nothing reads either.
        guard let id = conversationId, let c = conversations.first(where: { $0.id == id }), !c.isBackground else { return await decide() }
        let root = delegationRoot(of: id)
        let logged = conversations.first { $0.id == root }?.isUserFacing == true
        guard logged || c.loop != nil else { return await decide() }
        let tainted = c.hasUntrustedToolOutput
        let probe = LoopApprovalProbe()
        let outer = LoopApprovalProbe.current
        let source = await ApprovalRecord.$recording.withValue(true) {
            await LoopApprovalProbe.$current.withValue(probe) { await decide() }
        }
        if let loop = c.loop {
            // The caller's probe reads the judge's class too: a quiet refusal's result says why (#1582).
            if let judge = probe.judge { outer?.noteJudge(judge) }
            recordLoopApproval(c, loop: loop, toolName: toolName, details: details, args: args, isOwner: isOwner, tainted: tainted,
                               source: source, probe: probe)
        } else if let outer {
            // Before #1897 no probe stood between these calls and the caller's, which saw every note.
            probe.forward(to: outer)
        }
        if logged { recordApproval(conversationId: id, root: root, toolName: toolName, details: details, args: args,
                                   isOwner: isOwner, source: source, probe: probe, vibecop: vibecopEnabled) }
        return source
    }

    /// #1897: one line of `logs/approvals.jsonl` for a gated call in a user-facing conversation or its delegate.
    func recordApproval(conversationId id: UUID, root: UUID, toolName: String, details: String, args: [String: JSONValue],
                        isOwner: Bool, source: ApprovalSource?, probe: LoopApprovalProbe, vibecop: Bool? = nil,
                        layer: String? = nil) {
        let reason = probe.askReason
        let cancelled = Task.isCancelled
        approvalSink(ApprovalRecord(
            at: Date(), conversationId: root, delegateId: id == root ? nil : id, tool: toolName,
            shape: LoopApprovalRecord.shape(tool: toolName, details: details, action: args["action"]?.stringValue),
            layer: layer ?? ApprovalRecord.layer(source, probe: probe, cancelled: cancelled),
            outcome: layer != nil ? .approved : ApprovalRecord.outcome(source, probe: probe, cancelled: cancelled),
            reason: reason?.gate.rawValue, yoloGap: reason?.yoloGap?.rawValue, yolo: isYoloRequested(id),
            vibecop: vibecop ?? vibecopEnabledOverride ?? ConfigManager.shared.enableVibecop, ownerTurn: isOwner,
            role: conversations.first { $0.id == root }?.role, judge: probe.judge, waitSeconds: probe.waitSeconds))
    }

    /// #1897: an ask raised outside the ladder (a gate script, a library read, Vibecop refine's write), recorded by
    /// `enqueueUserApproval` itself; the ladder's own asks are `requestApprovalSource`'s.
    private func recordDirectAsk(toolName: String, details: String, conversationId: UUID?, approved: Bool, probe: LoopApprovalProbe) {
        guard let id = conversationId, let c = conversations.first(where: { $0.id == id }), !c.isBackground else { return }
        let root = delegationRoot(of: id)
        guard conversations.first(where: { $0.id == root })?.isUserFacing == true else { return }
        recordApproval(conversationId: id, root: root, toolName: toolName, details: details, args: [:], isOwner: isOwnerAttended(id),
                       source: approved ? .person(probe.askReason) : nil, probe: probe)
    }

    /// #1930: an outbound call "Allow in This Conversation" (or a job's exemption) let run without reaching the ladder.
    func recordOutboundExemption(toolName: String, details: String, args: [String: JSONValue], conversationId id: UUID,
                                 isOwner: Bool) {
        guard let c = conversations.first(where: { $0.id == id }), !c.isBackground else { return }
        let root = delegationRoot(of: id)
        guard conversations.first(where: { $0.id == root })?.isUserFacing == true else { return }
        recordApproval(conversationId: id, root: root, toolName: toolName, details: details, args: args, isOwner: isOwner,
                       source: nil, probe: LoopApprovalProbe(), layer: "exemption")
    }

    /// One line of `logs/loop-approvals.jsonl` for a gated call in a looping conversation: the ladder's, and (#1534) the
    /// vcs path's, which decides outside the ladder.
    func recordLoopApproval(_ c: Conversation, loop: ConversationLoop, toolName: String, details: String,
                            args: [String: JSONValue], isOwner: Bool, tainted: Bool, source: ApprovalSource?,
                            probe: LoopApprovalProbe) {
        loopApprovalSink(LoopApprovalRecord(
            at: Date(), conversationId: c.id, loopId: loop.id, tick: LoopApprovalProbe.inLoopTick, ownerTurn: isOwner,
            tool: toolName, shape: LoopApprovalRecord.shape(tool: toolName, details: details, action: args["action"]?.stringValue),
            tainted: tainted, layer: LoopApprovalRecord.layer(source, asked: probe.asked, held: probe.held), asked: probe.asked,
            waitSeconds: probe.waitSeconds, approved: source != nil, judge: probe.judge, role: c.role))
    }

    /// #1534: the vcs path's record (it decides outside `requestApprovalSource`), for a looping, user-facing conversation.
    func recordLoopVCSCall(conversationId: UUID?, details: String, args: [String: JSONValue], isOwner: Bool,
                           source: ApprovalSource?, probe: LoopApprovalProbe) {
        guard let id = conversationId, let c = conversations.first(where: { $0.id == id }), !c.isBackground else { return }
        if let loop = c.loop {
            recordLoopApproval(c, loop: loop, toolName: VCSTool.name, details: details, args: args, isOwner: isOwner,
                               tainted: c.hasUntrustedToolOutput, source: source, probe: probe)
        }
        let root = delegationRoot(of: id)
        if conversations.first(where: { $0.id == root })?.isUserFacing == true {
            recordApproval(conversationId: id, root: root, toolName: VCSTool.name, details: details, args: args, isOwner: isOwner,
                           source: source, probe: probe)
        }
    }

    /// #1425 step 0: where each `loopApprovalRecord` goes; a test hands its own.
    @ObservationIgnored var loopApprovalSink: @MainActor (LoopApprovalRecord) -> Void = { LoopApprovalProbe.appendToLog($0) }
    @ObservationIgnored var loopTickSink: @MainActor (LoopTickRecord) -> Void = { LoopApprovalProbe.appendToLog($0) }
    /// #1897: where each `ApprovalRecord` goes; a test hands its own.
    @ObservationIgnored var approvalSink: @MainActor (ApprovalRecord) -> Void = { LoopApprovalProbe.appendToLog($0, file: "approvals") }

    /// #1425 step 0: records what a loop tick spent, from the conversation's counters before it (`before`) and now.
    func recordLoopTick(conversationId: UUID, loopId: UUID, before: TokenUsage?, seconds: Double) {
        guard let c = conversations.first(where: { $0.id == conversationId }), !c.isBackground else { return }
        let spent = LoopTickRecord.spent(from: before ?? TokenUsage(), to: c.tokenUsage)
        loopTickSink(LoopTickRecord(at: Date(), conversationId: conversationId, loopId: loopId, seconds: seconds,
                                    inputTokens: spent.input, outputTokens: spent.output, cacheReadTokens: spent.read,
                                    cacheWrite5mTokens: spent.write5m, cacheWrite1hTokens: spent.write1h))
    }

    /// #1425 B: one counted turn in a looping conversation: its loop, the usage it started from, and the spend its
    /// delegates add meanwhile (`loopDelegatedSpend`).
    struct LoopSpendTurn: Sendable {
        let conversationId: UUID
        let loopId: UUID
        let before: TokenUsage
    }

    /// Delegated spend charged to a looping conversation during its counted turn, by that conversation (#1425 B): a
    /// subagent's or grader's own conversation keeps its usage, and is unlinked when it ends, so it's added here as it's
    /// spent. Transient.
    @ObservationIgnored private(set) var loopDelegatedSpend: [UUID: Int] = [:]

    /// Starts counting a turn toward its loop's spend cap: a turn the person didn't type (not "UI"), in a user-facing
    /// conversation with a loop that isn't an alarm. Nil for every other turn, a delegate's own included.
    func beginLoopSpendTurn(_ id: UUID, source: String) -> LoopSpendTurn? {
        guard source != "UI", delegationParent(of: id) == nil,
              let c = conversations.first(where: { $0.id == id }), !c.isBackground, !c.isSubagent,
              let loop = c.loop, !loop.isAlarm else { return nil }
        loopDelegatedSpend[id] = 0
        return LoopSpendTurn(conversationId: id, loopId: loop.id, before: c.tokenUsage)
    }

    /// Ends a counted turn: its own weighted spend plus its delegates', toward the loop's day, and the one warning when
    /// that passes the cap. A delegate still spending after the turn ends isn't counted.
    func endLoopSpendTurn(_ turn: LoopSpendTurn) {
        let delegated = loopDelegatedSpend.removeValue(forKey: turn.conversationId) ?? 0
        guard let c = conversations.first(where: { $0.id == turn.conversationId }) else { return }
        let own = LoopTickRecord.weightedSpent(from: turn.before, to: c.tokenUsage)
        if noteLoopSpend(own + delegated, in: turn.conversationId, loopId: turn.loopId) {
            loopCapWarningSink(turn.conversationId, turn.loopId)
        }
    }

    /// #1425 B: one Inbox item saying the loop passed its daily cap. It's still running: the item offers keeping on
    /// for today, or doubling the cap, and only that answer changes the cap (`applyLoopCapAnswer`).
    func raiseLoopCapItem(in id: UUID, loopId: UUID, now: Date = Date()) {
        guard let c = conversations.first(where: { $0.id == id }), let loop = c.loop, loop.id == loopId else { return }
        let spent = ConversationLoop.describe(tokens: loop.spentToday), cap = ConversationLoop.describe(tokens: loop.dailyCap)
        let raised = ConversationLoop.describe(tokens: LoopSpendCap.raised(loop.dailyCap))
        let chain = inboxOwnerChain(for: id)
        do {
            let item = InboxItem(id: try store.inbox.newItemId(), threadId: try store.inbox.newThreadId(ownerChain: chain),
                                 ownerChain: chain, emitter: id, emitterLabel: Self.inboxEmitterLabel(for: c),
                                 title: "A loop passed its daily cap: \(spent) of \(cap)",
                                 situation: LoopSpendCap.situation(loop: c.title, cadence: loop.cadence, prompt: loop.prompt,
                                                                   spent: spent, cap: cap, raised: raised),
                                 options: [InboxOption(id: LoopSpendCap.keepGoingOption, label: "Keep going today", pros: [], cons: []),
                                           InboxOption(id: LoopSpendCap.raiseOption, label: "Raise its cap to \(raised) a day", pros: [], cons: [])],
                                 responseMode: .optionsAndFreeform, routeBack: [], notify: [],
                                 deadline: nil, vetoDefaultOptionId: nil, emitterTainted: c.hasUntrustedToolOutput,
                                 state: .open, createdAt: now, lastActivityAt: now, answer: nil)
            guard case .success(let created) = try store.inbox.createItem(item, question: item.situation) else { return }
            try store.inbox.bindLoopCap(itemId: created.id, conversationId: id, loopId: loopId, cap: loop.dailyCap)
            bumpInboxRevision()
        } catch {
            print("[Inbox] couldn't raise a loop's spend-cap warning: \(error)")
        }
    }

    /// #1425 B: Brian's answer to a spend-cap warning, the only thing besides his typed `/loop cap` that changes a cap.
    /// Any answer spends it; "raise" doubles the cap it warned at, for the loop it warned about, if that loop still runs.
    func applyLoopCapAnswer(itemId: String, choice: String?, now: Date = Date()) {
        guard let bound = (try? store.inbox.loopCap(itemId: itemId)) ?? nil, !bound.answered,
              (try? store.inbox.claimLoopCapAnswer(itemId: itemId, at: now)) == true,
              let loop = conversations.first(where: { $0.id == bound.conversationId })?.loop, loop.id == bound.loopId else { return }
        if choice == LoopSpendCap.raiseOption {
            let raised = max(loop.dailyCap, LoopSpendCap.raised(bound.cap))
            setLoopDailyCap(raised, in: bound.conversationId, now: now)
            appendMessage(role: .system, content: "Daily spend cap raised to \(ConversationLoop.describe(tokens: raised)) (your Inbox answer).", to: bound.conversationId)
        } else if choice == LoopSpendCap.keepGoingOption {
            appendMessage(role: .system, content: "Keeping going today past the daily spend cap (your Inbox answer). It warns again tomorrow if it passes it.", to: bound.conversationId)
        }
    }

    /// #1425 B: where a loop's over-the-cap warning goes, the Inbox; a test hands its own.
    @ObservationIgnored lazy var loopCapWarningSink: @MainActor (UUID, UUID) -> Void = { [weak self] id, loopId in
        self?.raiseLoopCapItem(in: id, loopId: loopId)
    }

    private func decideApprovalSource(toolName: String, details: String, args: [String: JSONValue],
                                      workspace: String?, conversationId: UUID?, origin: String,
                                      inSandbox: Bool, callerRole: VibecopCallerRole,
                                      allowedCommands: [String], vibecopEnabled: Bool?,
                                      grantedMount: ContainerMount?, humanOnly: Bool,
                                      graderReadWalked: Bool, offersAlwaysAllow: Bool,
                                      offersConversationAllow: Bool, beforeToolFired: Bool,
                                      isOwner: Bool) async -> ApprovalSource? {
        // #1066: a guest's session is invisible to the person, so a dialog for it would be
        // unattributable. Nothing in its two-tool floor needs an approval; if the floor ever grows,
        // this keeps the answer no, with no UI and no recorded blocked call.
        if let id = conversationId, conversations.first(where: { $0.id == id })?.isGuest == true {
            return nil
        }
        // No pre-granted-approval branch here, deliberately (#187 R21, 2026-09-21): a call a
        // person clicked "Approve and run" on is dispatched by `IrisEngine.executeApprovedCall`,
        // which runs the tool through the hook layer directly and never enters this function. The
        // one-shot lives in the ledger (`approvedAt`), and the R10/R13/R20 checks that stand in
        // for this gate live in `JobRunner.runApproved` and `executeApprovedCall`. Anything that
        // does reach here from a background conversation fails closed below, including a second
        // ask made from inside an approved call's own conversation.
        //
        // Fail closed for background (unattended) conversations, before every other path —
        // including `autoApproveTools` — since nobody is watching to see the approval dialog and a
        // gated tool must never run unattended (#187). The deterministic allowlist still applies
        // (a call it already permits never needed a human, so it runs) — except to a granted run's
        // two file tools, which the grant alone decides (#282 §0.13, below); everything else is
        // denied and recorded for Task 6's ledger, without ever consulting Vibecop or a human.
        // #617: a write to a workspace's `.iris/` is a person's alone, whatever else would approve it.
        let irisWrite = permissions.writesWorkspaceIris(toolName: toolName, details: details, workspace: workspace,
                                                        inSandbox: inSandbox)
        // #867: and a write into a `.git` (hooks, the config git runs programs from), granted or not.
        // Unattended only: an attended turn keeps its approval flow.
        let gitWrite = permissions.writesGitDir(toolName: toolName, details: details, workspace: workspace)
        // #974 Task 9b (F6 / Invariant 6): and a host command that writes an access-policy store.
        let policyStoreWrite = permissions.writesPolicyStore(toolName: toolName, details: details, workspace: workspace,
                                                             inSandbox: inSandbox)
        // #1435 slice 3 (F5): a host command that reaches a code host or a credential is a person's alone. (Other git
        // config that runs programs, `core.hooksPath` and the like, keeps `HostRunFiles`' YOLO-off ladder.)
        // #1896: the owner's own plain sessions get `gh`'s list. Not a session with a role, or one delegated from it:
        // `vcs` is its path, with its own branch and ready rules (#1435 F4), which a host `gh` would step around
        // (dev-2's review).
        let codeHostCommand = toolName == "run_command" && !inSandbox
            && (HostVCSCommands.needsPerson(details, ownerAllowlist: isOwner && !inRoleSession(conversationId))
                // #1896: attended, outside text doesn't change a listed `gh` (Brian: "gh posts never ask (even after untrusted
                // content)"). Unattended (a job or a loop's tick), one that posts after outside text is the person's, as #812's
                // outbound gate holds it: a job refuses it, a tick holds it for the person.
                || (HostVCSCommands.ghPosts(details)
                    && (UnattendedLoop.turn || conversationId.flatMap { id in conversations.first { $0.id == id } }?.isBackground == true)
                    && (conversationId.map(readUntrustedThroughDelegation) ?? true)))
        let policyWrite = policyStoreWrite || codeHostCommand
        // #931 B2b: a peer's task asks nobody and takes no rule, YOLO, Vibecop or allowlist: the judge decides first,
        // and whatever it doesn't approve waits in the Inbox for the person, except a call its provider refused to read
        // as unsafe, which is refused (#1582).
        if let id = conversationId, conversations.first(where: { $0.id == id })?.a2aPeer != nil {
            return await a2aApprovalSource(toolName: toolName, details: details, args: args, workspace: workspace,
                                           inSandbox: inSandbox, conversationId: id,
                                           personOnly: irisWrite || gitWrite || policyWrite || humanOnly)
        }
        if let id = conversationId, let conversation = conversations.first(where: { $0.id == id }), conversation.isBackground {
            // A call that only a person may approve has nobody to ask here, and the allowlist
            // below must not stand in for them (#599). Its one caller refuses unattended
            // conversations before it asks; this keeps the ladder right without relying on that.
            if irisWrite || gitWrite || policyWrite || humanOnly {
                recordBackgroundDenial(call: BlockedCall(toolName: toolName, args: args, cwd: workspace, reason: .approval, hooksFired: beforeToolFired), in: id)
                return nil
            }
            // R10 first and on its own (#282 §3): a write into a protected directory is refused
            // before any grant is consulted, whatever a stored grant happens to say. The path is
            // resolved against the run's directory; `isProtectedWrite` judges it by real path (§0.9).
            let resolvedPath = ToolExecutor.resolvePath(details, cwd: workspace)
            if permissions.isProtectedWrite(toolName: toolName, path: resolvedPath) {
                recordBackgroundDenial(call: BlockedCall(toolName: toolName, args: args, cwd: workspace, reason: .approval, hooksFired: beforeToolFired), in: id)
                return nil
            }
            // §0.4, §0.5: inside the grant, no human is needed. A `run_command` reaching here has
            // already passed the R20 check in the dispatcher, so "yes" is a sandboxed yes.
            //
            // §0.13, one decision: in a granted run the two file tools are the grant's alone. The
            // dispatcher decided the covering mount before this call, and they are judged by that
            // decision — never re-derived here, and never widened by the allowlist, because the
            // executor has no Foundation branch for a granted run. A nil decision falls straight
            // to the record below, which names the nearest granted directory for these two tools
            // only: a command is not placed against directories, so its denial keeps the plain notice.
            let grant = conversation.sandboxGrant
            let isGrantedFileTool = grant != nil && (toolName == "write_file" || toolName == "read_file")
            if isGrantedFileTool {
                if let grantedMount { return .grant(mount: grantedMount.source) }
            } else if let grant, grant.allows(toolName: toolName, details: details, cwd: workspace, sandboxed: inSandbox) {
                // `inSandbox` is `resolveUseSandbox`'s answer for this call (IrisEngine's dispatcher):
                // the conversation's resolution for a `run_command` — the parameter §0.4 asks for.
                return .grant(mount: nil)   // the file tools are the branch above: this is a sandboxed command
            }
            if !isGrantedFileTool,
               let match = permissions.match(toolName: toolName, details: details, workspace: workspace, isBackground: true,
                                             isOwner: isOwner) {
                return .allowlist(match)
            }
            recordBackgroundDenial(call: BlockedCall(toolName: toolName, args: args, cwd: workspace, reason: .approval,
                                                     grantNearest: isGrantedFileTool ? grant?.nearest(to: details, cwd: workspace) : nil,
                                                     hooksFired: beforeToolFired),
                                   in: id)
            return nil
        }
        // Headless drivers auto-approve so a scenario run never blocks on a human or a local model.
        if autoApproveTools {
            var verdict: String?
            if vibecopUnderAutoApprove,
               let decision = await consultVibecop(toolName: toolName, details: details, workspace: workspace, inSandbox: inSandbox,
                                                   callerRole: callerRole, allowedCommands: allowedCommands, vibecopEnabled: vibecopEnabled) {
                verdict = "\(decision.decision): \(decision.reason)"
            }
            return .autoApprove(vibecop: verdict)
        }
        // #1115: a `humanOnly` call Brian reserved for himself (job creation, the gate-script
        // escalation), a write to a workspace's `.iris/` (`irisWrite`, #617), and a host command
        // that writes an access-policy store (`policyWrite`, #974 Task 9b F6) are critical
        // approvals a standing session convenience like YOLO must never bypass -- checked before
        // YOLO, not after. The one exception is `offersConversationAllow`, which is only ever set
        // for the #812 tainted-outbound-send gate: that gate is itself a per-conversation,
        // non-durable attended-session check (never global, never standing), exactly the kind of
        // thing YOLO already exists to skip for the session -- so it keeps its pre-existing YOLO
        // escape (below) rather than being folded into Brian's own reserved approvals.
        let yoloMayBypass = humanOnly && offersConversationAllow
        // #1425: an unattended loop's turn asks nobody: what would need the person is recorded, not run.
        let loopUnattended = UnattendedLoop.turn
        // #1897: which hard line asked, for the dialog and the pill. The order only picks the words.
        let hardLine: ApprovalAskReason.Gate = irisWrite ? .workspaceIrisWrite : policyStoreWrite ? .irisOwnStoreWrite
            : codeHostCommand ? .codeHostCommand : IrisEngine.jobCreationTools.contains(toolName) ? .jobCreation
            : offersConversationAllow ? (toolName == DelegateExternalTool.name ? .externalDelegate : .outsideSend) : .reservedForYou
        if irisWrite || policyWrite || (humanOnly && !yoloMayBypass) {
            let reason = ApprovalAskReason(gate: hardLine, yoloOn: isYoloMode(conversationId) && isOwner)
            if loopUnattended { recordUnattendedLoopDenial(toolName: toolName, details: details, args: args, workspace: workspace,
                                                           conversationId: conversationId, personOnly: true, askReason: reason); return nil }
            return await enqueueUserApproval(toolName: toolName, details: details, workspace: workspace,
                                             conversationId: conversationId, origin: origin, humanOnly: true,
                                             offersConversationAllow: offersConversationAllow, askReason: reason) ? .person(reason) : nil
        }
        // #1099: YOLO mode approves every other attended call (including a tainted outbound send,
        // which may reach here per the exception above) in this session and its delegates,
        // skipping the allowlist, Vibecop, and the user prompt -- never irisWrite or a
        // Brian-reserved humanOnly call (#1115). Nor, by Brian's ruling on #1115, a write that grants
        // permission (`config/`, `plugins/`, `exchange/`, `profiles/`, any `.git`), which outlives
        // `/yolo off`: it takes the ladder below as it would with YOLO off. Nor a non-owner turn's call.
        let resolvedTarget = ToolExecutor.resolvePath(details, cwd: workspace)
        // #1316: nor a write that plants something a Mac program runs later (a git hook or config, a
        // shell startup file, `.ssh/`, a launch agent), by file or by host command (`HostRunFiles`).
        let plantsRunFile = toolName == "write_file"
            ? HostRunFiles.isRunFile(resolvedTarget) || HostRunFiles.isRunFile(IrisPaths.realPath(resolvedTarget))
            : toolName == "run_command" && HostRunFiles.commandWrites(details)
        let grantsPermission = gitWrite || plantsRunFile
            || permissions.isProtectedWrite(toolName: toolName, path: resolvedTarget)
        if !loopUnattended, isYoloMode(conversationId), isOwner, !grantsPermission {
            return .yolo
        }
        // #1897: /yolo is on but didn't cover this call, which goes on down the ladder; the ask below says why.
        // Read from whether /yolo was switched on, not `isYoloMode`, which a guest's turn or a peer's message turns off unsaid.
        let guestTurn = conversationId.map { isGuestOriginTurn($0) || isGuestOriginTurn(delegationRoot(of: $0)) } ?? false
        let peerMessaged = conversationId.map { id in
            [id, delegationRoot(of: id)].contains { root in conversations.first { $0.id == root }?.hasPeerInput == true }
        } ?? false
        let yoloGap: ApprovalAskReason.YoloGap? = loopUnattended || !isYoloRequested(conversationId) ? nil
            : guestTurn || !isOwner ? .notYourTurn : peerMessaged ? .peerMessaged
            : gitWrite ? .gitDir : plantsRunFile ? .runFile : .irisSettings
        // #907 (planner): on an unattended loop's tick, a write into a git dir, or one that could become one, is the
        // person's alone, before any rule: an exact rule for `x.git/config` would otherwise run it unasked.
        if gitWrite, loopUnattended {
            recordUnattendedLoopDenial(toolName: toolName, details: details, args: args, workspace: workspace,
                                       conversationId: conversationId, personOnly: true, reason: UnattendedLoop.gitDirReason)
            return nil
        }
        // #1534: a fleet role's call in its own workspace, decided by the judge in place of a click, before any rule. A
        // hard line, a stuck Deny or no judge leaves it to the ladder below, as before.
        if loopUnattended, isOwner {
            switch await fleetJudgeOutcome(toolName: toolName, details: details, args: args, workspace: workspace,
                                           inSandbox: inSandbox, conversationId: conversationId, isOwner: isOwner) {
            case .notJudged: break
            case .approved(let source): return source
            case .held, .refused: return nil
            }
        }
        // `humanOnly`: straight to the prompt, bypassing the allowlist below (a standing "yes"
        // from some earlier, different call). Vibecop needs no bypass of its own any more --
        // `#336` made its disabled state "no verdict" rather than an outright APPROVE, so it
        // already falls through to this same prompt for an ordinary call too. Reached here only
        // for the tainted-outbound-send exception above, with YOLO off -- `policyWrite` is not
        // reachable here: it is folded into the pre-YOLO check above (#1115/#1221), so a
        // policy-store write never even reaches the YOLO check.
        if humanOnly || irisWrite {
            let reason = ApprovalAskReason(gate: hardLine, yoloGap: yoloGap)
            if loopUnattended { recordUnattendedLoopDenial(toolName: toolName, details: details, args: args, workspace: workspace,
                                                           conversationId: conversationId, personOnly: true, askReason: reason); return nil }
            return await enqueueUserApproval(toolName: toolName, details: details, workspace: workspace,
                                             conversationId: conversationId, origin: origin, humanOnly: true,
                                             offersConversationAllow: offersConversationAllow, askReason: reason) ? .person(reason) : nil
        }
        // Fast path: deterministic permissions.
        let guestOrigin = conversationId.map { isGuestOriginTurn($0) || isGuestOriginTurn(delegationRoot(of: $0)) } ?? false
        // #1088 S4 (F2 (a), Brian): a guest-steered command in the role's own worktree, in the sandbox with nothing else
        // mounted and the network off, is judged like the role's own turn: its saved rules, Vibecop's APPROVE and the
        // role's guidance all count. Anywhere else a guest's turn asks, as #1141/#1151 made it.
        let guestMiss = guestOrigin ? guestSandboxCommandMiss(toolName: toolName, inSandbox: inSandbox, workspace: workspace,
                                                              conversationId: conversationId, isOwner: isOwner) : nil
        let guestAsks = guestOrigin && guestMiss != nil
        // #1425 fork 2: on an unattended loop's turn, Always-allow prefixes and directory rules count only while the
        // conversation hasn't read outside text; once it has, only exact rules do, as for a job run.
        // A delegate counts as tainted when it or the turn's root conversation has read outside text.
        let chain = conversationId.map { id in [id, delegationRoot(of: id)].map { cid in conversations.first { $0.id == cid } } } ?? [nil]
        let exactRulesOnly = loopUnattended && chain.contains { $0?.hasUntrustedToolOutput ?? true }
        // #1420 (Brian): a turn whose only outside reading was another fleet role's work on a collaborators-only
        // repository still uses its saved build and test prefixes, and nothing else.
        let fleetCodeOnly = chain.allSatisfy { c in c.map { !$0.hasUntrustedToolOutput || $0.taintIsFleetCodeOnly } ?? false }
        if let match = permissions.match(toolName: toolName, details: details, workspace: workspace, isBackground: exactRulesOnly,
                                         isGuestOrigin: guestAsks, isOwner: isOwner,
                                         backgroundPrefixes: exactRulesOnly && fleetCodeOnly ? IrisEngine.fleetBuildPrefixes : []) {
            return .allowlist(match)
        }
        // Deterministic too, and only for the grader, never the agent or subagents: exactly a check
        // the human approved when locking this contract, run where they approved it (#334), and a
        // read inside that workspace (#336). Never a write, and never any other command.
        if callerRole == .evaluator, let id = conversationId,
           let contract = conversations.first(where: { $0.id == id })?.goalContract {
            if toolName == "run_command", contract.isHumanApprovedCheck(details, workingDirectory: workspace) {
                return .graderCheck(.check)
            }
            // `graderReadWalked` is the dispatcher's word that the executor walks this read from
            // the approved root (#339). It decided that on the model's spelling, which `details`
            // no longer carries once resolved (#256): a `..` or an outside link resolved into the
            // workspace must still ask, and must never be opened by path on this pre-approval.
            if toolName == "read_file", graderReadWalked,
               contract.isHumanApprovedRead(ToolExecutor.resolvePath(details, cwd: workspace)) {
                return .graderCheck(.read)
            }
        }

        // #1897: what the ask below says, set as Vibecop's verdict is weighed. Fixed text only: never Vibecop's own words.
        // The same switch `consultVibecop` reads first: off says so; on with no verdict failed or timed out (Iris's review).
        let vibecopOn = vibecopEnabled ?? vibecopEnabledOverride ?? ConfigManager.shared.enableVibecop
        var askGate: ApprovalAskReason.Gate = guestAsks ? .guestTurn : vibecopOn ? .noVerdict : .vibecopOff
        if let decision = await consultVibecop(toolName: toolName, details: details, workspace: workspace, inSandbox: inSandbox,
                                               callerRole: callerRole, allowedCommands: allowedCommands, vibecopEnabled: vibecopEnabled,
                                               profileGuidance: agentProfileVibecopGuidance(for: conversationId, guestOrigin: guestAsks),
                                               conversationGuidance: vibecopGuidance(for: conversationId, guestOrigin: guestAsks)) {
            askGate = guestAsks ? .guestTurn : decision.decision != "APPROVE" ? .vibecopUnsure
                : toolName == "run_command" && commandDenied(in: conversationId) ? .vibecopApprovedAfterDeny : .vibecopApprovalNotEnough
            // On the host, an APPROVE stands in for the person only on a read (#600), and not at all
            // for a command once the person has denied one in this conversation.
            // #1151: and never on a guest-origin turn: Vibecop may still DENY there, but a read-only
            // call is not harmless (cat takes any path), so a guest-steered one asks the person. #1088 S4: except a
            // command `guestSandboxCommandJudged` keeps to the role's worktree in the sandbox.
            if decision.decision == "APPROVE", !guestAsks, !(toolName == "run_command" && commandDenied(in: conversationId)) {
                // #974 Task 8 (C5): `read_file`'s APPROVE-stands-in-for-the-person carve-out does
                // not extend to a non-owner binding. dev-2/planner review: the caller's own
                // resolved binding is the source of truth, not a persisted `accessProfileId` read
                // here — `== nil` would read
                // as "owner" for every Principal, not only `.main` (BindingResolver's on-load
                // semantics apply the "absent means owner" rule to `.main` alone).
                switch ReadOnlyCommand.vibecopGate(toolName: toolName, details: details, inSandbox: inSandbox,
                                                   homeWritable: homeWritable(conversationId, workspace: workspace),
                                                   outsideInput: outsideInputAsks(conversationId, isOwner: isOwner),
                                                   isOwner: isOwner, cwd: workspace, workspace: workspace,
                                                   lookup: hostLookup(boxed: conversationId.map(runsInRoleBox) ?? false)) {
                case .run: return .vibecop(reason: decision.reason)
                case .runRestricted(let path):
                    // #616: a damaged record may have lost a root, so a silent restricted read can't
                    // be vouched for; the person is asked until it's repaired.
                    if writableRootsDamaged() { askGate = .writableRootsDamaged; break }
                    // #607: a git read needs a git with `--attr-source` (2.40+), asked once per binary.
                    if GitRead.argv(details) != nil {
                        guard let git = GitRead.executable(on: path), await GitRead.versionSupported(executable: git) else {
                            askGate = .gitTooOld; break
                        }
                    }
                    return .vibecopRestricted(path: path, reason: decision.reason)
                case .ask: break
                }
            }
            if decision.decision == "DENY" { LoopApprovalProbe.current?.noteVibecopDenied(); return nil }
            // ESCALATE → fall through to the user prompt.
        }
        // nil — Vibecop off, failed or timed out — decides nothing: the user prompt does (#334).

        let reason = ApprovalAskReason(gate: askGate, yoloGap: yoloGap)
        if loopUnattended { recordUnattendedLoopDenial(toolName: toolName, details: details, args: args, workspace: workspace,
                                                       conversationId: conversationId, personOnly: false, askReason: reason); return nil }
        let approved = await enqueueUserApproval(toolName: toolName, details: details, workspace: workspace,
                                         conversationId: conversationId, origin: origin,
                                         offersAlwaysAllow: offersAlwaysAllow,
                                         guestAskNote: guestMiss.map { miss in
                                             OwnerCardText([miss.cardNote, guestSandboxFix(miss, workspace: workspace, conversationId: conversationId,
                                                                             isOwner: isOwner)].compactMap { $0 }.joined(separator: " "))
                                         }, askReason: reason)
        guard approved else { return nil }
        if toolName == "run_command", !inSandbox, isOwner {
            recordGitReadBaseline(details: details, cwd: workspace, boxed: conversationId.map(runsInRoleBox) ?? false)
        }
        return .person(reason)
    }

    /// The owner approved a host git read (planner's ruling (a)): what it runs on becomes the baseline a later read there is
    /// checked against (`GitReadBaselines`), so it can run without asking until that repository's git dir changes. Only
    /// here, on the person's own yes: never from a silent run, a rule or /yolo. Only a repository the silent path could
    /// ever take: `.git` paths, outside the role box's own folders for a read outside it, with no live container on it.
    func recordGitReadBaseline(details: String, cwd: String?, boxed: Bool) {
        guard GitRead.argv(details) != nil,
              let repo = GitRead.repository(from: IrisEngine.expandTilde(cwd ?? FileManager.default.currentDirectoryPath)),
              GitRead.isDotGit(repo.gitDir), GitRead.isDotGit(repo.commonDir) else { return }
        let lookup = hostLookup(boxed: boxed)
        let levels = [repo.gitDir, repo.commonDir, repo.workTree].compactMap { $0 }
        guard !levels.contains(where: { GitRead.within($0, lookup.unsafeRoots) || GitRead.within($0, lookup.liveMounts) }) else { return }
        (lookup.gitBaselines ?? gitReadBaselines).record(repo)
    }

    /// #1425: the calls an unattended loop's turns couldn't run, once each, per conversation and for the loop's life
    /// (`UnattendedLoop`); slice A2 offers them in the Inbox. Transient, like `pendingApprovals`.
    @ObservationIgnored var unattendedLoopDenials: [UUID: (loopId: UUID, calls: [BlockedCall])] = [:]

    /// Records a call an unattended loop's turn may not run, and notes it in the transcript the first time.
    /// `reason` replaces the item's stock reason, for a call held by a gate that isn't the approval ladder (#1520).
    func recordUnattendedLoopDenial(toolName: String, details: String, args: [String: JSONValue], workspace: String?,
                                    conversationId: UUID?, personOnly: Bool = false, reason: String? = nil,
                                    askReason: ApprovalAskReason? = nil) {
        LoopApprovalProbe.current?.noteHeld()
        LoopApprovalProbe.current?.noteAskReason(askReason)
        // A delegate's call is held on the loop of the conversation it works for, where the person sees it.
        guard let child = conversationId else { return }
        let id = delegationRoot(of: child)
        guard let loop = conversations.first(where: { $0.id == id })?.loop else { return }
        var entry = unattendedLoopDenials[id].flatMap { $0.loopId == loop.id ? $0 : nil } ?? (loopId: loop.id, calls: [])
        let call = BlockedCall(toolName: toolName, args: args, cwd: workspace, reason: .approval)
        guard !entry.calls.contains(where: { $0.toolName == call.toolName && $0.args == call.args && $0.cwd == call.cwd }) else { return }
        entry.calls.append(call)
        unattendedLoopDenials[id] = entry
        appendMessage(role: .system, content: UnattendedLoop.notice(tool: toolName, details: details), to: id)
        raiseLoopApprovalItem(call: call, details: details, in: id, personOnly: personOnly, reason: reason)
    }

    // MARK: #1534 the fleet judge

    enum FleetJudgeOutcome: Equatable {
        /// Not the judge's: the ladder decides, as before.
        case notJudged
        case approved(ApprovalSource)
        /// Held for the person, with the judge's reason; recorded already.
        case held
        /// #1582: refused with nothing waiting and judging not stopped: the judge's provider refused to read it as unsafe.
        case refused
    }

    /// Tests inject a judge (or none) here; production builds the live one from the settings at each call.
    @ObservationIgnored var fleetJudgeFactory: (ConfigManager) -> Result<FleetJudge.Live, FleetJudge.OffReason> = { FleetJudge.live(config: $0) }
    /// The settings the judge reads (the toggle, the provider and its credentials). Tests inject their own (Invariant 7).
    @ObservationIgnored var fleetJudgeConfig: () -> ConfigManager = { .shared }
    /// The conversations already told the judge is off, once each per launch.
    @ObservationIgnored private var fleetJudgeOffNoticed: Set<UUID> = []

    /// The judge's decision on one call of an unattended loop: only for a role-holding conversation's own call (not a
    /// delegate's), in its workspace, past every hard line (`judgeHardLine`), with no Deny stuck on it, and with a judge
    /// that qualifies. Its APPROVE runs the call as judged; anything else holds it for the person with the judge's reason,
    /// and a DENY stops judging in that conversation until the person clears it. A call the judge's provider refused to
    /// read as unsafe is `.refused` instead (#1582): not run, no Inbox item, and judging goes on.
    func fleetJudgeOutcome(toolName: String, details: String, args: [String: JSONValue], workspace: String?, inSandbox: Bool,
                           conversationId: UUID?, heldDetails: String? = nil, personOnly: Bool = false,
                           isOwner: Bool, target: FleetJudgeTarget? = nil) async -> FleetJudgeOutcome {
        let config = fleetJudgeConfig()
        guard config.judgeFleetLoops, isOwner, let id = conversationId, delegationRoot(of: id) == id,
              let c = conversations.first(where: { $0.id == id }), let role = c.role, !c.isBackground, !c.fleetJudgeDenied,
              let workspace, permissions.judgeHardLine(toolName: toolName, details: details, workspace: workspace,
                                                       inSandbox: inSandbox) == nil else { return .notJudged }
        let judge: FleetJudge.Live
        switch fleetJudgeFactory(config) {
        case .success(let live): judge = live
        case .failure(let why):
            if fleetJudgeOffNoticed.insert(id).inserted { appendMessage(role: .system, content: why.notice, to: id) }
            return .notJudged
        }
        let root = IrisPaths.realPath(workspace)
        var path: [String] = []
        if toolName == "run_command" {
            // The person's PATH less home, the workspace and every sandbox-writable root, as a restricted read gets (#612).
            guard let judged = ReadOnlyCommand.restrictedPath(program: "true", cwd: workspace, lookup: hostLookup()) else { return .notJudged }
            path = judged
        }
        let facts = FleetJudgeFacts(role: role, issue: nil, outsideKinds: Self.fleetJudgeKinds(c).union(FleetJudge.batchKinds),
                                    target: target)
        let content = toolName == "write_file" ? args["content"]?.stringValue : nil
        let (verdict, outcome) = await FleetJudge.decideTraced(toolName: toolName, details: details, writeContent: content,
                                                               path: toolName == "write_file" ? details : nil, workspace: root,
                                                               facts: facts, engine: judge.engine,
                                                               timeoutSeconds: FleetJudge.timeoutSeconds)
        LoopApprovalProbe.current?.noteJudge(FleetJudge.judgeClass(verdict, outcome))
        // #1582 (planner): refused quietly, like a call outside the grant: no item, and later calls are still judged.
        if outcome == .safetyRefused { return .refused }
        switch verdict {
        case .approve(let reason):
            return .approved(.fleetJudge(path: path, workspace: root, reason: reason))
        case .deny(let reason):
            markFleetJudgeDenied(id)
            recordUnattendedLoopDenial(toolName: toolName, details: heldDetails ?? details, args: args, workspace: workspace, conversationId: id,
                                       personOnly: personOnly,
                                       reason: "The fleet judge refused it: \(reason) Nothing more in this conversation is judged until you clear it.")
            return .held
        case .hold(let reason):
            recordUnattendedLoopDenial(toolName: toolName, details: heldDetails ?? details, args: args, workspace: workspace, conversationId: id,
                                       personOnly: personOnly, reason: "The fleet judge left it to you: \(reason)")
            return .held
        }
    }

    // MARK: #931 B2b a peer's task

    enum A2AJudgeOutcome: Equatable {
        case approved(ApprovalSource)
        /// Waiting in the Inbox for the person; recorded already.
        case held
        /// The call doesn't run, and nothing waits: no qualified judge, a call outside the grant, or one the judge's
        /// provider refused to read as unsafe (#1582).
        case refused
    }

    /// The decision on one call of a peer's task. A call only a person may approve (Iris's settings, a workspace's
    /// `.iris`, a git dir, a policy store, a protected or run-later file) is refused.
    func a2aApprovalSource(toolName: String, details: String, args: [String: JSONValue], workspace: String?,
                           inSandbox: Bool, conversationId id: UUID, personOnly: Bool) async -> ApprovalSource? {
        let resolved = ToolExecutor.resolvePath(details, cwd: workspace)
        let plantsRunFile = toolName == "write_file"
            && (HostRunFiles.isRunFile(resolved) || HostRunFiles.isRunFile(IrisPaths.realPath(resolved)))
        // Refused, never raised: the profile is the owner's standing grant (planner). Dispatch refuses these first with
        // the profile's name; this keeps the ladder right without relying on that.
        if personOnly || plantsRunFile || permissions.isProtectedWrite(toolName: toolName, path: resolved) { return nil }
        switch await a2aJudgeOutcome(toolName: toolName, details: details, args: args, workspace: workspace,
                                     inSandbox: inSandbox, conversationId: id) {
        case .approved(let source): return source
        case .held, .refused: return nil
        }
    }

    /// The fleet judge on a peer task's call, whatever `judgeFleetLoops` says (Brian's F3): mandatory here, not opt-in. Its
    /// APPROVE runs the call; its DENY or HOLD waits for the person, and a DENY sends every later call there too. A call
    /// the judge's provider refused to read as unsafe is refused instead, with nothing waiting and later calls still
    /// judged (#1582). With no qualified judge, the call is refused: a peer's call never runs unjudged.
    func a2aJudgeOutcome(toolName: String, details: String, args: [String: JSONValue], workspace: String?, inSandbox: Bool,
                         conversationId id: UUID) async -> A2AJudgeOutcome {
        guard let c = conversations.first(where: { $0.id == id }), let peer = c.a2aPeer else { return .refused }
        let roots = a2aRoots[id] ?? []
        let judgedRoot = workspace.flatMap { Self.a2aJudgedRoot(toolName: toolName, details: details, cwd: $0, roots: roots,
                                                                 permissions: permissions) }
        // Outside the grant, or a write only the person may make: refused, not raised (planner).
        guard let judgedRoot else { return .refused }
        guard !c.fleetJudgeDenied else {
            holdA2ACall(toolName: toolName, details: details, args: args, workspace: workspace, in: id, reason: Self.a2aDeniedReason)
            return .held
        }
        let judge: FleetJudge.Live
        switch fleetJudgeFactory(fleetJudgeConfig()) {
        case .success(let live): judge = live
        case .failure(let why):
            if fleetJudgeOffNoticed.insert(id).inserted { appendMessage(role: .system, content: why.notice, to: id) }
            return .refused
        }
        var facts = Self.a2aJudgeFacts(c, peer: peer)
        facts.outsideKinds.formUnion(FleetJudge.batchKinds)
        let content = toolName == "write_file" ? args["content"]?.stringValue : nil
        let (verdict, outcome) = await FleetJudge.decideTraced(toolName: toolName, details: details, writeContent: content,
                                                               path: toolName == "write_file" ? details : nil,
                                                               workspace: judgedRoot, facts: facts,
                                                               engine: judge.engine, timeoutSeconds: FleetJudge.timeoutSeconds,
                                                               instructions: FleetJudge.peerInstructions,
                                                               charge: { [a2aSpend] promptBytes, replyBytes in
            // #1575: the judge's look at a peer's call is the peer's cost too; called only when it reported no usage (#1579).
            await a2aSpend.add(A2APeerSpend.judgeEstimate(promptBytes: promptBytes, replyBytes: replyBytes), for: A2APeerSpend.key(peer))
        })
        // #1579 (dev-1's review): a cloud judge's reported usage reaches the conversation's tokens at once, but the peer's
        // ledger only at the next round's record; record it now, so a task that ends first is still charged. The sink
        // adds only the growth since its last record, so that round doesn't charge it again.
        if let sink = a2aEngines[id]?.standingUsageSink { await sink.record(runUsage(for: id)) }
        LoopApprovalProbe.current?.noteJudge(FleetJudge.judgeClass(verdict, outcome))
        // #1582 (planner): refused quietly, as a call outside the grant is: nothing waits, and later calls are still judged.
        if outcome == .safetyRefused { return .refused }
        switch verdict {
        case .approve(let reason):
            return .approved(.fleetJudge(path: [], workspace: judgedRoot, reason: reason))
        case .deny(let reason):
            markFleetJudgeDenied(id)
            holdA2ACall(toolName: toolName, details: details, args: args, workspace: workspace, in: id,
                        reason: "The fleet judge refused it: \(reason) Every later call in this task waits for you too.")
            return .held
        case .hold(let reason):
            holdA2ACall(toolName: toolName, details: details, args: args, workspace: workspace, in: id,
                        reason: "The fleet judge left it to you: \(reason)")
            return .held
        }
    }

    /// The facts the judge reads for a call in `peer`'s task, before the turn's batch kinds. The eval's peer arm reads the
    /// same (`EvalJudgeTask.Call.peerFacts`), so what it measures is what ships.
    nonisolated static func a2aJudgeFacts(_ c: Conversation, peer: String) -> FleetJudgeFacts {
        // The peer is its own fact: a principal isn't a fleet role, and "a2a:<peer>" doesn't fit the role grammar.
        FleetJudgeFacts(role: "none", issue: nil, outsideKinds: fleetJudgeKinds(c).union([.a2a]), peer: peer)
    }

    static let a2aDeniedReason = "The judge, or you, refused an earlier call in this task, so every call waits for you."

    /// The peer's granted folder a call works in (its real path), which the judge is shown as the workspace, or nil when
    /// the call is refused outright: a tool other than the two file tools, a path in no granted folder, a host read
    /// a non-owner never gets, or a write into a git dir, a run-later file, a protected store, a workspace's `.iris`
    /// or an instruction file. `cwd` is the task's working folder, against which a relative path resolves.
    nonisolated static func a2aJudgedRoot(toolName: String, details: String, cwd: String, roots: [String],
                                          permissions: PermissionManager, home: String = NSHomeDirectory()) -> String? {
        guard toolName == "read_file" || toolName == "write_file" else { return nil }
        let target = ToolExecutor.resolvePath(details, cwd: cwd)
        let real = FilesystemFold.fold(IrisPaths.realPath(target))
        // The same validated mounts the executor confines a non-owner's file tools to, so the two never disagree.
        let root = FilesystemPolicy.grant(fromFsRoots: Set(roots)).mounts.compactMap { mount -> String? in
            let base = IrisPaths.realPath(mount.source)
            let lowered = FilesystemFold.fold(base)
            guard real == lowered || real.hasPrefix(lowered + "/") else { return nil }
            return toolName == "write_file" && mount.readOnly ? nil : base
        }.max { $0.count < $1.count }
        guard let root else { return nil }
        if toolName == "read_file" {
            return FilesystemPolicy.deniesNonOwnerHostRead(target, home: home) ? nil : root
        }
        if permissions.writesGitDir(toolName: toolName, details: target, workspace: root)
            || HostRunFiles.isRunFile(target) || HostRunFiles.isRunFile(IrisPaths.realPath(target))
            || permissions.isProtectedWrite(toolName: toolName, path: target)
            || permissions.writesWorkspaceIris(toolName: toolName, details: target, workspace: root, inSandbox: false)
            || PermissionManager.namesInstructionFile(target) {
            return nil
        }
        return root
    }

    /// Puts one call of a peer's task in the Inbox, bound to its exact arguments (`bindLoopCall`), for the person alone:
    /// no Always allow, since no rule decides a peer's calls. The same call held twice in one task is one item.
    func holdA2ACall(toolName: String, details: String, args: [String: JSONValue], workspace: String?, in id: UUID, reason: String) {
        LoopApprovalProbe.current?.noteHeld()
        let call = BlockedCall(toolName: toolName, args: args, cwd: workspace, reason: .approval)
        // Only against items still waiting: once the person has answered one, the same call again is a new ask
        // (dev-2's #1573 review), or the model would be told it waits when nothing does.
        let waiting = (a2aHeldCalls[id] ?? []).filter { held in
            guard let bound = (try? store.inbox.loopCall(itemId: held.itemId)) ?? nil else { return false }
            return !bound.ran
        }
        guard !waiting.contains(where: { $0.call.toolName == call.toolName && $0.call.args == call.args && $0.call.cwd == call.cwd }) else { return }
        appendMessage(role: .system, content: UnattendedLoop.notice(tool: toolName, details: details), to: id)
        if let itemId = raiseLoopApprovalItem(call: call, details: details, in: id, personOnly: true, reason: reason) {
            a2aHeldCalls[id, default: []].append((call, itemId))
        }
    }

    /// The calls each live peer task has put in the Inbox this launch, each with its item, to keep one waiting item per call.
    @ObservationIgnored private var a2aHeldCalls: [UUID: [(call: BlockedCall, itemId: String)]] = [:]

    /// The kinds of outside text a conversation has read, from what Iris records about it: never its words.
    nonisolated static func fleetJudgeKinds(_ c: Conversation) -> Set<OutsideKind> {
        var kinds: Set<OutsideKind> = []
        if c.hasGuestInput { kinds.insert(.guest) }
        if c.a2aPeer != nil { kinds.insert(.a2a) }
        if c.hasPeerInput { kinds.insert(c.taintHasOutsideInput ? .fleetPeerTainted : .fleetPeer) }
        if c.taintHasOutsideInput { kinds.insert(.unspecifiedOutside) }
        return kinds
    }

    /// A Deny sticks: the judge's, or the person's on a held call while the judge is on. Persisted (`fleetJudgeDenied`).
    func markFleetJudgeDenied(_ id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), !conversations[idx].fleetJudgeDenied else { return }
        conversations[idx].fleetJudgeDenied = true
        markChanged(id, .metadata)
    }

    /// The person clears a stuck Deny, from the conversation's menu; nothing a model sends reaches it.
    func clearFleetJudgeDenied(_ id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), conversations[idx].fleetJudgeDenied else { return }
        conversations[idx].fleetJudgeDenied = false
        markChanged(id, .metadata)
    }

    /// #1425 A2: saves what Always allow on this call saves, as the dialog's "in project" does when there's a workspace,
    /// else globally; a workspace script's rule only ever in its project (#1434). Brian's Inbox answer is the only caller.
    func saveLoopApprovalRule(toolName: String, details: String, workspace: String?) {
        let offer = PermissionRule.alwaysAllowOffer(toolName: toolName, details: details, workspace: workspace)
        guard offer.withheld == nil, !offer.rules.isEmpty else { return }
        if let workspace { permissions.allowInProject(offer.rules, workspace: workspace) }
        else if !offer.rules.contains(where: \.isScriptPrefix) { permissions.allowGlobally(offer.rules) }
    }

    /// #1425 A2: one Inbox item asking Brian about a call an unattended loop held, with the exact call bound to it
    /// (`InboxStore.bindLoopCall`). Options: run it once, run it and save the rule Always allow would, or don't.
    @discardableResult
    private func raiseLoopApprovalItem(call: BlockedCall, details: String, in id: UUID, personOnly: Bool, reason: String? = nil) -> String? {
        guard let c = conversations.first(where: { $0.id == id }) else { return nil }
        let offer = PermissionRule.alwaysAllowOffer(toolName: call.toolName, details: details, workspace: call.cwd)
        // A prefix rule that would allow this, were the conversation clean: Always allow then won't help (planner).
        let suspendedByTaint = !personOnly && c.hasUntrustedToolOutput
            && permissions.match(toolName: call.toolName, details: details, workspace: call.cwd, isOwner: true) != nil
        let arguments = UnattendedLoop.argumentsText(call)
        let runnable = details.count + arguments.count <= UnattendedLoop.argumentsShownLimit
        var options = runnable ? [InboxOption(id: UnattendedLoop.runOnceOption, label: "Run it once", pros: [], cons: [])] : []
        if runnable, !personOnly, offer.withheld == nil, !offer.rules.isEmpty {
            let rules = offer.rules.map { "`\($0.details)`" }.joined(separator: ", ")
            options.append(InboxOption(id: UnattendedLoop.alwaysOption, label: "Run it and always allow \(rules)",
                                       pros: [], cons: suspendedByTaint || c.hasUntrustedToolOutput ? [UnattendedLoop.ruleWontApplyWhileTainted] : []))
        }
        options.append(InboxOption(id: UnattendedLoop.dontRunOption, label: "Don't run it", pros: [], cons: []))
        let why = !runnable ? UnattendedLoop.tooLongToShowReason
            : reason ?? (personOnly ? UnattendedLoop.personOnlyReason
            : suspendedByTaint ? UnattendedLoop.ruleSuspendedReason : UnattendedLoop.noRuleReason)
        let now = Date()
        let chain = inboxOwnerChain(for: id)
        do {
            let item = InboxItem(id: try store.inbox.newItemId(), threadId: try store.inbox.newThreadId(ownerChain: chain),
                                 ownerChain: chain, emitter: id, emitterLabel: Self.inboxEmitterLabel(for: c),
                                 title: UnattendedLoop.itemTitle(tool: call.toolName, details: details),
                                 situation: UnattendedLoop.itemSituation(tool: call.toolName, details: details,
                                                                         arguments: runnable ? arguments : "", cwd: call.cwd,
                                                                         why: why, loop: c.title, runnable: runnable),
                                 options: options, responseMode: .optionsAndFreeform, routeBack: [], notify: [],
                                 deadline: nil, vetoDefaultOptionId: nil, emitterTainted: c.hasUntrustedToolOutput,
                                 state: .open, createdAt: now, lastActivityAt: now, answer: nil)
            guard case .success(let created) = try store.inbox.createItem(item, question: item.situation) else { return nil }
            try store.inbox.bindLoopCall(itemId: created.id, conversationId: id, call: call)
            bumpInboxRevision()
            return created.id
        } catch {
            print("[Inbox] couldn't raise the approval item for an unattended loop's call: \(error)")
            return nil
        }
    }

    /// The guidance the person typed for exactly this conversation (#1005). Not the delegation
    /// root's: a subagent or job run is its own conversation and inherits nothing silently. A
    /// guest-origin turn gets none, as it gets no Vibecop APPROVE either (#1151), unless the caller judges it like the
    /// role's own turn (#1088 S4) and passes false.
    func vibecopGuidance(for conversationId: UUID?, guestOrigin: Bool) -> String? {
        guard !guestOrigin, let id = conversationId else { return nil }
        return conversations.first(where: { $0.id == id })?.vibecopGuidance
    }

    /// The Vibecop guidance in the agent profile this conversation is linked to (#1005): its own profile
    /// only, as with `vibecopGuidance` (a delegate inherits nothing silently), and only while the file
    /// reads. Guidance adds allowances, so a missing or broken file gives none: the kept copy that stands
    /// in for a narrowing profile (`resolveAgentProfile`) does not stand in here. A guest-origin turn
    /// gets none, as it gets no Vibecop APPROVE either (#1151), unless the caller judges it like the role's own turn
    /// (#1088 S4) and passes false.
    func agentProfileVibecopGuidance(for conversationId: UUID?, guestOrigin: Bool) -> String? {
        guard !guestOrigin, let id = conversationId,
              let conv = conversations.first(where: { $0.id == id }), !conv.isPinned,
              let name = conv.agentProfile, case .loaded(let profile) = agentProfiles.load(name) else { return nil }
        return profile.vibecop
    }

    /// Vibecop, bounded by a timeout so a wedged local model can't hang the turn. nil means
    /// Vibecop is off, or the evaluation failed or timed out: no verdict, so the user prompt decides.
    /// Uses adaptive timeout: if the Ollama model is cold (unloaded), give it 30s to load.
    private func consultVibecop(toolName: String, details: String, workspace: String?, inSandbox: Bool,
                                callerRole: VibecopCallerRole, allowedCommands: [String], vibecopEnabled: Bool?,
                                profileGuidance: String? = nil, conversationGuidance: String? = nil) async -> VibecopDecision? {
        // Off is checked before the Ollama warm-up probe below, which would otherwise build an engine for nothing.
        let enabled = vibecopEnabled ?? vibecopEnabledOverride ?? ConfigManager.shared.enableVibecop
        guard enabled else { return nil }
        let configuredTimeout = Double(ConfigManager.shared.vibecopTimeoutSeconds)
        let engineType = AuxiliaryEngineType(rawValue: ConfigManager.shared.vibecopEngine) ?? .llamaCPP
        var timeout = configuredTimeout

        if engineType == .ollama {
            let model = ConfigManager.shared.vibecopModel
            timeout = await Self.ollamaVibecopBudget(configured: configuredTimeout, probeSeconds: Self.ollamaProbeTimeoutSeconds) {
                guard let engine = try? await AuxiliaryModelManager.shared.getEngine(
                    for: "vibecop", config: AuxiliaryModelConfig(role: "vibecop", engineType: .ollama, modelPathOrName: model)
                ) else { return nil }
                return await engine.isModelLoaded()
            }
            if timeout != configuredTimeout { print("Vibecop: Ollama model cold, using \(timeout)s timeout") }
        }

        let activePaths = permissions.paths
        let routedRef = VibecopOutage.activeRef(ConfigManager.shared)
        let named = routedRef.map { VibecopOutage.displayName($0, config: ConfigManager.shared) }
        return await Self.routedVibecopVerdict(seconds: timeout, routedRef: routedRef, named: named) {
            try await VibecopService.shared.evaluateAction(toolName: toolName, details: details, workspace: workspace, inSandbox: inSandbox,
                                                           callerRole: callerRole, allowedCommands: allowedCommands,
                                                           profileGuidance: profileGuidance, conversationGuidance: conversationGuidance, vibecopEnabled: enabled,
                                                           paths: activePaths)
        }
    }

    /// The bounded verdict (`boundedVibecopVerdict`) and, when a routed one didn't come in time, whose time ran out.
    nonisolated static func routedVibecopVerdict(seconds: Double, routedRef: String?, named: String?,
                                                 _ evaluate: @escaping @Sendable () async throws -> VibecopDecision?) async -> VibecopDecision? {
        let note = VibecopOutage.CallNote()
        // A fallback to a cold Ollama stand-in moves this bound out to the cold budget; the routed call keeps it (#1713).
        let bound = ExtendableDeadline(seconds: seconds)
        let verdict = await VibecopOutage.$callNote.withValue(note) {
            await boundedVibecopVerdict(seconds: seconds, deadline: bound, evaluate)
        }
        // #1666: a routed Vibecop that didn't answer in time is an outage too (an error has already said its own reason).
        // #1780: not when the caller was cancelled. The bound running out cancels only its own work, so a cancelled caller
        // is the person's Stop: nothing timed out, and the once-per-outage notice is kept for a real timeout.
        if verdict == nil, let routedRef, !Task.isCancelled {
            // #1768: every routed call with no verdict asks the person, whoever was slow; logged here, once per call.
            VibecopOutageLog.record(.asks)
            let named = named ?? routedRef
            if let standIn = note.standIn {
                // #1764: the provider had already failed and its stand-in was judging, so the stand-in was the slow one.
                await VibecopOutage.standInTimedOut(ref: routedRef, named: named, localModel: standIn)
            } else {
                // A timeout asks, even with a stand-in (#1691): a call can make its judge slow, so it isn't evidence the
                // provider is down.
                await VibecopOutage.failed(ref: routedRef, named: named, reason: "it didn't answer within \(Int(bound.seconds.rounded())) s")
            }
        }
        return verdict
    }

    /// The bound on the Ollama warm-up probe (#353). It asks the Ollama server whether the model is
    /// loaded, and it ran outside every timeout: a wedged server held the turn before Vibecop's own
    /// bound had even started.
    nonisolated static let ollamaProbeTimeoutSeconds: Double = 5
    /// What a cold Ollama model gets to load and answer in.
    nonisolated static let ollamaColdBudgetSeconds: Double = 30

    /// The Vibecop budget for an Ollama engine. `probe` answers whether the model is loaded, or nil
    /// when there is no engine to ask. A probe that has not answered within `probeSeconds` is taken
    /// to mean a cold model — a server too busy to say is the case the cold budget is for — so the
    /// whole consultation is bounded by `probeSeconds` plus at most the cold budget.
    nonisolated static func ollamaVibecopBudget(configured: Double, probeSeconds: Double,
                                                probe: @escaping @Sendable () async -> Bool?) async -> Double {
        let loaded: Bool?
        do {
            loaded = try await withTimeout(seconds: probeSeconds, probe)
        } catch {
            loaded = false
        }
        return loaded == false ? ollamaColdBudgetSeconds : configured
    }

    /// The bound itself, apart from the settings and the shared service so a test can hand it an
    /// evaluation that never answers. Returns at the deadline even when the evaluation ignores
    /// cancellation (a native llama.cpp or MLX call); that evaluation runs on in the background
    /// and its verdict is dropped (#345). nil on timeout or error: fail open to the user prompt.
    /// A timed-out inference is abandoned, not stopped: if the engine serves one request at a time,
    /// the next verdict may queue behind it.
    /// `deadline`, when given, is the bound, and the evaluation reaches it as `VibecopService.bound` to move it out (#1713).
    nonisolated static func boundedVibecopVerdict(seconds: Double, deadline: ExtendableDeadline? = nil,
                                                  _ evaluate: @escaping @Sendable () async throws -> VibecopDecision?) async -> VibecopDecision? {
        do {
            return try await VibecopService.$bound.withValue(deadline) {
                try await withTimeout(seconds: seconds, deadline: deadline, evaluate)
            }
        } catch {
            print("Vibecop evaluation failed/timed out: \(error)")
            return nil
        }
    }

    /// What Vibecop makes of a call a person is about to be offered "Approve and run" for (#187
    /// §6). Asked once the card is saved and written onto it (#521), not when the button is clicked:
    /// the verdict is there to inform the person deciding, and a click overrides a `DENY` rather than skipping the
    /// evaluation. `nil` when Vibecop is off, failed or timed out — the card then shows no verdict
    /// line, which is honest; it does not mean "approved".
    ///
    /// `vibecopEnabled` comes from the runner's own `ConfigManager`, so a test never has to mutate
    /// the process-global one (invariant 7).
    func vibecopVerdict(for call: BlockedCall, inSandbox: Bool,
                        vibecopEnabled: Bool?) async -> VibecopDecision? {
        await consultVibecop(toolName: call.toolName, details: call.details, workspace: call.cwd,
                             inSandbox: inSandbox, callerRole: .agent, allowedCommands: [],
                             vibecopEnabled: vibecopEnabled)
    }

    /// Dispatches the call an event card's "Approve and run" was clicked for. The work is the
    /// runner's — one call, once, as a tracked run of its own — and everything the user hears back
    /// about it arrives as a follow-up card, or as a line saying why nothing happened.
    ///
    /// The runner says why it refused, because it is the half that knows which conversation the
    /// card went to. Only the case it cannot reach — there is no runner at all — is answered here,
    /// and Iris is the only destination left to answer it in.
    func approveBlockedCall(runId: UUID) {
        runsActedOn.insert(runId)
        let engine = self.engine
        Task { [weak self] in
            guard let runner = await engine?.jobRunner() else {
                guard let self else { return }
                self.appendMessage(role: .system,
                                   content: JobRunner.refusalNotice(JobRunner.runnerUnavailableRefusal),
                                   to: self.activityConversationId())
                return
            }
            _ = await runner.runApproved(runId: runId)
        }
    }

    /// Opens the sheet with the call exactly as the ledger holds it, which is what "Approve and run"
    /// dispatches; the card's own copy is cut (#834). The ledger read and the rendering of a large
    /// body are off the main actor.
    func showWholeBlockedCall(runId: UUID, jobName: String) {
        let ledger = store.ledger
        Task { [weak self] in
            let sheet = await Task.detached { () -> WholeCallSheet in
                do {
                    guard let call = try ledger.run(id: runId)?.blockedCall else {
                        return WholeCallSheet(jobName: jobName, whole: nil,
                                              message: "The run's record no longer holds this call, so there is nothing to show, and Approve and run will refuse it too.")
                    }
                    return WholeCallSheet(jobName: jobName, whole: BlockedCallWhole(call: call), message: nil)
                } catch {
                    return WholeCallSheet(jobName: jobName, whole: nil, message: "Could not read the run's record: \(error.localizedDescription)")
                }
            }.value
            self?.wholeCallSheet = sheet
        }
    }

    /// Runs whose card was clicked (Approve and run, Dismiss, Acknowledge) in this process,
    /// recorded on the main actor at the click, before any hop. The ledger write comes later, from
    /// a detached task or the runner, so a verdict landing in between reads this instead (#521).
    /// Transient: never persisted.
    @ObservationIgnored var runsActedOn: Set<UUID> = []

    /// Marks a failed or blocked run seen, which takes it out of `/jobs`'s failure list and off
    /// retention's exemption. The card's Dismiss, the run log's Acknowledge and a notification's
    /// Dismiss all land here. The status item's snapshot is refreshed once the row is written
    /// (D6 decision 16). The card itself stays in the transcript: it is a record of what
    /// happened, not a notification to be cleared.
    ///
    /// Off the main actor, like every other write to the store.
    @discardableResult
    func acknowledgeRun(_ runId: UUID) -> Task<Void, Never> {
        runsActedOn.insert(runId)
        let ledger = store.ledger
        return Task { [weak self] in
            let written = await Task.detached { () -> Bool in
                do {
                    try ledger.acknowledge(runId: runId, at: Date())
                    return true
                } catch {
                    print("[AppState] could not acknowledge run \(runId): \(error)")
                    return false
                }
            }.value
            guard written, let self else { return }
            // Only once the run is really acknowledged: a failed write leaves it blocked, and
            // its banner up.
            self.withdrawCardBanner(runId: runId)
            await self.refreshLedgerAttention().value
        }
    }

    /// The card's "Dismiss".
    @discardableResult
    func dismissEventCard(runId: UUID) -> Task<Void, Never> { acknowledgeRun(runId) }

    /// Appends an approval request and awaits the user's decision. The queue/continuation seam,
    /// separated from `requestApproval`'s permission/Vibecop fast paths so it is unit-testable.
    func enqueueUserApproval(toolName: String, details: String, workspace: String?,
                             conversationId: UUID?, origin: String, humanOnly: Bool = false,
                             offersAlwaysAllow: Bool = true, offersConversationAllow: Bool = false,
                             guardBypass: GuardBypassScope? = nil, guestAskNote: OwnerCardText? = nil,
                             askReason: ApprovalAskReason? = nil) async -> Bool {
        // If our task was already cancelled (e.g. a subagent torn down while we were suspended
        // in the Vibecop/timeout window), do NOT enqueue a request nobody will resolve — the
        // teardown's denyPendingApprovals already ran and would miss a late append.
        if Task.isCancelled { return false }
        // #1425: an unattended loop's turn never shows a dialog, whichever gate asked. The ladder records its own
        // refusals first; this is the backstop for any other caller.
        if UnattendedLoop.turn { return false }
        // A bare `withCheckedContinuation` ignores cancellation, so Stop (which cancels the turn's
        // task, a grader's included) left the turn blocked on the dialog. The handler denies this
        // one request. It hops to the main actor, which this function holds until the append
        // below has run, so the request is always on the queue by the time it looks.
        let requestId = UUID()
        // #1425 step 0: how long a loop's call waits here (a measurement, so sleep counts: the loop was stuck).
        let asked = ContinuousClock.now
        // #1897: an ask outside the ladder has no probe of `requestApprovalSource`'s, so it gets one here and records itself.
        let direct = !ApprovalRecord.recording
        let probe = direct ? LoopApprovalProbe() : LoopApprovalProbe.current
        probe?.noteAskReason(askReason)
        defer { LoopApprovalProbe.current?.noteAsked(waited: ContinuousClock.now - asked) }
        let approved = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingApprovals.append(ToolApprovalRequest(
                    id: requestId, toolName: toolName, details: details, workspace: workspace,
                    conversationId: conversationId, origin: origin, humanOnly: humanOnly,
                    offersAlwaysAllow: offersAlwaysAllow, offersConversationAllow: offersConversationAllow,
                    guardBypass: guardBypass, guestAskNote: guestAskNote, askReason: askReason, probe: probe,
                    continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.denyApproval(id: requestId) }
        }
        if direct, let probe {
            probe.noteAsked(waited: ContinuousClock.now - asked)
            recordDirectAsk(toolName: toolName, details: details, conversationId: conversationId, approved: approved, probe: probe)
        }
        return approved
    }

    /// Resolves-false and removes one queued request, if it is still queued: the asking task was cancelled (Stop).
    private func denyApproval(id: UUID) {
        guard let index = pendingApprovals.firstIndex(where: { $0.id == id }) else { return }
        let pending = pendingApprovals.remove(at: index)
        pending.probe?.noteAskOutcome(.stopped)
        pending.continuation.resume(returning: false)
    }

    /// Resolves-false and removes every queued request for a conversation. Used to unstick a
    /// subagent blocked on approval when it is cancelled/timed-out.
    func denyPendingApprovals(for conversationId: UUID, outcome: ApprovalRecord.Outcome = .stopped) {
        let matching = pendingApprovals.filter { $0.conversationId == conversationId }
        pendingApprovals.removeAll { $0.conversationId == conversationId }
        for req in matching {
            req.probe?.noteAskOutcome(outcome)
            req.continuation.resume(returning: false)
        }
    }

    /// The `.system` transcript line `requestApproval` appends for a background conversation's
    /// fail-closed denial, formatted with the tool name.
    static let unattendedDenialNotice = "Not run: `%@` needs approval, and this is an unattended run."

    /// The same line for a granted run's call that fell outside the grant (#282 §5): it names the
    /// nearest granted directory so the person can widen once.
    static let outsideGrantDenialNotice = "Not run: `%@` needs approval — outside the grant (nearest: %@) — and this is an unattended run."

    /// The same line for a call a `readOnly` job's profile forbids outright (#187 §0.2). Separate
    /// from the approval notice because the two are not the same news: nobody can approve this one
    /// into running as it stands — the job would have to be created `mutating`.
    static let profileDenialNotice = "Not run: `%@` is not available to a read-only job."

    /// Records a call a background run failed closed on, and says so in its transcript (#187 §6).
    /// The record is attributed to the background RUN, not to whatever subagent or evaluator the
    /// run spawned, so it drains with the run; the transcript line goes where the call was made.
    func recordBackgroundDenial(call: BlockedCall, in conversationId: UUID) {
        backgroundDenials[backgroundRunRoot(of: conversationId), default: []].append(call)
        let notice: String
        if call.reason == .profile { notice = String(format: Self.profileDenialNotice, call.toolName) }
        else if let nearest = call.grantNearest { notice = String(format: Self.outsideGrantDenialNotice, call.toolName, nearest) }
        else { notice = String(format: Self.unattendedDenialNotice, call.toolName) }
        appendMessage(role: .system, content: notice, to: conversationId)
    }

    /// The first fail-closed denial recorded for a background run, without draining it. The
    /// engine's turn-stop line reads this rather than keeping a name of its own, so the sentence
    /// in the transcript always names the call the ledger row and the card will name: with two
    /// refusals in one concurrent tool batch, two copies of "the denied tool" disagreed.
    func firstBackgroundDenial(for conversationId: UUID) -> BlockedCall? {
        backgroundDenials[backgroundRunRoot(of: conversationId)]?.first
    }

    /// Returns and clears the recorded fail-closed denials for a background conversation (#187).
    /// The ledger drains this per run to mark it `blockedOnApproval`.
    @discardableResult
    func takeBackgroundDenials(for conversationId: UUID) -> [BlockedCall] {
        let denials = backgroundDenials[conversationId] ?? []
        backgroundDenials.removeValue(forKey: conversationId)
        // Its subagents' pricing goes with it (#705 review): a subagent outlives no run's accounting.
        for (child, run) in backgroundRunAncestor where run == conversationId { delegatedPricing.removeValue(forKey: child) }
        // The run is over, so nothing it spawned can be refused anything more.
        backgroundRunAncestor = backgroundRunAncestor.filter { $0.value != conversationId }
        // And nothing it spawned is charged to it any more (#313): a subagent that outlives its
        // run spends against nobody's row. Callers read `runUsage` before draining.
        backgroundRunDelegatedUsage.removeValue(forKey: conversationId)
        backgroundRunOtherModels.removeValue(forKey: conversationId)
        backgroundRunRoutedGuardOnRoot.removeValue(forKey: conversationId)
        let wasActive = activeRuns.removeValue(forKey: conversationId) != nil
        jobRunStamps[conversationId] = nil
        // And nothing it spawned goes on working (#323). Cancelling the run's turn reaches a
        // subagent it is still waiting on through structured cancellation; this is the backstop
        // for one that cancellation did not reach. Its delegates are noted first, for the close;
        // only on the run's own drain, since a turn back after its run closed drains again and
        // nothing would ever take what that one noted.
        let stopping = liveSubagentTasks.filter { $0.value.run == conversationId }
        if wasActive {
            let delegates = delegationDescendants(of: conversationId)
            if !delegates.isEmpty { drainedDelegates[conversationId, default: []] += delegates }
        }
        for (_, live) in stopping {
            live.stop(SubagentManager.runEndedReason)
        }
        return denials
    }

    /// Records a subagent whose engine is starting, under the run it works for (itself, when it
    /// works for none). Called after `linkBackgroundDescendant`, which is what names the run.
    ///
    /// A goal evaluator registers here too (#464), with `kind: .evaluator`, so everything that
    /// stops a delegate through the registry — the run drain, the parent's Stop, a walk of the
    /// delegation tree — stops a grade in flight as well. It offers no row Stop.
    func registerLiveSubagent(_ subagentId: UUID, parent: UUID, background: Bool,
                              kind: DelegateKind = .subagent,
                              stop: @escaping @Sendable (String) -> Void) {
        linkDelegate(subagentId, of: parent, kind: kind)   // the registry's parent lives in the delegation map
        liveSubagentTasks[subagentId] = LiveSubagent(run: backgroundRunRoot(of: subagentId),
                                                     background: background, stop: stop)
        if kind == .subagent { userStoppableSubagents.insert(subagentId) }
    }

    /// Whether `id` is a registered background subagent: an evaluator grading it is reached by
    /// the parent's Stop the same way, since no cancellation of the parent's tasks reaches either.
    func isLiveBackgroundSubagent(_ id: UUID) -> Bool {
        liveSubagentTasks[id]?.background == true
    }

    /// Its result is decided: from here on the user's Stop no longer stops it (#236).
    func settleLiveSubagent(_ subagentId: UUID) {
        liveSubagentTasks[subagentId]?.settled = true
        userStoppableSubagents.remove(subagentId)
    }

    /// The user's Stop that reached this subagent, if any: what its post-back is routed on.
    func subagentStopRequest(_ subagentId: UUID) -> SubagentStopKind? {
        liveSubagentTasks[subagentId]?.stopRequest
    }

    /// The user stops one subagent (#236): `.row` from its activity-strip row, `.parent` from Stop,
    /// Esc or `/stop` in the conversation it works under. Through the same `stop` the run drain
    /// uses, so the loop is halted before its turn is cancelled. True when this call stopped it.
    ///
    /// A parent Stop is recorded on a settled subagent too (one being graded), so its result is
    /// delivered without waking the parent; it outranks a row Stop, since "stop everything" is
    /// the stronger request. A row Stop of a settled subagent does nothing: there is no button.
    @discardableResult
    func stopSubagent(_ subagentId: UUID, kind: SubagentStopKind = .row) -> Bool {
        guard var live = liveSubagentTasks[subagentId] else { return false }
        if live.settled && kind == .row { return false }
        let first = live.stopRequest == nil
        if first || kind == .parent { live.stopRequest = kind }
        liveSubagentTasks[subagentId] = live
        userStoppableSubagents.remove(subagentId)
        guard first, !live.settled else { return false }
        live.stop(kind == .parent ? SubagentManager.parentStoppedReason : SubagentManager.rowStoppedReason)
        return true
    }

    /// The background subagents working under `conversationId`: its own, and any a subagent under
    /// it spawned in turn. A foreground subagent is not one of them, because the cancellation of
    /// the turn that waits on it already stops it (#323); it is walked through, since a background
    /// subagent it spawned is reached by nothing else. `stoppableOnly` keeps only those a Stop
    /// would still stop: unsettled and not already stopped.
    func backgroundSubagents(under conversationId: UUID, stoppableOnly: Bool = true) -> [UUID] {
        liveSubagentTasks.filter { id, live in
            id != conversationId && isDelegated(id, under: conversationId) && live.background
                && (!stoppableOnly || (!live.settled && live.stopRequest == nil))
        }.map(\.key)
    }

    /// The parent's Stop, Esc or `/stop` (#236): stops every background subagent under
    /// `conversationId` and marks the settled ones too, so none of them wakes it afterwards.
    /// Returns how many it stopped, for the notice.
    @discardableResult
    /// An evaluator grading a background subagent is stopped too (#464) but not counted: the
    /// notice speaks of subagents, and the one it grades is already settled.
    func stopBackgroundSubagents(under conversationId: UUID) -> Int {
        backgroundSubagents(under: conversationId, stoppableOnly: false)
            .filter { id in
                let evaluator = evaluatorDelegates.contains(id)
                return stopSubagent(id, kind: .parent) && !evaluator
            }.count
    }

    /// " Also stopped N background subagent(s).", or "" for none.
    static func stoppedSubagentsSuffix(_ count: Int) -> String {
        count == 0 ? "" : " Also stopped \(count) background subagent\(count == 1 ? "" : "s")."
    }

    func unregisterLiveSubagent(_ subagentId: UUID) {
        liveSubagentTasks.removeValue(forKey: subagentId)
        userStoppableSubagents.remove(subagentId)
        unlinkDelegate(subagentId)
    }

    /// The subagents still working for `run`, for a test to check none outlived it.
    func liveSubagents(ofRun run: UUID) -> [UUID] {
        liveSubagentTasks.filter { $0.value.run == run }.map(\.key)
    }

    /// Records that `child` (a subagent or evaluator conversation) belongs to the background run
    /// `parent` is part of, so a denial anywhere in the tree is drained with the run.
    func linkBackgroundDescendant(_ child: UUID, of parent: UUID) {
        backgroundRunAncestor[child] = backgroundRunRoot(of: parent)
    }

    func registerRun(_ runConversationId: UUID, budget: TurnBudget, sink: any TurnUsageSink) {
        activeRuns[runConversationId] = RunAccounting(budget: budget, sink: sink)
    }

    /// The registration of the run `conversationId` is, or works for, with the run's id; nil for
    /// an attended conversation and for anything whose run has ended.
    func registeredRun(for conversationId: UUID) -> (run: UUID, accounting: RunAccounting)? {
        let run = backgroundRunRoot(of: conversationId)
        return activeRuns[run].map { (run, $0) }
    }

    /// What a background run has spent so far:its own conversation's usage plus everything its
    /// linked descendants spent while linked (#313). This is the figure the run row, the mid-run
    /// `TurnBudget` check and so `weightedTokensToday` read. For a conversation that is not a run it is
    /// just that conversation's own usage.
    func runUsage(for runConversationId: UUID) -> TokenUsage {
        var usage = conversations.first(where: { $0.id == runConversationId })?.tokenUsage ?? TokenUsage()
        if let routed = backgroundRunRoutedGuardOnRoot[runConversationId] {
            usage.promptTokenCount -= routed.promptTokenCount
            usage.candidatesTokenCount -= routed.candidatesTokenCount
            usage.totalTokenCount -= routed.totalTokenCount
            if let read = routed.cacheReadTokenCount { usage.cacheReadTokenCount = (usage.cacheReadTokenCount ?? 0) - read }
            if let write = routed.cacheWriteTokenCount { usage.cacheWriteTokenCount = (usage.cacheWriteTokenCount ?? 0) - write }
            if let write1h = routed.cacheWrite1hTokenCount { usage.cacheWrite1hTokenCount = (usage.cacheWrite1hTokenCount ?? 0) - write1h }
        }
        if let delegated = backgroundRunDelegatedUsage[runConversationId] {
            usage.promptTokenCount += delegated.promptTokenCount
            usage.candidatesTokenCount += delegated.candidatesTokenCount
            usage.totalTokenCount += delegated.totalTokenCount
            if let read = delegated.cacheReadTokenCount {
                usage.cacheReadTokenCount = (usage.cacheReadTokenCount ?? 0) + read
                usage.delegatedCacheReadTokenCount = read
            }
            if let write = delegated.cacheWriteTokenCount {
                usage.cacheWriteTokenCount = (usage.cacheWriteTokenCount ?? 0) + write
            }
            if let write1h = delegated.cacheWrite1hTokenCount {
                usage.cacheWrite1hTokenCount = (usage.cacheWrite1hTokenCount ?? 0) + write1h
            }
        }
        if let others = backgroundRunOtherModels[runConversationId], !others.isEmpty {
            let budget = activeRuns[runConversationId]?.budget
            usage.delegatedCharges = others.keys.sorted().compactMap { key in
                others[key].map { priceBook.charge($0.1, pricing: $0.0, longContext: $0.2, primaryProvider: budget?.provider,
                                                   primaryModel: budget?.model) }
            }
        }
        return usage
    }

    /// #239 3b: `subagentId` runs on `pricing`'s model, other than its run's primary, so what it
    /// spends inside a job run is priced at that model's rate.
    func setDelegatedPricing(_ pricing: DelegatedPricing, for subagentId: UUID) {
        delegatedPricing[subagentId] = pricing
    }

    /// The background run `id` belongs to — itself when it is the run, or when nothing linked it.
    private func backgroundRunRoot(of id: UUID) -> UUID {
        backgroundRunAncestor[id] ?? id
    }

    /// The conversations (by `delegationRoot`; nil for an unattributed call) where the person has
    /// clicked Deny on a `run_command` since launch (#600). There, Vibecop no longer approves any
    /// command on its own; the allowlist still does, since the person set it. Transient on purpose.
    @ObservationIgnored private var commandDeniedRoots: Set<UUID?> = []
    /// The conversations where the guard withheld a `read_file` or `run_command` result whole (#874), which counts like
    /// a Deny for `commandDenied`, each with the guard settings that withheld it. Kept apart from the person's own Denies
    /// (#1834), so `/guard clear` lifts a block and never a Deny, and a block from other settings ends at the next turn
    /// (`forgetStaleGuardBlocks`).
    @ObservationIgnored private var guardBlockedRoots: [UUID: InjectionGuard.GuardConfigFingerprint?] = [:]
    /// The conversations already told once that `/guard clear` exists (#1834).
    @ObservationIgnored private var guardClearHinted: Set<UUID> = []
    /// A file read the guard withheld whole: the settings that withheld it, and a SHA-256 of the file's bytes then (nil
    /// when it couldn't be read back), which `/guard clear` turns into an owner allow for exactly those bytes.
    struct WithheldRead: Equatable {
        var guardSettings: InjectionGuard.GuardConfigFingerprint?
        var bytes: String?
    }
    /// The real paths whose content the guard withheld whole (tier 2 or 3) in each conversation, by
    /// `delegationRoot` (#874). A later `read_file` of one of them, any range, is answered "withheld" without a guard
    /// call: the block would otherwise be one more roll of the dice per re-ask. It holds for the conversation even if
    /// the file changes, which fails closed, until the guard settings change (#1834: the read is then judged under the
    /// new ones) or the person types `/guard clear`. Transient: a new session starts clean, and nothing here is on a
    /// `Codable` type (Invariants 1 and 5).
    @ObservationIgnored private var withheldReadPaths: [UUID: [String: WithheldRead]] = [:]
    /// #1834: the files the person let past the guard with `/guard clear`, by `delegationRoot`, each with the SHA-256 of
    /// the bytes that were withheld. A `read_file` of one whose bytes still hash the same skips tiers 2 and 3 in this
    /// conversation only; a changed file is judged as any other. The read still taints the conversation.
    @ObservationIgnored private var ownerAllowedReads: [UUID: [String: String]] = [:]

    /// What `/guard clear` drops the process's cached guard verdicts with; a test injects its own (#1834, dev-2).
    @ObservationIgnored var clearGuardVerdictCache: () -> Void = InjectionGuard.clearSanitizationCache

    static let guardClearHint = "The injection guard withheld a result in this conversation. If you judge it a false positive, type `/guard clear`: the files withheld so far can then be read in this conversation, as long as they don't change. The guard still judges anything else."

    /// A `read_file` or `run_command` result of this conversation was withheld whole (#874): the
    /// path, if a file read, is remembered, and a block counts like a Deny for Vibecop's host
    /// APPROVE (`commandDenied`), so a `cat` of the same text asks the person. Only these two tools:
    /// Vibecop's APPROVE covers `ReadOnlyCommand`, which has no way to fetch a URL, so a blocked
    /// search or MCP result cannot be re-fetched by an auto-approved host command, and asking
    /// there would buy nothing. `guardSettings` is what judged it and `bytes` the file's hash; the first block tells
    /// the person about `/guard clear`.
    func recordGuardBlock(conversationId: UUID, realPath: String?, guardSettings: InjectionGuard.GuardConfigFingerprint? = nil,
                          bytes: String? = nil) {
        let root = delegationRoot(of: conversationId)
        guardBlockedRoots[root] = .some(guardSettings)
        if let realPath {
            withheldReadPaths[root, default: [:]][realPath] = WithheldRead(guardSettings: guardSettings, bytes: bytes)
            ownerAllowedReads[root]?[realPath] = nil
        }
        if guardClearHinted.insert(root).inserted, conversations.contains(where: { $0.id == root }) {
            appendMessage(role: .system, content: Self.guardClearHint, to: root)
        }
    }

    /// Whether `realPath` was withheld whole earlier in this conversation (#874), under these same guard settings. One
    /// withheld under other settings is forgotten here (#1834), so the read is judged under the current ones.
    func isWithheldRead(conversationId: UUID, realPath: String, guardSettings: InjectionGuard.GuardConfigFingerprint? = nil) -> Bool {
        let root = delegationRoot(of: conversationId)
        guard let entry = withheldReadPaths[root]?[realPath] else { return false }
        if entry.guardSettings == guardSettings { return true }
        withheldReadPaths[root]?[realPath] = nil
        return false
    }

    /// #1834 (the minder's review): a turn under other guard settings than a block's ends that block's hold on Vibecop
    /// and its withheld files, as a re-read would, so turning a tier off isn't followed by a Vibecop that still asks.
    func forgetStaleGuardBlocks(conversationId: UUID, guardSettings: InjectionGuard.GuardConfigFingerprint?) {
        let root = delegationRoot(of: conversationId)
        if let judgedUnder = guardBlockedRoots[root], judgedUnder != guardSettings { guardBlockedRoots[root] = nil }
        withheldReadPaths[root] = withheldReadPaths[root]?.filter { $0.value.guardSettings == guardSettings }
    }

    /// #1834: the SHA-256 the person allowed `realPath` at in this conversation, or nil.
    func ownerAllowedRead(conversationId: UUID, realPath: String) -> String? {
        ownerAllowedReads[delegationRoot(of: conversationId)]?[realPath]
    }

    /// `/guard clear` (#1834): the files withheld in this conversation become readable here while their bytes stay as
    /// they were withheld; a block's Deny-like hold on Vibecop ends; and the process's cached guard verdicts are
    /// dropped, so other text (a `cat` of the same file) is judged afresh. The person's own Denies, and the
    /// conversation's taint, stay as they are. Returns the files allowed.
    func clearGuardBlocks(conversationId: UUID) -> (files: [String], blocked: Bool) {
        let root = delegationRoot(of: conversationId)
        let withheld = withheldReadPaths.removeValue(forKey: root) ?? [:]
        for (path, entry) in withheld {
            if let bytes = entry.bytes { ownerAllowedReads[root, default: [:]][path] = bytes }
        }
        let blocked = guardBlockedRoots.removeValue(forKey: root) != nil
        clearGuardVerdictCache()
        return (withheld.keys.sorted(), blocked)
    }

    /// Where a host command runs from, for the read-only gate (#606 review); a test injects its own.
    @ObservationIgnored var hostLookupOverride: (@MainActor () -> ReadOnlyCommand.HostLookup)?
    /// Vibecop on or off for this state's own calls, so an engine test need not touch the global
    /// setting (Invariant 7). nil follows `ConfigManager.shared`.
    @ObservationIgnored var vibecopEnabledOverride: Bool?

    /// `boxed`: the command runs in the role box (`ToolExecutor.roleBox`, a role conversation's). Outside it, the box's own
    /// writable folders aren't the person's (`GitRead.ownRepository`'s `unsafe`); inside it, a read there stays as today.
    func hostLookup(boxed: Bool = false) -> ReadOnlyCommand.HostLookup {
        hostLookupOverride?() ?? .live(writableRoots: sandboxWritableRoots(), unsafeRoots: boxed ? [] : [NSTemporaryDirectory()],
                                       liveMounts: GitConfigGuard.shared.liveSources(), gitBaselines: gitReadBaselines)
    }

    /// Where the owner's approved git reads are fingerprinted (`GitReadBaselines`); a test injects its own.
    @ObservationIgnored var gitReadBaselines = GitReadBaselines.shared

    /// A role conversation, or a delegate of one: its host commands run in the role box (#1534 S4).
    func runsInRoleBox(_ id: UUID) -> Bool {
        conversations.first { $0.id == id }?.role != nil || conversations.first { $0.id == delegationRoot(of: id) }?.role != nil
    }

    /// Every folder a sandbox mount can write (#612): each conversation's workspace, whether or
    /// not it is sandboxed now (that can change), and each grant's read-write mounts.
    func sandboxWritableRoots() -> [String] {
        liveWritableRoots() + writableRoots.all()
    }

    /// The writable roots the loaded conversations name now. #616 adds every one ever recorded,
    /// since a conversation deleted, unloaded or re-linked keeps what its VM wrote.
    func liveWritableRoots() -> [String] {
        conversations.flatMap { c in
            [c.workspacePath].compactMap { $0 } + (c.sandboxGrant?.mounts.filter { !$0.readOnly }.map(\.source) ?? [])
                + [c.homeWritableOptIn].compactMap { $0 }
        }
    }

    /// #616: what's writable now, recorded at launch, so an install from before the record has its
    /// existing roots covered from day one: the loaded conversations and every job's grant.
    func seedWritableRoots() {
        let jobs = (try? store.ledger.jobs()) ?? []
        writableRoots.record(liveWritableRoots() + jobs.flatMap { $0.policy.grants?.mounts.filter { !$0.readOnly }.map(\.source) ?? [] })
    }

    /// Where #616's record lives. Injectable for tests.
    @ObservationIgnored var writableRoots = WritableRootsRecord()
    @ObservationIgnored private var writableRootsDamageNoticed = false

    /// The record kept in the guarded item can't be read (#717).
    nonisolated static let writableRootsUnreadableNotice = "Iris can't read its record of the folders a sandbox could write, which it keeps in its Keychain item, so Vibecop can't approve host reads on its own: you'll be asked for each one until Iris can read the item again."

    /// #678's legacy mode only, where the file is the record.
    nonisolated static func writableRootsDamagedNotice(_ path: String) -> String {
        "Iris's record of the folders a sandbox could write (\(path)) is damaged, so Vibecop can't approve host reads on its own until it's repaired: you'll be asked for each one. Delete the file's broken line, or the file, to repair it; a root lost with it is the risk."
    }

    /// The file was missing roots the guarded record has (#717): informational, nothing breaks.
    nonisolated static func writableRootsChangedNotice(_ path: String) -> String {
        "Iris's list of the folders a sandbox could write (\(path)) was changed outside Iris: it was missing folders Iris had recorded. Iris uses its own copy, kept in its Keychain item, so nothing was lost, and it rewrote the file."
    }

    /// #616: whether the record is damaged. The first time this process finds it so, says so once.
    func writableRootsDamaged() -> Bool {
        let damaged: Bool
        switch writableRoots.contents() {
        case .damaged: damaged = true
        case .missing, .roots: damaged = false
        }
        guard damaged else { return false }
        if !writableRootsDamageNoticed, let target = selectedConversationId {
            writableRootsDamageNoticed = true
            appendLaunchNotice(writableRoots.store.isGuarded ? Self.writableRootsUnreadableNotice
                                                             : Self.writableRootsDamagedNotice(writableRoots.url.path), to: target)
        }
        return true
    }

    func commandDenied(in conversationId: UUID?) -> Bool {
        let root = conversationId.map(delegationRoot(of:))
        return commandDeniedRoots.contains(root) || root.map { guardBlockedRoots[$0] != nil } == true
    }

    /// Resolves the request the click was shown, by id: Stop removes requests from anywhere in the
    /// queue (#334), so the head is not necessarily what the banner showed. A click on a request
    /// that is gone resolves nothing.
    /// The rules an Always Allow click saves for `choice` (#1137), or nil, with a note in the
    /// conversation, when the choice is refused: nothing is saved then, and never the broader proposed
    /// rule in its place. The call itself is still approved, once, by the caller.
    private func alwaysAllowRulesToSave(_ pending: ToolApprovalRequest, _ choice: AlwaysAllowChoice) -> [PermissionRule]? {
        switch pending.alwaysAllowRules(for: choice) {
        case .success(let rules):
            return rules
        case .failure(let refusal):
            if let id = pending.conversationId {
                appendMessage(role: .system, content: "Always Allow wasn't saved: \(refusal.message) This call was approved once.", to: id)
            }
            return nil
        }
    }

    func resolveApproval(id: UUID, _ resolution: ApprovalResolution, choice: AlwaysAllowChoice = .proposed) {
        guard let index = pendingApprovals.firstIndex(where: { $0.id == id }) else { return }
        let pending = pendingApprovals.remove(at: index)
        var approved = false
        switch resolution {
        case .approve:
            approved = true
        case .deny:
            approved = false
            pending.probe?.noteAskOutcome(.denied)
            if pending.toolName == "run_command" { commandDeniedRoots.insert(pending.conversationId.map(delegationRoot(of:))) }
        case .alwaysAllowGlobal:
            // Review #340, item 3 (defense in depth): `ChatView`'s banner already hides the
            // Always-Allow buttons for a `humanOnly` request, but that is UI-level — any other
            // caller of `resolveApproval` (a test, a future surface) could still reach this case
            // for one. `humanOnly` exists specifically so neither the allowlist nor Vibecop can
            // stand in for a human's click on THIS job (`AppState.requestApproval`); persisting a
            // rule here would let that same click silently approve every future one, which is the
            // exact thing `humanOnly` was built to prevent. This call is still honored — the human
            // did approve it — only the standing rule is refused. The same for a gate script
            // (#648): `offersAlwaysAllow` is off for both.
            if pending.offersAlwaysAllow, let rules = alwaysAllowRulesToSave(pending, choice) {
                // #1434: a script rule names a different program in every repo, so it is never global.
                if rules.contains(where: \.isScriptPrefix) {
                    if let id = pending.conversationId {
                        appendMessage(role: .system, content: "Always Allow wasn't saved: \(ToolApprovalRequest.scriptGlobalMessage) This call was approved once.", to: id)
                    }
                } else {
                    permissions.allowGlobally(rules)
                }
            }
            approved = true
        case .alwaysAllowProject:
            if pending.offersAlwaysAllow, let rules = alwaysAllowRulesToSave(pending, choice) {
                if let workspace = pending.workspace {
                    permissions.allowInProject(rules, workspace: workspace)
                } else {
                    permissions.allowGlobally(rules)
                }
            }
            approved = true
        case .alwaysAllowDirectory:
            // Like the Always-Allow cases: a click on a card that offered no directory rule approves
            // this call and writes nothing standing.
            if pending.offersAlwaysAllow, let rule = pending.directoryRule {
                permissions.allowGlobally([rule])
            }
            approved = true
        case .allowInConversation:
            // Like the Always-Allow cases: a click on a card that didn't offer it approves this
            // call and writes nothing standing.
            if pending.offersConversationAllow, let id = pending.conversationId {
                allowOutboundInConversation(pending.toolName, conversationId: id)
            }
            approved = true
        case .bypassGuardUntilRestart:
            // Like the cases above: a click on a card that didn't offer it reads this once and records nothing.
            switch pending.guardBypass {
            case .library(let root)?: guardBypassedRoots.insert(root)
            case .allOutsideReads?: guardBypassAllOutsideReads = true
            case nil: break
            }
            approved = true
        }
        pending.continuation.resume(returning: approved)
    }

    /// #1397 part 2: the on-device check a person chose to skip until Iris restarts. Memory only, never saved:
    /// a relaunch asks again. There's no "always": that is the library's `none` setting.
    @ObservationIgnored private(set) var guardBypassedRoots: Set<String> = []
    @ObservationIgnored private(set) var guardBypassAllOutsideReads = false

    func isGuardBypassed(_ scope: GuardBypassScope) -> Bool {
        switch scope {
        case .library(let root): return guardBypassAllOutsideReads || guardBypassedRoots.contains(root)
        case .allOutsideReads: return guardBypassAllOutsideReads
        }
    }

    /// #1397 part 2 (Brian, 11-26): asks the person whether to read `path` with no on-device check, because none
    /// could run (`cause`). Only on a turn the owner is at (`isOwnerAtGuardBypass`): a job, a guest's or a peer's turn, a
    /// delegate of one, and a headless run all get false at once, so the read stays blocked. It's a person's call: YOLO,
    /// the allowlist and Vibecop never answer it. True to read this once (a "until restart" click also records the scope).
    func requestGuardBypass(conversationId: UUID, path: String, cause: String, scope: GuardBypassScope,
                            ownerAtTurn: Bool = VCSTool.ownerAtTurn) async -> Bool {
        // `autoApproveTools` is a headless driver's switch (ScenarioRunner), not YOLO: nobody is there to answer.
        guard isOwnerAtGuardBypass(conversationId, ownerAtTurn: ownerAtTurn), !autoApproveTools else { return false }
        let what: String
        switch scope {
        case .library: what = "This library is set to on-device checks only"
        case .allOutsideReads: what = "Iris's library list (config/library-guard.json) can't be read, so every tool result is held to on-device checks"
        }
        let because = cause.isEmpty ? "" : " (\(cause))"
        let details = "\(path)\n\(what), and the on-device check couldn't judge it\(because). Read it without the Tier 3 check? "
            + "The structural strip still runs, and the note still counts as outside text."
        return await enqueueUserApproval(toolName: "read_file", details: details, workspace: nil, conversationId: conversationId,
                                         origin: "guard", humanOnly: true, offersAlwaysAllow: false, guardBypass: scope,
                                         askReason: ApprovalAskReason(gate: .libraryRead, yoloOn: isYoloMode(conversationId)))
    }

    /// The person is at this turn: a user-facing conversation (and root), not a job's, not started or steered by
    /// a guest, and no peer's message ever reached it or its root. The same reading YOLO uses (`isYoloMode`).
    func isOwnerAttended(_ conversationId: UUID) -> Bool {
        let root = delegationRoot(of: conversationId)
        if [conversationId, root].contains(where: { id in conversations.first { $0.id == id }?.hasPeerInput == true }) { return false }
        return isOwnersConversation(conversationId)
    }

    /// #1397 part 2's "the owner is at this turn", for the on-device bypass ask and its until-restart scope (Iris's #1933
    /// dogfood F3): `isOwnerAttended`, or, after a peer's message reached the conversation or its root, the owner's own turn
    /// (`VCSTool.ownerAtTurn`) in a conversation of theirs. Only wider than `isOwnerAttended`, never narrower: a delegate's
    /// turn, a tick or an alarm keeps the prompt it had while no peer wrote, and a peer-started turn still gets false.
    func isOwnerAtGuardBypass(_ conversationId: UUID, ownerAtTurn: Bool = VCSTool.ownerAtTurn) -> Bool {
        isOwnersConversation(conversationId) && (ownerAtTurn || !peerMessaged(conversationId))
    }

    /// `isOwnerAttended` without its peer-input clause: a user-facing conversation (and root), not a job's, not
    /// started or steered by a guest. #1929: `vcs`'s attended check reads this, so a peer's message that once reached
    /// the conversation doesn't make the owner's own later typed turn unattended; it still turns YOLO off there.
    func isOwnersConversation(_ conversationId: UUID) -> Bool {
        let root = delegationRoot(of: conversationId)
        if isGuestOriginTurn(conversationId) || isGuestOriginTurn(root) { return false }
        guard let conv = conversations.first(where: { $0.id == conversationId }), !conv.isBackground, !conv.isGuest,
              let rootConv = conversations.first(where: { $0.id == root }), rootConv.isUserFacing else { return false }
        return true
    }
    
    private var saveTask: Task<Void, Never>? = nil
    /// When the oldest currently-unwritten change arrived; nil when nothing is pending.
    private var firstDirtyAt: Date? = nil
    /// Changes recorded since the last flush, per conversation (spec §3).
    private var pendingChanges: [UUID: ChangeSet] = [:]
    /// The batch a detached write is currently applying. Exactly one at a time; `flushSave`
    /// folds it back into `pendingChanges` so the quit-time write uses current snapshots.
    private var inFlight: [ConversationWrite]? = nil
    /// The detached write applying `inFlight`, kept so `flushSave` can tell it to stand down.
    private var writeTask: Task<Void, Never>? = nil
    /// The stand-down flag the detached write checks under the writer lock. Explicit rather than
    /// `Task.isCancelled`: `apply`'s check runs inside GRDB's synchronous write block, which is
    /// not the detached task's execution context, so the cancellation flag read there belongs to
    /// whatever task (if any) owns that thread — for a `DatabasePool` writer, never the one we
    /// cancelled (review finding, #163 round 2).
    private var writeStandDown: WriteStandDown? = nil
    /// Test seam (#325): called at the end of a detached write's completion hop, after any
    /// re-queue or follow-on flush, so a test can await the write instead of polling a wall
    /// clock that a busy main actor makes meaningless. Nil in the app.
    var onWriteSettled: (@MainActor () -> Void)? = nil
    /// Whether a detached write is applying a batch right now.
    var isWriteInFlight: Bool { inFlight != nil }

    /// The conversations that belong on disk: durable, user-facing ones only. Sub-process
    /// (subagent / drift-evaluator) scratch conversations are ephemeral and must never persist.
    nonisolated static func durableConversations(_ all: [Conversation]) -> [Conversation] {
        all.filter { !$0.isSubagent && !$0.isGuest }
    }

    /// Restores load-time invariants. The completion report and evaluation are per-session
    /// surfacing state **except** while a judgement or checkpoint pause is open on the user
    /// (#191): then they are the pause's inputs and are kept so a restored pause is still
    /// answerable. The unconditional clear that used to live here was the workaround for a
    /// window-blanking render bug whose root cause was fixed in aa141d5 (invariant 8); if
    /// blanking returns at launch, this is the change to suspect (spec §3.1).
    ///
    /// `roleNormalizationChanged` is `SessionRoles.normalize`'s own return (#480 review item 5):
    /// this function only touches the in-memory array, so the load path (`loadConversations`)
    /// needs the ids back to `markChanged` them — without that, a duplicate-role repair's loser
    /// keeps its stale role in the STORE and can win it back at the next launch, even though this
    /// in-memory copy is already correct.
    nonisolated static func sanitizeLoaded(_ decoded: [Conversation]) -> (conversations: [Conversation], roleNormalizationChanged: Set<UUID>) {
        var loaded = durableConversations(decoded)
        let roleNormalizationChanged = SessionRoles.normalize(&loaded)
        for i in loaded.indices {
            // #191: while the run is stopped on the user, the surfacing fields are the pause's
            // inputs — `lastGoalEvaluation` is the only thing Accept/Reject act on and the only
            // thing that makes the chip render a row to click — so they must come back from the
            // v6 columns intact. Spelled as the two flags rather than `GoalContract.isPaused`,
            // whose doc comment reserves it for loop-control sites; `lockedChipHeader` sets the
            // same precedent for a surfacing question. Everywhere else they are per-session and
            // cleared as before.
            let pausedOnUser = loaded[i].goalContract.map {
                $0.checkpointStatus == .pausedForReview || $0.awaitingHumanJudgement
            } ?? false
            if !pausedOnUser {
                loaded[i].lastGoalCompletionReport = nil
                loaded[i].lastGoalEvaluation = nil
            }
            loaded[i].messages = loaded[i].messages.map(LLMErrorMessage.migrateLegacy)
            // #190: a loop comes back paused, so nothing fires at launch that the person stopped (one marked
            // `resumeOnLaunch` is resumed after, by `start`, #1424)
            // looking at, and never on Iris, where it is refused.
            if loaded[i].isPinned || loaded[i].isBackground || loaded[i].isSubagent { loaded[i].loop = nil }
            else { loaded[i].loop?.paused = true }
        }
        return (loaded, roleNormalizationChanged)
    }

    /// Quiet period before a debounced save fires.
    static let saveDebounce: TimeInterval = 0.5
    /// Longest a pending change may go unwritten. A trailing-only debounce that cancels its
    /// predecessor on every call never fires at all while mutations keep arriving faster than
    /// the quiet period — and a working goal loop (messages, tool results, token usage, plus a
    /// concurrent drift evaluator) mutates continuously for minutes. That starved the save
    /// indefinitely, so the store held an arbitrarily stale snapshot and a locked goal contract
    /// could lose criteria across a restart (#62). The max wait bounds that staleness.
    static let saveMaxWait: TimeInterval = 2.0

    /// Records one change and schedules a flush with the #62 debounce and max-wait.
    ///
    /// Also stamps `updatedAt` in memory (#185 §4, whole-branch review M3). The store column has
    /// always been written on upsert, but nothing wrote the field back onto the live object, so
    /// the in-memory value meant "when this was loaded or created" and the peer listing's
    /// most-recently-active ordering was frozen at launch: a session working all day never moved,
    /// and any conversation created later outranked every one loaded at startup. This is the one
    /// place every persisted mutation already passes through, which is exactly what makes it the
    /// right signal for "touched". Set directly on the element — routing it back through
    /// `markChanged` would recurse without end.
    ///
    /// `stamp: false` saves without moving `updatedAt`: for bookkeeping that isn't activity, such
    /// as #231's clock and session mark, which would otherwise show a session the person merely
    /// clicked as `idle 0m` to its peers and reorder their listing.
    func markChanged(_ id: UUID, _ change: ConversationChange, stamp: Bool = true) {
        let now = Date()
        // Not on `.deleted`: there is nothing left to stamp, and the row is on its way out.
        if stamp, change != .deleted, let idx = conversations.firstIndex(where: { $0.id == id }) {
            conversations[idx].updatedAt = now
        }
        pendingChanges[id, default: ChangeSet()].add(change)
        let dirtySince = firstDirtyAt ?? now
        firstDirtyAt = dirtySince

        // Deadline reached: write now rather than schedule yet another cancellable timer.
        let elapsed = now.timeIntervalSince(dirtySince)
        guard elapsed < Self.saveMaxWait else {
            saveTask?.cancel()
            flush()
            return
        }

        // Otherwise debounce, but never past the deadline.
        saveTask?.cancel()
        let wait = min(Self.saveDebounce, Self.saveMaxWait - elapsed)
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    func pendingChangeSet(for id: UUID) -> ChangeSet? { pendingChanges[id] }

    /// Snapshots the dirty conversations (value copies) and clears the pending set. Sub-process
    /// (subagent / drift-evaluator) conversations are ephemeral scratch and must never persist —
    /// an orphan surviving a mid-run quit would resurrect on the next launch as a normal
    /// main-principal conversation carrying a stale `activeGoal` but WITHOUT its restricted
    /// toolset — so their changes are dropped here.
    ///
    /// The batch is ordered by the conversation's index in `conversations`, because the store
    /// assigns `position` as `MAX(position) + 1` at first insert: taken in `pendingChanges`'
    /// dictionary order, several conversations created inside one debounce window landed on disk
    /// in an arbitrary order and came back in the sidebar shuffled (review finding, #163 round 2).
    /// Deleted and vanished ids sort last; their order among themselves does not matter, but it is
    /// pinned by id so a batch is reproducible.
    private func takeBatch() -> [ConversationWrite] {
        firstDirtyAt = nil
        var order: [UUID: Int] = [:]
        for (index, c) in conversations.enumerated() { order[c.id] = index }
        let batch: [ConversationWrite] = pendingChanges.compactMap { id, changes in
            var changes = changes
            let live = conversations.first { $0.id == id }
            if let live, live.isSubagent || live.isGuest { return nil }
            if live == nil && !changes.deleted { return nil }   // vanished without a delete: nothing to write
            // Deleted and re-created inside one window (the same id came back): the conversation
            // is live, so write the current snapshot rather than deleting the row out from under it.
            if live != nil { changes.deleted = false }
            return ConversationWrite(id: id, snapshot: changes.deleted ? nil : live.map(overlayingStreams),
                                     changes: changes)
        }
        pendingChanges = [:]
        return batch.sorted { lhs, rhs in
            let l = order[lhs.id] ?? Int.max, r = order[rhs.id] ?? Int.max
            return l == r ? lhs.id.uuidString < rhs.id.uuidString : l < r
        }
    }

    /// The snapshot as it reads right now: a streaming message's latest text over its content, so a
    /// save mid-reply writes what was shown, as it did when the stream wrote `conversations`
    /// (#541). Main actor, like `takeBatch`.
    private func overlayingStreams(_ conversation: Conversation) -> Conversation {
        guard !streaming.boxes(in: conversation.id).isEmpty else { return conversation }
        var snapshot = conversation
        snapshot.messages = liveMessages(conversation.messages)
        return snapshot
    }

    /// Re-queues a failed write's changes behind whatever arrived since (spec §3 retry-by-merge).
    private func requeue(_ writes: [ConversationWrite]) {
        guard !writes.isEmpty else { return }
        for w in writes { pendingChanges[w.id, default: ChangeSet()].merge(w.changes) }
        firstDirtyAt = firstDirtyAt ?? Date()
    }

    /// Off-main write of the dirty set. One batch in flight at a time; a batch that arrives
    /// while one is being written waits and is flushed when that write completes.
    private func flush() {
        guard inFlight == nil, !pendingChanges.isEmpty else { return }
        let batch = takeBatch()
        guard !batch.isEmpty else { return }
        inFlight = batch
        let store = self.store
        let standDown = WriteStandDown()
        writeStandDown = standDown
        writeTask = Task.detached(priority: .utility) { [weak self] in
            var failure: Error? = nil
            do { try store.apply(batch, unlessCancelled: { standDown.isSignalled }) } catch { failure = error }
            await MainActor.run {
                guard let self else { return }
                self.inFlight = nil
                if self.writeStandDown === standDown { self.writeStandDown = nil }
                // Whether anything NEW arrived while this batch was being written, sampled before
                // a failure puts the batch back: a durable error (disk full, a corrupt database)
                // would otherwise loop fail → re-queue → flush forever, one log line and one
                // main-actor hop per turn of the spin. A failed batch is logged once and waits for
                // the next `markChanged` or `flushSave` to retry it (spec §3).
                let arrivedDuringWrite = !self.pendingChanges.isEmpty
                if let failure {
                    print("Conversation store write failed; will retry on the next change: \(failure)")
                    // A partial failure already committed everything not listed, so only the
                    // named conversations go back on the queue; anything else means the whole
                    // batch is unaccounted for.
                    if case ConversationStoreError.partialFailure(let failedIds) = failure {
                        let failed = Set(failedIds)
                        self.requeue(batch.filter { failed.contains($0.id) })
                    } else {
                        self.requeue(batch)
                    }
                    if arrivedDuringWrite { self.flush() }
                } else if !self.pendingChanges.isEmpty {
                    self.flush()
                }
                self.onWriteSettled?()
            }
        }
    }

    /// Writes everything pending synchronously, right now. `applicationWillTerminate` calls
    /// `_exit(0)` after this, which runs no atexit handlers and would kill the debounce task
    /// and any detached write (#62).
    ///
    /// An in-flight batch is folded back into `pendingChanges` rather than appended to the write,
    /// so every id is written exactly once from its CURRENT snapshot. Appending the in-flight
    /// batch instead would hand `apply` a stale snapshot, and the append paths truncate trailing
    /// rows — a detached write that took the writer lock after this one committed would delete the
    /// very rows we just wrote. The write's `WriteStandDown` flag is signalled (and its task
    /// cancelled) for the same reason; `apply` checks the flag under the writer lock and stands
    /// down. `inFlight` itself is left alone: the detached task's completion clears it.
    func flushSave() {
        saveTask?.cancel()
        writeStandDown?.signal()
        writeTask?.cancel()
        if let inFlight { requeue(inFlight) }
        let batch = takeBatch()
        guard !batch.isEmpty else { return }
        // Nothing to retry with: the process exits immediately after this on the quit path, so a
        // failure here is logged and lost. Every other write retries on the next change.
        do { try store.apply(batch) } catch { print("Conversation store flush failed: \(error)") }
    }
    
    /// 5b: refuses on the pinned conversation (spec §0.2). Final-review fix wave (#187): the two
    /// refusals `renameConversation` used to conflate into a single `Bool` are distinguished here so
    /// the dispatcher can tell the model (and a test can prove) which one happened — a stale or
    /// forged call naming a conversation that no longer exists is a different fact than Iris
    /// refusing to rename itself.
    enum RenameRefusal: Equatable {
        case noSuchConversation
        case pinned
    }

    /// #1829: the person names a session from its sidebar row. The name is its title, which the sidebar shows, and its
    /// card's name, which peers address (`name:`); its role, the address peers may already be using, never changes. A
    /// refusal is said in the session itself. Returns whether it was renamed.
    @discardableResult
    func renameSession(_ id: UUID, to raw: String) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return false }
        let name = IrisEngine.flattenCardField(raw.trimmingCharacters(in: .whitespacesAndNewlines), cap: IrisEngine.cardNameCap)
        let refusal: String?
        if conversations[idx].isPinned {
            refusal = "Iris keeps its name."
        } else if name.isEmpty {
            refusal = "a session's name can't be empty."
        } else if !SessionRoles.sessions(named: name, in: conversations, excluding: id).isEmpty {
            refusal = "another session is already named `\(name)`, and peers address sessions by name."
        } else if let role = SessionRoles.normalizedName(name), let holder = SessionRoles.holder(of: role, in: conversations),
                  holder != id {
            // dev-1's review: a bare `name` would then be two sessions, which send_to_session refuses.
            refusal = "`\(name)` is another session's role, and peers address sessions by role too."
        } else {
            refusal = nil
        }
        if let refusal {
            appendMessage(role: .system, content: "[session] Not renamed: " + refusal, to: id)
            // The minder's review: a refused rename from another row's menu would otherwise show nothing on screen.
            if let shown = selectedConversationId, shown != id, conversations.contains(where: { $0.id == shown }) {
                appendMessage(role: .system, content: "[session] `\(conversations[idx].title)` not renamed: " + refusal, to: shown)
            }
            return false
        }
        conversations[idx].title = name
        if conversations[idx].sessionCard != nil {
            conversations[idx].sessionCard?.name = name
        } else {
            conversations[idx].sessionCard = SessionCard(name: name, description: "")
        }
        markChanged(id, .metadata)
        return true
    }

    /// `nil` means the rename happened. Mirrors `archiveConversation`'s shape: check the refusal
    /// reasons in order, act only if there are none.
    @discardableResult
    func renameConversation(id: UUID, newTitle: String) -> RenameRefusal? {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return .noSuchConversation }
        guard !conversations[idx].isPinned else { return .pinned }
        conversations[idx].title = newTitle
        markChanged(id, .metadata)
        return nil
    }
    
    /// Set by `loadConversations()` when the legacy UserDefaults blob existed but could not be
    /// decoded, so `init` can surface it once a conversation exists to attach the notice to.
    private var legacyBlobUndecodable = false
    /// Set by `loadConversations()` when the legacy blob decoded fine but the write into the
    /// store failed (the live key is left in place by `LegacyConversationBlob` for a retry).
    private var legacyBlobImportFailed = false
    /// Set by `loadConversations()` when `store.loadAll()` itself threw (not a per-row skip).
    private var loadFailureHeadline: String? = nil
    /// #184: what retiring the old blob's settings keys did this launch, for its one-time notice.
    private var legacyRetirement = LegacyBlobRetirement.Outcome()

    /// #920 slice 3 (dev-2's #1375 review): whether launch failed to read the conversations at all, and
    /// which ones it could not read. The inbox's stale sweep must never read "not loaded" as "gone".
    var conversationLoadFailed: Bool { loadFailureHeadline != nil }
    var unloadedConversationIds: Set<UUID> {
        let loaded = Set(conversations.map(\.id))
        return Set(loadedSkippedRows.compactMap(\.conversationId)).union(loadedRepairFailed).subtracting(loaded)
    }

    /// #182 §5. `position` is assigned at INSERT and never changed, so the last row may well be an
    /// archived one — which would open every launch inside the collapsed section. Prefer the last
    /// active conversation; fall back to an archived one only when there is nothing else, in which
    /// case §6.2 un-archives it on the first thing sent.
    ///
    /// #187: nil when every persisted conversation is a background job run — those are never
    /// selected, not even as a last resort, so `init` creates a fresh one to open in instead.
    nonisolated static func selectLaunchConversation(_ loaded: [Conversation]) -> Conversation? {
        loaded.last(where: { $0.isSelectable }) ?? loaded.last(where: { $0.isUserFacing })
    }

    private func loadConversations() {
        // One-time move off the UserDefaults blob (spec §6). Cheap when there is no key. A
        // memory-fallback store returns `.storeUnavailable` and leaves the blob for a real one.
        let outcome = LegacyConversationBlob.migrateIfNeeded(into: store, defaults: IrisDefaults.store)
        if case .imported(let n) = outcome { print("Imported \(n) conversations from the legacy blob.") }
        if outcome == .undecodable { legacyBlobUndecodable = true }
        if outcome == .importFailed { legacyBlobImportFailed = true }

        do {
            let result = try store.loadAll()
            pendingContextWrites = (try? store.loadPendingWrites()) ?? []
            // #1281 review (dev-2, round 2): a groups read that throws as a WHOLE (a locked database,
            // a damaged table) must not be treated as "no groups" below — that would ungroup and
            // persist-ungroup every member on a transient failure. `canReconcileGroups` is true only
            // when the read itself succeeded; a row the read skipped internally and returned a
            // partial list for is still a real "this group is gone", and reconciles.
            var canReconcileGroups = true
            do { sidebarGroups = try store.loadSidebarGroups() }
            catch { sidebarGroups = []; canReconcileGroups = false }
            loadedSkippedRows = result.skipped
            loadedRepairFailed = result.repairFailed
            let (sanitized, roleNormalizationChanged) = Self.sanitizeLoaded(result.conversations)
            // #1281 review (dev-2): a conversation can carry a sidebarGroupId for a group whose row
            // is gone (quit between deleteSidebarGroup's in-memory ungroup and its row delete; an
            // unreadable group row `loadSidebarGroups` skipped) — invisible in both `ungrouped` and
            // `teams`, and exempt from the idle sweep forever. Cleared the same way role
            // normalization is: in memory here, then persisted so it does not recur every launch.
            let groupIds = Set(sidebarGroups.map(\.id))
            var danglingGroupCleared: Set<UUID> = []
            let loaded = sanitized.map { conv -> Conversation in
                guard canReconcileGroups, let gid = conv.sidebarGroupId, !groupIds.contains(gid) else { return conv }
                var fixed = conv
                fixed.sidebarGroupId = nil
                danglingGroupCleared.insert(conv.id)
                return fixed
            }
            self.conversations = loaded
            self.selectedConversationId = Self.selectLaunchConversation(loaded)?.id
            // #480 review item 5: persist the repair, not just this in-memory copy — otherwise
            // the loser of a duplicate-role (or invalid-role) cleanup keeps its stale role in the
            // store and can win it back at the next launch.
            for id in roleNormalizationChanged { markChanged(id, .metadata) }
            for id in danglingGroupCleared { markChanged(id, .metadata) }
            // A whole-table corruption can be thousands of rows; one line each would bury
            // everything else in the log.
            let logCap = 10
            for row in result.skipped.prefix(logCap) {
                print("Unreadable \(row.table) row (conversation \(row.conversationId?.uuidString ?? "?"), ordinal \(row.ordinal.map(String.init) ?? "-")): \(row.reason)")
            }
            if result.skipped.count > logCap {
                print("… and \(result.skipped.count - logCap) more unreadable row(s).")
            }
            // #469 §5.3: a closed request has nothing left to tell either side, and a message
            // that never expected a reply has nothing to wait for — both pruned here, once per
            // launch, rather than growing the ledger forever. An open request is kept regardless
            // of age. Best-effort; a failure here must not stop the app from finishing its load.
            try? store.peers.prune(before: Date().addingTimeInterval(-30 * 86_400))
            if LegacyBlobRetirement.isDue(storeOpened: store.openFailure == nil, loaded: true,
                                          volatileSettings: IrisDefaults.isVolatileCopy) {
                legacyRetirement = LegacyBlobRetirement.run(defaults: IrisDefaults.store,
                                                            recoveredDirectory: IrisPaths.default.recoveredDirectory,
                                                            force: outcome == .undecodable)
            }
            sweepArtifacts()
            launchInboxRedeliver = redeliverInboxAnswers()
        } catch {
            print("Failed to load conversations: \(error)")
            loadFailureHeadline = "\(error)"
        }
    }

    /// #469 §5.3: a request whose target goes away closes visibly — its sender is told, rather
    /// than left waiting on a session that will never answer.
    ///
    /// Routed the way `deliverEvent`/`deliverStoppedSubagentResult` route an event line: appended
    /// to the sender's transcript now, then either joined to history immediately (idle sender) or
    /// queued for the sender's own running turn to pick up (`enqueueEventLine` only drains at the
    /// destination's next model round — an idle sender would otherwise never see it, and it would
    /// be lost on quit).
    func closeRequestsToGone(_ id: UUID, verb: String) {
        let now = Date()
        let name = conversations.first { $0.id == id }.map { $0.sessionCard?.name ?? $0.title } ?? id.uuidString
        guard let closed = try? store.peers.closeOpenRequests(to: id, reason: "target \(verb)", at: now) else { return }
        for r in closed {
            let safeLine = "[Event] Session \"\(IrisEngine.flattenCardField(name, cap: IrisEngine.cardNameCap))\" \(verb); msg \(r.msgId) closed unanswered."
            appendMessage(role: .system, content: safeLine, to: r.fromSession)
            if hasTurnInFlight(for: r.fromSession) {
                enqueueEventLine(safeLine, for: r.fromSession)
            } else {
                appendContentToHistory(for: r.fromSession, content: Self.eventLineContent(safeLine))
            }
        }
        // #881: the other direction. A request this session sent is closed too, and its addressee, which
        // may be about to work on it, is told the same way, by a line in its transcript and history that
        // wakes nothing: nobody is waiting for its reply any more. One line per request up to a cap, then a
        // count, so a sender with many open requests does not fill the addressee's history.
        guard let orphaned = try? store.peers.closeOpenRequests(from: id, reason: "sender \(verb)", at: now) else { return }
        for (target, requests) in Dictionary(grouping: orphaned, by: \.toSession) where conversations.contains(where: { $0.id == target }) {
            let shown = requests.prefix(Self.orphanedRequestLines)
            var lines = shown.map { "[Event] Session \"\(IrisEngine.flattenCardField(name, cap: IrisEngine.cardNameCap))\" \(verb); msg \($0.msgId) closed: nobody is waiting for your reply." }
            if requests.count > shown.count {
                lines.append("[Event] \(requests.count - shown.count) more requests from that session closed the same way: nobody is waiting for your reply.")
            }
            for safeLine in lines {
                appendMessage(role: .system, content: safeLine, to: target)
                if hasTurnInFlight(for: target) {
                    enqueueEventLine(safeLine, for: target)
                } else {
                    appendContentToHistory(for: target, content: Self.eventLineContent(safeLine))
                }
            }
        }
    }

    /// How many closed requests from one departed sender are named to one addressee before the rest are counted (#881).
    static let orphanedRequestLines = 5

    /// #469 review item 4: `send_to_session` resolves and decides the send in `decidePeerSend`,
    /// then crosses an `await` (sanitisation) before the record lands in `peers.insert`. The user
    /// can archive or delete the target in that gap. `closeRequestsToGone` does not catch it — at
    /// the moment the user archives or deletes, this message's row does not exist yet, so there is
    /// nothing for it to close. Called right after the insert, so a request that expects a reply
    /// never sits open against a target that can no longer answer it. A no-op for a message that
    /// never expected a reply, or whose target is still active.
    func closeIfTargetGone(_ msgId: String, target: UUID) {
        guard let record = try? store.peers.message(msgId), record.isOpen,
              let reason = peerTargetGoneReason(target) else { return }
        _ = try? store.peers.close(msgId, reason: reason, at: Date())
    }

    /// Why a peer can no longer reach `target`, or nil while it is active: "target deleted" or
    /// "target archived", the reasons a request to it is closed with.
    func peerTargetGoneReason(_ target: UUID) -> String? {
        guard let c = conversations.first(where: { $0.id == target }) else { return "target deleted" }
        return c.isArchived ? "target archived" : nil
    }

    // MARK: - Slash Command Handlers

    private func handleSkillsCommand(_ trimmed: String, convId: UUID) {
        let args = trimmed.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            guard let self = self else { return }
            if args.hasPrefix("curate") {
                let engine = self.engine
                // Non-destructive by default (#48): `--apply` is what moves anything.
                let apply = SkillCurator.curateApplies(String(args.dropFirst("curate".count)))
                let report = await SkillCurator.shared.curateSkills(apply: apply, onSkillsChanged: { await engine?.invalidateSystemPrompt() })
                let markdown = SkillCurator.shared.formatReportMarkdown(report)
                self.emitCommandOutput(markdown, format: .markdown, to: convId)
            } else if args.hasPrefix("restore") {
                let engine = self.engine
                let name = String(args.dropFirst("restore".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let result = await SkillCurator.shared.restoreSkill(name: name, onSkillsChanged: { await engine?.invalidateSystemPrompt() })
                self.emitCommandOutput(SkillCurator.restoreMessage(result), format: .markdown, to: convId)
            } else if args.hasPrefix("new ") {
                let name = String(args.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                let templateBody = """
                # Overview
                Provide a clear summary of when to use this skill.

                # Steps
                1. Step one
                2. Step two

                # Pitfalls & Verification
                - Step verification criteria
                """
                let res = await self.engine.executor.createSkill(
                    name: name,
                    description: "Scaffolded skill '\(name)'",
                    body: templateBody
                )
                // The headline used to be unconditional, because before #284 this path could not
                // fail on the name. It can now, and a success line above an error reads as both.
                let scaffolded = res.hasPrefix("Successfully saved skill '")
                    || res.hasPrefix("Successfully updated skill '")
                self.emitCommandOutput(scaffolded ? "✨ Scaffolded skill template for **\(name)**.\n\(res)" : res,
                                       format: .markdown, to: convId)
            } else if args.hasPrefix("reload") {
                let skillArg = args.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
                await self.engine.invalidateSystemPrompt()
                let skills = await SkillManager.shared.listSkills()
                let body = skillArg.isEmpty
                    ? "Skill definitions reloaded from disk (\(skills.count) active). System prompt cache invalidated."
                    : "Reloaded skill '\(skillArg)'. System prompt cache invalidated."
                self.emitCommandOutput(body, format: .markdown, to: convId)
            } else if args.hasPrefix("show ") || args.hasPrefix("view ") {
                let name = String(args.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let body = await SkillManager.shared.readSkillBody(name: name) {
                    self.emitCommandOutput("### Skill: \(name)\n\n\(body)", format: .markdown, to: convId)
                } else {
                    self.emitCommandOutput("Skill '\(name)' not found.", format: .markdown, to: convId)
                }
            } else {
                let skills = await SkillManager.shared.listSkills()
                let body: String
                if skills.isEmpty {
                    body = "No skills are currently registered."
                } else {
                    let list = skills.map { skill -> String in
                        let line = "- **\(skill.name)** — \(skill.description)"
                        guard let warning = skill.warning else { return line }
                        return line + "\n  Warning: \(warning)"
                    }.joined(separator: "\n")
                    body = "**Registered skills (\(skills.count))**\n\n\(list)"
                }
                self.emitCommandOutput(body, format: .markdown, to: convId)
            }
        }
    }

    private func handleBundleCommand(_ trimmed: String, convId: UUID) {
        let args = trimmed.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        if args.hasPrefix("save ") {
            let rest = String(args.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = rest.split(separator: " ", maxSplits: 1).map { String($0) }
            guard parts.count == 2 else {
                emitCommandOutput("Usage: `/bundle save <name> skill1,skill2,...`", format: .markdown, to: convId)
                return
            }
            let name = parts[0]
            let skills = parts[1].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            let bundle = SkillBundle(name: name, description: "Custom bundle '\(name)'", skillNames: skills)
            do {
                try SkillBundleManager.shared.saveBundle(bundle)
                emitCommandOutput("Saved skill bundle **\(name)** (\(skills.joined(separator: ", "))).", format: .markdown, to: convId)
            } catch {
                emitCommandOutput("Failed to save bundle: \(error.localizedDescription)", format: .markdown, to: convId)
            }
        } else if !args.isEmpty {
            if args == "clear" || args == "off" {
                SkillBundleManager.shared.activeBundle = nil
                Task { [weak self] in
                    await self?.engine.invalidateSystemPrompt()
                    self?.emitCommandOutput("Cleared active skill bundle filter. All registered skills are now loaded.", format: .markdown, to: convId)
                }
            } else if let bundle = SkillBundleManager.shared.getBundle(name: args) {
                SkillBundleManager.shared.activeBundle = bundle
                Task { [weak self] in
                    await self?.engine.invalidateSystemPrompt()
                    self?.emitCommandOutput("Activated skill bundle **\(bundle.name)** (\(bundle.skillNames.joined(separator: ", "))). Context filtered & prompt cache updated.", format: .markdown, to: convId)
                }
            } else {
                emitCommandOutput("Bundle '\(args)' not found. Type `/bundle` to list saved bundles.", format: .markdown, to: convId)
            }
        } else {
            let bundles = SkillBundleManager.shared.listBundles()
            if bundles.isEmpty {
                emitCommandOutput("No skill bundles defined. Use `/bundle save <name> skill1,skill2` to create one.", format: .markdown, to: convId)
            } else {
                var body = "**Defined Skill Bundles (\(bundles.count))**\n\n"
                for b in bundles {
                    body += "• **\(b.name)**: \(b.skillNames.joined(separator: ", "))\n"
                }
                emitCommandOutput(body, format: .markdown, to: convId)
            }
        }
    }

    /// The `/jobs` listing itself, once the coordinator has answered: every other figure is a
    /// synchronous ledger read, rendered by `JobsCommand.render`.
    private func emitJobsListing(ledger: JobLedger, absorbed: [UUID: AbsorbedCounts]?, to convId: UUID) {
        do {
            let now = Date()
            let jobs = try ledger.jobs()
            var lastRuns: [UUID: JobRun] = [:]
            var lastBursts: [UUID: WatchSummary] = [:]
            var lastPosted: [UUID: Date] = [:]
            for job in jobs {
                lastRuns[job.id] = try ledger.runs(jobId: job.id, limit: 1).first
                // #330: a script job posts only on a change, so "last posted" is its own column.
                if job.action.scriptSpec != nil { lastPosted[job.id] = try ledger.lastPosted(jobId: job.id) }
                // Only a watch has a burst to report; the query is skipped for the rest.
                if case .fsEvent = job.trigger {
                    lastBursts[job.id] = try ledger.lastWatchSummary(jobId: job.id)
                }
            }
            // What each job has spent today and how hard it has been running (§0.1), against
            // the same limits admission resolves. Read leniently — a figure that will not come
            // back leaves its column blank rather than costing the listing.
            let usage = JobsCommand.usageSnapshot(jobs: jobs, ledger: ledger,
                                                  config: ConfigManager.shared, now: now)
            // Read after `jobs()`: that call is what publishes the skipped-row count.
            let body = JobsCommand.render(jobs: jobs, lastRuns: lastRuns, usage: usage,
                                          unacknowledged: try ledger.unacknowledgedFailures(),
                                          unreadableJobs: ledger.unreadableJobCount, now: now,
                                          lastBursts: lastBursts, absorbed: absorbed, lastPosted: lastPosted)
            emitCommandOutput(body, format: .markdown, to: convId)
        } catch {
            emitCommandOutput("Could not read the jobs: \(error).", format: .markdown, to: convId)
        }
    }

    /// The URL trigger link `/jobs url … on` just minted, shown once in `URLTriggerLinkSheet`
    /// (plan note 17). Transient: never on a `Codable` type, never persisted, never logged, and
    /// cleared when the sheet closes or the trigger is turned off.
    var revealedURLTrigger: RevealedURLTrigger?

    /// Test seam: where `/jobs url … on` gets its token, so a test can force a digest collision
    /// or a failed random source.
    @ObservationIgnored var urlTriggerTokenSource: () -> String? = { URLTriggerToken.generate() }

    /// `/jobs` (#187 §9). Works in every conversation, pinned or not, and never starts a turn:
    /// everything it says comes from the ledger through `JobsCommand`'s pure rendering. The
    /// ledger calls are synchronous, so the answer is in the transcript before this returns —
    /// except the listing, which first awaits the watch coordinator for the absorbed totals (§6) —
    /// only the watcher reload after a delete is deferred.
    /// Test seam (#366): the most recent `/jobs` listing hop, so a test can await the listing
    /// instead of polling a wall clock that a busy main actor makes meaningless.
    @ObservationIgnored private(set) var jobsListingTask: Task<Void, Never>? = nil

    /// D6 decisions 12-13: one refusal line per job (or per `unmatched`) per hour, updated with a
    /// running count at most once a second. Written only by `RunJobURLHandling.swift`.
    @ObservationIgnored var urlRefusalLines: [String: URLRefusalLine] = [:]
    /// Schedules a coalesced refusal line's catch-up, on a dispatch queue. A seam for tests.
    @ObservationIgnored var urlRefusalFlushTimer = URLTimer.dispatch
    /// The lines with a catch-up already scheduled. Written only by `RunJobURLHandling.swift`.
    @ObservationIgnored var urlRefusalFlushPending: Set<String> = []
    /// Each job's outstanding URL fires (in flight, or held by the `queue` policy), counted by
    /// the limit until their runs have started. Written only by `RunJobURLHandling.swift`.
    @ObservationIgnored var urlFireBatches: [UUID: URLFireBatch] = [:]
    /// The clock the URL limit and the coalescing window read. A seam for tests.
    @ObservationIgnored var urlClock: @Sendable () -> Date = { Date() }
    /// Test seam: the most recent URL fire, so a test can await it.
    @ObservationIgnored var urlFireTask: Task<JobRunner.Admission?, Never>?
    /// D2: links held until the job bookkeeping is done. Written only by `RunJobURLIntake.swift`.
    @ObservationIgnored var urlIntake: RunJobURLIntake = .starting([])
    /// Whether `start()` has run in this process; `startOnce()` reads it.
    @ObservationIgnored private(set) var engineStarted = false
    /// What `start()` does with the engine. A seam for tests, which must not load plugins or MCP.
    @ObservationIgnored var launchEngine: @MainActor (IrisEngine) -> Void = { engine in
        Task { await engine.start() }
    }

    /// `/jobs enable` and `/jobs disable` (#590): the `enabled` flag through the ledger, by the
    /// same exact-name lookup as `pause` and `resume`.
    private func setJobEnabled(named name: String, _ enabling: Bool, ledger: JobLedger, to convId: UUID) {
        do {
            guard let job = try ledger.job(named: name) else {
                emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                return
            }
            guard job.enabled != enabling else {
                emitCommandOutput("**\(job.name)** is already \(enabling ? "enabled" : "disabled").",
                                  format: .markdown, to: convId)
                return
            }
            var updated = job
            updated.enabled = enabling
            if enabling { updated.nextFireAt = JobScheduler.nextFire(for: job.trigger, after: Date()) }
            try ledger.setEnabled(jobId: job.id, enabled: enabling, nextFireAt: updated.nextFireAt)
            refreshLedgerAttention()
            emitCommandOutput(enabling ? JobsCommand.enabledText(updated, now: Date()) : JobsCommand.disabledText(updated),
                              format: .markdown, to: convId)
        } catch {
            emitCommandOutput("Could not \(enabling ? "enable" : "disable") that job: \(error).",
                              format: .markdown, to: convId)
        }
    }

    /// #812: `/jobs exempt|unexempt <name> <tool>`, the person's edit of a job's exemptions after
    /// creation. Adding one states what it lets the job do, in the creation card's own sentence.
    private func handleExemptCommand(name: String, tool: String, adding: Bool, ledger: JobLedger, convId: UUID) async {
        let readOnlyMCP = adding && JobProfile.isMCPTool(tool) ? await MCPManager.shared.readOnlyToolNames() : []
        do {
            guard var job = try ledger.job(named: name) else {
                emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                return
            }
            var names = job.policy.outboundExemptions
            if adding {
                if let refusal = OutboundTools.exemptionRefusal([tool], profile: job.profile, readOnlyMCPTools: readOnlyMCP) {
                    emitCommandOutput(refusal.text.replacingOccurrences(of: "Not created: ", with: "Not exempted: "),
                                      format: .markdown, to: convId)
                    return
                }
                if !names.contains(tool) { names.append(tool) }
            } else {
                guard names.contains(tool) else {
                    emitCommandOutput("**\(job.name)** has no exemption for `\(tool)`.", format: .markdown, to: convId)
                    return
                }
                names.removeAll { $0 == tool }
            }
            job.policy.outboundExemptions = names.sorted()
            let outcome = try ledger.upsert(job)
            // A policy change turns a job's link off, as `/jobs url` documents.
            if outcome.urlTriggerCleared { announceURLTriggerCleared(jobId: job.id, jobName: job.name) }
            emitCommandOutput(adding
                ? "Exempted `\(tool)` for **\(job.name)**. \(OutboundTools.exemptionSentence(tool)) `/jobs unexempt \(job.name) \(tool)` removes it."
                : "Removed the exemption for `\(tool)` from **\(job.name)**: once a run has read untrusted content, that tool is refused again.",
                format: .markdown, to: convId)
        } catch {
            emitCommandOutput("Could not change that job's exemptions: \(error).", format: .markdown, to: convId)
        }
    }

    private func handleJobsCommand(_ trimmed: String, convId: UUID) {
        let ledger = store.ledger
        switch JobsCommand.parse(trimmed) {
        case .usage:
            emitCommandOutput(JobsCommand.usageText, format: .markdown, to: convId)

        case .list:
            // The one half of the listing that is not in the ledger — what each watch has absorbed
            // since launch — lives in the coordinator's memory (§6), so the listing is a hop away.
            // `nil` when this process has no coordinator, and the watch line prints `—`.
            let engine = self.engine
            jobsListingTask = Task { [weak self] in
                let absorbed = await engine?.watchCoordinator()?.absorbedSinceLaunch()
                self?.emitJobsListing(ledger: ledger, absorbed: absorbed, to: convId)
            }

        case .ack(let runId):
            do {
                switch try JobsCommand.resolveRun(runId, in: ledger) {
                case .none:
                    emitCommandOutput("No run matching '\(runId)'.", format: .markdown, to: convId)
                case .ambiguous:
                    emitCommandOutput("Ambiguous run id prefix.", format: .markdown, to: convId)
                case .found(let id):
                    try ledger.acknowledge(runId: id, at: Date())
                    withdrawCardBanner(runId: id)
                    refreshLedgerAttention()
                    let short = id.uuidString.lowercased().prefix(8)
                    emitCommandOutput("Acknowledged run \(short).", format: .markdown, to: convId)
                }
            } catch {
                emitCommandOutput("Could not acknowledge that run: \(error).", format: .markdown, to: convId)
            }

        case .pause(let name):
            do {
                guard let job = try ledger.job(named: name) else {
                    emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                    return
                }
                // #693: a gate waiting for review stays that way; an owner's pause over it would
                // let `/jobs resume` lift it with no review.
                if Self.reviewPauseReasons.contains(job.pausedReason ?? "") {
                    emitCommandOutput(Self.gateNeedsReviewResume(job.name), format: .markdown, to: convId)
                    return
                }
                try ledger.setPaused(jobId: job.id, reason: JobsCommand.pausedByUserReason)
                refreshLedgerAttention()
                emitCommandOutput("Paused **\(job.name)**. `/jobs resume \(job.name)` puts it back.",
                                  format: .markdown, to: convId)
            } catch {
                emitCommandOutput("Could not pause that job: \(error).", format: .markdown, to: convId)
            }

        case .resume(let name):
            do {
                guard let job = try ledger.job(named: name) else {
                    emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                    return
                }
                // #693: only a re-schedule lifts this pause, since that is what shows the person
                // the script (ruling a: an unreviewed script doesn't run).
                if Self.reviewPauseReasons.contains(job.pausedReason ?? "") {
                    emitCommandOutput(Self.gateNeedsReviewResume(job.name), format: .markdown, to: convId)
                    return
                }
                // Both fields, always: a job paused off the end of the retry ladder that kept its
                // attempt count would pause again on its very next failure (§4).
                let next = JobScheduler.nextFire(for: job.trigger, after: Date())
                try ledger.setPaused(jobId: job.id, reason: nil)
                try ledger.setRetry(jobId: job.id, attempt: 0, nextFireAt: next)
                refreshLedgerAttention()
                var resumed = job
                resumed.pausedReason = nil
                resumed.retryAttempt = 0
                resumed.nextFireAt = next
                emitCommandOutput("Resumed **\(job.name)** · next \(JobsCommand.nextText(for: resumed, now: Date())).",
                                  format: .markdown, to: convId)
            } catch {
                emitCommandOutput("Could not resume that job: \(error).", format: .markdown, to: convId)
            }

        case .enable(let name):
            setJobEnabled(named: name, true, ledger: ledger, to: convId)

        case .disable(let name):
            setJobEnabled(named: name, false, ledger: ledger, to: convId)

        case .run(let name):
            do {
                guard let job = try ledger.job(named: name) else {
                    emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                    return
                }
                runJobByHand(job: job, origin: .manual, announceTo: convId)
            } catch {
                emitCommandOutput("Could not run that job: \(error).", format: .markdown, to: convId)
            }

        case .reschedule(let name, let cron, let timeZone):
            do {
                guard let job = try ledger.job(named: name) else {
                    if let six = JobsCommand.sixFieldReading(name: name, cron: cron),
                       try ledger.job(named: six.name) != nil {
                        emitCommandOutput(JobsCommand.sixFieldRefusal(name: six.name, cron: six.cron),
                                          format: .markdown, to: convId)
                    } else {
                        emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                    }
                    return
                }
                switch JobsCommand.rescheduledTrigger(for: job, cron: cron, timeZone: timeZone,
                                                      defaultTimeZone: TimeZone.current.identifier) {
                case .failure(let message):
                    emitCommandOutput(message.text, format: .markdown, to: convId)
                case .success(let trigger):
                    var updated = job
                    updated.trigger = trigger
                    // The scheduler's own computation, as `/jobs resume` uses. A pending retry is
                    // dropped with the old cadence: its time belonged to the schedule just replaced.
                    updated.nextFireAt = JobScheduler.nextFire(for: trigger, after: Date())
                    updated.retryAttempt = 0
                    // #693: a review pause survives a reschedule. Replaced by "unmatchable" here, a
                    // second reschedule with a good cron would clear it with no review (dev-1).
                    if Self.reviewPauseReasons.contains(job.pausedReason ?? "") {
                        updated.pausedReason = job.pausedReason
                    } else if updated.nextFireAt == nil {
                        updated.pausedReason = JobScheduler.unmatchableReason
                    } else if updated.pausedReason == JobScheduler.unmatchableReason {
                        updated.pausedReason = nil
                    }
                    // A cron that never matches replaces even the owner's pause, and lifting that
                    // pause turns the link off (`JobLedger.upsert`): said like every other clear.
                    let outcome = try ledger.upsert(updated)
                    emitCommandOutput(JobsCommand.rescheduledText(updated), format: .markdown, to: convId)
                    if outcome.urlTriggerCleared { announceURLTriggerCleared(jobId: job.id, jobName: job.name) }
                }
            } catch {
                emitCommandOutput("Could not reschedule that job: \(error).", format: .markdown, to: convId)
            }

        case .url(let name, let setting):
            handleURLTriggerCommand(name: name, setting: setting, ledger: ledger, convId: convId)

        case .exempt(let name, let tool):
            Task { await handleExemptCommand(name: name, tool: tool, adding: true, ledger: ledger, convId: convId) }
        case .unexempt(let name, let tool):
            Task { await handleExemptCommand(name: name, tool: tool, adding: false, ledger: ledger, convId: convId) }

        case .delete(let name):
            do {
                guard let job = try ledger.job(named: name) else {
                    emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                    return
                }
                // A run in flight is writing into rows this would delete under it: the runner
                // would then fail its `finish` with `unknownRun`, and the person would have
                // deleted a job without being told anything about the work that was happening.
                // Refusing is recoverable in a way that is not — the run ends on its own, or the
                // next launch interrupts it (`closeRunningRuns`).
                guard try ledger.runCount(jobId: job.id, status: .running) == 0 else {
                    emitCommandOutput("'\(job.name)' is running; wait for it to finish or let it be interrupted at next launch.",
                                      format: .markdown, to: convId)
                    return
                }
                // The runs go with the job (the `job_runs` foreign key cascades); their transcripts
                // do not — those are ordinary conversations, and retention clears them on its own
                // schedule rather than this command deleting a person's evidence out from under a
                // card they are still reading.
                let runCount = try ledger.runCount(jobId: job.id)
                try ledger.delete(jobId: job.id)
                // #330: its fingerprint goes with it, so the item doesn't collect dead ones.
                if let keychain = scriptKeychain { ScriptFingerprints.forget(jobId: job.id, keychain: keychain) }
                refreshLedgerAttention()
                withdrawRevealedURLTrigger(jobId: job.id)
                forgetURLState(jobId: job.id)
                // The delete fires the ledger's `onJobsChanged` hook, which drops the job's
                // subscriber and stops its stream if nothing else is watching that directory. What
                // the hook cannot reach is the runner's own memory of a fire it held for this job.
                let engine = self.engine
                Task { await engine?.jobRunner()?.forget(jobId: job.id) }
                emitCommandOutput("Deleted **\(job.name)** and its \(runCount) run(s). Transcripts are left for retention to clear.",
                                  format: .markdown, to: convId)
            } catch {
                emitCommandOutput("Could not delete that job: \(error).", format: .markdown, to: convId)
            }
        }
    }

    /// `/jobs url <name> [on|off]` (D6 decisions 9 and 10). Plan note 17: only the token's digest
    /// is stored, and the link never passes through `appendMessage`, `ConversationStore` or a log.
    /// It lives in `revealedURLTrigger` until the sheet closes; the conversation keeps a redacted
    /// line. A failure prints fixed words, never the error, which can be a raw SQLite message.
    private func handleURLTriggerCommand(name: String, setting: Bool?, ledger: JobLedger, convId: UUID) {
        let job: Job
        do {
            guard let found = try ledger.job(named: name) else {
                emitCommandOutput("No job named '\(name)'.", format: .markdown, to: convId)
                return
            }
            job = found
        } catch {
            emitCommandOutput("Could not read the jobs table. Nothing changed.", format: .markdown, to: convId)
            return
        }
        switch setting {
        case nil:
            emitCommandOutput(JobsCommand.urlStatusText(job), format: .markdown, to: convId)
        case false?:
            do {
                try ledger.setURLTrigger(jobId: job.id, tokenHash: nil)
            } catch {
                emitCommandOutput(JobsCommand.urlChangeFailedText(job), format: .markdown, to: convId)
                return
            }
            withdrawRevealedURLTrigger(jobId: job.id)
            emitCommandOutput(JobsCommand.urlOffText(job), format: .markdown, to: convId)
        case true?:
            // Two attempts: a digest another job holds fails the unique index, and a fresh token
            // cures that. A second collision means the random source is not random; stop there.
            for attempt in 1...2 {
                guard let token = urlTriggerTokenSource() else {
                    emitCommandOutput("Could not make a link for **\(job.name)**: the system's random source failed. Nothing changed.",
                                      format: .markdown, to: convId)
                    return
                }
                do {
                    try ledger.setURLTrigger(jobId: job.id, tokenHash: URLTriggerToken.digest(token))
                } catch {
                    if attempt == 1 && JobLedger.isURLTokenHashCollision(error) { continue }
                    emitCommandOutput(JobsCommand.urlChangeFailedText(job), format: .markdown, to: convId)
                    return
                }
                revealedURLTrigger = RevealedURLTrigger(jobId: job.id, jobName: job.name,
                                                        url: RunJobURL.url(token: token, identity: .current))
                emitCommandOutput(JobsCommand.urlOnText(job), format: .markdown, to: convId)
                return
            }
        }
    }

    /// Closes the link sheet when it shows `jobId`'s link, which `off`, `delete` or a model's
    /// change (`announceURLTriggerCleared`) just killed.
    /// Ends the reveal of one link, and only that one: a sheet that disappears because a newer
    /// reveal replaced it must not take the newer one with it.
    func endURLTriggerReveal(_ id: UUID) {
        if revealedURLTrigger?.id == id { revealedURLTrigger = nil }
    }

    private func withdrawRevealedURLTrigger(jobId: UUID) {
        if revealedURLTrigger?.jobId == jobId { revealedURLTrigger = nil }
    }

    /// D6 decision 11's line in Iris, when a change turned a job's URL trigger off.
    nonisolated static func urlTriggerClearedLine(_ name: String) -> String {
        "URL trigger for \(name) turned off: the job was changed. `/jobs url \(name) on` makes a new link."
    }

    /// Said once the ledger has cleared the trigger. The sheet goes too: its link is dead.
    func announceURLTriggerCleared(jobId: UUID, jobName: String) {
        withdrawRevealedURLTrigger(jobId: jobId)
        appendMessage(role: .system, content: Self.urlTriggerClearedLine(jobName), to: activityConversationId())
    }

    private func handleJourneyCommand(convId: UUID) {
        Task { [weak self] in
            guard let self = self else { return }
            let items = await JourneyManager.shared.buildTimeline()
            let markdown = JourneyManager.shared.formatTimelineMarkdown(items: items)
            self.emitCommandOutput(markdown, format: .markdown, to: convId)
        }
    }

    private func handleRulesCommand(_ trimmed: String, convId: UUID) {
        let args = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            guard let self = self else { return }
            if args == "reload" {
                await self.engine.invalidateSystemPrompt()
                self.emitCommandOutput(IrisPaths.standard.agentFacing("Custom rules reloaded from `~/.iris/rules/`. System prompt cache invalidated."), format: .markdown, to: convId)
            } else {
                let custom = await SkillManager.shared.loadCustomRules()
                let body = custom.isEmpty
                    ? IrisPaths.standard.agentFacing("No custom rules found in `~/.iris/rules/`.")
                    : "**Active Custom Rules:**\n\(custom)"
                self.emitCommandOutput(body, format: .markdown, to: convId)
            }
        }
    }

    // MARK: /loop (#190)

    /// When each conversation's next loop tick is due, for the chip. Wall time, for display only:
    /// the tick itself waits on uptime (`UptimeWait`).
    var loopNextTick: [UUID: Date] = [:]
    /// A self-paced loop's next delay, set by `schedule_next_tick` and taken when the next tick is
    /// armed (#190 PR 2). Transient: a loop comes back paused after a relaunch, or resumes with a fresh first tick (#1424).
    @ObservationIgnored var loopRequestedDelay: [UUID: Double] = [:]

    /// #1423 (planner's ruling): when each conversation's next loop tick is due, on uptime. An interval loop's is its last
    /// tick's start plus the interval, but never sooner than `loopRestSeconds` after that tick ended, so a tick that
    /// outlasts its interval doesn't run the next back to back. A self-paced loop's is what the model last asked for, from
    /// the end of the turn that asked. A turn that isn't a tick keeps it: a peer writing more often than the interval used
    /// to push every tick back, so the loop's own prompt never ran. Cleared to be taken afresh at the next arm (a
    /// self-paced tick, `schedule_next_tick`, resume). Not for an alarm, which keeps its own early return in
    /// `armLoopTick`. Transient: a relaunched loop comes back paused, or resumes with its first tick set afresh (#1424).
    @ObservationIgnored var loopDue: [UUID: (loopId: UUID, at: SuspendingClock.Instant)] = [:]
    /// An interval loop's tick that has started and whose end hasn't armed the next one yet (#1423).
    @ObservationIgnored var loopTickStarted: [UUID: (loopId: UUID, at: SuspendingClock.Instant)] = [:]
    /// The least rest after an interval loop's tick ends, the shortest interval `/loop` takes. A test shortens it.
    @ObservationIgnored var loopRestSeconds: Double = ConversationLoop.minimumInterval

    /// When the next tick of `loop` fires: its due time (taken now when there is none), and never sooner than `notBefore`
    /// seconds from now. A due time that has passed fires at once, once: a missed tick has no catch-up burst.
    func loopFireTime(for id: UUID, loop: ConversationLoop, delay: Double, notBefore: Double = 0) -> SuspendingClock.Instant {
        let now = SuspendingClock().now
        let due: SuspendingClock.Instant
        if loop.isAlarm {
            due = now + .seconds(delay)
        } else if let started = loopTickStarted.removeValue(forKey: id), started.loopId == loop.id {
            // The tick's own turn ending: an interval from its start, with at least the rest from now.
            due = max(started.at + .seconds(loop.intervalSeconds), now + .seconds(loopRestSeconds))
            loopDue[id] = (loop.id, due)
        } else if let kept = loopDue[id], kept.loopId == loop.id {
            due = kept.at
        } else {
            due = now + .seconds(delay)
            loopDue[id] = (loop.id, due)
        }
        return max(due, now + .seconds(notBefore))
    }

    /// #1429: the loops whose profile's model was unavailable and that have already said so in the Inbox, so a loop
    /// paused, resumed and paused again for the same reason raises one item, not one per tick. Transient.
    @ObservationIgnored var loopModelNoticesRaised: Set<UUID> = []

    /// `schedule_next_tick`: records the clamped delay for this conversation's self-paced loop, or
    /// nil when it has none (the dispatcher's refusal).
    func scheduleNextLoopTick(for id: UUID, requested: Double) -> String? {
        guard conversations.first(where: { $0.id == id })?.loop?.selfPaced == true else { return nil }
        let (seconds, result) = ConversationLoop.clampedDelay(requested.isFinite ? requested : ConversationLoop.selfPacedDefault)
        loopRequestedDelay[id] = seconds
        // The turn that reschedules moves the due time; one that doesn't keeps it (#1423).
        loopDue[id] = nil
        return result
    }

    /// `set_alarm` (#1022): a one-tick alarm in `id`, replacing an earlier alarm. The answer is the
    /// tool's result: what was set, or why not. The slot is the conversation's one loop, so a
    /// person's `/loop` is never replaced from here.
    func setAlarm(for id: UUID, requested: Double, note: String) -> String {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return "Not set: no such conversation." }
        let conv = conversations[idx]
        if let running = conv.loop, !running.isAlarm {
            return "Not set: a /loop is running in this conversation (\(running.cadence): \(running.prompt)). Its ticks already do the waiting; `/loop stop` ends it."
        }
        if let refusal = loopRefusal(conv, forAlarm: true) { return "Not set: " + refusal }
        let (seconds, result) = ConversationLoop.clampedAlarmDelay(requested)
        let trimmed = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ConversationLoop.alarmNoteLimit))
        let alarm = ConversationLoop.alarm(note: trimmed.isEmpty ? "see what you were waiting for" : trimmed, delaySeconds: seconds)
        let replaced = conv.loop
        conversations[idx].loop = alarm
        loopRequestedDelay[id] = nil
        markChanged(id, .metadata)
        appendMessage(role: .system, content: "⏰ \(alarm.cadence): \(alarm.prompt)", to: id)
        armLoopIfIdle(id)
        return result + (replaced != nil ? " This replaces the alarm that was set." : "")
            + " It wakes this conversation with a new turn, so end this turn rather than waiting. It does not survive quitting Iris: after a relaunch it comes back paused."
    }

    /// The delay before `loop`'s next tick: its interval, or for a self-paced loop the delay asked
    /// for since the last tick started, else the default. Read, not taken: a chat turn between
    /// ticks re-arms at the same pace; the request is cleared as the next tick starts (#684 review).
    func nextLoopDelay(for id: UUID, loop: ConversationLoop) -> Double {
        guard loop.selfPaced else { return loop.intervalSeconds }
        return loopRequestedDelay[id] ?? ConversationLoop.selfPacedDefault
    }
    /// Where reviewed scripts' fingerprints live (#330): the guarded config's Keychain, so a test
    /// that injects one records into and forgets from its own. Nil only in #678's legacy mode.
    @ObservationIgnored private(set) var scriptKeychain: KeychainManager?

    private func handleLoopCommand(_ arguments: String, convId: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == convId }) else { return }
        let conv = conversations[idx]
        switch ConversationLoop.parse(arguments) {
        case .invalid(let why):
            appendMessage(role: .system, content: why, to: convId)
        case .status:
            appendMessage(role: .system, content: loopStatus(conv.loop), to: convId)
        case .stop:
            appendMessage(role: .system, content: clearLoop(for: convId) ? "Loop stopped." : "No loop is running here.", to: convId)
        case .pause:
            guard conv.loop != nil else { appendMessage(role: .system, content: "No loop is running here.", to: convId); return }
            pauseLoop(for: convId)
        case .resume:
            guard conv.loop != nil else { appendMessage(role: .system, content: "No loop is running here. " + ConversationLoop.usage, to: convId); return }
            resumeLoop(for: convId)
        case .start(let interval, let prompt, let unattended, let ticks, let resumeOnLaunch):
            if let refusal = loopRefusal(conv) {
                appendMessage(role: .system, content: refusal, to: convId)
                return
            }
            let loop = ConversationLoop(prompt: prompt, intervalSeconds: interval, cap: ticks ?? max(1, ConfigManager.shared.loopTickCap),
                                        unattended: unattended, resumeOnLaunch: resumeOnLaunch)
            startLoop(loop, in: convId)
        case .startSelfPaced(let prompt, let unattended, let ticks, let resumeOnLaunch):
            if let refusal = loopRefusal(conv) {
                appendMessage(role: .system, content: refusal, to: convId)
                return
            }
            let loop = ConversationLoop(prompt: prompt, intervalSeconds: ConversationLoop.selfPacedMinimum,
                                        cap: ticks ?? max(1, ConfigManager.shared.loopTickCap), selfPaced: true, unattended: unattended,
                                        resumeOnLaunch: resumeOnLaunch)
            startLoop(loop, in: convId)
        case .setTicks(let n):
            // Typed only (`sendMessage`): N more ticks from now, the count so far kept, so a tick's number reads on.
            guard let loop = conversations[idx].loop, !loop.isAlarm else {
                appendMessage(role: .system, content: "No loop is running here. " + ConversationLoop.usage, to: convId); return
            }
            conversations[idx].loop?.cap = (loop.cap - loop.ticksLeft) + n
            conversations[idx].loop?.ticksLeft = n
            markChanged(convId, .metadata)
            appendMessage(role: .system, content: "This loop now runs \(n) more tick\(n == 1 ? "" : "s").", to: convId)
        case .setUnattended(let on):
            guard conversations[idx].loop?.isAlarm == false else {
                appendMessage(role: .system, content: "No loop is running here. " + ConversationLoop.usage, to: convId); return
            }
            conversations[idx].loop?.unattended = on
            markChanged(convId, .metadata)
            appendMessage(role: .system, content: on ? UnattendedLoop.turnedOnNotice : UnattendedLoop.turnedOffNotice, to: convId)
        case .setDailyCap(let tokens):
            // Reached only from the composer (`sendMessage`): a tick, a peer or a tool never sets a cap (planner, #1425 B).
            guard conversations[idx].loop?.isAlarm == false else {
                appendMessage(role: .system, content: "No loop is running here. " + ConversationLoop.usage, to: convId); return
            }
            setLoopDailyCap(tokens, in: convId)
            appendMessage(role: .system, content: "This loop now warns you in the Inbox once it spends more than \(ConversationLoop.describe(tokens: tokens)) weighted tokens in a day. It never stops the loop.", to: convId)
        case .setResumeOnLaunch(let on):
            // Typed only: a tick, a peer or a tool never reaches `handleLoopCommand` (#1424).
            guard conversations[idx].loop?.isAlarm == false else {
                appendMessage(role: .system, content: "No loop is running here. " + ConversationLoop.usage, to: convId); return
            }
            conversations[idx].loop?.resumeOnLaunch = on
            markChanged(convId, .metadata)
            appendMessage(role: .system, content: on ? LoopResume.turnedOnNotice : LoopResume.turnedOffNotice, to: convId)
        }
    }

    /// `applicationWillTerminate`'s save: the pending write, and then the mark that this quit was clean, so a loop that
    /// resumes on launch isn't held back as if Iris had crashed mid-turn (#1424).
    func flushSaveForTermination() {
        flushSave()
        loopLaunchGuard.cleanQuit()
    }

    /// #1424: what `LoopLaunchGuard` records; injectable so a test keeps its own file.
    @ObservationIgnored lazy var loopLaunchGuard = LoopLaunchGuard()

    /// #1424: only a launch that announces itself (the app's window, never `--run-job`) resumes loops.
    @ObservationIgnored private(set) var launchResumesLoops = false

    /// #1424: after a launch, resumes every loop marked to, each first tick staggered (`firstTickAfterLaunch`). A loop
    /// whose conversation had a turn running when the previous launch ended uncleanly stays paused and says why: the
    /// crash-loop guard (planner). Returns how many resumed.
    @discardableResult
    func resumeLoopsAfterLaunch(unfinished: Set<UUID>? = nil) -> Int {
        let unfinished = unfinished ?? loopLaunchGuard.takeUnfinished()
        var resumed = 0
        for c in conversations {
            guard let loop = c.loop, loop.resumeOnLaunch, loop.paused, !loop.isAlarm else { continue }
            if unfinished.contains(c.id) {
                appendMessage(role: .system, content: LoopResume.notResumedNotice, to: c.id)
                continue
            }
            guard loopRefusal(c) == nil, let idx = conversations.firstIndex(where: { $0.id == c.id }) else { continue }
            let first = loop.firstTickAfterLaunch(index: resumed)
            conversations[idx].loop?.paused = false
            loopDue[c.id] = (loop.id, SuspendingClock().now + .seconds(first))
            markChanged(c.id, .metadata)
            appendMessage(role: .system, content: LoopResume.resumedNotice(firstTickIn: first), to: c.id)
            armLoopIfIdle(c.id)
            resumed += 1
        }
        if resumed > 0, let target = selectedConversationId {
            appendLaunchNotice("↻ \(resumed) loop\(resumed == 1 ? "" : "s") resumed after relaunch (resume on launch is on).", to: target)
        }
        return resumed
    }

    /// #1425 B: sets the loop's daily cap. A cap above today's spend lets that cap warn again today.
    func setLoopDailyCap(_ tokens: Int, in id: UUID, now: Date = Date(), calendar: Calendar = .current) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), var loop = conversations[idx].loop else { return }
        loop.dailyCap = tokens
        if loop.spent(on: calendar.startOfDay(for: now)) <= tokens { loop.warnedDay = nil }
        conversations[idx].loop = loop
        markChanged(id, .metadata)
    }

    /// #1425 B: adds a tick's weighted spend to its loop's day, starting a new day at local midnight. Returns true the
    /// first time that day's spend passes the cap, when the one warning is due. Warn-only: nothing here stops a tick.
    @discardableResult
    func noteLoopSpend(_ weighted: Int, in id: UUID, loopId: UUID, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), var loop = conversations[idx].loop,
              loop.id == loopId, !loop.isAlarm else { return false }
        let day = calendar.startOfDay(for: now)
        if loop.spentDay != day { loop.spentDay = day; loop.spentToday = 0 }
        loop.spentToday += max(0, weighted)
        let warn = loop.spentToday > loop.dailyCap && loop.warnedDay != day
        if warn { loop.warnedDay = day }
        conversations[idx].loop = loop
        markChanged(id, .metadata)
        return warn
    }

    /// Why `/loop` cannot start in `conv`, or nil. An alarm (#1022) is one tick, so the pinned
    /// conversation may hold one: the fill-up this guards against is a loop's many ticks.
    func loopRefusal(_ conv: Conversation, forAlarm: Bool = false) -> String? {
        if conv.isPinned && !forAlarm {
            return "Iris can't run a loop: it's the conversation your memory and `/new` work from, and a loop would fill it with ticks. Start one in another conversation."
        }
        if conv.isBackground || conv.isSubagent || conv.isGuest {
            return "A loop needs someone to talk to, so it runs only in a conversation of your own."
        }
        if let goal = conv.activeGoal {
            return "A goal is running in this conversation (\"\(goal)\"). `/stop` it first, then start the loop."
        }
        return nil
    }

    /// Why a goal cannot start in `id` while its loop runs, or nil.
    func goalRefusalForLoop(_ id: UUID) -> String? {
        guard let loop = conversations.first(where: { $0.id == id })?.loop else { return nil }
        return "A loop is running in this conversation (\(loop.cadence): \(loop.prompt)). `/loop stop` it first, then start the goal."
    }

    /// Starts `loop` in `id`, replacing any loop there, and arms its first tick unless a turn is
    /// running (that turn's end arms it).
    func startLoop(_ loop: ConversationLoop, in id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        let replaced = conversations[idx].loop
        conversations[idx].loop = loop
        // A self-paced loop's first tick comes at its first interval; later ones at what the
        // model asks for, else the default.
        if loop.selfPaced { loopRequestedDelay[id] = loop.intervalSeconds } else { loopRequestedDelay[id] = nil }
        markChanged(id, .metadata)
        appendMessage(role: .system, content: """
            ↻ Looping \(loop.cadence): \(loop.prompt)\(replaced.map { "\nThis replaces the loop that was running (\($0.cadence): \($0.prompt))." } ?? "")
            Up to \(loop.cap) ticks (`--ticks N` when you start it, else Settings → Advanced → Agent Limits → Loop tick limit; `/loop ticks N` gives a running loop N more). Each tick sends the whole conversation so far, so each costs a little more than the last. Talk to it any time; `/loop pause`, `/loop resume` and `/loop stop` control it.
            """, to: id)
        armLoopIfIdle(id)
    }

    func pauseLoop(for id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), conversations[idx].loop != nil else { return }
        conversations[idx].loop?.paused = true
        loopNextTick[id] = nil
        cancelWaitingLoopTick(id)
        markChanged(id, .metadata)
        let paused = conversations.first(where: { $0.id == id })?.loop
        appendMessage(role: .system, content: paused?.isAlarm == true
            ? "Alarm paused. Resume on the chip sets it going again, for its full delay from then."
            : "Loop paused. `/loop resume` or the chip's Resume starts it again.", to: id)
    }

    func resumeLoop(for id: UUID) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), let loop = conversations[idx].loop else { return }
        conversations[idx].loop?.paused = false
        markChanged(id, .metadata)
        if loop.isAlarm {
            appendMessage(role: .system, content: "Alarm resumed: it rings in \(ConversationLoop.describe(seconds: loop.intervalSeconds)).", to: id)
            armLoopIfIdle(id)
            return
        }
        loopDue[id] = nil
        appendMessage(role: .system, content: "Loop resumed: the next tick in \(ConversationLoop.describe(seconds: loop.selfPaced ? loopRequestedDelay[id] ?? ConversationLoop.selfPacedDefault : loop.intervalSeconds)).", to: id)
        armLoopIfIdle(id)
    }

    /// Ends `id`'s loop; true when there was one. A tick already scheduled finds no loop and
    /// runs nothing; a tick turn already running finishes.
    @discardableResult
    func clearLoop(for id: UUID) -> Bool {
        guard let idx = conversations.firstIndex(where: { $0.id == id }), conversations[idx].loop != nil else { return false }
        conversations[idx].loop = nil
        loopNextTick[id] = nil
        loopRequestedDelay[id] = nil
        loopDue[id] = nil
        loopTickStarted[id] = nil
        cancelWaitingLoopTick(id)
        markChanged(id, .metadata)
        return true
    }

    /// A tick still waiting for its interval is dropped; one already running finishes.
    private func cancelWaitingLoopTick(_ id: UUID) {
        let engine = self.engine
        Task { await engine?.cancelLoopTick(for: id, includingRunning: false) }
    }

    private func armLoopIfIdle(_ id: UUID) {
        guard !isThinking(in: id) else { return }
        let engine = self.engine
        Task { await engine?.armLoopTick(for: id) }
    }

    /// The loop the engine may schedule a tick for, or nil.
    func armableLoop(for id: UUID) -> ConversationLoop? {
        guard let conv = conversations.first(where: { $0.id == id }), let loop = conv.loop,
              !loop.paused, loopRefusal(conv, forAlarm: loop.isAlarm) == nil else {
            loopNextTick[id] = nil
            return nil
        }
        return loop
    }

    enum LoopTake: Equatable { case run(String), busy, none }

    /// Takes one tick of loop `loopId` in `id`. `.none` when that loop has ended, been replaced or
    /// paused, or has no ticks left. `.busy` when a turn is running: this tick waits for that turn's end
    /// (`endEngineTurn` re-arms it, #1423), and an alarm comes back soon.
    func takeLoopTick(for id: UUID, loopId: UUID) -> LoopTake {
        loopNextTick[id] = nil
        guard let idx = conversations.firstIndex(where: { $0.id == id }), let loop = conversations[idx].loop,
              loop.id == loopId, !loop.paused, loop.ticksLeft > 0,
              loopRefusal(conversations[idx], forAlarm: loop.isAlarm) == nil else { return .none }
        if isThinking(in: id) {
            // A skipped loop tick is an interval away; a skipped alarm is not spent, and comes
            // back soon rather than a whole delay later.
            if loop.isAlarm { conversations[idx].loop?.intervalSeconds = ConversationLoop.alarmMinimum }
            return .busy
        }
        conversations[idx].loop?.ticksLeft -= 1
        // Each tick asks for its own next delay; without a call it falls back to the default.
        loopRequestedDelay[id] = nil
        // #1423: the next tick's due time is taken as this tick's turn ends (`loopFireTime`), and no turn between ticks
        // moves it.
        loopDue[id] = nil
        if !loop.selfPaced, !loop.isAlarm { loopTickStarted[id] = (loop.id, SuspendingClock().now) }
        markChanged(id, .metadata)
        let number = loop.cap - loop.ticksLeft + 1
        appendMessage(role: .system, content: loop.isAlarm ? "⏰ Alarm: \(loop.prompt)" : "↻ Loop tick \(number) of \(loop.cap)", to: id)
        // Reserved in the same main-actor step that took the tick, so an arrival before the tick's
        // own turn begins queues behind it instead of running beside it (#676 review). The engine
        // releases it once the tick's turn has run.
        beginEngineTurn(for: id)
        return .run(loop.tickText(number: number))
    }

    /// The loop spent its ticks: it ends, said once.
    func endLoopAtCap(for id: UUID) {
        guard let loop = conversations.first(where: { $0.id == id })?.loop, clearLoop(for: id) else { return }
        // A fired alarm is spent by design; it has no limit to report.
        if loop.isAlarm { return }
        appendMessage(role: .system, content: "The loop reached its \(loop.cap)-tick limit and stopped. Run `/loop` again to start it anew.", to: id)
    }

    private func loopStatus(_ loop: ConversationLoop?) -> String {
        guard let loop else { return "No loop is running here. " + ConversationLoop.usage }
        if loop.isAlarm { return "⏰ \(loop.cadence.prefix(1).uppercased() + loop.cadence.dropFirst())\(loop.paused ? " (paused)" : ""): \(loop.prompt)" }
        return "↻ \(loop.cadence.prefix(1).uppercased() + loop.cadence.dropFirst()), \(loop.ticksLeft) of \(loop.cap) ticks left\(loop.paused ? ", paused" : "")\(loop.unattended ? ", unattended" : "")\(loop.resumeOnLaunch ? ", resumes on launch" : ""), \(loop.spendLine()): \(loop.prompt)"
    }

    /// #1429 slice 4 (d): whether the model a turn of `id` runs on can read images. A profile's model is judged by its
    /// own id, and an id `VisionRouter` doesn't recognise (an endpoint's) counts as text-only, the safe side: its images
    /// go through `VisionRouter`'s description. Without a profile model, the conversation's own tier's model, where it
    /// used to be the medium tier's for every conversation (a `/model easy` chat is now judged by its easy model).
    func runModelSupportsVision(for id: UUID, config: ConfigManager = .shared) -> Bool {
        let model = profileModel(for: id)?.model.model ?? config.getModel(for: effectiveTier(for: id).tier)
        return VisionRouter.isVisionCapable(modelName: model)
    }

    /// #1429: the model this conversation's turns run on when its profile names one and it has no `/model` of its own
    /// (Fork A), with where that came from; nil when its tier decides, as `effectiveTier` says.
    func profileModel(for id: UUID) -> (model: ModelRef, source: String)? {
        guard let conv = conversations.first(where: { $0.id == id }), conv.modelTier == nil, !conv.isPinned,
              let name = conv.agentProfile, let model = conv.agentProfileSnapshot?.profile.model else { return nil }
        return (model, "from agent profile `\(name)`")
    }

    /// The tier `id` runs on, and why (#667): its own (`/model`), else its agent profile's, else
    /// the engine's default. What the engine resolves each turn; read here for display.
    func effectiveTier(for id: UUID) -> (tier: ModelTier, source: String) {
        let conv = conversations.first { $0.id == id }
        if let tier = conv?.modelTier { return (tier, "set by /model") }
        if let conv, !conv.isPinned, let name = conv.agentProfile, let tier = conv.agentProfileSnapshot?.profile.tier {
            return (tier, "from agent profile `\(name)`")
        }
        return (engine?.modelTier ?? .medium, "the default")
    }

    /// `/model`: shows this conversation's tier, or sets it (#667). It sets *this* conversation's
    /// tier from its next turn, never the shared engine's, and the reply names the model.
    private func handleModelCommand(_ trimmed: String, convId: UUID) {
        let arg = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let config = ConfigManager.shared
        func name(_ tier: ModelTier) -> String { tier.rawValue.capitalized }
        let tier: ModelTier?
        switch arg {
        case "":
            let (current, source) = effectiveTier(for: convId)
            let this = profileModel(for: convId).map { "`\($0.model.text)`, \($0.source)" }
                ?? "\(name(current)) (`\(config.getModel(for: current))`), \(source)"
            let body = """
            **This conversation:** \(this).

            - **Easy:** `\(config.getModel(for: .easy))`
            - **Medium:** `\(config.getModel(for: .medium))`
            - **Hard:** `\(config.getModel(for: .hard))`

            `/model easy|medium|hard` sets this conversation's tier; `/model default` clears it.
            """
            emitCommandOutput(body, format: .markdown, to: convId)
            return
        case "easy", "fast": tier = .easy
        case "medium": tier = .medium
        case "hard", "heavy": tier = .hard
        case "default", "clear", "reset": tier = nil
        default:
            let custom = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            emitCommandOutput("`\(custom)` isn't a tier. Models are set per tier (`easy`, `medium`, `hard`) in Settings → Models; `/model <tier>` picks one for this conversation.", format: .markdown, to: convId)
            return
        }
        guard let idx = conversations.firstIndex(where: { $0.id == convId }) else { return }
        conversations[idx].modelTier = tier
        markChanged(convId, .metadata)
        let (now, source) = effectiveTier(for: convId)
        let cleared = profileModel(for: convId).map { "`\($0.model.text)`, \($0.source)" } ?? "\(name(now)) (`\(config.getModel(for: now))`), \(source)"
        emitCommandOutput(tier == nil
            ? "This conversation's tier is cleared: from its next turn it runs on \(cleared)."
            : "From its next turn this conversation runs on **\(name(now))** (`\(config.getModel(for: now))`).",
            format: .markdown, to: convId)
    }

    private func handleMcpCommand(_ trimmed: String, convId: UUID) {
        let arg = trimmed.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            guard let self = self else { return }
            if arg == "reload" {
                await PluginManager.shared.loadAll()
                let pluginConfigs = await PluginManager.shared.mcpConfigs()
                await MCPManager.shared.setPluginConfigs(pluginConfigs)
                await MCPManager.shared.reloadServers()
                let servers = await MCPManager.shared.getServerNames()
                self.emitCommandOutput("MCP servers reloaded (\(servers.count) connected: \(servers.joined(separator: ", "))).", format: .markdown, to: convId)
            } else {
                let servers = await MCPManager.shared.getServerNames()
                let body = servers.isEmpty
                    ? "No MCP servers connected."
                    : "**Connected MCP Servers (\(servers.count)):**\n" + servers.map { "- \($0)" }.joined(separator: "\n")
                self.emitCommandOutput(body, format: .markdown, to: convId)
            }
        }
    }

    private func handleFactsCommand(_ trimmed: String, convId: UUID) {
        let args = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
        if args.hasPrefix("probe ") {
            let entity = String(args.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            let facts = (try? FactStoreManager.shared.probe(entity: entity, countsAsRetrieval: false)) ?? []
            let body = facts.isEmpty
                ? "No facts found for entity '\(entity)'."
                : "**Facts for Entity '\(entity)':**\n\n" + facts.map(Self.factLine).joined(separator: "\n")
            emitCommandOutput(body, format: .markdown, to: convId)
        } else if args.hasPrefix("search ") {
            let query = String(args.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            let facts = (try? FactStoreManager.shared.search(query: query, limit: 10, countsAsRetrieval: false)) ?? []
            let body = facts.isEmpty
                ? "No facts found matching '\(query)'."
                : "**Facts matching '\(query)':**\n\n" + facts.map(Self.factLine).joined(separator: "\n")
            emitCommandOutput(body, format: .markdown, to: convId)
        } else if args == "all" {
            let facts = (try? FactStoreManager.shared.listFacts(includeInactive: true, limit: 50)) ?? []
            let body = facts.isEmpty
                ? "FactStore is empty."
                : "**All Facts in FactStore (\(facts.count)):**\n\n" + facts.map(Self.factLine).joined(separator: "\n")
            emitCommandOutput(body, format: .markdown, to: convId)
        } else {
            let facts = (try? FactStoreManager.shared.search(query: "", limit: 10, countsAsRetrieval: false)) ?? []
            let body = facts.isEmpty
                ? "FactStore is empty."
                : "**Recent Facts in FactStore (\(facts.count)):**\n\n" + facts.map(Self.factLine).joined(separator: "\n")
            emitCommandOutput(body, format: .markdown, to: convId)
        }
    }

    /// `/search <query>`: full-text search across every saved conversation (#177). Deterministic
    /// and model-free — the same index `search_memory scope=conversations` reads.
    private func handleSearchCommand(_ trimmed: String, convId: UUID) {
        let query = String(trimmed.dropFirst("/search".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            emitCommandOutput("Usage: `/search <query>`", format: .markdown, to: convId)
            return
        }
        let hits = (try? store.searchConversations(query: query, limit: 10)) ?? []
        let body = hits.isEmpty
            ? "No conversations matching '\(query)'."
            : "**Conversations matching '\(query)':**\n\n"
                + hits.map { "**\($0.title)** \u{2014} \($0.role.rawValue): \($0.snippet)" }.joined(separator: "\n")
        emitCommandOutput(body, format: .markdown, to: convId)
    }

    /// One `/facts` row. The id is shown because the model and the user both need it to call
    /// `manage_fact`; inactive rows carry their lifecycle state.
    static func factLine(_ fact: Fact) -> String {
        let line = "- [\(fact.id)] \(fact.content)"
        switch fact.status {
        case FactStatus.retracted.rawValue:
            return line + " (retracted)"
        case FactStatus.superseded.rawValue:
            return line + " (superseded" + (fact.supersededBy.map { " \u{2192} [\($0)]" } ?? "") + ")"
        default:
            return line
        }
    }

    private func handleTokensCommand(convId: UUID) {
        let usage = conversations.first(where: { $0.id == convId })?.tokenUsage ?? TokenUsage()
        let body = """
        **Token Usage for Current Conversation**

        - **Prompt Tokens:** \(usage.promptTokenCount)
        - **Candidate Tokens:** \(usage.candidatesTokenCount)
        - **Total Tokens Used:** \(usage.totalTokenCount)
        - **Cache Read Tokens:** \(usage.cacheReadTokenCount.map(String.init) ?? "—")
        - **Cache Write Tokens:** \(usage.cacheWriteTokenCount.map(String.init) ?? "—")
        """
        emitCommandOutput(body, format: .markdown, to: convId)
    }

    func handleClearCommand(convId: UUID) {
        // #187 — a pinned conversation (Iris) keeps its history; `/clear` says so
        // rather than silently doing nothing.
        if let refusal = clearRefusal(for: convId) {
            emitCommandOutput(refusal.reason, format: .system, to: convId)
            return
        }
        if let idx = conversations.firstIndex(where: { $0.id == convId }) {
            purgeCommandTimings(forMessagesIn: convId)   // before the messages go — they are the keys
            conversations[idx].messages.removeAll()
            markChanged(convId, .messagesReplaced)
            emitCommandOutput("Conversation cleared.", format: .markdown, to: convId)
        }
    }

    static func updateCommandReply(updater: UpdaterController?) -> String? {
        guard let updater else {
            return "Updates are disabled in dev builds. Install Iris from a release DMG to get updates."
        }
        updater.checkForUpdates()
        return nil   // Sparkle's own window reports the result.
    }

    private func handleUpdateCommand(convId: UUID) {
        if let reply = Self.updateCommandReply(updater: UpdaterController.shared) {
            emitCommandOutput(reply, format: .markdown, to: convId)
        }
    }

    // MARK: - YOLO Mode (#1099)

    /// Whether `/yolo on` is active for `conversationId` or the session it was delegated from.
    /// Background job runs and MCP guests never qualify, even if their id or an ancestor was passed.
    func isYoloMode(_ conversationId: UUID?) -> Bool {
        guard let conversationId else { return false }
        // #1119: a turn a guest's message started or steered is never YOLO, whichever session in
        // the delegation chain asks (a delegate's calls ride the same turn).
        if isGuestOriginTurn(conversationId) || isGuestOriginTurn(delegationRoot(of: conversationId)) { return false }
        // #1115: nor once a peer's message has reached the session or the one it was delegated from, for good.
        if [conversationId, delegationRoot(of: conversationId)].contains(where: { id in
            conversations.first { $0.id == id }?.hasPeerInput == true
        }) { return false }
        if let conv = conversations.first(where: { $0.id == conversationId }),
           conv.isBackground || conv.isGuest {
            return false
        }
        let root = delegationRoot(of: conversationId)
        guard let rootConv = conversations.first(where: { $0.id == root }),
              rootConv.isUserFacing else {
            return false
        }
        return yoloConversations.contains(root)
    }

    /// #1897: whether the person switched /yolo on for this conversation's root, whatever has since ended it there
    /// (a guest's turn, a peer's message). For the ask's words only: `isYoloMode` decides.
    func isYoloRequested(_ conversationId: UUID?) -> Bool {
        guard let conversationId,
              let conv = conversations.first(where: { $0.id == conversationId }), !conv.isBackground, !conv.isGuest else { return false }
        let root = delegationRoot(of: conversationId)
        guard conversations.first(where: { $0.id == root })?.isUserFacing == true else { return false }
        return yoloConversations.contains(root)
    }

    /// Enables or disables YOLO mode for a user-facing conversation, resolving any pending
    /// approval prompts for it (and its delegates) when turned on.
    func setYoloMode(_ enabled: Bool, for conversationId: UUID) {
        let root = delegationRoot(of: conversationId)
        guard let conv = conversations.first(where: { $0.id == root }),
              conv.isUserFacing else { return }
        if enabled {
            yoloConversations.insert(root)
            // #1115 review: a queued request flushes only if the ladder YOLO now joins would
            // itself approve it unasked -- a humanOnly request that is not the #812
            // tainted-send exception (`offersConversationAllow`) stays queued, exactly as a new
            // one of the same shape would. Reading `isYoloMode` per request (not just inserting
            // into `yoloConversations` first) also keeps a guest-origin request queued: YOLO
            // never applies to one regardless of this flush.
            let matching = pendingApprovals.filter { req in
                guard let id = req.conversationId else { return false }
                guard delegationRoot(of: id) == root else { return false }
                guard isYoloMode(id) else { return false }
                return !(req.humanOnly && !req.offersConversationAllow)
            }
            for req in matching {
                resolveApproval(id: req.id, .approve)
            }
        } else {
            yoloConversations.remove(root)
        }
    }

    static let vibecopInitPrompt = "System Event [Vibecop Init]: Analyze the current workspace directory to understand the project structure, language, framework, and tooling. Generate a custom Guardian prompt that defines what terminal commands and file operations are 'routine' for this specific workspace, and what should be escalated to the user. Write this prompt to a new file at `.iris/vibecop.md` inside the workspace using the `write_file` tool; the user approves that write, then reviews and trusts the rules before they take effect, since rules in `.iris/` are theirs to accept. Output a transparent summary of the generated rules for the user."

    /// `/vibecop init`, and the conversation menu's "Vibecop: Generate Rules…" (#1278), which is the same call.
    func startVibecopInit(convId: UUID) {
        appendMessage(role: .system, content: "Initializing Vibecop Guardian mode...", to: convId)
        runThinkingTask(conversationId: convId) { [self] in
            await engine.processInput(Self.vibecopInitPrompt, source: "System", conversationId: convId)
        }
    }

    /// `/guard clear` (#1834), typed by the person: the composer is its only way in, with no tool for it.
    private func handleGuardCommand(_ trimmed: String, convId: UUID) {
        guard trimmed.split(whereSeparator: \.isWhitespace).dropFirst().joined(separator: " ") == "clear" else {
            emitCommandOutput("Usage: `/guard clear` forgets this conversation's injection-guard blocks after a false positive.", format: .markdown, to: convId)
            return
        }
        let cleared = clearGuardBlocks(conversationId: convId)
        let n = cleared.files.count
        if n > 0 {
            let list = cleared.files.map { "- `\($0)`" }.joined(separator: "\n")
            emitCommandOutput("Guard blocks cleared: \(n == 1 ? "this file" : "these \(n) files") can be read in this conversation while they stay as they are; the guard still judges anything else.\n\n\(list)", format: .markdown, to: convId)
        } else {
            emitCommandOutput(cleared.blocked
                ? "Guard blocks cleared: Vibecop can approve commands here again; the guard still judges everything."
                : "This conversation has no guard blocks to clear.", format: .markdown, to: convId)
        }
    }

    private func handleVibecopCommand(_ trimmed: String, convId: UUID) {
        let rest = String(trimmed.dropFirst("/vibecop".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest == "init" || rest.hasPrefix("init ") {
            startVibecopInit(convId: convId)
            return
        }
        if rest == "refine" {
            startVibecopRefine(convId: convId)
            return
        }
        if rest == "clear" {
            guard let idx = conversations.firstIndex(where: { $0.id == convId }) else { return }
            let had = conversations[idx].vibecopGuidance != nil
            conversations[idx].vibecopGuidance = nil
            markChanged(convId, .metadata)
            emitCommandOutput(had ? "Cleared this conversation's Vibecop guidance." : "This conversation has no Vibecop guidance of its own.", format: .markdown, to: convId)
            return
        }
        if rest == "tweak" || rest.hasPrefix("tweak ") {
            var guidance = String(rest.dropFirst("tweak".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            // #1005: a leading `here` or `global` picks where it goes; anything else is guidance.
            enum TweakScope { case here, global, byWorkspace }
            var scope = TweakScope.byWorkspace
            for (word, value) in [("here", TweakScope.here), ("global", TweakScope.global)] where guidance == word || guidance.hasPrefix(word + " ") {
                scope = value
                guidance = String(guidance.dropFirst(word.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            guard !guidance.isEmpty else {
                emitCommandOutput("Usage: `/vibecop tweak [here|global] <guidance>` (or `/vibecop init`, `/vibecop refine`, `/vibecop show`, `/vibecop clear`)", format: .markdown, to: convId)
                return
            }
            let workspace = conversations.first(where: { $0.id == convId })?.workspacePath
            let hasWorkspace = !(workspace ?? "").isEmpty
            if scope == .here || (scope == .byWorkspace && !hasWorkspace) {
                guard let idx = conversations.firstIndex(where: { $0.id == convId }) else { return }
                let existing = conversations[idx].vibecopGuidance ?? ""
                let separator = existing.isEmpty ? "" : (existing.hasSuffix("\n") ? "" : "\n")
                let updated = existing + separator + "- \(guidance)\n"
                guard updated.utf8.count <= VibecopService.conversationGuidanceLimit else {
                    emitCommandOutput("This conversation's Vibecop guidance is at its \(VibecopService.conversationGuidanceLimit)-byte limit. Run `/vibecop clear`, or `/vibecop tweak global <guidance>` for something that should apply everywhere.", format: .markdown, to: convId)
                    return
                }
                conversations[idx].vibecopGuidance = updated
                markChanged(convId, .metadata)
                let hint = scope == .here ? "" : "\n\n(No workspace is bound, so this applies to this conversation only. `/vibecop tweak global <guidance>` applies it to every session.)"
                emitCommandOutput("Added Vibecop guidance for this conversation:\n- \(guidance)" + hint, format: .markdown, to: convId)
                return
            }
            if scope == .global {
                let configDir = permissions.paths.configDir
                try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
                let fileURL = configDir.appendingPathComponent("vibecop.md")
                let existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                let separator = existing.isEmpty ? "" : (existing.hasSuffix("\n") ? "" : "\n")
                let updated = existing + separator + "- \(guidance)\n"
                do {
                    try Data(updated.utf8).write(to: fileURL, options: .atomic)
                    emitCommandOutput("Added global Vibecop guidance (`config/vibecop.md`):\n- \(guidance)", format: .markdown, to: convId)
                } catch {
                    emitCommandOutput("Failed to write `config/vibecop.md`: \(error)", format: .markdown, to: convId)
                }
                return
            }
            // A workspace is bound and no scope was named: the workspace rules, as before (#1017).
            let trust = WorkspaceIrisTrust(paths: permissions.paths)
            if let ws = workspace, !ws.isEmpty {
                let expandedWS = IrisEngine.expandTilde(ws)
                if let unverified = WorkspaceIrisDir.readUnverified("vibecop.md", workspace: expandedWS),
                   !trust.isTrusted("vibecop.md", workspace: expandedWS, data: unverified) {
                    emitCommandOutput("Cannot tweak `.iris/vibecop.md`: this workspace already has unreviewed Vibecop rules. Right-click the conversation and choose **Review Workspace Rules...** to trust or replace them first.", format: .markdown, to: convId)
                    return
                }
                guard case .ready(let irisPath) = WorkspaceIrisDir.prepareForMount(expandedWS) else {
                    emitCommandOutput("Cannot tweak `.iris/vibecop.md`: the workspace's `.iris` folder could not be prepared safely.", format: .markdown, to: convId)
                    return
                }
                let fileURL = URL(fileURLWithPath: irisPath).appendingPathComponent("vibecop.md")
                let existing = WorkspaceIrisDir.read("vibecop.md", workspace: expandedWS, trust: trust)
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let separator = existing.isEmpty ? "" : (existing.hasSuffix("\n") ? "" : "\n")
                let updated = existing + separator + "- \(guidance)\n"
                let data = Data(updated.utf8)
                do {
                    try data.write(to: fileURL, options: .atomic)
                    trust.recordWritten("vibecop.md", workspace: expandedWS, written: data)
                    emitCommandOutput("Added Vibecop guidance to `\(ws)/.iris/vibecop.md`:\n- \(guidance)", format: .markdown, to: convId)
                } catch {
                    emitCommandOutput("Failed to write `.iris/vibecop.md`: \(error)", format: .markdown, to: convId)
                }
            }
            return
        }
        if rest.isEmpty || rest == "show" {
            let workspace = conversations.first(where: { $0.id == convId })?.workspacePath
            let own = conversations.first(where: { $0.id == convId })?.vibecopGuidance
            let additions = VibecopService.guardianAdditions(workspace: workspace,
                                                             profileGuidance: agentProfileVibecopGuidance(for: convId, guestOrigin: false),
                                                             conversationGuidance: own, paths: permissions.paths)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if additions.isEmpty {
                emitCommandOutput("No custom Vibecop guidance configured. Use `/vibecop tweak <guidance>` to add guidance for this conversation or `/vibecop init` to analyze the workspace.", format: .markdown, to: convId)
            } else {
                emitCommandOutput(additions, format: .markdown, to: convId)
            }
            return
        }
        emitCommandOutput("Usage: `/vibecop [init|refine|tweak [here|global] <guidance>|show|clear]`", format: .markdown, to: convId)
    }

    /// #1278: `/vibecop refine`. Proposes `VibecopRefine`'s lines for the bound workspace's `.iris/vibecop.md`,
    /// shows them, and writes them only on the person's click: the same person-only ask a write to a
    /// workspace's `.iris/` always gets (#617), then trusted as Iris's own write, as `tweak`'s is.
    func startVibecopRefine(convId: UUID) {
        guard let ws = conversations.first(where: { $0.id == convId })?.workspacePath, !ws.isEmpty else {
            emitCommandOutput("`/vibecop refine` needs a workspace: it reads what you approved there. Link one first.", format: .markdown, to: convId)
            return
        }
        let expandedWS = IrisEngine.expandTilde(ws)
        let trust = WorkspaceIrisTrust(paths: permissions.paths)
        if let unverified = WorkspaceIrisDir.readUnverified("vibecop.md", workspace: expandedWS),
           !trust.isTrusted("vibecop.md", workspace: expandedWS, data: unverified) {
            emitCommandOutput("Cannot refine `.iris/vibecop.md`: this workspace already has unreviewed Vibecop rules. Right-click the conversation and choose **Review Workspace Rules...** to trust or replace them first.", format: .markdown, to: convId)
            return
        }
        let existing = WorkspaceIrisDir.read("vibecop.md", workspace: expandedWS, trust: trust)
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let calls = VibecopRefine.recentCommands(VibecopRefine.evidence(conversations, workspace: ws))
        let proposals = VibecopRefine.proposals(calls, existing: existing)
        guard !proposals.isEmpty else {
            emitCommandOutput("Nothing to add to `.iris/vibecop.md`: no command here was approved by you \(VibecopRefine.minimumApprovals) or more times without ever being denied, among the last \(calls.count) commands in this workspace's conversations.", format: .markdown, to: convId)
            return
        }
        let added = proposals.map(\.line).joined(separator: "\n")
        emitCommandOutput("Proposed additions to `\(ws)/.iris/vibecop.md`, from the commands you approved here (the existing rules are kept as they are):\n\n```\n\(added)\n```", format: .markdown, to: convId)
        Task { @MainActor [self] in
            guard await enqueueUserApproval(toolName: "write_file", details: "\(ws)/.iris/vibecop.md",
                                            workspace: ws, conversationId: convId, origin: "Vibecop refine",
                                            humanOnly: true, offersAlwaysAllow: false,
                                            askReason: ApprovalAskReason(gate: .vibecopRefineWrite, yoloOn: isYoloMode(convId))) else {
                emitCommandOutput("Not written: `.iris/vibecop.md` is unchanged.", format: .markdown, to: convId)
                return
            }
            guard case .ready(let irisPath) = WorkspaceIrisDir.prepareForMount(expandedWS) else {
                emitCommandOutput("Cannot refine `.iris/vibecop.md`: the workspace's `.iris` folder could not be prepared safely.", format: .markdown, to: convId)
                return
            }
            // Read again after the click: a change made while the card waited is kept, not overwritten, and
            // one that left the rules unreviewed stops the write rather than lose lines nobody has trusted.
            let unverified = WorkspaceIrisDir.readUnverified("vibecop.md", workspace: expandedWS)
            if let unverified, !trust.isTrusted("vibecop.md", workspace: expandedWS, data: unverified) {
                emitCommandOutput("Not written: `.iris/vibecop.md` changed while you were asked and now has unreviewed rules. Review them first.", format: .markdown, to: convId)
                return
            }
            let current = unverified.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let data = Data(VibecopRefine.appended(current, proposals).utf8)
            do {
                try data.write(to: URL(fileURLWithPath: irisPath).appendingPathComponent("vibecop.md"), options: .atomic)
                trust.recordWritten("vibecop.md", workspace: expandedWS, written: data)
                emitCommandOutput("Added to `\(ws)/.iris/vibecop.md`:\n\(added)", format: .markdown, to: convId)
            } catch {
                emitCommandOutput("Failed to write `.iris/vibecop.md`: \(error)", format: .markdown, to: convId)
            }
        }
    }

    static let yoloRefusedForPeerInput = "Yolo mode stays off here: another session has messaged this conversation, and a session a peer can reach never runs in YOLO."
    static let yoloRefusedForBoundSession = "Yolo mode stays off here: this session is bound to an access profile, and only your own sessions run in YOLO."

    /// #1888: the peers `ask_peer` may name, empty when there's no gateway URL to send through (then it isn't declared).
    /// Tests inject their own.
    func a2aPeersForTools() -> [String] {
        if let a2aPeersOverride { return a2aPeersOverride() }
        return A2AConfig.baseURL(config: .shared) == nil ? [] : PeerKeyRegistry(paths: a2aPaths).principals()
    }
    @ObservationIgnored var a2aPeersOverride: (() -> [String])?

    /// #931 A2b: the A2A client this conversation's `/a2a` uses. Tests inject a client on a fake gateway.
    @ObservationIgnored var a2aClient: () throws -> A2AClient = { try A2AClient.live() }

    /// `/a2a`'s client: an ask whose deadline passes shows in Settings and `iris --a2a-status` too (#1747).
    nonisolated static func a2aAskClient(_ make: () throws -> A2AClient, stats: A2AStats,
                                         peer: String = "", show: (@MainActor @Sendable (String) -> Void)? = nil) throws -> A2AClient {
        var client = try make()
        client.stats = stats
        if let show { client.onHint = a2aHintSink(peer: peer, show) }
        return client
    }

    /// #1761: the ask's progress line, built here, off the main actor, since the stream calls it on its own thread; it
    /// hops back to show the line.
    nonisolated static func a2aHintSink(peer: String, _ show: @escaping @MainActor @Sendable (String) -> Void)
        -> @Sendable (A2AUnverifiedClaim?, Date) -> Void {
        { claim, until in
            let line = A2ARender.hint(claim, peer: peer, until: until.formatted(date: .omitted, time: .standard))
            Task { @MainActor in show(line) }
        }
    }
    /// #931 A3: the home whose exchange keeps a peer's files, and whose root `/a2a ask --file` refuses to send from.
    @ObservationIgnored var a2aPaths: IrisPaths = .default

    // MARK: #931 B1: Iris's inbox at the A2A gateway

    /// Open while Settings' "Accept tasks from peers" is on and the app runs; nil otherwise. A peer's task it delivers
    /// runs on that peer's own engine through `a2aTaskRunner` (#931 B2b-2).
    @ObservationIgnored private(set) var a2aInbox: A2AInbox?
    /// The inbox's runner: one task at a time, its signed statuses, its deadline, and its cancel (B2b-2).
    @ObservationIgnored private(set) var a2aTaskRunner: A2ATaskRunner?
    /// Where peer tasks' working folders live, for the launch cleanup. Under a test it's inside the process's own empty
    /// home, never the real caches folder, which another build's live task may be using (Invariant 7).
    @ObservationIgnored var a2aScratchRootForCleanup: URL = NSClassFromString("XCTestCase") != nil
        ? IrisPaths.default.root.appendingPathComponent("a2a-scratch-under-test") : AppState.a2aScratchRoot()
    @ObservationIgnored private var a2aLaunchCleanupDone = false
    /// Where the inbox stands, for Settings.
    var a2aInboxStatus: A2AInbox.Status = .stopped
    /// Deliveries the inbox couldn't route since it opened (#1529's ruling: visible to the owner). Each one costs the
    /// task and a reconnect, so a count that grows is a peer, or a gateway, Iris can't read.
    var a2aInboxUnroutable = 0
    /// Tests inject an inbox on a fake gateway.
    @ObservationIgnored var makeA2AInbox: @MainActor (AppState) throws -> A2AInbox = { try $0.liveA2AInbox() }
    @ObservationIgnored private var a2aInboxObservers: [NSObjectProtocol] = []
    /// What every inbox of this launch has done, for Settings and the status file (#1729 S1). Process-lifetime.
    @ObservationIgnored nonisolated let a2aStats = A2AStats()
    /// Writes the status file while an inbox is open (#1729 S1).
    @ObservationIgnored private(set) var a2aStatusFile: A2AStatusWriter?
    /// Logs the network path's changes while an inbox has been opened, so the next dropped stream names its cause.
    @ObservationIgnored private var a2aPathMonitor: NWPathMonitor?
    /// The last close's stop (and sign-off), still running: a new inbox starts only after it, or the old `DELETE` could
    /// land after the new inbox's `GET` and sign that one off (dev-1).
    @ObservationIgnored private var a2aInboxClosing: Task<Void, Never>?

    /// The inbox as Settings configured it: the guarded gateway URL and its token, this build's principal and key, the
    /// peers pinned in Settings, and the persisted seen-set.
    func liveA2AInbox(config: ConfigManager = .shared, keychain: KeychainManager = .shared) throws -> A2AInbox {
        let transport = try A2AConfig.transport(config: config, keychain: keychain)
        let keys = IrisSigningKeyStore.app(config: config, paths: a2aPaths)
        return A2AInbox(transport: transport, principal: config.a2aPrincipal, signingKey: { try keys.loadOrCreate() },
                        registry: PeerKeyRegistry(paths: a2aPaths), seenSet: store.a2aSeen, pause: A2AClient.dispatchPause)
    }

    /// Opens or closes the inbox to match Settings: at launch, when the toggle changes, and on wake.
    func syncA2AInbox(config: ConfigManager = .shared) {
        installA2AInboxLifecycle()
        cleanUpA2AAfterLaunch()
        if config.a2aAcceptInbound {
            guard a2aInbox == nil else { return }
            do {
                let inbox = try makeA2AInbox(self)
                // Weak, or the inbox (whose handlers hold the runner) and the runner keep each other alive after a close
                // (#1578). The close path holds both until `stop` returns, and quit posts through its own reference.
                let runner = A2ATaskRunner(state: self) { [weak inbox] route, state, text, final in
                    guard let inbox else { return .failed }
                    return await inbox.post(route, state: state, text: text, final: final)
                }
                a2aTaskRunner = runner
                // Bound to this inbox's own runner, not to whichever is current when a delivery lands: one still in
                // flight as the inbox closes is answered by its closing runner, never started on a newer one (dev-1).
                inbox.onTask = { [runner] held, route in await runner.accept(held, route: route) }
                inbox.onCancel = { [runner] taskId, peer in await runner.cancel(taskId: taskId, peer: peer) }
                inbox.activeTaskIds = runner.activeTaskIds
                // The file follows each change at once, not at its next tick (#1744).
                let statusFile = a2aStatusFileWriter()
                inbox.onStatus = { [weak self] status in
                    statusFile.writeNow()
                    Task { @MainActor in self?.a2aInboxStatus = status }
                }
                // So do its counts, on each delivery decision and final state; keepalives ride the tick (#1747).
                inbox.onCounts = { statusFile.writeNow() }
                inbox.stats = a2aStats
                // Both are logged by the inbox (#1729 S1).
                inbox.onUnroutable = { [weak self] _ in Task { @MainActor in self?.a2aInboxUnroutable += 1 } }
                a2aInboxUnroutable = 0
                a2aInbox = inbox
                startA2APathMonitor()
                let closing = a2aInboxClosing
                // Only if it's still the inbox by then: a close in between would otherwise leave it started and orphaned,
                // taking tasks with the toggle off and never signed off (dev-2).
                Task { @MainActor [weak self] in
                    await closing?.value
                    self?.startA2AInboxIfCurrent(inbox)
                }
            } catch {
                a2aInboxStatus = .failed((error as? LocalizedError)?.errorDescription ?? A2AError.shown("\(error)"))
            }
        } else {
            closeA2AInbox(signOff: true)
        }
    }

    /// Starts `inbox` only if it's still the one Settings asked for: a close since would leave it orphaned (dev-2).
    func startA2AInboxIfCurrent(_ inbox: A2AInbox) {
        guard a2aInbox === inbox else { return }
        // Here, after the last close finished, never when the inbox is made: that close's `stop()` would cancel this
        // inbox's timer (dev-3's #1745 review).
        a2aStatusFileWriter().start()
        inbox.start()
    }

    /// Closes the inbox; with `signOff`, the gateway marks Iris offline at once rather than after its 30 s heartbeat
    /// window, and queues or fails what arrives, per each task's `queuePolicy`.
    func closeA2AInbox(signOff: Bool) {
        guard let inbox = a2aInbox else { return }
        a2aInbox = nil
        a2aInboxStatus = .stopped
        let runner = a2aTaskRunner
        a2aTaskRunner = nil
        runner?.stopAccepting()
        let earlier = a2aInboxClosing
        // A running task is stopped and answered `canceled` before the sign-off, which would fail it at the gateway with
        // no word to the peer (B2b-2, fork 3a).
        let statusFile = a2aStatusFile
        // Network changes are logged only while an inbox is open (#1744).
        a2aPathMonitor?.cancel()
        a2aPathMonitor = nil
        a2aInboxClosing = Task {
            await earlier?.value; await runner?.cancelAll(); await inbox.stop(signOff: signOff)
            // The last state stays readable, "stopped", while the app runs.
            statusFile?.stop()
        }
    }

    /// The status file's writer, one per launch (#1729 S1). Its timer and handlers run on its own queue, built in a
    /// nonisolated class: a closure formed in this main-actor class would trap there.
    private func a2aStatusFileWriter() -> A2AStatusWriter {
        if let writer = a2aStatusFile { return writer }
        let writer = A2AStatusWriter(stats: a2aStats, url: a2aPaths.a2aStatusFile)
        a2aStatusFile = writer
        return writer
    }

    /// Quit: signs off within 1.5 s at most, before `_exit` (romar §4.5). The sign-off is a plain request on its own
    /// task, so blocking here waits on nothing the main actor has to do.
    func signOffA2AInboxForTermination() {
        guard let inbox = a2aInbox else { return }
        a2aInbox = nil
        // The running task stops here, on the main actor, and its `canceled` goes with the sign-off, inside the same bound.
        let route = a2aTaskRunner?.stopForTermination()
        a2aTaskRunner = nil
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if let route { _ = await inbox.post(route, state: "canceled", text: "Iris quit, so this task was stopped.", final: true) }
            await inbox.stop(signOff: true)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1.5)
        a2aPathMonitor?.cancel()
        a2aPathMonitor = nil
        if let statusFile = a2aStatusFile { statusFile.remove() } else { try? FileManager.default.removeItem(at: a2aPaths.a2aStatusFile) }
    }

    /// Once per launch (fork 4a): nothing of a peer's task survives a relaunch. Its working folders are removed, and a
    /// call of one still waiting in the Inbox is spent and marked stale, so no later answer runs it (B2b-1 spends one
    /// anyway when no engine is live; this also takes it off the owner's list). Its conversation stays, to be read.
    func cleanUpA2AAfterLaunch() {
        guard !a2aLaunchCleanupDone else { return }
        a2aLaunchCleanupDone = true
        let fm = FileManager.default
        if let leftovers = try? fm.contentsOfDirectory(at: a2aScratchRootForCleanup, includingPropertiesForKeys: nil) {
            for folder in leftovers { try? fm.removeItem(at: folder) }
        }
        let peerTasks = Set(conversations.filter { $0.a2aPeer != nil }.map(\.id))
        guard !peerTasks.isEmpty, let open = try? store.inbox.openItems() else { return }
        var changed = false
        for item in open {
            guard let bound = (try? store.inbox.loopCall(itemId: item.id)) ?? nil, peerTasks.contains(bound.conversationId),
                  a2aEngines[bound.conversationId] == nil else { continue }
            _ = try? store.inbox.claimLoopCallRun(itemId: item.id, at: Date())
            _ = try? store.inbox.setState(itemId: item.id, .stale)
            changed = true
        }
        if changed { bumpInboxRevision() }
    }

    /// Sleep signs off (the gateway would otherwise count Iris online for 30 s it can't answer in); wake reopens it if
    /// Settings still says so. Installed once.
    private func installA2AInboxLifecycle() {
        guard a2aInboxObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        a2aInboxObservers = [
            // The sign-off here is best effort: the Mac may sleep before its request goes out. Don't add a blocking wait
            // to make sure (sleep isn't delayed for apps); the gateway's 30 s heartbeat window marks Iris offline anyway.
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                A2ALog.logger.notice("the Mac is going to sleep: closing the inbox")
                MainActor.assumeIsolated { self?.closeA2AInbox(signOff: true) }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                A2ALog.logger.notice("the Mac woke")
                MainActor.assumeIsolated { self?.syncA2AInbox() }
            },
        ]
    }

    /// Logs the network path's changes while an inbox is open: the status and interface kinds only, never an address or
    /// a name (#1729 S1). The close stops it (#1744).
    private func startA2APathMonitor() {
        guard a2aPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = Self.a2aPathLogger(a2aStats)
        monitor.start(queue: DispatchQueue(label: "iris.a2a.path-monitor"))
        a2aPathMonitor = monitor
    }

    /// Built off the main actor: it runs on the monitor's queue.
    nonisolated static func a2aPathLogger(_ stats: A2AStats) -> @Sendable (NWPath) -> Void {
        { path in
            stats.update { $0.networkChanges += 1 }
            let kinds = path.availableInterfaces.map { "\($0.type)" }.joined(separator: ",")
            A2ALog.logger.notice("network path: \("\(path.status)", privacy: .public) via \(kinds, privacy: .public)\(path.isExpensive ? ", expensive" : "", privacy: .public)")
        }
    }

    /// #931 B1: the Inbox chain of an A2A peer, `a2a:<principal>`. No session has it.
    nonisolated static func a2aInboxChain(_ peer: String) -> String { "a2a:" + peer }

    static let a2aRefusedForOutsideInput = "`/a2a` runs only in a conversation only you have written in: this one, or the one it was delegated from, has a guest's or a peer's messages."
    static let a2aRefusedForBoundSession = "`/a2a` isn't available in a conversation bound to an access profile."

    /// #931 A2b (planner): `/a2a` is the owner's own typed command. It reaches here only from the composer
    /// (`sendMessage`; a loop tick or job runs its prompt through the engine, never this dispatcher), and is refused
    /// where the conversation, or its delegation root, isn't the owner's alone.
    func a2aRefusal(for convId: UUID) -> String? {
        // The whole delegation chain, as `outsideInputAsks` reads it (dev-2); a conversation the app doesn't know counts.
        var current: UUID? = convId
        for _ in 0..<16 {
            guard let id = current else { break }
            guard let c = conversations.first(where: { $0.id == id }) else { return Self.a2aRefusedForOutsideInput }
            if c.hasGuestInput || c.hasPeerInput { return Self.a2aRefusedForOutsideInput }
            current = delegationParent[id]
        }
        if persistedAccessProfileId(for: convId) != nil { return Self.a2aRefusedForBoundSession }
        return nil
    }

    private func handleA2ACommand(_ trimmed: String, convId: UUID) {
        let command = A2ACommand.parse(trimmed)
        switch command {
        case .help: emitCommandOutput(A2ACommand.usage, format: .markdown, to: convId); return
        case .invalid(let why): emitCommandOutput(why, format: .markdown, to: convId); return
        case .card, .ask: break
        }
        if let refusal = a2aRefusal(for: convId) {
            emitCommandOutput(refusal, format: .markdown, to: convId)
            return
        }
        let makeClient = a2aClient
        let stats = a2aStats
        let paths = a2aPaths
        let ledger = store.artifacts
        let capBytes = Int64(ConfigManager.shared.artifactExchangeCapMB) * 1024 * 1024
        runThinkingTask(conversationId: convId) { [self] in
            // Display-only, never model history: a peer's words reach no model through this conversation.
            @MainActor func show(_ text: String) { emitCommandOutput(text, format: .system, to: convId) }
            switch command {
            case .card(let peer):
                do { show(A2ARender.card(try await makeClient().agentCard(peer), peer: peer)) }
                catch { show(A2ARender.failure(error, peer: peer)) }
            case .ask(let peer, let text, let filePath):
                var principal: String?
                do {
                    let client = try Self.a2aAskClient(makeClient, stats: stats, peer: peer) { show($0) }
                    principal = client.principal
                    let taskId = client.mintTaskId()
                    var parts: [A2APart] = [.text(text)]
                    if let filePath {
                        // The owner's own file, never one from Iris's home, a Keychains folder or a credential's shape
                        // (planner's A3 rulings); read off the main actor.
                        let homes = [paths, IrisPaths.standard, IrisPaths.release]
                        let read = await Task.detached { A2AFileTransfer.readOwnersFile(filePath, homes: homes) }.value
                        let (url, data) = try read.get()
                        let name = url.lastPathComponent
                        parts.append(try await A2AFileTransfer.outboundPart(data, name: name, taskId: taskId) {
                            try await client.transport.putObject(taskId: $0, data: $1)
                        })
                        show(A2ARender.fileSent(peer: peer, name: name, bytes: data.count, inline: data.count <= A2AFileTransfer.inlineLimit))
                    }
                    show(A2ARender.header(peer: peer, ["asking, signed"]))
                    // At most this many status updates and this many results, counted apart, so a peer's chatter can't
                    // hide its result; the end is always shown (dev-2).
                    var statuses = 0, results = 0, noted = false
                    var files = A2AFileTransfer.Assembler()
                    for try await envelope in client.stream(to: peer, .init(parts: parts, taskId: taskId)) {
                        // A result's file is reassembled (or downloaded), checked and stored before anything shows it.
                        if case .artifactUpdate(let update) = envelope.payload {
                            let received = try await files.feed(update) { uri, sha in
                                // Only this task's objects (dev-1): a peer's file part can't make Iris fetch another task's.
                                guard client.transport.objectPath(of: uri)?.hasPrefix("/v1/objects/\(taskId)/") == true else {
                                    throw A2AError.malformedResponse("\"\(A2AError.shown(uri))\" isn't an object of this task")
                                }
                                return try await client.transport.getObject(uri: uri, sha256: sha)
                            }
                            // A stored file counts as a result, toward the cap on shown events (dev-1).
                            results += received.count
                            for file in received {
                                // Up to 64 MiB hashed and written: off the main actor.
                                let side = try await Task.detached {
                                    try A2AFileTransfer.store(file, peer: peer, taskId: taskId, conversationId: convId,
                                                              paths: paths, ledger: ledger, capBytes: capBytes)
                                }.value
                                show(A2ARender.fileStored(side, peer: peer, taskId: taskId))
                            }
                            if A2ARender.isFileOnly(envelope) { continue }
                        }
                        let isResult = if case .artifactUpdate = envelope.payload { true } else { false }
                        if isResult { results += 1 } else { statuses += 1 }
                        if A2AClient.isTerminal(envelope) || (isResult ? results : statuses) <= A2ARender.eventLimit {
                            show(A2ARender.event(envelope, peer: peer, principal: client.principal))
                        } else if !noted {
                            noted = true
                            show(A2ARender.header(peer: peer, ["more events not shown, until its end"]))
                        }
                    }
                    try files.finish()
                } catch is CancellationError {
                    show(A2ARender.header(peer: peer, ["stopped by you"]))
                } catch {
                    show(A2ARender.failure(error, peer: peer, principal: principal))
                }
            case .help, .invalid: break
            }
        }
    }

    /// #1115: why `/yolo on` would change nothing here, or nil. `isYoloMode` and the ladder's owner
    /// check enforce it either way; this only keeps the status from claiming a YOLO that never applies.
    func yoloRefusal(for convId: UUID) -> String? {
        let ids = [convId, delegationRoot(of: convId)]
        if ids.contains(where: { id in conversations.first { $0.id == id }?.hasPeerInput == true }) {
            return Self.yoloRefusedForPeerInput
        }
        if persistedAccessProfileId(for: convId) != nil { return Self.yoloRefusedForBoundSession }
        return nil
    }

    /// `/fake-thinking` (#1949, dev builds only): plays `FakeThinking.script` into the thinking bubble as a model round's
    /// thinking arrives (`consumeModelStream`'s append, then its clear), with no model call, so the bubble's scroll-pin,
    /// Markdown and hover-hold can be checked by hand. A tracked task like any turn's, so Stop ends it.
    private func playFakeThinking(in convId: UUID) {
        emitCommandOutput(FakeThinking.notice, format: .system, to: convId)
        let pace = fakeThinkingPace
        fakeThinkingTask = runThinkingTask(conversationId: convId) { [self] in
            for (index, fragment) in FakeThinking.fragments.enumerated() {
                if pace > .zero {
                    do { try await Task.sleep(for: pace) } catch { break }
                } else if Task.isCancelled { break }
                thinkingNotes.append(fragment, to: convId)
                fakeThinkingStep?(index)
            }
            thinkingNotes.clear(convId)
        }
    }

    private func handleYoloCommand(_ trimmed: String, convId: UUID) {
        let arg = trimmed.dropFirst("/yolo".count).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch arg {
        case "":
            let status = isYoloMode(convId) ? "on" : "off"
            emitCommandOutput("Yolo mode is \(status).", format: .markdown, to: convId)
        case "on":
            if let refusal = yoloRefusal(for: convId) {
                emitCommandOutput(refusal, format: .markdown, to: convId)
                return
            }
            setYoloMode(true, for: convId)
            yoloAudio.playVengabusYolo()
            emitCommandOutput("Yolo mode is on.", format: .markdown, to: convId)
        case "off":
            setYoloMode(false, for: convId)
            yoloAudio.playPowerDown()
            emitCommandOutput("Yolo mode is off.", format: .markdown, to: convId)
        default:
            emitCommandOutput("Usage: `/yolo [on|off]`", format: .markdown, to: convId)
        }
    }
}

/// #925: where a taint came from. `.local` is this machine's own output, a command's or a file read's, which by design
/// includes a cloned repository's files and a download's output (docs/vibecop.md says what that misses). `.fleetCode`
/// is #1420's fleet role's work on a collaborators-only repository. `.outside` is everything else, and anything a call
/// site doesn't classify: it fails closed.
/// `guest` (#1088 S2b): a guest's own message, delivered straight from its session. Outside input like `outside` in every
/// respect, and kept apart only so a granted guest's write can be lifted while nothing else tainted the conversation.
/// `offlineCommand` (#1088 S2b, Brian's I-116): a `run_command` that ran in the sandbox on the isolated network, so it
/// could reach no outside text. Local in every respect, except that it doesn't mark the conversation non-guest.
enum TaintSource: Sendable, Equatable { case local, fleetCode, outside, guest, offlineCommand }
