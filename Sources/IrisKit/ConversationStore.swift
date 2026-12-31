import Foundation
import GRDB

/// What changed on one conversation since the last write (spec §3). `AppState` records these
/// instead of re-encoding the whole array; the store turns them into row writes.
enum ConversationChange: Sendable, Equatable {
    case created
    case metadata
    /// `checkpointHistory` changed (#205): the one change that writes that column. A metadata
    /// write leaves it alone, since it holds every checkpoint's verdicts and would otherwise be
    /// rewritten whole on every model response.
    case checkpointHistory
    case messagesAppended(from: Int)
    case messageUpdated(id: UUID)
    case messagesReplaced
    case historyAppended(from: Int)
    case historyReplaced
    case deleted
}

/// The coalesced changes for one conversation.
struct ChangeSet: Sendable, Equatable {
    var created = false
    var deleted = false
    var metadata = false
    var checkpointHistory = false
    var messagesFrom: Int? = nil
    var messagesReplaced = false
    var updatedMessageIds: Set<UUID> = []
    var historyFrom: Int? = nil
    var historyReplaced = false

    var isEmpty: Bool {
        !created && !deleted && !metadata && !checkpointHistory && messagesFrom == nil && !messagesReplaced
            && updatedMessageIds.isEmpty && historyFrom == nil && !historyReplaced
    }

    mutating func add(_ change: ConversationChange) {
        switch change {
        case .created: created = true
        case .metadata: metadata = true
        case .checkpointHistory: checkpointHistory = true
        case .messagesAppended(let from): if !messagesReplaced { messagesFrom = min(messagesFrom ?? from, from) }
        case .messageUpdated(let id): updatedMessageIds.insert(id)
        case .messagesReplaced: messagesReplaced = true; messagesFrom = nil
        case .historyAppended(let from): if !historyReplaced { historyFrom = min(historyFrom ?? from, from) }
        case .historyReplaced: historyReplaced = true; historyFrom = nil
        case .deleted: deleted = true
        }
    }

    /// Fold another set in (a failed batch re-queued behind newer changes).
    mutating func merge(_ other: ChangeSet) {
        created = created || other.created
        deleted = deleted || other.deleted
        metadata = metadata || other.metadata
        checkpointHistory = checkpointHistory || other.checkpointHistory
        messagesReplaced = messagesReplaced || other.messagesReplaced
        historyReplaced = historyReplaced || other.historyReplaced
        messagesFrom = messagesReplaced ? nil : [messagesFrom, other.messagesFrom].compactMap { $0 }.min()
        historyFrom = historyReplaced ? nil : [historyFrom, other.historyFrom].compactMap { $0 }.min()
        updatedMessageIds.formUnion(other.updatedMessageIds)
    }
}

/// One conversation's pending write: a value snapshot (nil when deleted) plus what changed.
struct ConversationWrite: Sendable {
    let id: UUID
    let snapshot: Conversation?
    let changes: ChangeSet
}

struct SkippedRow: Sendable, Equatable {
    let conversationId: UUID?
    let table: String
    let ordinal: Int?
    let reason: String
    /// Whether the conversation survived this loss (#233).
    ///
    /// A field rather than a suffix on `reason`, because the launch notice has to tell "this
    /// conversation could not be read" apart from "this conversation lost an audit trail", and
    /// substring-matching prose to decide which sentence a user sees is a way to get it wrong
    /// later. Defaults to `false`: a row that does not say it was kept is a row that cost the
    /// conversation.
    var kept: Bool = false
}

struct LoadResult: Sendable {
    var conversations: [Conversation]
    var skipped: [SkippedRow]
    /// Conversations that had a quarantine or ordinal-gap repair to write (#501), where the
    /// repair transaction itself failed (#189) — e.g. a read-only database. They are excluded
    /// from `conversations` rather than returned with their in-memory array compacted past
    /// ordinals the disk still has gaps in, which would re-open the append-clobber bug #163's
    /// quarantine exists to prevent. Left entirely untouched on disk, so the repair is retried
    /// at the next launch.
    var repairFailed: [UUID] = []
}

/// A message/history row `loadAll` could not decode, captured with its raw bytes so it can be
/// moved to `quarantine` and the surviving rows renumbered before the read returns (review
/// finding, #163 round 1: leaving the bad row's ordinal occupied while the in-memory array is
/// compacted made the next append — which uses the compacted index as the ordinal — overwrite
/// the wrong row and its trailing-row cleanup delete a good one).
private struct QuarantineCandidate {
    let conversationId: UUID
    let table: String   // "messages" | "history"
    /// nil when the ordinal itself is what's unreadable (#189) — the row is then found and
    /// deleted by `rowid` instead, and the quarantine row records `ordinal` as NULL.
    let ordinal: Int?
    /// Needed only to locate the row when `ordinal` is nil; the `messages`/`history` primary key
    /// is `(conversationId, ordinal)`, so an unreadable ordinal leaves rowid as the only handle.
    let rowid: Int64?
    let payload: Data?
    let reason: String
}

/// One conversation's `messages` or `history` table, to be renumbered to 0..<n at load.
private struct RenumberTarget: Hashable {
    let conversationId: UUID
    let table: String   // "messages" | "history"
}

/// Thrown by `apply(_:)` when one or more conversations in the batch failed to write. The
/// conversations not listed here committed normally.
enum ConversationStoreError: Error, Equatable {
    case partialFailure(failedIds: [UUID])
}

/// Internal signal thrown by `failInjection` to make one conversation's savepoint roll back;
/// never escapes `apply(_:)`, which reports the id through `ConversationStoreError` instead;
/// `importLegacy` lets it propagate so the legacy import can report `.importFailed`.
private struct InjectedWriteFailure: Error {}

/// The stand-down flag a detached write checks under the writer lock. One instance per detached
/// write; `AppState.flushSave` signals it before cancelling the task, so the write knows to write
/// nothing even though a detached `Task`'s cancellation is invisible from inside a synchronous
/// GRDB write block (`Task.isCancelled` read there is the *enclosing* task's flag, which on a
/// non-Task thread is simply always false — an explicit flag says what we mean).
final class WriteStandDown: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var flag = false
    func signal() { lock.withLock { flag = true } }
    var isSignalled: Bool { lock.withLock { flag } }
}

/// One message matching a conversation search, with enough context for the model or the user to
/// know which chat it came from (#177).
struct ConversationHit: Sendable, Equatable {
    let conversationId: UUID
    let title: String
    let role: ChatRole
    let ordinal: Int
    let snippet: String
    /// The conversation's own `updatedAt` (#187 §0.5), so `search_conversations` can show a date
    /// without a second query. `nil` when the stored column could not be parsed as a date — a
    /// fallback to "now" would tell the model a stale hit was just touched (fix round 1 review).
    /// Defaulted so existing hand-built fixtures (`SidebarSearchTests`, `SidebarSearchResultsTests`)
    /// do not all need updating for a field they do not assert on.
    let updatedAt: Date?

    init(conversationId: UUID, title: String, role: ChatRole, ordinal: Int, snippet: String, updatedAt: Date? = nil) {
        self.conversationId = conversationId
        self.title = title
        self.role = role
        self.ordinal = ordinal
        self.snippet = snippet
        self.updatedAt = updatedAt
    }
}

/// Per-conversation SQLite persistence (spec §2, §4, §5). One metadata row per conversation,
/// one JSON row per message and per history entry. Every write is keyed by ordinal or id, so
/// applying the same batch twice is harmless.
final class ConversationStore: Sendable {
    /// Internal, not private: `JobLedger` (#187) shares this writer so a job row and the
    /// conversation it produces commit against one database, and a store test can seed a raw
    /// row that the typed API would refuse to write.
    let writer: any DatabaseWriter
    private let failInjectionLock = NSLock()
    nonisolated(unsafe) private var _failInjection: (@Sendable (UUID) -> Bool)?

    /// Test-only seam: when set, consulted with each conversation's id at the top of its
    /// savepoint in `apply(_:)`; returning `true` makes that conversation's write fail without
    /// needing a naturally-occurring constraint violation, so `apply`'s partial-failure handling
    /// (spec §3 retry-by-merge) can be exercised deterministically. `nil` (the default) never
    /// fails anything; nothing in the app sets this. Also consulted once (with a throwaway id) at
    /// the top of `importLegacy`'s transaction, so `LegacyConversationBlob`'s `.importFailed`
    /// outcome can be exercised the same way; and once per conversation at the top of `loadAll`'s
    /// quarantine-repair transaction, so its failure handling (#189) can be exercised the same way
    /// a real write failure (a read-only database, a full disk) cannot be triggered on demand.
    var failInjection: (@Sendable (UUID) -> Bool)? {
        get { failInjectionLock.withLock { _failInjection } }
        set { failInjectionLock.withLock { _failInjection = newValue } }
    }

    /// Where this store's database file lives, or nil for an in-memory store. Lets a test assert
    /// the isolation rule in §1 directly ("this process got a memory store") instead of only
    /// inferring it from the absence of a file under the real paths.
    let path: URL?
    /// Why the on-disk store could not be opened, when this memory store stands in for it.
    /// `AppState` turns it into a launch notice; nil for every store opened as asked.
    let openFailure: String?
    var isOnDisk: Bool { path != nil }

    /// Scheduled and event-driven jobs (#187), on this store's writer and this store's schema.
    let ledger: JobLedger
    /// Peer messages ledger for correlation and open requests (#469).
    let peers: PeerLedger
    /// Session artifacts' references (#469 §7): who may read each, and what keeps it.
    let artifacts: ArtifactLedger
    /// Pending human-decision items and their threads (#920): independent of any conversation, so
    /// a reply outlives a dead emitter.
    let inbox: InboxStore
    /// What job runs proposed instead of sending, and the Inbox items that show them (#1921 part 2).
    let proposals: JobProposalStore
    /// The replay seen-set `PeerSignatureVerifier` checks every inbound A2A frame against (#974
    /// H4 Task 5). `isOnDisk` matters here: see `A2ASeenLedger`'s own doc comment.
    let a2aSeen: A2ASeenLedger

    private init(writer: any DatabaseWriter, path: URL?, alreadyMigrated: Bool = false,
                 openFailure: String? = nil) throws {
        self.writer = writer
        self.path = path
        self.openFailure = openFailure
        if !alreadyMigrated { try Self.migrator.migrate(writer) }
        self.ledger = JobLedger(writer: writer)
        self.peers = PeerLedger(writer: writer)
        self.artifacts = ArtifactLedger(writer: writer)
        self.inbox = InboxStore(writer: writer)
        self.proposals = JobProposalStore(writer: writer)
        self.a2aSeen = A2ASeenLedger(writer: writer, isOnDisk: path != nil)
    }

    static func inMemory() throws -> ConversationStore {
        try inMemory(openFailure: nil)
    }

    static func inMemory(openFailure: String?) throws -> ConversationStore {
        let queue = try DatabaseQueue(configuration: Self.configuration)
        try migratedTemplate.get().backup(to: queue)
        return try ConversationStore(writer: queue, path: nil, alreadyMigrated: true, openFailure: openFailure)
    }

    /// An empty in-memory database with every migration applied, built once per process. Each
    /// in-memory store starts as a page copy of it, so it skips the migrator entirely. Running
    /// every migration per store cost a few ms of SQL each on the caller's thread; in the test
    /// suite that was every `AppState()`, and about 4.8 s of main-actor time per run (#366).
    private static let migratedTemplate = Result<DatabaseQueue, any Error> {
        let queue = try DatabaseQueue(configuration: ConversationStore.configuration)
        try ConversationStore.migrator.migrate(queue)
        return queue
    }

    static func onDisk(at url: URL) throws -> ConversationStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: Self.configuration)
        try repairPreMergeArchive(pool)
        return try ConversationStore(writer: pool, path: url)
    }

    /// The on-disk store, or a memory store carrying the reason it could not be opened. The app
    /// must still launch, but a store that silently loses every write has to say so.
    static func openOrFallBack(at url: URL) -> ConversationStore {
        do { return try onDisk(at: url) } catch {
            print("WARNING: conversation store failed to open on disk, using memory only: \(error)")
            return try! inMemory(openFailure: "\(error)")
        }
    }

    /// A build of #226's branch before it merged registered the archive migration as
    /// `v6_archive`; main renumbered it `v7_archive` (3756fde) with an identical body: one
    /// nullable BOOLEAN `isArchived` column. A store from that build has the column but not the
    /// identifier, so the migrator re-ran the ALTER and the open failed with "duplicate column
    /// name: isArchived". Record `v7_archive` as applied when its column is already there, and
    /// drop the stray `v6_archive` row: GRDB ignores it today, but under
    /// `eraseDatabaseOnSchemaChange` an unknown identifier would erase the whole store.
    static func repairPreMergeArchive(_ writer: some DatabaseWriter) throws {
        try writer.write { db in
            guard try db.tableExists("grdb_migrations") else { return }
            let applied = Set(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"))
            guard applied.contains("v6_archive"), !applied.contains("v7_archive"),
                  try db.columns(in: "conversations").contains(where: { $0.name == "isArchived" })
            else { return }
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v7_archive')")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v6_archive'")
        }
    }

    private static var configuration: Configuration {
        var c = Configuration()
        c.foreignKeysEnabled = true
        c.prepareDatabase { db in db.trace { _ in } }
        return c
    }

    /// Internal, not private, so a test can build a v1-era database (`migrate(_:upTo:)`) and prove
    /// the v2 backfill runs against it.
    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1_conversation_store") { db in
            try db.create(table: "conversations") { t in
                t.column("id", .text).primaryKey()
                t.column("position", .integer).notNull()
                t.column("title", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("workspacePath", .text)
                t.column("activeGoal", .text)
                t.column("messageCountSinceReflection", .integer).notNull().defaults(to: 0)
                t.column("goalIterationCount", .integer).notNull().defaults(to: 0)
                t.column("mainAgentSandbox", .text)
                t.column("tokenUsage", .text).notNull()
                t.column("goalContract", .text)
                t.column("subagentResult", .text)
            }
            try db.create(table: "messages") { t in
                t.column("conversationId", .text).notNull().references("conversations", column: "id", onDelete: .cascade)
                t.column("ordinal", .integer).notNull()
                t.column("id", .text).notNull()
                t.column("payload", .text).notNull()
                t.primaryKey(["conversationId", "ordinal"])
            }
            try db.create(index: "messages_by_id", on: "messages", columns: ["conversationId", "id"])
            try db.create(table: "history") { t in
                t.column("conversationId", .text).notNull().references("conversations", column: "id", onDelete: .cascade)
                t.column("ordinal", .integer).notNull()
                t.column("payload", .text).notNull()
                t.primaryKey(["conversationId", "ordinal"])
            }
            // Where `loadAll` moves a message/history row it could not decode (review finding,
            // #163 round 1). Deliberately NOT a foreign key to `conversations`: a quarantined row
            // must survive the conversation being deleted so it can still be recovered manually.
            try db.create(table: "quarantine") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("conversationId", .text).notNull()
                t.column("sourceTable", .text).notNull()      // "messages" | "history"
                t.column("ordinal", .integer).notNull()       // the ordinal it occupied
                t.column("payload", .blob)                    // raw bytes as stored; may be NULL
                t.column("reason", .text).notNull()
                t.column("quarantinedAt", .datetime).notNull()
            }
            // One-off facts about the store itself. Today it holds exactly one key,
            // `legacy_import_done`, which is what makes the blob import at-most-once (review
            // finding, #163 round 2: "the store has rows" is not the same question — after a
            // failed import the app creates its default conversation, so the next launch saw a
            // non-empty store, declared the import already done, and parked the blob unimported).
            try db.create(table: "meta") { t in
                t.column("key", .text).primaryKey()
                t.column("value", .text).notNull()
            }
        }
        // Cross-conversation full-text search (#177). A standalone FTS5 table, deliberately NOT
        // `synchronize(withTable: "messages")`: the indexed text is a field *inside* the message
        // payload JSON, and only two of the four roles are indexed at all, so the shadow triggers
        // GRDB would install cannot express what belongs in the index. Every write path in
        // `applyOne` maintains it explicitly, in the same transaction as the row it mirrors.
        m.registerMigration("v2_conversation_search") { db in
            try db.create(virtualTable: "messages_fts", using: FTS5()) { t in
                t.column("conversationId").notIndexed()
                t.column("ordinal").notIndexed()
                t.column("role").notIndexed()
                t.column("content")
            }
            let decoder = JSONDecoder()
            // Streamed, not `fetchAll`: this runs once over every message the user has ever sent,
            // and materializing all of them — payload text included — would spike memory on a
            // large store at the worst moment, during a migration.
            let cursor = try Row.fetchCursor(db, sql: "SELECT rowid, conversationId, ordinal, payload FROM messages")
            while let row = try cursor.next() {
                guard let conversationId = Self.readText(row, "conversationId"),
                      let rowid: Int64 = row["rowid"],
                      let payload: Data = row["payload"],
                      let m = try? decoder.decode(ChatMessage.self, from: payload)
                else { continue }   // an undecodable row is #163's quarantine concern, not ours
                // Not the trapping `Int` subscript (#189): a pre-existing TEXT ordinal must skip
                // this row, not crash the migration before #189's own hardening ever runs.
                guard case .value(let ordinal) = Self.readInt(row, "ordinal") else { continue }
                try Self.indexMessage(m, conversationId: conversationId, ordinal: ordinal, rowid: rowid, db: db)
            }
        }
        // Slice D3's audit trail (`Conversation.checkpointHistory`). A new nullable column rather
        // than a rebuild: every existing row reads back as SQL NULL, which `loadAll` turns into
        // `[]` — the same forward-compat rule invariant 1 imposes on the JSON codec.
        m.registerMigration("v3_checkpoint_history") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "checkpointHistory", .text)
            }
        }
        // Keys `messages_fts` rows by the `messages` rowid instead of finding them by a
        // `(conversationId, ordinal)` scan over UNINDEXED columns (#201). The index is derived
        // data, so a full rebuild is safe and simplest: it also gives existing installs, which
        // built their v2 rows with FTS5's own auto-assigned rowids, a consistent keying.
        m.registerMigration("v4_fts_rowid") { db in
            try db.execute(sql: "DELETE FROM messages_fts")
            let decoder = JSONDecoder()
            let cursor = try Row.fetchCursor(db, sql: "SELECT rowid, conversationId, ordinal, payload FROM messages")
            while let row = try cursor.next() {
                guard let conversationId = Self.readText(row, "conversationId"),
                      let rowid: Int64 = row["rowid"],
                      let payload: Data = row["payload"],
                      let m = try? decoder.decode(ChatMessage.self, from: payload)
                else { continue }
                // Not the trapping `Int` subscript (#189): a store with a TEXT ordinal must skip
                // this row during the migration, not crash on every launch before `loadAll` (and
                // #189's own hardening) ever gets a chance to quarantine it.
                guard case .value(let ordinal) = Self.readInt(row, "ordinal") else { continue }
                try Self.indexMessage(m, conversationId: conversationId, ordinal: ordinal, rowid: rowid, db: db)
            }
        }
        // `quarantine.ordinal` was NOT NULL, but an unreadable ordinal (#189) has no valid ordinal
        // to record — the row is found and deleted by rowid instead, and NULL is what the
        // quarantine row honestly reports. SQLite has no ALTER to drop a NOT NULL constraint, so
        // the table is rebuilt: renamed aside, recreated with the relaxed column, data copied back.
        m.registerMigration("v5_quarantine_ordinal_nullable") { db in
            try db.execute(sql: "ALTER TABLE quarantine RENAME TO quarantine_v1")
            try db.create(table: "quarantine") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("conversationId", .text).notNull()
                t.column("sourceTable", .text).notNull()
                t.column("ordinal", .integer)
                t.column("payload", .blob)
                t.column("reason", .text).notNull()
                t.column("quarantinedAt", .datetime).notNull()
            }
            try db.execute(sql: """
                INSERT INTO quarantine (id, conversationId, sourceTable, ordinal, payload, reason, quarantinedAt)
                SELECT id, conversationId, sourceTable, ordinal, payload, reason, quarantinedAt FROM quarantine_v1
                """)
            try db.drop(table: "quarantine_v1")
        }
        // #191: the checkpoint judgement pause's surfacing state. `lastGoalEvaluation` is the only
        // thing Accept/Reject act on and the only thing that makes the chip render a row to click,
        // so a pause restored without it is a question nobody can answer. Nullable: every row
        // written before v6 reads back NULL, which `loadAll` turns into nil — exactly the value
        // those fields had on load before this migration, so an existing store is unchanged.
        m.registerMigration("v6_pause_surfacing") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "lastGoalEvaluation", .text)
                t.add(column: "lastGoalCompletionReport", .text)
            }
        }
        // #182. A new nullable column rather than a table rebuild: NULL reads back as `false`,
        // so every existing conversation loads active, which is the desired migration. v7, not
        // v6: v6_pause_surfacing (#191) landed on main first and took that number.
        m.registerMigration("v7_archive") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "isArchived", .boolean)
            }
        }
        // #185. Nullable: NULL reads back as nil, so every existing conversation loads uncarded.
        m.registerMigration("v8_session_card") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "sessionCard", .text)
            }
        }
        // #187 deliverables 1–2: jobs and their run ledger live beside the conversations they
        // produce. Both tables are created here so deliverable 2 needs no second migration; the
        // two conversation columns are nullable so NULL reads back as false for every existing row.
        m.registerMigration("v9_jobs") { db in
            try db.create(table: "jobs") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull().unique()
                t.column("prompt", .text).notNull()
                t.column("triggerKind", .text).notNull()
                t.column("trigger", .text).notNull()
                t.column("profile", .text).notNull().defaults(to: "readOnly")
                t.column("destinationConversationId", .text)
                t.column("createdInConversationId", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("nextFireAt", .datetime)
                t.column("lastRunAt", .datetime)
                t.column("pausedReason", .text)
            }
            try db.create(index: "jobs_due", on: "jobs", columns: ["enabled", "nextFireAt"])
            try db.create(table: "job_runs") { t in
                t.column("id", .text).primaryKey()
                t.column("jobId", .text).notNull().references("jobs", onDelete: .cascade)
                t.column("jobName", .text).notNull()
                t.column("triggerKind", .text).notNull()
                t.column("startedAt", .datetime).notNull()
                t.column("finishedAt", .datetime)
                t.column("status", .text).notNull()
                t.column("outcome", .text)
                t.column("failureReason", .text)
                t.column("blockedTool", .text)
                t.column("promptTokens", .integer).notNull().defaults(to: 0)
                t.column("candidateTokens", .integer).notNull().defaults(to: 0)
                t.column("totalTokens", .integer).notNull().defaults(to: 0)
                t.column("costMicros", .integer)
                t.column("gateSignal", .text)
                t.column("transcriptConversationId", .text)
                t.column("acknowledgedAt", .datetime)
            }
            try db.create(index: "job_runs_by_job", on: "job_runs", columns: ["jobId", "startedAt"])
            try db.create(index: "job_runs_open", on: "job_runs", columns: ["status", "acknowledgedAt"])
            try db.alter(table: "conversations") { t in
                t.add(column: "isBackground", .boolean)
                t.add(column: "isPinned", .boolean)
            }
        }
        // #187 deliverable 3: one additive migration for every column the runtime needs (spec
        // ruling 6). `jobs.policy` is JSON like `trigger` is — the policy fields are read together
        // and the set of them will grow; NULL reads back as the default policy. The `job_runs`
        // columns carry the persisted blocked call and its one-shot approval, and `jobProfile` is
        // what a background conversation's turn narrows its tool surface by. All nullable except
        // `retryAttempt`, which SQLite needs a default for to add NOT NULL in place.
        m.registerMigration("v10_job_policy") { db in
            try db.alter(table: "jobs") { t in
                t.add(column: "policy", .text)
                t.add(column: "retryAttempt", .integer).notNull().defaults(to: 0)
                t.add(column: "queuedFire", .datetime)
            }
            try db.alter(table: "job_runs") { t in
                t.add(column: "blockedCall", .text)
                t.add(column: "approvedAt", .datetime)
                t.add(column: "parentRunId", .text)
            }
            try db.alter(table: "conversations") { t in
                t.add(column: "jobProfile", .text)
            }
        }
        // #187 deliverable 4: the figures a watch fire produced (spec §6), plus a one-time rewrite
        // of each stored watch root whose canonical spelling differs from what is stored. The
        // rewrite is the load-bearing half: from here on, FSEvents paths are canonicalised and
        // matched against the root by lexical prefix, so a root stored as `/tmp/notes` when the
        // events say `/private/tmp/notes` would match nothing and the watch would go quiet without
        // saying why. A root that no longer exists is
        // left exactly as stored — there is nothing to resolve it against, and the launch check
        // pauses the job with a reason instead.
        //
        // The decision is "did the root move?", never "does the re-encoded JSON differ?" (ruling
        // R-D4-3). Every row whose root was already canonical is left byte for byte as it was,
        // including one whose stored `quietWindowSeconds` is out of range: the clamp is a rule the
        // decoder applies on read, and a data migration that quietly wrote it back would be doing
        // a second, unannounced thing. That keeps the set of rows this touches auditable — exactly
        // the ones that moved — which matters because the rewrite is a round-trip through
        // `Trigger`/`FSWatch` and so drops any key a future build had written into the blob.
        m.registerMigration("v11_watches") { db in
            try db.alter(table: "job_runs") { t in
                t.add(column: "watchSummary", .text)
            }
            let rows = try Row.fetchAll(db, sql: "SELECT id, trigger FROM jobs WHERE triggerKind = ?",
                                        arguments: [Trigger.fsEventKind])
            for row in rows {
                guard let id = String.fromDatabaseValue(row["id"]),
                      let json: String = String.fromDatabaseValue(row["trigger"]),
                      case .fsEvent(var watch)? = try? JSONDecoder()
                        .decode(Trigger.self, from: Data(json.utf8)),
                      let canonical = WatchRoot.canonical(watch.path),
                      canonical != watch.path
                else { continue }
                watch.path = canonical
                guard let rewritten = try? JobLedger.encodeJSON(Trigger.fsEvent(watch)) else { continue }
                try db.execute(sql: "UPDATE jobs SET trigger = ? WHERE id = ?",
                               arguments: [rewritten, id])
            }
        }
        // #282: the grant of the job whose run a background conversation holds. One JSON column,
        // NULL for every conversation that is not a granted run; an unreadable blob reads as nil,
        // which is "no grant" — the narrow direction — and never costs the row.
        m.registerMigration("v12_sandbox_grant") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "sandboxGrant", .text)
            }
        }
        // #187 §0.5 structural ruling, renamed under review #340 (the principle is "content that
        // started a turn without the owner present", not only "peer"): the sticky unattended-input
        // taint. One boolean column, NULL for every conversation that predates it, which reads back
        // as false — "no turn here ever started without the owner present", the correct default.
        m.registerMigration("v13_unattended_input") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "hasUnattendedInput", .boolean)
            }
        }
        // 5b §0.9: NULL means `.prompt`, so every existing job reads back unchanged.
        m.registerMigration("v14_job_action") { db in
            try db.alter(table: "jobs") { t in
                t.add(column: "action", .text)
            }
        }
        // 5c §0.6: the raw components a weighted total is computed from, and whose prices apply.
        // Never a weighted figure: weights are a table and history is re-priced at read time. NULL
        // reads back as 0 (counts) or unknown (provider, tier), which prices a pre-5c row at its
        // plain total.
        m.registerMigration("v15_job_run_cost") { db in
            try db.alter(table: "job_runs") { t in
                t.add(column: "cacheReadTokens", .integer)
                t.add(column: "cacheWriteTokens", .integer)
                t.add(column: "cacheWrite1hTokens", .integer)
                t.add(column: "provider", .text)
                t.add(column: "tier", .text)
            }
        }
        // #370: the model the run's tier resolved to at `begin`, so cache reads price at that
        // model's ratio. NULL (every earlier row) prices at the provider's, as before.
        m.registerMigration("v16_job_run_model") { db in
            try db.alter(table: "job_runs") { t in
                t.add(column: "model", .text)
            }
        }
        // #370: the share of `cacheReadTokens` delegated subagents read, priced at no less than
        // the provider's ratio. NULL reads back as 0: every earlier read is the run's own.
        m.registerMigration("v17_job_run_delegated_reads") { db in
            try db.alter(table: "job_runs") { t in
                t.add(column: "delegatedCacheReadTokens", .integer)
            }
        }
        // #314 decision 6: `drop_block` once a binding 400's retry succeeded. NULL (every earlier
        // row) is unset, which sends nothing, exactly as before.
        m.registerMigration("v18_prefix_mismatch_behavior") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "prefixMismatchBehavior", .text)
            }
        }
        // D6 decisions 10-11: a per-job owner opt-in to URL fires, and the SHA-256 digest of its
        // token. NULL (every earlier row) is off with no token. Unique through an index, because
        // SQLite cannot add a UNIQUE column with ALTER TABLE; a unique index still allows any
        // number of NULLs.
        m.registerMigration("v19_job_url_trigger") { db in
            try db.alter(table: "jobs") { t in
                t.add(column: "urlTrigger", .boolean)
                t.add(column: "urlTokenHash", .text)
            }
            try db.create(index: "jobs_urlTokenHash", on: "jobs", columns: ["urlTokenHash"], unique: true)
        }
        // #469. Nullable: NULL reads back as no role. No unique index — see `SessionRoles`.
        m.registerMigration("v20_session_role") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "role", .text)
            }
        }
        // #469 §5, §8. No foreign keys to `conversations`: a new conversation's row is written
        // asynchronously and may not exist when it sends. `PeerLedger.deleteMessages` cleans up.
        m.registerMigration("v21_peer_messages") { db in
            try db.create(table: "peer_messages") { t in
                t.column("msgId", .text).primaryKey()
                t.column("fromSession", .text).notNull()
                t.column("toSession", .text).notNull()
                t.column("contextId", .text).notNull()
                t.column("inReplyTo", .text)
                t.column("depth", .integer).notNull()
                t.column("firstLine", .text).notNull()
                t.column("sentAt", .datetime).notNull()
                t.column("expectsReply", .boolean).notNull()
                t.column("closedAt", .datetime)
                t.column("closeReason", .text)
            }
            try db.create(index: "peer_messages_open_from", on: "peer_messages",
                          columns: ["fromSession", "expectsReply", "closedAt"])
            try db.create(index: "peer_messages_to", on: "peer_messages", columns: ["toSession"])
        }
        // #611: nullable; NULL is no opt-in.
        m.registerMigration("v22_home_writable_opt_in") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "homeWritableOptIn", .text)
            }
        }
        // #465: nullable; NULL is no agent profile, and no last-known-good copy of one.
        m.registerMigration("v23_agent_profile") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "agentProfile", .text)
                t.add(column: "agentProfileSnapshot", .text)
            }
        }
        // #190: nullable JSON text; NULL is no loop.
        m.registerMigration("v24_conversation_loop") { db in
            try db.alter(table: "conversations") { t in t.add(column: "loop", .text) }
        }
        // #465 part 3 / #667: the conversation's own model tier, set by `/model`. NULL is none.
        m.registerMigration("v25_conversation_tier") { db in
            try db.alter(table: "conversations") { t in t.add(column: "modelTier", .text) }
        }
        // #239 3b: what a run's subagents on other models spent, per model, as JSON
        // (`DelegatedCharge`). NULL (every earlier row) is none.
        m.registerMigration("v26_job_run_delegated_charges") { db in
            try db.alter(table: "job_runs") { t in t.add(column: "delegatedCharges", .text) }
        }
        // #330: a script job's output and whether its run posted a card. NULL on every other run.
        m.registerMigration("v27_script_jobs") { db in
            try db.alter(table: "job_runs") { t in
                t.add(column: "scriptOutput", .text)
                t.add(column: "scriptStderr", .text)
                t.add(column: "posted", .boolean)
            }
        }
        // #688: after #708's v28 (the order the overseer set); renumbered if that changes.
        m.registerMigration("v29_script_mount_figures") { db in
            try db.alter(table: "job_runs") { t in t.add(column: "mountFigures", .text) }
        }
        // #469 §7.6 B: who may read an artifact, and what keeps it. v28 by the overseer's numbering,
        // registered after #739's v29, which landed first: migrations are applied by name, so a store
        // that already has v29 gets this one next.
        m.registerMigration("v28_artifact_refs") { db in
            try db.create(table: "artifact_refs") { t in
                t.column("sha256", .text).notNull()
                t.column("conversationId", .text).notNull()
                t.column("msgId", .text).notNull()
                t.column("sent", .boolean).notNull()
                t.column("bytes", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.primaryKey(["sha256", "conversationId", "msgId"])
            }
            try db.create(index: "artifact_refs_conversation", on: "artifact_refs", columns: ["conversationId"])
        }
        // #231: the TTL auto-archive's clock, its mark on the row, and whether it may apply.
        m.registerMigration("v30_auto_archive") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "lastTouchedAt", .datetime)
                t.add(column: "archivedAutomaticallyAt", .datetime)
                t.add(column: "inSessions", .boolean)
            }
        }
        // #813: the sticky untrusted-output taint. NULL for every conversation that predates it,
        // which reads back as TRUE (tainted): unlike `hasUnattendedInput`, the cautious side of this
        // flag is set, and nothing says what an older conversation's model read.
        m.registerMigration("v31_untrusted_tool_output") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "hasUntrustedToolOutput", .boolean)
            }
        }
        // #813: standing-context writes held for the person's approval. Not keyed to the
        // conversation by a foreign key: a held item outlives a job run's hidden conversation.
        // `turnId`, `isPinnedIris` and `decidedAt` are #817's read-out, nullable from the start.
        m.registerMigration("v32_pending_context_writes") { db in
            try db.create(table: "pending_context_writes") { t in
                t.column("id", .text).primaryKey()
                t.column("conversationId", .text).notNull()
                t.column("rootConversationId", .text)
                t.column("toolName", .text).notNull()
                t.column("args", .text).notNull()
                t.column("workspacePath", .text)
                t.column("targetPath", .text)
                t.column("targetSha256", .text)
                t.column("firstLine", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("state", .text).notNull()
                t.column("turnId", .text)
                t.column("isPinnedIris", .boolean)
                t.column("decidedAt", .datetime)
                t.column("outcome", .text)
            }
        }
        // #812: the outbound tools the person allowed in this conversation, and a job run's
        // exemptions, each a JSON array. NULL, the value of every row before them, is none. A
        // column already there is kept: a pre-merge build registered this under another name, and
        // re-running the ALTER would fail the open ("duplicate column", as #226's archive did).
        m.registerMigration("v33_outbound_allowed_tools") { db in
            let existing = Set(try db.columns(in: "conversations").map(\.name))
            for column in ["outboundAllowedTools", "jobOutboundExemptions"] where !existing.contains(column) {
                try db.alter(table: "conversations") { t in t.add(column: column, .text) }
            }
        }
        // #696: the topic messages kept for a late subscriber, at most 50 per topic and 7 days
        // (`PeerLedger.appendTopicMessage` prunes). A new table, so no existing row is touched.
        m.registerMigration("v34_topic_messages") { db in
            try db.create(table: "topic_messages", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("seq")
                t.column("topic", .text).notNull()
                t.column("fromSession", .text).notNull()
                t.column("fromLabel", .text).notNull()
                t.column("sentAt", .datetime).notNull()
                t.column("body", .text).notNull()
            }
            try db.create(index: "topic_messages_by_topic", on: "topic_messages", columns: ["topic", "seq"], ifNotExists: true)
        }
        // #920: pending human-decision items and their thread entries. Standalone, no FK to
        // `conversations` — a held decision must outlive the emitter that raised it, like
        // `pending_context_writes` above.
        m.registerMigration("v35_inbox") { db in
            try db.create(table: "inbox_items", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("threadId", .text).notNull()
                t.column("ownerChain", .text).notNull()
                t.column("emitter", .text).notNull()
                t.column("emitterLabel", .text).notNull()
                t.column("title", .text).notNull()
                t.column("situation", .text).notNull()
                t.column("optionsJSON", .text).notNull()
                t.column("responseMode", .text).notNull()
                t.column("routeBackJSON", .text).notNull()
                t.column("notifyJSON", .text).notNull()
                t.column("deadline", .datetime)
                t.column("vetoDefaultOptionId", .text)
                t.column("emitterTainted", .boolean).notNull()
                t.column("state", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("lastActivityAt", .datetime).notNull()
                t.column("answerJSON", .text)
            }
            // UNIQUE: exactly one inbox_items row per thread — a thread's followups are rows in
            // inbox_thread, never a second inbox_items row. This is also the hijack defence
            // (dev-2 #924 review finding 1): a second create for the same threadId fails at the
            // database, never silently takes over the thread's ownerChain.
            try db.create(index: "inbox_items_by_thread", on: "inbox_items", columns: ["threadId"], unique: true, ifNotExists: true)
            try db.create(index: "inbox_items_by_state", on: "inbox_items", columns: ["state", "lastActivityAt"], ifNotExists: true)
            try db.create(table: "inbox_thread", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("seq")
                t.column("itemId", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("author", .text).notNull()
                t.column("body", .text).notNull()
                t.column("at", .datetime).notNull()
            }
            try db.create(index: "inbox_thread_by_item", on: "inbox_thread", columns: ["itemId", "seq"], ifNotExists: true)
        }
        // #920 Task 3: the route-back targets an answer has not reached yet (a JSON array of the
        // original target strings, re-resolved at every attempt). Nullable: a row from before this
        // migration reads as no pending target.
        m.registerMigration("v36_inbox_pending_targets") { db in
            try db.alter(table: "inbox_items") { t in t.add(column: "pendingTargetsJSON", .text) }
        }
        // #962: nullable JSON text; NULL/absent is no additional roots, same as workspacePath's own default.
        m.registerMigration("v37_additional_roots") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "additionalRoots", .text)
            }
        }
        // #1027: when Brian last looked at an inbox item. Nullable: a row from before this reads
        // as never viewed, so every existing item starts out unread once.
        m.registerMigration("v38_inbox_viewed") { db in
            try db.alter(table: "inbox_items") { t in t.add(column: "viewedAt", .datetime) }
        }
        // #974 H4 Task 5: the persisted replay seen-set `PeerSignatureVerifier` (Task 4) checks
        // every inbound A2A frame against. `retain_until` is stored and compared as a
        // `timeIntervalSince1970` double (`A2ASeenLedger`), not through GRDB's default
        // Date-as-text encoding, so the boundary comparisons there are exact rather than rounded
        // to that format's millisecond granularity.
        m.registerMigration("v39_a2a_seen") { db in
            try db.create(table: "seen_nonces") { t in
                t.autoIncrementedPrimaryKey("seq")
                t.column("peer", .text).notNull()
                t.column("envelope_id", .text).notNull()
                t.column("retain_until", .double).notNull()
            }
            try db.create(index: "seen_nonces_peer_envelope", on: "seen_nonces",
                          columns: ["peer", "envelope_id"], unique: true)
            try db.create(index: "seen_nonces_retain_until", on: "seen_nonces", columns: ["retain_until"])
        }
        // #1005: the conversation's own Vibecop guidance, plain text. NULL/absent is none.
        m.registerMigration("v40_vibecop_guidance") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "vibecopGuidance", .text)
            }
        }
        // #974 R2: the AccessProfile id this conversation resolved to. NULL/absent is "no
        // persisted profile" — decoded by `Conversation`'s own Invariant-1 `decodeIfPresent`, but
        // that alone is not enough: the store is columnar, so the column must exist too, or the
        // field silently vanishes on load regardless of what the Codable init does.
        m.registerMigration("v41_access_profile_id") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "accessProfileId", .text)
            }
        }
        // #974 Task 12 (C8): the profile id a job was created under, copied onto its run's
        // conversation. NULL (every earlier row) is the owner's. Paired with `Job`'s own
        // `decodeIfPresent`: the ledger is columnar, so the column must exist or the stamp vanishes.
        m.registerMigration("v42_job_access_profile_id") { db in
            try db.alter(table: "jobs") { t in
                t.add(column: "accessProfileId", .text)
            }
        }
        // #1246: a guest's text has entered this conversation's history. NULL (every earlier row) reads
        // as false. Paired with `Conversation`'s own `decodeIfPresent`: the store is columnar.
        m.registerMigration("v43_has_guest_input") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "hasGuestInput", .boolean)
            }
        }
        // #960: persistent sidebar teams. The group's own identity (name, order) lives in its own
        // table, never derived from a member — deleting every member must not lose the group's
        // name. `sidebarGroupId` NULL (every earlier row) reads as ungrouped, the status-quo
        // default. Paired with `Conversation`'s own `decodeIfPresent`: the store is columnar.
        m.registerMigration("v44_sidebar_groups") { db in
            try db.create(table: "sidebar_groups") { t in
                t.column("id", .text).notNull().primaryKey()
                t.column("name", .text).notNull()
                t.column("position", .integer).notNull()
            }
            try db.alter(table: "conversations") { t in
                t.add(column: "sidebarGroupId", .text)
            }
        }
        // #1135: the guest daily spend count, one row per client: the UTC day it counts (`floor(unix / 86400)`) and
        // the tokens spent that day. A row from an earlier day is replaced by the next add, never summed.
        m.registerMigration("v45_guest_spend") { db in
            try db.create(table: "guest_spend") { t in
                t.column("client_id", .text).notNull().primaryKey()
                t.column("day", .integer).notNull()
                t.column("tokens", .integer).notNull()
            }
        }
        // #1115: a peer's message has reached this conversation. NULL (every earlier row) reads as
        // false. Paired with `Conversation`'s own `decodeIfPresent`: the store is columnar.
        m.registerMigration("v46_has_peer_input") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "hasPeerInput", .boolean)
            }
        }
        // #920 slice 2: when Brian put an item away. A visibility flag beside `state`, never a state of its own.
        m.registerMigration("v47_inbox_archived") { db in
            try db.alter(table: "inbox_items") { t in t.add(column: "archivedAt", .datetime) }
        }
        // #1425 A2: the exact call an unattended loop held, bound to the Inbox item that asks Brian about it. The
        // answer runs this row's call, never anything read back from the item's own text.
        m.registerMigration("v48_inbox_loop_calls") { db in
            try db.create(table: "inbox_loop_calls") { t in
                t.column("itemId", .text).primaryKey().references("inbox_items", onDelete: .cascade)
                t.column("conversationId", .text).notNull()
                t.column("callJSON", .text).notNull()
                t.column("ranAt", .datetime)
            }
        }
        // #1425 B: the loop a spend-cap warning is about, and the cap it warned at, bound to the Inbox item that asks
        // Brian. His answer changes that loop's cap through this row alone, once (`answeredAt`).
        m.registerMigration("v49_inbox_loop_caps") { db in
            try db.create(table: "inbox_loop_caps") { t in
                t.column("itemId", .text).primaryKey().references("inbox_items", onDelete: .cascade)
                t.column("conversationId", .text).notNull()
                t.column("loopId", .text).notNull()
                t.column("cap", .integer).notNull()
                t.column("answeredAt", .datetime)
            }
        }
        // #1420: whether every taint so far was fleet code. NULL for older rows, which read as false: full taint. Once
        // numbered v48 and then v49 on its branch (#1462 and #1470 took those), so a dev home that ran that build may
        // hold the column already.
        m.registerMigration("v50_taint_fleet_code_only") { db in
            guard try !db.columns(in: "conversations").contains(where: { $0.name == "taintIsFleetCodeOnly" }) else { return }
            try db.alter(table: "conversations") { t in t.add(column: "taintIsFleetCodeOnly", .boolean) }
        }
        // #925: whether any taint came from outside the machine. NULL for older rows, which back-fill on load from the
        // taint: tainted and not fleet-only is a taint of unknown source, so it reads as outside.
        // And F3's owner opt-out from the ask that flag drives, NULL (off) for every older row.
        m.registerMigration("v51_taint_has_outside_input") { db in
            try db.alter(table: "conversations") { t in
                t.add(column: "taintHasOutsideInput", .boolean)
                t.add(column: "outsideInputOptOut", .boolean)
            }
        }
        // #1534: a fleet judge's DENY, or the person's Deny of a judged call, sticks on the conversation. NULL (never) for
        // every older row.
        m.registerMigration("v52_fleet_judge_denied") { db in
            try db.alter(table: "conversations") { t in t.add(column: "fleetJudgeDenied", .boolean) }
        }
        // #931 B2b: the A2A peer whose task a conversation runs. NULL for every existing row: none is a peer's.
        m.registerMigration("v53_a2a_peer") { db in
            try db.alter(table: "conversations") { t in t.add(column: "a2aPeer", .text) }
        }
        // #1088 S2b: whether any taint came from something other than a guest's own message. NULL for older rows, which
        // load as true when tainted: a taint of unknown source isn't a guest's.
        m.registerMigration("v54_taint_has_non_guest_input") { db in
            try db.alter(table: "conversations") { t in t.add(column: "taintHasNonGuestInput", .boolean) }
        }
        // #1921 part 2: the outbound calls a job run proposed, frozen as asked, and the Inbox item each run's set is
        // bound to, with the version it showed. No foreign key to `job_runs`: a proposal outlives its run's retention.
        m.registerMigration("v55_job_run_proposals") { db in
            try db.create(table: "job_run_proposals") { t in
                t.column("id", .text).primaryKey()
                t.column("runId", .text).notNull().indexed()
                t.column("jobId", .text).notNull()
                t.column("jobName", .text).notNull()
                t.column("seq", .integer).notNull()
                t.column("callJSON", .text).notNull()
                t.column("state", .text).notNull()
                t.column("outcome", .text)
                t.column("decidedAt", .datetime)
                t.uniqueKey(["runId", "seq"])
            }
            try db.create(table: "inbox_job_proposals") { t in
                t.column("itemId", .text).primaryKey().references("inbox_items", onDelete: .cascade)
                t.column("runId", .text).notNull()
                t.column("version", .text).notNull()
                t.column("refusedPastCap", .integer).notNull().defaults(to: 0)
            }
        }
        return m
    }

    // MARK: Search index (#177)

    /// The roles whose text is worth searching: what the user and Iris actually said. `system`
    /// (tool-call pills, launch notices) and `command` (deterministic slash output) are harness
    /// chatter that would drown the record of the conversation.
    private static let indexedRoles: Set<ChatRole> = [.user, .agent]

    /// `rowid` is the indexed row's key, explicitly set to the mirrored `messages` row's own
    /// rowid (#201) rather than left to FTS5's own auto-assignment, so the index can be found and
    /// maintained by primary-key subselect instead of a scan over the UNINDEXED
    /// `(conversationId, ordinal)` columns.
    private static func indexMessage(_ m: ChatMessage, conversationId: String, ordinal: Int, rowid: Int64, db: Database) throws {
        guard indexedRoles.contains(m.role) else { return }
        try db.execute(sql: "INSERT INTO messages_fts (rowid, conversationId, ordinal, role, content) VALUES (?, ?, ?, ?, ?)",
                       arguments: [rowid, conversationId, ordinal, m.role.rawValue, m.content])
    }

    /// Deletes index rows by a primary-key subselect against the *current* `messages` table, so
    /// this must run before the `messages` rows it targets are themselves deleted or replaced:
    /// `INSERT OR REPLACE` allocates a new rowid, and a plain `DELETE` removes the very rows the
    /// subselect needs to find their index counterparts (#201).
    private static func deleteIndex(conversationId: String, fromOrdinal: Int?, db: Database) throws {
        if let fromOrdinal {
            try db.execute(sql: """
                DELETE FROM messages_fts WHERE rowid IN (
                    SELECT rowid FROM messages WHERE conversationId = ? AND ordinal >= ?
                )
                """, arguments: [conversationId, fromOrdinal])
        } else {
            try db.execute(sql: """
                DELETE FROM messages_fts WHERE rowid IN (
                    SELECT rowid FROM messages WHERE conversationId = ?
                )
                """, arguments: [conversationId])
        }
    }

    /// Rebuilds one conversation's index rows from what is currently in `messages`. Used by the
    /// load-time repair, quarantine or ordinal gap (#501), which renumbers the surviving rows
    /// underneath the index. A
    /// direct wipe by `conversationId` rather than `deleteIndex`'s rowid subselect: some of the
    /// stale index rows here point at `messages` rows already quarantined and deleted, so a
    /// subselect against the current table would silently leave those orphaned.
    private static func rebuildIndex(conversationId: String, db: Database) throws {
        try db.execute(sql: "DELETE FROM messages_fts WHERE conversationId = ?", arguments: [conversationId])
        let decoder = JSONDecoder()
        for row in try Row.fetchAll(db, sql: "SELECT rowid, ordinal, payload FROM messages WHERE conversationId = ? ORDER BY ordinal",
                                    arguments: [conversationId]) {
            guard let rowid: Int64 = row["rowid"], let payload: Data = row["payload"],
                  let m = try? decoder.decode(ChatMessage.self, from: payload) else { continue }
            // Not the trapping `Int` subscript (#189).
            guard case .value(let ordinal) = readInt(row, "ordinal") else { continue }
            try indexMessage(m, conversationId: conversationId, ordinal: ordinal, rowid: rowid, db: db)
        }
    }

    /// Test support: how many index rows this conversation has.
    func indexCount(for id: UUID) throws -> Int {
        try writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages_fts WHERE conversationId = ?",
                             arguments: [id.uuidString]) ?? 0
        }
    }

    /// Test support: proves the #201 keying invariant directly — each index row's rowid, by
    /// ordinal — rather than only observing search behavior that would also pass under the old
    /// ordinal-scan keying. Compare against `messageRowidsByOrdinal(for:)`.
    func ftsRowidsByOrdinal(for id: UUID) throws -> [Int: Int64] {
        try writer.read { db in
            var out: [Int: Int64] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT rowid, ordinal FROM messages_fts WHERE conversationId = ?",
                                        arguments: [id.uuidString]) {
                // Not the trapping `Int` subscript (#189): a fixture testing an unreadable-ordinal
                // row can otherwise crash this test-support helper itself.
                guard case .value(let ordinal) = Self.readInt(row, "ordinal"), let rowid: Int64 = row["rowid"] else { continue }
                out[ordinal] = rowid
            }
            return out
        }
    }

    /// Test support: the `messages` table's own rowids, by ordinal — the ground truth
    /// `ftsRowidsByOrdinal(for:)` is checked against.
    func messageRowidsByOrdinal(for id: UUID) throws -> [Int: Int64] {
        try writer.read { db in
            var out: [Int: Int64] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT rowid, ordinal FROM messages WHERE conversationId = ?",
                                        arguments: [id.uuidString]) {
                // Not the trapping `Int` subscript (#189): a fixture testing an unreadable-ordinal
                // row can otherwise crash this test-support helper itself.
                guard case .value(let ordinal) = Self.readInt(row, "ordinal"), let rowid: Int64 = row["rowid"] else { continue }
                out[ordinal] = rowid
            }
            return out
        }
    }

    /// Set once the legacy blob import has run to completion, successful or empty.
    static let legacyImportDoneKey = "legacy_import_done"

    // MARK: Write

    /// Applies a batch of conversation writes in one transaction, but each conversation gets its
    /// own savepoint: if one conversation's writes fail, only that savepoint rolls back and the
    /// rest of the batch still commits. This matters because the spec's retry-by-merge (§3) folds
    /// a failed write's `ChangeSet` into the next one and tries again — one conversation stuck in
    /// a permanently failing state (a decode bug, a future migration mismatch) must not block
    /// persistence for every other open conversation. If any conversation failed, `apply` throws
    /// `ConversationStoreError.partialFailure(failedIds:)` after the transaction commits the
    /// successful ones, so the caller knows exactly which writes to re-queue.
    ///
    /// `unlessCancelled` is checked as the first statement inside the write transaction, after the
    /// writer lock is held: a detached write that lost the race to `AppState.flushSave` must not
    /// re-apply its now-stale snapshot, because the append paths truncate trailing rows and would
    /// delete exactly the rows the quit-time write just added. Standing down here writes nothing
    /// and throws nothing — the caller that cancelled it has already written the current state.
    func apply(_ batch: [ConversationWrite], unlessCancelled: @Sendable () -> Bool = { false }) throws {
        guard !batch.isEmpty else { return }
        let encoder = JSONEncoder()
        var failedIds: [UUID] = []
        try writer.write { db in
            if unlessCancelled() { return }
            for w in batch {
                do {
                    try db.inSavepoint {
                        if self.failInjection?(w.id) == true {
                            throw InjectedWriteFailure()
                        }
                        try Self.applyOne(w, db: db, encoder: encoder)
                        return .commit
                    }
                } catch {
                    failedIds.append(w.id)
                }
            }
        }
        if !failedIds.isEmpty {
            throw ConversationStoreError.partialFailure(failedIds: failedIds)
        }
    }

    private static func applyOne(_ w: ConversationWrite, db: Database, encoder: JSONEncoder) throws {
        if w.changes.deleted {
            // Before the cascade delete: `deleteIndex` finds its rows through a subselect against
            // `messages`, so it must run while those rows still exist (#201). `messages` goes with
            // the conversation by foreign key; a virtual table cannot carry one, so the search
            // index is cleared by hand (#177).
            try Self.deleteIndex(conversationId: w.id.uuidString, fromOrdinal: nil, db: db)
            try db.execute(sql: "DELETE FROM conversations WHERE id = ?", arguments: [w.id.uuidString])
            return
        }
        guard let c = w.snapshot else { return }
        let exists = try (Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversations WHERE id = ?)", arguments: [c.id.uuidString]) ?? 0) == 1
        if !exists || w.changes.created || w.changes.metadata {
            try Self.upsertMetadata(c, exists: exists, db: db, encoder: encoder)
        }
        // #205: written only when it changed. An insert above already wrote it.
        if exists, w.changes.checkpointHistory || w.changes.created {
            try db.execute(sql: "UPDATE conversations SET checkpointHistory = ? WHERE id = ?",
                           arguments: [try Self.historyColumn(c, encoder), c.id.uuidString])
        }
        if w.changes.messagesReplaced {
            // Before the delete, same reason as the conversation-deleted branch above (#201).
            try Self.deleteIndex(conversationId: c.id.uuidString, fromOrdinal: nil, db: db)
            try db.execute(sql: "DELETE FROM messages WHERE conversationId = ?", arguments: [c.id.uuidString])
            try Self.insertMessages(c, from: 0, db: db, encoder: encoder)
        } else {
            if let from = w.changes.messagesFrom { try Self.insertMessages(c, from: from, db: db, encoder: encoder) }
            for id in w.changes.updatedMessageIds {
                guard let m = c.messages.first(where: { $0.id == id }) else { continue }
                try db.execute(sql: "UPDATE messages SET payload = ? WHERE conversationId = ? AND id = ?",
                               arguments: [try Self.json(m, encoder), c.id.uuidString, id.uuidString])
                // A plain UPDATE, unlike `INSERT OR REPLACE`, never reallocates the row's rowid, so
                // the index row keyed by it is still the right one to update in place (#201) — no
                // need to read the ordinal back first or scan the UNINDEXED columns.
                try db.execute(sql: """
                    UPDATE messages_fts SET content = ? WHERE rowid = (
                        SELECT rowid FROM messages WHERE conversationId = ? AND id = ?
                    )
                    """, arguments: [m.content, c.id.uuidString, id.uuidString])
            }
        }
        if w.changes.historyReplaced {
            try db.execute(sql: "DELETE FROM history WHERE conversationId = ?", arguments: [c.id.uuidString])
            try Self.insertHistory(c, from: 0, db: db, encoder: encoder)
        } else if let from = w.changes.historyFrom {
            try Self.insertHistory(c, from: from, db: db, encoder: encoder)
        }
    }

    private static func json<T: Encodable>(_ value: T, _ encoder: JSONEncoder) throws -> String {
        String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// The `checkpointHistory` column's value. NULL when empty, so the overwhelming majority of
    /// rows carry nothing rather than "[]"; `loadAll` reads NULL back as `[]`, so the two are
    /// indistinguishable to every caller.
    private static func historyColumn(_ c: Conversation, _ encoder: JSONEncoder) throws -> String? {
        c.checkpointHistory.isEmpty ? nil : try json(c.checkpointHistory, encoder)
    }

    /// Every column but `checkpointHistory` on an update (#205: that one is written only when it
    /// changed, in `applyOne`); all of them on an insert.
    private static func upsertMetadata(_ c: Conversation, exists: Bool, db: Database, encoder: JSONEncoder) throws {
        let now = Date()
        // The column takes the conversation's own `updatedAt`, not the write clock. Now that
        // `markChanged` advances the field when a conversation is touched (#185 §4), a batch of
        // several dirty conversations flushed together would otherwise all land on the same
        // instant and come back from a restart ordered by flush order rather than by activity.
        let touched = c.updatedAt
        let tokenUsage = try json(c.tokenUsage, encoder)
        let contract = try c.goalContract.map { try json($0, encoder) }
        let result = try c.subagentResult.map { try json($0, encoder) }
        let history = try historyColumn(c, encoder)
        // NULL when absent (the overwhelming majority of rows), like `checkpointHistory` (#191).
        let evaluation = try c.lastGoalEvaluation.map { try json($0, encoder) }
        let report = try c.lastGoalCompletionReport.map { try json($0, encoder) }
        // NULL when absent, like `goalContract` a few lines above (#185).
        let card = try c.sessionCard.map { try json($0, encoder) }
        let grant = try c.sandboxGrant.map { try json($0, encoder) }
        let outboundAllowed = c.outboundAllowedTools.isEmpty ? nil : try json(c.outboundAllowedTools, encoder)
        let jobExemptions = c.jobOutboundExemptions.isEmpty ? nil : try json(c.jobOutboundExemptions, encoder)
        let profileSnapshot = try c.agentProfileSnapshot.map { try json($0, encoder) }
        let loop = try c.loop.map { try json($0, encoder) }
        // NULL when absent, same as outboundAllowedTools/jobOutboundExemptions above (#962).
        let additionalRoots = c.additionalRoots.isEmpty ? nil : try json(c.additionalRoots, encoder)
        if exists {
            try db.execute(sql: """
                UPDATE conversations SET title = ?, updatedAt = ?, workspacePath = ?, activeGoal = ?,
                    messageCountSinceReflection = ?, goalIterationCount = ?, mainAgentSandbox = ?,
                    tokenUsage = ?, goalContract = ?, subagentResult = ?,
                    lastGoalEvaluation = ?, lastGoalCompletionReport = ?, isArchived = ?,
                    isBackground = ?, isPinned = ?, sessionCard = ?, jobProfile = ?, sandboxGrant = ?,
                    hasUnattendedInput = ?, hasUntrustedToolOutput = ?, outboundAllowedTools = ?, jobOutboundExemptions = ?, prefixMismatchBehavior = ?, role = ?, homeWritableOptIn = ?,
                    agentProfile = ?, agentProfileSnapshot = ?,
                    loop = ?, modelTier = ?, lastTouchedAt = ?, archivedAutomaticallyAt = ?, inSessions = ?, additionalRoots = ?, vibecopGuidance = ?, accessProfileId = ?, hasGuestInput = ?, hasPeerInput = ?, sidebarGroupId = ?, taintIsFleetCodeOnly = ?, taintHasOutsideInput = ?, taintHasNonGuestInput = ?, outsideInputOptOut = ?, fleetJudgeDenied = ?, a2aPeer = ?
                WHERE id = ?
                """, arguments: [c.title, touched, c.workspacePath, c.activeGoal, c.messageCountSinceReflection,
                                 c.goalIterationCount, c.mainAgentSandbox?.rawValue, tokenUsage, contract, result,
                                 evaluation, report, c.isArchived, c.isBackground, c.isPinned, card,
                                 c.jobProfile?.rawValue, grant, c.hasUnattendedInput, c.hasUntrustedToolOutput, outboundAllowed, jobExemptions, c.prefixMismatchBehavior?.rawValue,
                                 c.role, c.homeWritableOptIn, c.agentProfile, profileSnapshot, loop, c.modelTier?.rawValue,
                                 c.lastTouchedAt, c.archivedAutomaticallyAt, c.inSessions, additionalRoots, c.vibecopGuidance, c.accessProfileId, c.hasGuestInput, c.hasPeerInput, c.sidebarGroupId?.uuidString, c.taintIsFleetCodeOnly, c.taintHasOutsideInput, c.taintHasNonGuestInput, c.outsideInputOptOut, c.fleetJudgeDenied, c.a2aPeer, c.id.uuidString])
        } else {
            let position = (try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position), 0) FROM conversations") ?? 0) + 1
            try db.execute(sql: """
                INSERT INTO conversations (id, position, title, createdAt, updatedAt, workspacePath, activeGoal,
                    messageCountSinceReflection, goalIterationCount, mainAgentSandbox, tokenUsage, goalContract,
                    subagentResult, checkpointHistory, lastGoalEvaluation, lastGoalCompletionReport, isArchived,
                    isBackground, isPinned, sessionCard, jobProfile, sandboxGrant, hasUnattendedInput,
                    hasUntrustedToolOutput, outboundAllowedTools, jobOutboundExemptions, prefixMismatchBehavior, role, homeWritableOptIn, agentProfile, agentProfileSnapshot, loop, modelTier,
                    lastTouchedAt, archivedAutomaticallyAt, inSessions, additionalRoots, vibecopGuidance, accessProfileId, hasGuestInput, hasPeerInput, sidebarGroupId, taintIsFleetCodeOnly, taintHasOutsideInput, taintHasNonGuestInput, outsideInputOptOut, fleetJudgeDenied, a2aPeer)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [c.id.uuidString, position, c.title, now, touched, c.workspacePath, c.activeGoal,
                                 c.messageCountSinceReflection, c.goalIterationCount, c.mainAgentSandbox?.rawValue,
                                 tokenUsage, contract, result, history, evaluation, report, c.isArchived,
                                 c.isBackground, c.isPinned, card, c.jobProfile?.rawValue, grant, c.hasUnattendedInput,
                                 c.hasUntrustedToolOutput, outboundAllowed, jobExemptions, c.prefixMismatchBehavior?.rawValue, c.role, c.homeWritableOptIn, c.agentProfile, profileSnapshot, loop, c.modelTier?.rawValue,
                                 c.lastTouchedAt, c.archivedAutomaticallyAt, c.inSessions, additionalRoots, c.vibecopGuidance, c.accessProfileId, c.hasGuestInput, c.hasPeerInput, c.sidebarGroupId?.uuidString, c.taintIsFleetCodeOnly, c.taintHasOutsideInput, c.taintHasNonGuestInput, c.outsideInputOptOut, c.fleetJudgeDenied, c.a2aPeer])
        }
    }

    private static func insertMessages(_ c: Conversation, from: Int, db: Database, encoder: JSONEncoder) throws {
        // The search index mirrors exactly what this method writes, so it is truncated from the
        // same ordinal and refilled alongside the rows (#177). `INSERT OR REPLACE` has no
        // equivalent on a virtual table, hence delete-then-insert; it also allocates a fresh
        // `messages` rowid for any ordinal it overwrites, so the truncating delete below (which
        // finds its rows through a `messages` subselect, #201) must run before this loop's
        // `INSERT OR REPLACE`s, while the old rows — and their old rowids — are still there to
        // find. The truncating delete is taken only when there is something at or past `from`:
        // even keyed by rowid, it costs a scan to build the subselect, and a plain append — the
        // hot path, once per message — has nothing there to remove. `messagesReplaced` clears the
        // index itself, before it empties `messages` out from under this check.
        //
        // Both are taken from `min(from, count)`, never `from`: the row truncation below deletes
        // everything at or past `count`, so a `from` beyond the end of the array — a coalesced
        // ChangeSet against a snapshot that shrank — would otherwise check and clear a range
        // starting past the rows it is removing, and leave orphaned index entries behind.
        let truncateFrom = min(from, c.messages.count)
        let staleRows = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE conversationId = ? AND ordinal >= ?",
                                         arguments: [c.id.uuidString, truncateFrom]) ?? 0
        if staleRows > 0 {
            try deleteIndex(conversationId: c.id.uuidString, fromOrdinal: truncateFrom, db: db)
        }
        if from < c.messages.count {
            for ordinal in from..<c.messages.count {
                let m = c.messages[ordinal]
                try db.execute(sql: "INSERT OR REPLACE INTO messages (conversationId, ordinal, id, payload) VALUES (?, ?, ?, ?)",
                               arguments: [c.id.uuidString, ordinal, m.id.uuidString, try json(m, encoder)])
                try indexMessage(m, conversationId: c.id.uuidString, ordinal: ordinal, rowid: db.lastInsertedRowID, db: db)
            }
        }
        // A snapshot shorter than what's on disk (e.g. history/messages cleared and re-appended
        // to fewer entries) leaves stale trailing rows behind; drop anything past the new end.
        try db.execute(sql: "DELETE FROM messages WHERE conversationId = ? AND ordinal >= ?", arguments: [c.id.uuidString, c.messages.count])
    }

    private static func insertHistory(_ c: Conversation, from: Int, db: Database, encoder: JSONEncoder) throws {
        if from < c.history.count {
            for ordinal in from..<c.history.count {
                try db.execute(sql: "INSERT OR REPLACE INTO history (conversationId, ordinal, payload) VALUES (?, ?, ?)",
                               arguments: [c.id.uuidString, ordinal, try json(c.history[ordinal], encoder)])
            }
        }
        try db.execute(sql: "DELETE FROM history WHERE conversationId = ? AND ordinal >= ?", arguments: [c.id.uuidString, c.history.count])
    }

    /// Reads a nullable text column without GRDB's forced-conversion trap on invalid UTF8 bytes.
    /// GRDB's typed `Row` subscript force-tries (`try!`) the SQLite→Swift conversion for both
    /// `String` and `String?`, and `String.fromDatabaseValue` *fails* — rather than returning
    /// nil — when the stored bytes are not valid UTF8, so an ordinary `row[column] as String?`
    /// still crashes the whole load on a corrupted or `rawWrite`-poked column. `Data` never fails
    /// that conversion (it just copies the bytes), so the metadata text columns are read through it
    /// (message and history payloads are read as `Data?` directly and decoded from bytes)
    /// and decoded ourselves; invalid bytes and SQL NULL both come back as `nil`, which is what
    /// every caller below already treats them as (missing/unreadable).
    private static func readText(_ row: Row, _ column: String) -> String? {
        guard let data: Data = row[column] else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// `readText` with SQL NULL and undecodable bytes told apart. A missing value is ordinary
    /// (`workspacePath` is nullable); bytes that are not UTF8 are damage, and silently reading
    /// them as "absent" would load the conversation with a blanked title or a dropped goal
    /// contract and then persist that loss on the next metadata write (review finding, #163
    /// round 2). `loadAll` skips the whole conversation instead.
    private enum TextValue {
        case null
        case invalid
        case text(String)
    }

    private static func readTextValue(_ row: Row, _ column: String) -> TextValue {
        guard let data: Data = row[column] else { return .null }
        guard let s = String(data: data, encoding: .utf8) else { return .invalid }
        return .text(s)
    }

    /// The same trap as `readText`, for integer columns: GRDB's typed `Row` subscript
    /// force-tries the SQLite→Swift conversion, so `row[column] as Int` *and* `row[column] as
    /// Int?` both crash — rather than returning nil — when a `rawWrite` (or any other means) has
    /// left a non-NULL, non-numeric value in the column (#189). `.null` and `.unconvertible` are
    /// told apart because callers treat them differently: an absent `ordinal` is quarantine-worthy
    /// damage the same as a garbled one, but a NULL `messageCountSinceReflection` is just an
    /// unset counter defaulting to 0, while a *garbled* one is still worth a console warning.
    private enum IntValue {
        case null
        case unconvertible
        case value(Int)
    }

    private static func readInt(_ row: Row, _ column: String) -> IntValue {
        let dbValue: DatabaseValue = row[column]
        switch dbValue.storage {
        case .null: return .null
        case .int64(let v): return .value(Int(v))
        default: return .unconvertible
        }
    }

    /// Same trap, for `isArchived` (#182): SQLite stores a `Bool` column as an integer 0/1, so
    /// this mirrors `readInt` rather than reusing GRDB's typed subscript, which force-tries the
    /// conversion and crashes the whole load on a garbled (non-NULL, non-0/1) value (#189).
    private enum BoolValue {
        case null
        case unconvertible
        case value(Bool)
    }

    private static func readBool(_ row: Row, _ column: String) -> BoolValue {
        let dbValue: DatabaseValue = row[column]
        switch dbValue.storage {
        case .null: return .null
        case .int64(let v): return .value(v != 0)
        default: return .unconvertible
        }
    }

    // MARK: Read

    func loadAll() throws -> LoadResult {
        let decoder = JSONDecoder()
        var (result, candidates, gapped, gapNotes): (LoadResult, [QuarantineCandidate], [RenumberTarget], [RenumberTarget: String])
            = try writer.read { db in
            var out = LoadResult(conversations: [], skipped: [])
            var candidates: [QuarantineCandidate] = []
            var gapped: [RenumberTarget] = []
            // What each gap was, for the console line once it is healed. Absent for a table whose
            // only gap is a row being quarantined, which `skipped` already reports.
            var gapNotes: [RenumberTarget: String] = [:]
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM conversations ORDER BY position")
            for row in rows {
                guard let idString = Self.readText(row, "id"), let id = UUID(uuidString: idString) else {
                    out.skipped.append(SkippedRow(conversationId: nil, table: "conversations", ordinal: nil, reason: "bad id"))
                    continue
                }
                // Read every metadata text column first: an undecodable one is damage, and loading
                // the conversation with that column silently blank would persist the loss on the
                // next metadata write.
                var unreadableColumn: String? = nil
                func text(_ column: String) -> String? {
                    switch Self.readTextValue(row, column) {
                    case .null: return nil
                    case .invalid:
                        if unreadableColumn == nil { unreadableColumn = column }
                        return nil
                    case .text(let s): return s
                    }
                }
                let title = text("title")
                let workspacePath = text("workspacePath")
                let activeGoal = text("activeGoal")
                let sandbox = text("mainAgentSandbox")
                let tokenUsage = text("tokenUsage")
                let goalContract = text("goalContract")
                // Supplementary columns lose themselves rather than the conversation (#233).
                //
                // The line is what the conversation *is* versus what happened in it. `title`,
                // `workspacePath`, `activeGoal` and `position` are identity. `mainAgentSandbox`
                // read as absent means "no preference", which would run on the host what was meant
                // to be contained. `tokenUsage` read as absent is a fresh `TokenUsage()`, which a
                // per-run budget compares against as an unspent allowance. `goalContract` is the
                // goal. Those four still take the conversation with them.
                // Collected, not appended: a loss is only reported once the conversation is known
                // to survive it. Three later paths still drop the row — the metadata decode
                // `catch` below, the bulk message/history breaker, and the repair-failure rollback
                // — and a row that reported "kept without its audit trail" and then vanished would
                // tell someone reading the log the opposite of what happened.
                var localSoftLosses: [(column: String, detail: String)] = []
                func supplementary(_ column: String) -> String? {
                    switch Self.readTextValue(row, column) {
                    case .null: return nil
                    case .invalid:
                        localSoftLosses.append((column, "invalid text encoding"))
                        return nil
                    case .text(let s): return s
                    }
                }
                let subagentResult = supplementary("subagentResult")
                let sandboxGrant = supplementary("sandboxGrant")
                let outboundAllowed = supplementary("outboundAllowedTools")
                let jobExemptions = supplementary("jobOutboundExemptions")
                let additionalRoots = supplementary("additionalRoots")
                // #1005: an unreadable value is none (the supplementary read records the loss).
                let vibecopGuidance = supplementary("vibecopGuidance")
                // #974: an unreadable id is none, the same soft-loss shape as above — NOT a
                // reason to decide anything about owner here; `BindingResolver` is what turns a
                // nil or a dangling id into an actual refusal or bind.
                let accessProfileId = supplementary("accessProfileId")
                // #931 B2b: unlike the soft losses above, an unreadable peer stays a peer's task (an empty name no
                // engine can match), so a damaged value never turns a peer's conversation into an ordinary one.
                let a2aPeer: String? = switch Self.readTextValue(row, "a2aPeer") {
                case .null: nil
                case .invalid: ""
                case .text(let s): s
                }
                // #960: an unreadable id is ungrouped, the safe-soft-loss shape above — not a
                // reason to decide anything about the group's own existence here.
                let sidebarGroupId = supplementary("sidebarGroupId")
                let prefixMismatch = supplementary("prefixMismatchBehavior")
                let checkpointHistory = supplementary("checkpointHistory")
                let lastGoalEvaluation = supplementary("lastGoalEvaluation")
                let lastGoalCompletionReport = supplementary("lastGoalCompletionReport")
                // `position` only orders the `SELECT` above and is never decoded into `Conversation`,
                // but an unconvertible value is exactly the same class of damage as an unreadable
                // text column, so it is checked the same way (#189).
                switch Self.readInt(row, "position") {
                case .null, .unconvertible:
                    if unreadableColumn == nil { unreadableColumn = "position" }
                case .value: break
                }
                if let column = unreadableColumn {
                    out.skipped.append(SkippedRow(conversationId: id, table: "conversations", ordinal: nil, reason: "unreadable \(column)"))
                    continue
                }

                var c: Conversation
                do {
                    c = Conversation(id: id, title: title ?? Conversation.untitledTitle, workspacePath: workspacePath)
                    c.activeGoal = activeGoal
                    // Losing a whole conversation over a counter is disproportionate: NULL already
                    // means 0 here, and a garbled value gets the same default plus a console
                    // warning rather than quarantining the conversation (#189).
                    func counter(_ column: String) -> Int {
                        switch Self.readInt(row, column) {
                        case .null: return 0
                        case .value(let v): return v
                        case .unconvertible:
                            print("WARNING: unreadable \(column) for conversation \(id); defaulting to 0")
                            return 0
                        }
                    }
                    c.messageCountSinceReflection = counter("messageCountSinceReflection")
                    c.goalIterationCount = counter("goalIterationCount")
                    c.mainAgentSandbox = sandbox.flatMap(SandboxPref.init(rawValue:))
                    c.tokenUsage = try tokenUsage.map { try decoder.decode(TokenUsage.self, from: Data($0.utf8)) } ?? TokenUsage()
                    if let s = goalContract { c.goalContract = try decoder.decode(GoalContract.self, from: Data(s.utf8)) }
                } catch {
                    // Whole-conversation skip: nothing in memory represents this conversation, so
                    // nothing can ever write to it again. No quarantine/renumber needed.
                    out.skipped.append(SkippedRow(conversationId: id, table: "conversations", ordinal: nil, reason: "\(error)"))
                    continue
                }

                // NULL (a row written before v3) leaves the property at its `[]` default. Unlike
                // goalContract/tokenUsage above, a corrupt checkpointHistory is not fatal to the
                // conversation: it's slice D3's supplementary audit trail of past checkpoint
                // resolutions, not the goal itself. Degrade to `[]` and record the loss rather
                // than dropping every message, contract, and workspace the row also carries.
                // #233 round 2: this decode used to sit in the fatal `do` above, so the column was
                // soft on bad bytes and fatal on bad JSON — the asymmetry #233 exists to remove,
                // with the two halves swapped. Bad JSON is the likelier corruption of the two, and
                // the argument for the column being supplementary does not change with which byte
                // went wrong: it records a run that already finished, and the parent reads its
                // result from `SubagentManager`'s return value rather than from here.
                if let s = subagentResult {
                    do { c.subagentResult = try decoder.decode(SubagentResult.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("subagentResult", "\(error)")) }
                }

                // #282 — supplementary like `subagentResult`: a grant this build cannot read is no
                // grant, which is the narrow answer, and the conversation is kept.
                if let s = sandboxGrant {
                    do { c.sandboxGrant = try decoder.decode(JobGrant.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("sandboxGrant", "\(error)")) }
                }
                // #314: a value this build does not know reads as unset. The next binding 400
                // retries and writes it again, so nothing is lost but one retry.
                if let s = prefixMismatch {
                    c.prefixMismatchBehavior = PrefixMismatchBehavior(rawValue: s)
                    if c.prefixMismatchBehavior == nil {
                        print("WARNING: unrecognised prefixMismatchBehavior \"\(s)\" for conversation \(id); reading as unset")
                    }
                }

                if let s = checkpointHistory {
                    do { c.checkpointHistory = try decoder.decode([CheckpointOutcome].self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("checkpointHistory", "\(error)")) }
                }

                // #191: the pause's surfacing state follows the `checkpointHistory` policy, not the
                // `goalContract` one — a snapshot that will not parse means one empty chip, not a
                // lost conversation (spec §4). The `SkippedRow` reaches the launch notice.
                if let s = lastGoalEvaluation {
                    do { c.lastGoalEvaluation = try decoder.decode(GoalEvaluation.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("lastGoalEvaluation", "\(error)")) }
                }
                if let s = lastGoalCompletionReport {
                    do { c.lastGoalCompletionReport = try decoder.decode(JSONValue.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("lastGoalCompletionReport", "\(error)")) }
                }

                // A garbled flag must not cost the user a conversation: default to active and
                // warn, matching the counter policy above rather than `position`'s quarantine
                // (#189). The failure direction is toward visibility. Read through `readBool`,
                // not GRDB's typed subscript, which force-tries the conversion and crashes the
                // whole load on a non-NULL, non-0/1 value instead of defaulting.
                switch Self.readBool(row, "isArchived") {
                case .null: c.isArchived = false
                case .value(let v): c.isArchived = v
                case .unconvertible:
                    print("WARNING: unreadable isArchived for conversation \(id); defaulting to active")
                    c.isArchived = false
                }

                // #187 — same policy as `isArchived` above: a garbled flag degrades to false
                // (visible, foreground, unpinned) with a warning rather than costing the row.
                switch Self.readBool(row, "isBackground") {
                case .null: c.isBackground = false
                case .value(let v): c.isBackground = v
                case .unconvertible:
                    print("WARNING: unreadable isBackground for conversation \(id); defaulting to foreground")
                    c.isBackground = false
                }
                switch Self.readBool(row, "isPinned") {
                case .null: c.isPinned = false
                case .value(let v): c.isPinned = v
                case .unconvertible:
                    print("WARNING: unreadable isPinned for conversation \(id); defaulting to unpinned")
                    c.isPinned = false
                }
                // #187 §0.5 structural ruling: degrades to false (untainted) like the flags above.
                // The narrow direction here is "false" — a conversation a garbled flag cost its
                // taint is read as never having one, same as a pre-migration row with NULL — never
                // "true", which would gate job creation in a conversation that never had a turn
                // start on it without the owner present.
                switch Self.readBool(row, "hasUnattendedInput") {
                case .null: c.hasUnattendedInput = false
                case .value(let v): c.hasUnattendedInput = v
                case .unconvertible:
                    print("WARNING: unreadable hasUnattendedInput for conversation \(id); defaulting to untainted")
                    c.hasUnattendedInput = false
                }
                // #1246: false for a NULL or garbled value, the status-quo default (no guest message known).
                switch Self.readBool(row, "hasGuestInput") {
                case .null: c.hasGuestInput = false
                case .value(let v): c.hasGuestInput = v
                case .unconvertible:
                    print("WARNING: unreadable hasGuestInput for conversation \(id); defaulting to false")
                    c.hasGuestInput = false
                }
                // #1115: false for NULL (every earlier row: no peer message known). A garbled value reads
                // as true, the cautious side: YOLO stays off rather than coming back on a bad read.
                switch Self.readBool(row, "hasPeerInput") {
                case .null: c.hasPeerInput = false
                case .value(let v): c.hasPeerInput = v
                case .unconvertible:
                    print("WARNING: unreadable hasPeerInput for conversation \(id); treating it as set")
                    c.hasPeerInput = true
                }
                // #813: the opposite default. True is the cautious side of this flag, so a row that
                // predates it (NULL) or whose value is garbled reads as tainted.
                switch Self.readBool(row, "hasUntrustedToolOutput") {
                case .null: c.hasUntrustedToolOutput = true
                case .value(let v): c.hasUntrustedToolOutput = v
                case .unconvertible:
                    print("WARNING: unreadable hasUntrustedToolOutput for conversation \(id); defaulting to tainted")
                    c.hasUntrustedToolOutput = true
                }
                // #1420: false, full taint, is the cautious side, for an older row and an unreadable one alike. Read only
                // when the taint itself read cleanly: a garbled taint loads tainted, and then fully (dev-2's #1466 review).
                if case .value = Self.readBool(row, "hasUntrustedToolOutput"),
                   case .value(let v) = Self.readBool(row, "taintIsFleetCodeOnly") { c.taintIsFleetCodeOnly = v }
                // #925: true, outside input, is the cautious side. A garbled or NULL taint loads tainted and so outside; an
                // older row (NULL) back-fills from its taint, whose source is unknown unless it was fleet-code-only.
                switch (Self.readBool(row, "hasUntrustedToolOutput"), Self.readBool(row, "taintHasOutsideInput")) {
                case (.value, .value(let v)): c.taintHasOutsideInput = v
                case (.value, .null): c.taintHasOutsideInput = c.hasUntrustedToolOutput && !c.taintIsFleetCodeOnly
                default: c.taintHasOutsideInput = true
                }
                // #1088 S2b: true, a taint that isn't only a guest's, is the cautious side. A garbled or NULL taint loads
                // tainted and so not a guest's; an older row (NULL) back-fills from its taint, whose source is unknown.
                switch (Self.readBool(row, "hasUntrustedToolOutput"), Self.readBool(row, "taintHasNonGuestInput")) {
                case (.value, .value(let v)): c.taintHasNonGuestInput = v
                case (.value, .null): c.taintHasNonGuestInput = c.hasUntrustedToolOutput
                default: c.taintHasNonGuestInput = true
                }
                // #925 F3: only a clean true is the owner's opt-out; NULL and garbled read as off, the cautious side.
                if case .value(let v) = Self.readBool(row, "outsideInputOptOut") { c.outsideInputOptOut = v }
                // #1534: a garbled value reads as denied, which keeps the judge off: the cautious side. NULL is never.
                switch Self.readBool(row, "fleetJudgeDenied") {
                case .value(let v): c.fleetJudgeDenied = v
                case .null: c.fleetJudgeDenied = false
                default: c.fleetJudgeDenied = true
                }
                // #812: an unreadable list is none. That fails toward asking, which is the safe side.
                if let s = outboundAllowed {
                    do { c.outboundAllowedTools = try decoder.decode([String].self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("outboundAllowedTools", "\(error)")) }
                }
                c.vibecopGuidance = vibecopGuidance
                c.accessProfileId = accessProfileId
                c.a2aPeer = a2aPeer
                // #960: an id that no longer parses as a UUID (damaged text) is ungrouped, same
                // fail-safe direction as an unreadable column — never promoted to an error state.
                if let sidebarGroupId, let parsed = UUID(uuidString: sidebarGroupId) {
                    c.sidebarGroupId = parsed
                }
                // #962: an unreadable list is none, same fail-safe shape as outboundAllowedTools above.
                if let s = additionalRoots {
                    do { c.additionalRoots = try decoder.decode([String].self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("additionalRoots", "\(error)")) }
                }
                if let s = jobExemptions {
                    do { c.jobOutboundExemptions = try decoder.decode([String].self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("jobOutboundExemptions", "\(error)")) }
                }

                // #187 deliverable 3 — degrades like the flags above rather than costing the
                // conversation, but NOT to nil: nil means "not a job run", which is the unnarrowed
                // tool surface, so a profile this build cannot read would fail *open* and the next
                // metadata write would make that permanent. A stamped-but-unrecognized value
                // therefore reads as `.readOnly`, the narrowest profile. Only SQL NULL is nil.
                let profileValue: DatabaseValue? = row["jobProfile"]
                if let profileValue, !profileValue.isNull {
                    if let parsed = String.fromDatabaseValue(profileValue).flatMap(JobProfile.init(rawValue:)) {
                        c.jobProfile = parsed
                    } else {
                        print("WARNING: unreadable jobProfile for conversation \(id); narrowing to readOnly")
                        c.jobProfile = .readOnly
                    }
                }

                // #185 -- surfaced, not just written: `updatedAt` has been a store column since v1
                // but nothing decoded it back into `Conversation` until now. `Date`'s own
                // `fromDatabaseValue` (unlike the trapping typed row subscript, #189) returns nil
                // rather than crashing on a garbled value, so a damaged timestamp defaults instead
                // of costing the conversation.
                let updatedAtValue: DatabaseValue = row["updatedAt"]
                c.updatedAt = Date.fromDatabaseValue(updatedAtValue) ?? Date()
                // #231: NULL on every row before v30. An unreadable date is no date: the sweep
                // restamps it from `updatedAt`, and an unreadable flag is "not in sessions", so
                // neither can get a conversation archived early.
                c.lastTouchedAt = Date.fromDatabaseValue(row["lastTouchedAt"] as DatabaseValue)
                c.archivedAutomaticallyAt = Date.fromDatabaseValue(row["archivedAutomaticallyAt"] as DatabaseValue)
                if case .value(let v) = Self.readBool(row, "inSessions") { c.inSessions = v }

                // An unreadable identity must not cost the user a conversation (#185 §6.1). Same
                // policy as `checkpointHistory`, opposite of `goalContract`: read directly through
                // `readTextValue` rather than the `text()` closure above, whose `.invalid` case is
                // fatal to the whole row -- here even non-UTF8 bytes degrade to "uncarded" plus a
                // reported loss, never a dropped conversation.
                switch Self.readTextValue(row, "sessionCard") {
                case .null:
                    break
                case .invalid:
                    localSoftLosses.append(("sessionCard", "invalid text encoding"))
                case .text(let s):
                    do { c.sessionCard = try decoder.decode(SessionCard.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("sessionCard", "\(error)")) }
                }

                // #469: like the card, an unreadable role degrades to "no role" plus a reported loss.
                switch Self.readTextValue(row, "role") {
                case .null: break
                case .invalid: localSoftLosses.append(("role", "invalid text encoding"))
                case .text(let s): c.role = s
                }
                // #611: an unreadable opt-in degrades to none (the safe side) plus a reported loss.
                switch Self.readTextValue(row, "homeWritableOptIn") {
                case .null: break
                case .invalid: localSoftLosses.append(("homeWritableOptIn", "invalid text encoding"))
                case .text(let s): c.homeWritableOptIn = s
                }
                // #465: the link degrades to none plus a reported loss; a snapshot that does not
                // decode drops only itself, like `checkpointHistory`, and the link still stands.
                switch Self.readTextValue(row, "agentProfile") {
                case .null: break
                case .invalid: localSoftLosses.append(("agentProfile", "invalid text encoding"))
                case .text(let s): c.agentProfile = s
                }
                switch Self.readTextValue(row, "agentProfileSnapshot") {
                case .null: break
                case .invalid: localSoftLosses.append(("agentProfileSnapshot", "invalid text encoding"))
                case .text(let s):
                    do { c.agentProfileSnapshot = try decoder.decode(AgentProfileSnapshot.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("agentProfileSnapshot", "\(error)")) }
                }
                // #190: a loop that does not decode drops only itself, as a reported loss.
                switch Self.readTextValue(row, "loop") {
                case .null: break
                case .invalid: localSoftLosses.append(("loop", "invalid text encoding"))
                case .text(let s):
                    do { c.loop = try decoder.decode(ConversationLoop.self, from: Data(s.utf8)) }
                    catch { localSoftLosses.append(("loop", "\(error)")) }
                }
                // #667: an unknown tier name drops only the tier, as a reported loss.
                switch Self.readTextValue(row, "modelTier") {
                case .null: break
                case .invalid: localSoftLosses.append(("modelTier", "invalid text encoding"))
                case .text(let s):
                    if let tier = ModelTier(rawValue: s) { c.modelTier = tier }
                    else { localSoftLosses.append(("modelTier", "unknown tier \(s)")) }
                }

                // Per-conversation, so the bulk breaker below can throw the lot away.
                var localSkipped: [SkippedRow] = []
                var localCandidates: [QuarantineCandidate] = []
                var totals: [String: Int] = ["messages": 0, "history": 0]
                var failures: [String: Int] = ["messages": 0, "history": 0]
                // The ordinals of the rows that decoded, in order (#501). The in-memory array is
                // indexed 0..<n and the next append writes at index n, so any gap here means that
                // append lands on a row that is already there.
                var kept: [String: [Int]] = ["messages": [], "history": []]
                // Every readable ordinal, decoded or not, to tell a real hole from a quarantine.
                var seen: [String: [Int]] = ["messages": [], "history": []]

                // `rowid` is selected alongside `ordinal`/`payload` so a row whose ordinal is
                // itself unreadable can still be found and removed in the repair transaction
                // below — its primary key, `(conversationId, ordinal)`, is exactly the column
                // that's damaged (#189).
                for r in try Row.fetchAll(db, sql: "SELECT rowid, ordinal, payload FROM messages WHERE conversationId = ? ORDER BY ordinal", arguments: [idString]) {
                    let rowid: Int64? = r["rowid"]
                    let raw: Data? = r["payload"]
                    totals["messages", default: 0] += 1
                    let readOrdinal = Self.readInt(r, "ordinal")
                    if case .value(let ordinal) = readOrdinal { seen["messages", default: []].append(ordinal) }
                    switch readOrdinal {
                    case .null, .unconvertible:
                        failures["messages", default: 0] += 1
                        localSkipped.append(SkippedRow(conversationId: id, table: "messages", ordinal: nil, reason: "unreadable ordinal"))
                        localCandidates.append(QuarantineCandidate(conversationId: id, table: "messages", ordinal: nil, rowid: rowid, payload: raw, reason: "unreadable ordinal"))
                    case .value(let ordinal):
                        guard let raw else {
                            failures["messages", default: 0] += 1
                            localSkipped.append(SkippedRow(conversationId: id, table: "messages", ordinal: ordinal, reason: "unreadable payload"))
                            localCandidates.append(QuarantineCandidate(conversationId: id, table: "messages", ordinal: ordinal, rowid: rowid, payload: nil, reason: "unreadable payload"))
                            continue
                        }
                        do { c.messages.append(try decoder.decode(ChatMessage.self, from: raw)); kept["messages", default: []].append(ordinal) }
                        catch {
                            failures["messages", default: 0] += 1
                            localSkipped.append(SkippedRow(conversationId: id, table: "messages", ordinal: ordinal, reason: "\(error)"))
                            localCandidates.append(QuarantineCandidate(conversationId: id, table: "messages", ordinal: ordinal, rowid: rowid, payload: raw, reason: "\(error)"))
                        }
                    }
                }
                for r in try Row.fetchAll(db, sql: "SELECT rowid, ordinal, payload FROM history WHERE conversationId = ? ORDER BY ordinal", arguments: [idString]) {
                    let rowid: Int64? = r["rowid"]
                    let raw: Data? = r["payload"]
                    totals["history", default: 0] += 1
                    let readOrdinal = Self.readInt(r, "ordinal")
                    if case .value(let ordinal) = readOrdinal { seen["history", default: []].append(ordinal) }
                    switch readOrdinal {
                    case .null, .unconvertible:
                        failures["history", default: 0] += 1
                        localSkipped.append(SkippedRow(conversationId: id, table: "history", ordinal: nil, reason: "unreadable ordinal"))
                        localCandidates.append(QuarantineCandidate(conversationId: id, table: "history", ordinal: nil, rowid: rowid, payload: raw, reason: "unreadable ordinal"))
                    case .value(let ordinal):
                        guard let raw else {
                            failures["history", default: 0] += 1
                            localSkipped.append(SkippedRow(conversationId: id, table: "history", ordinal: ordinal, reason: "unreadable payload"))
                            localCandidates.append(QuarantineCandidate(conversationId: id, table: "history", ordinal: ordinal, rowid: rowid, payload: nil, reason: "unreadable payload"))
                            continue
                        }
                        do { c.history.append(try decoder.decode(Content.self, from: raw)); kept["history", default: []].append(ordinal) }
                        catch {
                            failures["history", default: 0] += 1
                            localSkipped.append(SkippedRow(conversationId: id, table: "history", ordinal: ordinal, reason: "\(error)"))
                            localCandidates.append(QuarantineCandidate(conversationId: id, table: "history", ordinal: ordinal, rowid: rowid, payload: raw, reason: "\(error)"))
                        }
                    }
                }

                // Bulk breaker (review finding, #163 round 2): one bad row among good ones is a
                // damaged row and gets quarantined so the good ones stay usable. An entire table
                // failing is a different animal — a schema or decoder regression, not rot — and
                // emptying it into `quarantine` would turn a fixable bug into real data loss. Leave
                // every row exactly where it is, report it once, and drop the conversation from
                // this load so nothing in memory can overwrite it.
                let bulkFailed = ["messages", "history"].filter { (totals[$0] ?? 0) > 0 && failures[$0] == totals[$0] }
                if !bulkFailed.isEmpty {
                    for table in bulkFailed {
                        out.skipped.append(SkippedRow(conversationId: id, table: table, ordinal: nil,
                                                      reason: "all \(totals[table] ?? 0) rows unreadable; left in place"))
                    }
                    // The other table's individual bad rows are still worth reporting — they are
                    // real damage and the console log is the only place they surface. They are not
                    // quarantined: this conversation is excluded from the load, so nothing may be
                    // rewritten under it.
                    out.skipped.append(contentsOf: localSkipped.filter { !bulkFailed.contains($0.table) })
                    continue
                }

                out.skipped.append(contentsOf: localSkipped)
                // The one point the conversation is genuinely known to survive.
                for loss in localSoftLosses {
                    out.skipped.append(SkippedRow(conversationId: id, table: "conversations", ordinal: nil,
                                                  reason: "unreadable \(loss.column): \(loss.detail)", kept: true))
                }
                candidates.append(contentsOf: localCandidates)
                for table in ["messages", "history"] {
                    let target = RenumberTarget(conversationId: id, table: table)
                    if !Self.isContiguousFromZero(kept[table] ?? []) { gapped.append(target) }
                    if let note = Self.gapNote(seen[table] ?? []) { gapNotes[target] = note }
                }
                out.conversations.append(c)
            }
            return (out, candidates, gapped, gapNotes)
        }

        guard !candidates.isEmpty || !gapped.isEmpty else { return result }
        let candidateConversationIds = Set(candidates.map(\.conversationId) + gapped.map(\.conversationId))
        var failed: Set<UUID> = []

        // Repair inside one write transaction, only when there is something to repair: quarantine
        // the bad rows, then renumber what's left so ordinals stay contiguous 0..<n. Left as-is,
        // the in-memory array above (already compacted by the skips) and the on-disk ordinals
        // disagree — the next append uses the compacted in-memory index as the ordinal, so it
        // `INSERT OR REPLACE`s the wrong row while the trailing-row `DELETE` drops a good one
        // (review finding, #163 round 1). A gap with no bad row in it, such as the hole two
        // writers left before #491, disagrees the same way and is renumbered the same way (#501).
        //
        // Each conversation's repair runs in its own savepoint (#501 review): one that throws rolls
        // back only that conversation's quarantine and renumber, and only it is excluded and
        // reported via `repairFailed` (#189). If the transaction itself fails, every conversation
        // that had a candidate or a gap is excluded. A conversation with nothing to repair was
        // never touched by this transaction and is returned as-is.
        do {
            try writer.write { db in
                let now = Date()
                // A gap with nothing to quarantine (#501) is a group with no candidates: the
                // renumber below still runs for it.
                var grouped: [RenumberTarget: [QuarantineCandidate]] = [:]
                for candidate in candidates {
                    grouped[RenumberTarget(conversationId: candidate.conversationId, table: candidate.table), default: []].append(candidate)
                }
                for target in gapped where grouped[target] == nil { grouped[target] = [] }
                // One savepoint per conversation, as `apply` does: a repair that fails rolls back
                // only that conversation's tables, and the others still heal.
                for (conversationId, targets) in Dictionary(grouping: grouped.keys, by: \.conversationId) {
                    do {
                        try db.inSavepoint {
                            if self.failInjection?(conversationId) == true {
                                throw InjectedWriteFailure()
                            }
                            for target in targets {
                                try Self.repairTable(target, quarantining: grouped[target] ?? [], at: now, db: db)
                            }
                            return .commit
                        }
                    } catch {
                        failed.insert(conversationId)
                    }
                }
            }
        } catch {
            // The transaction itself failed (it could not begin or commit): nothing was written.
            failed = candidateConversationIds
        }
        if !failed.isEmpty {
            result.conversations.removeAll { failed.contains($0.id) }
            result.repairFailed = failed.sorted { $0.uuidString < $1.uuidString }
        }
        for target in gapped.sorted(by: { ($0.conversationId.uuidString, $0.table) < ($1.conversationId.uuidString, $1.table) })
        where !failed.contains(target.conversationId) {
            if let note = gapNotes[target] {
                print("Renumbered \(target.table) of conversation \(target.conversationId.uuidString) to 0..<n at load: \(note) (#501).")
            }
        }
        return result
    }

    /// One table's load-time repair: quarantine `group`, renumber the rest to 0..<n in order, and
    /// rebuild the search index when it is `messages`. An empty `group` is a gap alone (#501).
    private static func repairTable(_ target: RenumberTarget, quarantining group: [QuarantineCandidate],
                                    at now: Date, db: Database) throws {
        let convIdString = target.conversationId.uuidString
        let table = target.table
        for candidate in group {
            try db.execute(sql: """
                INSERT INTO quarantine (conversationId, sourceTable, ordinal, payload, reason, quarantinedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [convIdString, table, candidate.ordinal, candidate.payload, candidate.reason, now])
            // A normal candidate is found by its (conversationId, ordinal) primary key;
            // one whose ordinal is itself unreadable (#189) has no usable ordinal to
            // match on, so it is found and removed by rowid instead.
            if let ordinal = candidate.ordinal {
                try db.execute(sql: "DELETE FROM \(table) WHERE conversationId = ? AND ordinal = ?",
                               arguments: [convIdString, ordinal])
            } else if let rowid = candidate.rowid {
                try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowid])
            }
        }
        // Renumber the survivors to a contiguous 0..<n, preserving relative order.
        // Shifting by a large, out-of-range offset first avoids colliding with the
        // (conversationId, ordinal) primary key while rows are retargeted one at a time.
        try db.execute(sql: "UPDATE \(table) SET ordinal = ordinal + 1000000 WHERE conversationId = ?", arguments: [convIdString])
        let survivors = try Row.fetchAll(db, sql: "SELECT ordinal FROM \(table) WHERE conversationId = ? ORDER BY ordinal ASC", arguments: [convIdString])
        for (index, row) in survivors.enumerated() {
            let shifted: Int = row["ordinal"]
            try db.execute(sql: "UPDATE \(table) SET ordinal = ? WHERE conversationId = ? AND ordinal = ?", arguments: [index, convIdString, shifted])
        }
        // The index row itself is now correctly keyed (rowid is untouched by the plain
        // UPDATEs above, #201), but it still carries the pre-renumber `ordinal` as a
        // display column, and some index rows point at messages just quarantined and
        // deleted. Rebuild from the survivors so both are right (#177).
        if table == "messages" {
            try Self.rebuildIndex(conversationId: convIdString, db: db)
        }
    }

    /// Whether ascending, unique ordinals are exactly 0..<count. Unique because they are read off
    /// the `(conversationId, ordinal)` primary key, so the ends decide it.
    static func isContiguousFromZero(_ ascending: [Int]) -> Bool {
        guard let first = ascending.first, let last = ascending.last else { return true }
        return first == 0 && last == ascending.count - 1
    }

    /// What is wrong with a table's readable ordinals, or nil when they are 0..<n. Lists at most
    /// ten missing ordinals; a table can be thousands of rows.
    static func gapNote(_ ascending: [Int]) -> String? {
        guard !isContiguousFromZero(ascending), let last = ascending.last else { return nil }
        let present = Set(ascending)
        let range = 0...max(last, 0)
        let missingCount = range.count - present.filter { range.contains($0) }.count
        let missing = range.lazy.filter { !present.contains($0) }.prefix(10).map(String.init)
        var note = "\(ascending.count) rows, \(missingCount) missing ordinal\(missingCount == 1 ? "" : "s")"
        if !missing.isEmpty {
            note += " (" + missing.joined(separator: ", ") + (missingCount > missing.count ? ", …" : "") + ")"
        }
        if let first = ascending.first, first < 0 { note += ", first ordinal \(first)" }
        return note
    }

    func counts(for id: UUID) throws -> (messages: Int, history: Int) {
        try writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE conversationId = ?", arguments: [id.uuidString]) ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM history WHERE conversationId = ?", arguments: [id.uuidString]) ?? 0)
        }
    }

    /// Test support: how many rows this conversation has had quarantined by `loadAll`.
    func quarantineCount(for id: UUID) throws -> Int {
        try writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quarantine WHERE conversationId = ?", arguments: [id.uuidString]) ?? 0
        }
    }

    /// Test support: the `(sourceTable, ordinal, reason)` of every quarantined row for this
    /// conversation. `ordinal` is nil for #189's "unreadable ordinal" case — proves the
    /// `v5_quarantine_ordinal_nullable` migration actually relaxed the column, since a still-NOT
    /// NULL column would have failed the `INSERT` that put the row here in the first place.
    func quarantinedRows(for id: UUID) throws -> [(table: String, ordinal: Int?, reason: String)] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT sourceTable, ordinal, reason FROM quarantine WHERE conversationId = ?",
                             arguments: [id.uuidString]).map {
                (table: Self.readText($0, "sourceTable") ?? "", ordinal: $0["ordinal"], reason: Self.readText($0, "reason") ?? "")
            }
        }
    }

    func isEmpty() throws -> Bool {
        try writer.read { db in (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversations") ?? 0) == 0 }
    }

    /// Test support: the raw `position` column, keyed by conversation id — lets a test assert
    /// positions stay distinct across deletions and re-insertions without relying solely on
    /// `loadAll`'s array order.
    func positions() throws -> [UUID: Int] {
        try writer.read { db in
            var out: [UUID: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, position FROM conversations") {
                guard let idString = Self.readText(row, "id"), let id = UUID(uuidString: idString) else { continue }
                if let position: Int = row["position"] { out[id] = position }
            }
            return out
        }
    }

    /// #960: assigns sequential `position` values (0, 1, 2, …) to exactly the conversations
    /// named, in the order given — a drag-reorder within a sidebar bucket (a team, or the
    /// ungrouped list). One transaction, so a crash mid-reorder never leaves two rows sharing a
    /// position. Does not touch any conversation not named.
    func reorderConversations(_ orderedIds: [UUID]) throws {
        try writer.write { db in
            for (index, id) in orderedIds.enumerated() {
                try db.execute(sql: "UPDATE conversations SET position = ? WHERE id = ?", arguments: [index, id.uuidString])
            }
        }
    }

    /// Full-text search across every persisted conversation's user and agent messages. Ranked by
    /// bm25 (best match first), ties broken by the conversation's `updatedAt` so the more recent
    /// chat wins. An empty or all-punctuation query matches nothing: the fact store answers a
    /// blank query with "the most recent facts", but there is no equivalent here — "the most
    /// recent messages" are the ones already in context.
    /// `excluding` and `includeBackground` default to no filter, background included, which is what
    /// `/search` and the sidebar's search field use. The model's two narrow it: `search_memory`
    /// (#1884) and `search_conversations` (#187 §0.5) both exclude the calling conversation and
    /// every subagent's. `search_conversations` also leaves out guests' conversations and never
    /// surfaces a background job run's transcript, which `get_job_run` reads instead.
    func searchConversations(query: String, limit: Int = 10, excluding: Set<UUID> = [],
                             includeBackground: Bool = true) throws -> [ConversationHit] {
        let sanitized = Self.sanitizeFTSQuery(query.trimmingCharacters(in: .whitespacesAndNewlines))
        // FTS5Pattern, not FTS3Pattern: the pattern is tokenized by the same unicode61 tokenizer
        // that built the index, so a query for "Café" finds the row indexed as "cafe". The FTS3
        // tokenizer folds ASCII case only and keeps diacritics, which silently missed those rows.
        guard !sanitized.trimmingCharacters(in: .whitespaces).isEmpty,
              let pattern = FTS5Pattern(matchingAnyTokenIn: sanitized) else { return [] }
        return try writer.read { db in
            var sql = """
                SELECT messages_fts.conversationId AS cid, messages_fts.ordinal AS ord,
                       messages_fts.role AS role, conversations.title AS title,
                       conversations.updatedAt AS updatedAt,
                       snippet(messages_fts, 3, '', '', '\u{2026}', 12) AS snippet
                FROM messages_fts
                JOIN conversations ON conversations.id = messages_fts.conversationId
                WHERE messages_fts MATCH ?
                """
            var arguments: [DatabaseValueConvertible?] = [pattern]
            if !includeBackground {
                sql += " AND conversations.isBackground = 0"
            }
            if !excluding.isEmpty {
                let placeholders = excluding.map { _ in "?" }.joined(separator: ", ")
                sql += " AND conversations.id NOT IN (\(placeholders))"
                arguments.append(contentsOf: excluding.map { $0.uuidString })
            }
            sql += """
                 ORDER BY bm25(messages_fts), conversations.updatedAt DESC
                LIMIT ?
                """
            arguments.append(limit)
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.compactMap { row in
                guard let idString = Self.readText(row, "cid"), let id = UUID(uuidString: idString),
                      let ordinal: Int = row["ord"],
                      let role = Self.readText(row, "role").flatMap(ChatRole.init(rawValue:))
                else { return nil }
                // GRDB's typed `Date` subscript is pickier about the stored format than
                // `fromDatabaseValue`, and a hit should not vanish over an unparsed timestamp —
                // but unlike `loadAll`'s `?? Date()`, there is no good default to report here: a
                // hit from 2019 falling back to "now" would tell the model it was just touched
                // (fix round 1 review). `nil` and the caller omits the date instead.
                let updatedAtValue: DatabaseValue = row["updatedAt"]
                let updatedAt = Date.fromDatabaseValue(updatedAtValue)
                return ConversationHit(conversationId: id,
                                       title: Self.readText(row, "title") ?? "Untitled",
                                       role: role,
                                       ordinal: ordinal,
                                       snippet: Self.readText(row, "snippet") ?? "",
                                       updatedAt: updatedAt)
            }
        }
    }

    /// Same rule as the fact store's: strip everything that is not alphanumeric or whitespace, so
    /// no user text can be read as FTS5 query syntax.
    private static func sanitizeFTSQuery(_ query: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        return String(String.UnicodeScalarView(query.unicodeScalars.filter { allowed.contains($0) }))
    }

    // MARK: Held context writes (#813)

    /// Inserts or replaces one held item, whole.
    func savePendingWrite(_ item: PendingContextWrite) throws {
        let args = String(decoding: try JSONEncoder().encode(item.args), as: UTF8.self)
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO pending_context_writes (id, conversationId, rootConversationId, toolName, args, workspacePath,
                    targetPath, targetSha256, firstLine, createdAt, state, turnId, isPinnedIris, decidedAt, outcome)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET state = excluded.state, decidedAt = excluded.decidedAt,
                    outcome = excluded.outcome
                """, arguments: [item.id.uuidString, item.conversationId.uuidString, item.rootConversationId?.uuidString,
                                 item.toolName, args,
                                 item.workspacePath, item.targetPath, item.targetSha256, item.firstLine,
                                 item.createdAt, item.state.rawValue, item.turnId?.uuidString, item.isPinnedIris,
                                 item.decidedAt, item.outcome])
        }
    }

    /// Every held item, oldest first. A row this build can't read is skipped and logged, never
    /// fatal: the store must still load.
    func loadPendingWrites() throws -> [PendingContextWrite] {
        try writer.read { db in try Self.pendingWrites(db) }
    }

    static func pendingWrites(_ db: Database) throws -> [PendingContextWrite] {
        try Row.fetchAll(db, sql: "SELECT * FROM pending_context_writes ORDER BY createdAt, id").compactMap { row in
            guard let id = (row["id"] as String?).flatMap(UUID.init(uuidString:)),
                  let conversationId = (row["conversationId"] as String?).flatMap(UUID.init(uuidString:)),
                  let toolName = row["toolName"] as String?,
                  let argsText = row["args"] as String?,
                  let args = try? JSONDecoder().decode([String: JSONValue].self, from: Data(argsText.utf8)),
                  let firstLine = row["firstLine"] as String?,
                  let createdAt = row["createdAt"] as Date?,
                  let state = (row["state"] as String?).flatMap(PendingContextWrite.State.init(rawValue:)) else {
                print("WARNING: unreadable held context write row; skipped")
                return nil
            }
            return PendingContextWrite(id: id, conversationId: conversationId,
                                       rootConversationId: (row["rootConversationId"] as String?).flatMap(UUID.init(uuidString:)),
                                       toolName: toolName, args: args,
                                       workspacePath: row["workspacePath"], targetPath: row["targetPath"],
                                       targetSha256: row["targetSha256"], firstLine: firstLine, createdAt: createdAt,
                                       state: state, turnId: (row["turnId"] as String?).flatMap(UUID.init(uuidString:)),
                                       isPinnedIris: row["isPinnedIris"], decidedAt: row["decidedAt"], outcome: row["outcome"])
        }
    }

    /// #817's report reads the store file directly, read-only: no migration, no lock, no write.
    /// A store with no such table yet (older than #813) reads as no rows.
    static func readPendingWrites(at url: URL) throws -> [PendingContextWrite] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        var c = Configuration()
        c.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: c)
        return try queue.read { db in
            guard try db.tableExists("pending_context_writes") else { return [] }
            return try pendingWrites(db)
        }
    }

    // MARK: Sidebar teams (#960)

    /// Every persisted group, lowest `position` first. A row this build can't read is skipped and
    /// logged, never fatal — same shape as `loadPendingWrites`.
    func loadSidebarGroups() throws -> [SidebarGroup] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, position FROM sidebar_groups ORDER BY position").compactMap { row in
                guard let idString = Self.readText(row, "id"), let id = UUID(uuidString: idString),
                      let name = Self.readText(row, "name") else {
                    print("WARNING: unreadable sidebar_groups row; skipped")
                    return nil
                }
                let position: Int = (row["position"] as Int?) ?? 0
                return SidebarGroup(id: id, name: name, position: position)
            }
        }
    }

    /// Inserts or replaces one group, whole.
    func upsertSidebarGroup(_ group: SidebarGroup) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO sidebar_groups (id, name, position) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, position = excluded.position
                """, arguments: [group.id.uuidString, group.name, group.position])
        }
    }

    /// Deletes a group row. Never touches `conversations.sidebarGroupId` — ungrouping members is
    /// the caller's job (`AppState.deleteSidebarGroup`), done before this so the two writes land
    /// as one visible step from the person's side even though they are two statements here.
    func deleteSidebarGroup(id: UUID) throws {
        try writer.write { db in try db.execute(sql: "DELETE FROM sidebar_groups WHERE id = ?", arguments: [id.uuidString]) }
    }

    // MARK: Guest spend (#1135)

    /// What `loadGuestDailySpend` found. A row that cannot be read is not "nothing spent": it is returned so the
    /// ledger can fail to the cautious side (the cap must not reset because a row is damaged).
    struct GuestSpendRows: Equatable {
        /// Clients with a readable row for `day`.
        var counts: [String: Int] = [:]
        /// Clients whose row names them but whose day or tokens do not read: spent, as far as today goes.
        var damagedClients: Set<String> = []
        /// A row whose client cannot be read, so no client can be cleared of it.
        var unattributableRow = false
    }

    /// The rows that matter for `day`: a row for an earlier day is skipped, a row that does not read is reported.
    /// Reads through `readInt`/`readText`, never the typed subscript, which crashes on a garbled value (#189).
    func loadGuestDailySpend(day: Int) throws -> GuestSpendRows {
        try writer.read { db in
            var out = GuestSpendRows()
            for row in try Row.fetchAll(db, sql: "SELECT client_id, day, tokens FROM guest_spend") {
                guard let client = Self.readText(row, "client_id") else {
                    print("WARNING: guest_spend has a row whose client does not read; guest turns are refused until the day turns")
                    out.unattributableRow = true
                    continue
                }
                guard case .value(let rowDay) = Self.readInt(row, "day"), case .value(let tokens) = Self.readInt(row, "tokens") else {
                    print("WARNING: guest_spend row for \(client) does not read; its day's budget counts as spent")
                    out.damagedClients.insert(client)
                    continue
                }
                if rowDay == day { out.counts[client] = tokens }
            }
            return out
        }
    }

    /// Adds `tokens` to `clientId`'s count for `day`. A row left from an earlier day is replaced, not added to.
    func addGuestDailySpend(_ tokens: Int, clientId: String, day: Int) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO guest_spend (client_id, day, tokens) VALUES (?, ?, ?)
                ON CONFLICT(client_id) DO UPDATE SET
                    tokens = CASE WHEN guest_spend.day = excluded.day THEN guest_spend.tokens + excluded.tokens ELSE excluded.tokens END,
                    day = excluded.day
                """, arguments: [clientId, day, tokens])
        }
    }

    /// Tests corrupt rows through this; nothing in the app calls it.
    func rawWrite(_ sql: String, arguments: StatementArguments = []) throws {
        try writer.write { db in try db.execute(sql: sql, arguments: arguments) }
    }

    /// Tests read a single scalar (e.g. `typeof(column)`) through this; nothing in the app calls it.
    func rawScalar(_ sql: String, arguments: StatementArguments = []) throws -> String? {
        try writer.read { try String.fetchOne($0, sql: sql, arguments: arguments) }
    }
}

extension ConversationStore {
    /// First-launch import (spec §6). Returns nil and writes nothing when the `meta` marker says
    /// an import already ran; otherwise imports everything, sets the marker, and returns how many
    /// conversations were actually written. Both the check and the marker live in the same write
    /// transaction as the rows, so a crash between the commit and the key move cannot
    /// double-import.
    ///
    /// The gate is the marker, deliberately not "the store has rows": after an `.importFailed`
    /// launch the app goes on to create its default conversation, so a row-count gate declared the
    /// import already done on the next launch and `migrateIfNeeded` parked the blob unimported —
    /// silent data loss (review finding, #163 round 2). Importing behind conversations that
    /// already exist is fine: positions continue from `MAX(position) + 1`, so the imported ones
    /// simply land after them.
    func importLegacy(_ conversations: [Conversation]) throws -> Int? {
        try writer.write { db in
            let done = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meta WHERE key = ?",
                                        arguments: [Self.legacyImportDoneKey]) ?? 0
            if done > 0 { return nil }
            if self.failInjection?(UUID()) == true { throw InjectedWriteFailure() }
            let encoder = JSONEncoder()
            var collided = 0
            for c in conversations {
                let exists = try (Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversations WHERE id = ?)",
                                               arguments: [c.id.uuidString]) ?? 0) == 1
                // An id the store already holds is the live copy; the blob's is the older one.
                if exists { collided += 1; continue }
                try Self.upsertMetadata(c, exists: false, db: db, encoder: encoder)
                try Self.insertMessages(c, from: 0, db: db, encoder: encoder)
                try Self.insertHistory(c, from: 0, db: db, encoder: encoder)
            }
            if collided > 0 {
                print("Legacy import skipped \(collided) conversation(s) already present in the store.")
            }
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)",
                           arguments: [Self.legacyImportDoneKey, ISO8601DateFormatter().string(from: Date())])
            return conversations.count - collided
        }
    }

    /// Generic `meta` get by key — nil when the key has never been set. #187's
    /// `activity_conversation_id` is the first caller; `legacyImportDoneKey` predates it and keeps
    /// its own inline SQL because it is read and written inside the import transaction.
    func metaValue(forKey key: String) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
        }
    }

    /// Sets `key` only if it has never been set, in one statement, and says whether this call set
    /// it — a claim two concurrent callers cannot both win (`DailyDigest.registerDigestOnce`).
    func insertMetaValueIfAbsent(_ value: String, forKey key: String) throws -> Bool {
        try writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO meta (key, value) VALUES (?, ?)",
                           arguments: [key, value])
            return db.changesCount > 0
        }
    }

    /// Removes `key`; a no-op when it was never set.
    func removeMetaValue(forKey key: String) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
        }
    }

    /// Generic `meta` set by key, overwriting any previous value.
    func setMetaValue(_ value: String, forKey key: String) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO meta (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """, arguments: [key, value])
        }
    }

    /// Test support: whether the legacy-import marker has been set.
    func legacyImportMarked() throws -> Bool {
        try writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meta WHERE key = ?",
                              arguments: [Self.legacyImportDoneKey]) ?? 0) > 0
        }
    }
}

extension ConversationStore {
    /// Spec §1: on disk only in a normal app process. The test bundle links XCTest (the same
    /// signal `IrisDefaults` uses); headless runs set `HeadlessMode`; a fake-lane perf run has
    /// volatile defaults but the real `IrisPaths`, and must not open the user's database.
    /// An `IRIS_DEV_HOME` override (#1478) also has volatile defaults, but its `IrisPaths` is the
    /// scratch home it names, whose store is the one it was pointed at to open (#1522).
    /// The §1 rule as a pure function, so it can be tested as a truth table rather than only
    /// through whichever process the suite happens to run in.
    static func shouldIsolate(xctestLinked: Bool, headless: Bool, volatileDefaults: Bool, devHomeOverride: Bool = false) -> Bool {
        xctestLinked || headless || (volatileDefaults && !devHomeOverride)
    }

    static func makeDefault() -> ConversationStore {
        let isolated = shouldIsolate(xctestLinked: NSClassFromString("XCTestCase") != nil,
                                     headless: HeadlessMode.isEnabled,
                                     volatileDefaults: IrisDefaults.isVolatileCopy,
                                     devHomeOverride: DevHomeOverride.active != nil)
        if !isolated { return openOrFallBack(at: IrisPaths.default.conversationsDB) }
        return try! inMemory()
    }
}
