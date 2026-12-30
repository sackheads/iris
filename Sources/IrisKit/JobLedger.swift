import Foundation
import GRDB
import os

/// The two figures admission decides on. A protocol only so the failure has a seam: a read that
/// throws used to be swallowed into zero, which opens the breaker and both budgets at once on a
/// job that may be far past either, and a test cannot make a real SQLite read fail while leaving
/// the writes that record the refusal working.
protocol JobUsageReading: Sendable {
    func usage(jobId: UUID, now: Date, calendar: Calendar) throws -> JobUsage
    func weightedTokensToday(jobId: UUID?, calendar: Calendar, now: Date) throws -> Int
}

/// Jobs' half of the agency ledger (#187 deliverable 1): the `jobs` table, read and written
/// through the conversation store's own writer so a job and the conversation it produces commit
/// against one database. Scalar `Job` fields are columns — the scheduler queries `enabled` and
/// `nextFireAt` directly — while the two open-ended fields, `trigger` and `policy`, are stored as
/// JSON.
///
/// Reads are deliberately lenient: a row whose `trigger` JSON no longer decodes (a kind written by
/// a newer build, a hand-edited row) is skipped rather than failing the whole listing, so one bad
/// job cannot stop every other job from running. `unreadableJobCount` reports how many the last
/// `jobs()` call skipped.
final class JobLedger: JobUsageReading, Sendable {
    private let writer: any DatabaseWriter
    private let skippedCount = OSAllocatedUnfairLock(initialState: 0)
    /// What to tell when the *set* of jobs changes (#187 deliverable 4, §7). A lock rather than a
    /// `var` because this class is `Sendable` by being immutable, and one hook rather than a list
    /// because there is exactly one caller: `IrisEngine.start()`, wiring the watch layer.
    private let jobsChanged = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    /// Installs the hook that runs after every write that can change which directories are
    /// watched. Set once, at launch; a second call replaces the first.
    func onJobsChanged(_ hook: @escaping @Sendable () -> Void) {
        jobsChanged.withLock { $0 = hook }
    }

    /// Runs the hook, if there is one. Called **after** `writer.write` returns and never inside
    /// it: the hook reads `jobs()`, and a read from inside the write would re-enter the writer
    /// this thread is already holding. Only the three writes that can change the watch set call
    /// it — `upsert`, `delete`, `setPaused` — so the cadence writers, which run every few seconds
    /// for every scheduled job, cost nothing. A write that threw never gets here: nothing changed,
    /// so there is nothing to resync.
    private func notifyJobsChanged() {
        jobsChanged.withLock { $0 }?()
    }

    /// How many rows the most recent `jobs()` call could not decode. Reset by each `jobs()` call.
    /// Read by `/jobs`, deliverable 2.
    var unreadableJobCount: Int { skippedCount.withLock { $0 } }

    // MARK: Writes

    /// What an `upsert` changed beyond the row itself.
    struct UpsertOutcome: Equatable, Sendable {
        /// The job was URL-enabled and its prompt, profile or policy changed, or a pause its owner
        /// put on it was lifted, so the opt-in and its token were dropped (D6 decision 11). The
        /// caller says so.
        let urlTriggerCleared: Bool
    }

    /// A conditional upsert's condition no longer held inside its write (#713).
    struct ChangedSinceRead: Error, Equatable {}

    /// Inserts `job`, or replaces the row with the same id. A rename onto another job's name
    /// surfaces as the UNIQUE violation on `name` rather than silently clobbering that job, which
    /// is why this is an `ON CONFLICT(id)` upsert and not `INSERT OR REPLACE`.
    ///
    /// Editing a job's **gate** also drops every signal its runs recorded, in the same write (#187
    /// §7). A signal is a reading taken by one gate: an ETag cannot answer for an mtime, and
    /// leaving the old one behind would have the new gate compare against something it never saw.
    ///
    /// The URL trigger and its token digest are never written here (D6 decision 11): only
    /// `setURLTrigger` writes them, so a stale `Job` copy written back by the scheduler or a tool
    /// cannot set them. And when a URL-enabled job's prompt, profile or policy (grant and budgets
    /// included) changes, both are cleared in this same write. That one rule covers both model
    /// rewrite paths, `schedule_job`'s re-schedule and `register_directory_watcher`'s update, and
    /// any later `/jobs` verb. Every path that changes a job comes through here, so this is the
    /// one place it has to be done.
    ///
    /// Lifting an owner's pause (`ownerPauseReasons`) clears them too. Both model rewrite paths
    /// clear `pausedReason`, so a re-schedule that changed only the cadence would otherwise
    /// unpause a job the owner stopped and make its link live again. `/jobs resume` does not
    /// come through here: it is the owner's own act and keeps the link.
    /// `ifStill`: the write goes ahead only if this holds for the jobs as they are inside the same
    /// transaction (#713), so a decision taken on an earlier read can't land over a change made
    /// since. It throws `ChangedSinceRead` and writes nothing when it doesn't.
    @discardableResult
    func upsert(_ job: Job, ifStill stillHolds: (([Job]) -> Bool)? = nil) throws -> UpsertOutcome {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let triggerJSON = String(decoding: try encoder.encode(job.trigger), as: UTF8.self)
        let policyJSON = String(decoding: try encoder.encode(job.policy), as: UTF8.self)
        let cleared: Bool = try writer.write { db in
            if let stillHolds {
                let current = try Row.fetchAll(db, sql: "SELECT * FROM jobs ORDER BY createdAt, rowid")
                    .compactMap { try? Self.job(from: $0) }
                guard stillHolds(current) else { throw ChangedSinceRead() }
            }
            let stored = try Row.fetchOne(db, sql: """
                SELECT trigger, prompt, profile, policy, urlTrigger, pausedReason FROM jobs WHERE id = ?
                """, arguments: [job.id.uuidString])
            try db.execute(sql: """
                INSERT INTO jobs (
                    id, name, prompt, triggerKind, trigger, profile, destinationConversationId,
                    createdInConversationId, createdAt, enabled, nextFireAt, lastRunAt, pausedReason,
                    policy, retryAttempt, queuedFire, action, accessProfileId)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    prompt = excluded.prompt,
                    triggerKind = excluded.triggerKind,
                    trigger = excluded.trigger,
                    profile = excluded.profile,
                    destinationConversationId = excluded.destinationConversationId,
                    createdInConversationId = excluded.createdInConversationId,
                    createdAt = excluded.createdAt,
                    enabled = excluded.enabled,
                    nextFireAt = excluded.nextFireAt,
                    lastRunAt = excluded.lastRunAt,
                    pausedReason = excluded.pausedReason,
                    policy = excluded.policy,
                    retryAttempt = excluded.retryAttempt,
                    queuedFire = excluded.queuedFire,
                    action = excluded.action,
                    accessProfileId = excluded.accessProfileId
                """, arguments: [
                    job.id.uuidString, job.name, job.prompt, job.trigger.kind, triggerJSON,
                    job.profile.rawValue, job.destinationConversationId?.uuidString,
                    job.createdInConversationId?.uuidString, job.createdAt, job.enabled,
                    job.nextFireAt, job.lastRunAt, job.pausedReason,
                    policyJSON, job.retryAttempt, job.queuedFire, job.action.stored, job.accessProfileId,
                ])
            guard let stored else { return false }
            if let storedTrigger = String.fromDatabaseValue(stored["trigger"] as DatabaseValue),
               Self.storedGate(storedTrigger) != job.trigger.gate {
                // A stored trigger this build cannot read decodes as "no gate", so a job that
                // *gains* one clears — the safe direction, since a signal nobody can vouch for
                // costs one run rather than a gate that never fires. A job that had no gate and
                // still has none clears nothing, because there is nothing to compare against.
                try db.execute(sql: "UPDATE job_runs SET gateSignal = NULL WHERE jobId = ?",
                               arguments: [job.id.uuidString])
            }
            guard Bool.fromDatabaseValue(stored["urlTrigger"] as DatabaseValue) == true else { return false }
            // Read leniently: a stored value this build cannot read counts as changed, which
            // clears the opt-in, the safe direction.
            let storedPrompt = String.fromDatabaseValue(stored["prompt"] as DatabaseValue)
            let storedProfile = String.fromDatabaseValue(stored["profile"] as DatabaseValue)
                .flatMap(JobProfile.init(rawValue:))
            // `JobPolicy`'s decoder drops negative figures and unreadable grants
            // (`JobPolicy.init(from:)`), so a stored policy holding one compares unequal to an
            // in-memory job still carrying it, and clears the opt-in: the safe direction.
            let storedPause = String.fromDatabaseValue(stored["pausedReason"] as DatabaseValue)
            let ownerPauseLifted = storedPause.map(Self.ownerPauseReasons.contains) == true
                && job.pausedReason != storedPause
            let changed = storedPrompt != job.prompt || storedProfile != job.profile
                || Self.policy(from: stored["policy"] as DatabaseValue?) != job.policy
                || ownerPauseLifted
            guard changed else { return false }
            try db.execute(sql: "UPDATE jobs SET urlTrigger = NULL, urlTokenHash = NULL WHERE id = ?",
                           arguments: [job.id.uuidString])
            return true
        }
        notifyJobsChanged()
        return UpsertOutcome(urlTriggerCleared: cleared)
    }

    /// The pauses only the owner puts on a job: `/jobs pause`, and the dev-home seeder's, which
    /// stands in for the owner's choice to run a copied job here. Lifting one anywhere but
    /// `/jobs resume` turns the URL trigger off.
    static let ownerPauseReasons: Set<String> = [JobsCommand.pausedByUserReason, DevHomeSeeder.copiedJobPausedReason]

    /// The gate inside a stored `trigger` column, or `nil` — for a trigger that carries none, and
    /// for one this build cannot read.
    private static func storedGate(_ json: String) -> Gate? {
        (try? JSONDecoder().decode(Trigger.self, from: Data(json.utf8)))?.gate
    }

    func delete(jobId: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM jobs WHERE id = ?", arguments: [jobId.uuidString])
        }
        notifyJobsChanged()
    }

    /// Records the outcome of a fire: when this job next runs and when it last ran. Leaves
    /// everything else — prompt, trigger, paused reason — untouched. Throws
    /// `JobLedgerError.unknownJob` if the job has been deleted out from under the caller, rather
    /// than updating nothing and reporting success: a scheduler that keeps re-firing a job whose
    /// row is gone should hear about it.
    func setNextFire(jobId: UUID, at: Date?, lastRunAt: Date?) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET nextFireAt = ?, lastRunAt = ? WHERE id = ?",
                           arguments: [at, lastRunAt, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
    }

    /// Sets (or clears, with `nil`) the human-readable reason this job is not firing. Throws
    /// `JobLedgerError.unknownJob` for an id that is not in the table.
    /// Turns a job on or off (#590), and, turning it on, sets when it next fires: the scheduler
    /// would otherwise fire at once on a time that went by while it was off. `nextFireAt` is
    /// written only when enabling, and nil there means a job with no cadence (a watch).
    func setEnabled(jobId: UUID, enabled: Bool, nextFireAt: Date? = nil) throws {
        try writer.write { db in
            if enabled {
                try db.execute(sql: "UPDATE jobs SET enabled = 1, nextFireAt = ? WHERE id = ?",
                               arguments: [nextFireAt, jobId.uuidString])
            } else {
                try db.execute(sql: "UPDATE jobs SET enabled = 0 WHERE id = ?", arguments: [jobId.uuidString])
            }
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
        notifyJobsChanged()
    }

    func setPaused(jobId: UUID, reason: String?) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET pausedReason = ? WHERE id = ?",
                           arguments: [reason, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
        notifyJobsChanged()
    }

    /// Pauses a job unless its owner already has: one write, so a `/jobs pause` that lands
    /// while a run is going is never replaced by a reason the runner reaches afterwards (the
    /// retry ladder's, a gate's). An owner's pause replaced that way could be lifted by a model's
    /// re-schedule without turning the URL trigger off (`upsert` treats only an owner's pause
    /// as one). Returns whether it paused; false for an owner-paused job or one that is gone.
    @discardableResult
    func pauseUnlessOwnerPaused(jobId: UUID, reason: String) throws -> Bool {
        let owner = Self.ownerPauseReasons.sorted()
        let changed: Bool = try writer.write { db in
            try db.execute(sql: """
                UPDATE jobs SET pausedReason = ?
                WHERE id = ? AND (pausedReason IS NULL OR pausedReason NOT IN (\(owner.map { _ in "?" }.joined(separator: ", "))))
                """, arguments: StatementArguments([reason, jobId.uuidString] + owner))
            return db.changesCount > 0
        }
        if changed { notifyJobsChanged() }
        return changed
    }

    /// Stamps when a job last actually started a turn, without touching its cadence. The runner
    /// writes it as a run begins: the scheduler hands a trigger over before it knows whether
    /// admission will refuse it, so a refused fire must not move the field `/jobs` prints as "last
    /// run". Throws `JobLedgerError.unknownJob` for an id that is not in the table.
    func setLastRun(jobId: UUID, at: Date) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET lastRunAt = ? WHERE id = ?",
                           arguments: [at, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
    }

    /// Records where a job is on the retry ladder and when the next attempt is due. One statement
    /// so a crash cannot leave an attempt counted with no fire scheduled, or the reverse. Throws
    /// `JobLedgerError.unknownJob` for an id that is not in the table.
    func setRetry(jobId: UUID, attempt: Int, nextFireAt: Date?) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET retryAttempt = ?, nextFireAt = ? WHERE id = ?",
                           arguments: [attempt, nextFireAt, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
    }

    /// Remembers (or forgets, with `nil`) the one fire held back while this job's previous run was
    /// still going — `policy.overlap == .queue`. Throws `JobLedgerError.unknownJob` for an id that
    /// is not in the table.
    func setQueuedFire(jobId: UUID, at: Date?) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET queuedFire = ? WHERE id = ?",
                           arguments: [at, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
    }

    /// D6 decisions 10-11: the only writer of the URL trigger and its token digest. A digest
    /// turns it on, replacing any earlier one; nil turns it off and deletes the digest. Throws
    /// `JobLedgerError.unknownJob` for an id that is not in the table, `emptyURLTokenHash` for an
    /// empty digest, and a constraint error for a digest another job already holds.
    func setURLTrigger(jobId: UUID, tokenHash: String?) throws {
        if tokenHash?.isEmpty == true { throw JobLedgerError.emptyURLTokenHash }
        let flag: Bool? = tokenHash == nil ? nil : true
        try writer.write { db in
            try db.execute(sql: "UPDATE jobs SET urlTrigger = ?, urlTokenHash = ? WHERE id = ?",
                           arguments: [flag, tokenHash, jobId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownJob(jobId) }
        }
    }

    /// Whether `setURLTrigger` failed because another job already holds the digest: the only
    /// unique constraint that write can hit is `jobs_urlTokenHash`, so a fresh token cures it.
    static func isURLTokenHashCollision(_ error: any Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE
    }

    // MARK: Reads

    /// Every job, enabled and disabled, oldest first. `rowid` breaks ties: two jobs created in the
    /// same stored millisecond still list in the order they were inserted. This is the only read
    /// that publishes `unreadableJobCount`: the scheduler's `dueJobs` poll runs every few seconds
    /// and must not overwrite what the listing reported to the UI.
    func jobs() throws -> [Job] {
        let (jobs, skipped) = try decodeAll(sql: "SELECT * FROM jobs ORDER BY createdAt, rowid", arguments: [])
        skippedCount.withLock { $0 = skipped }
        if skipped > 0 { print("[JobLedger] skipped \(skipped) unreadable job row(s)") }
        return jobs
    }

    func job(named name: String) throws -> Job? {
        try decodeAll(sql: "SELECT * FROM jobs WHERE name = ?", arguments: [name]).jobs.first
    }

    /// One job by id — what the runner re-reads after a run to see whether a trigger was queued
    /// while it was going, rather than trusting the copy it was handed when the run began.
    func job(id: UUID) throws -> Job? {
        try decodeAll(sql: "SELECT * FROM jobs WHERE id = ?", arguments: [id.uuidString]).jobs.first
    }

    /// The job a URL's token digest names, if its trigger is still on (D6 decision 10).
    func job(urlTokenHash: String) throws -> Job? {
        try decodeAll(sql: "SELECT * FROM jobs WHERE urlTokenHash = ? AND urlTrigger",
                      arguments: [urlTokenHash]).jobs.first
    }

    /// The enabled jobs whose `nextFireAt` has arrived, soonest first. Inclusive at `now`, so a job
    /// scheduled for exactly this tick fires on it.
    func dueJobs(at now: Date) throws -> [Job] {
        try decodeAll(
            sql: """
                SELECT * FROM jobs
                WHERE enabled AND nextFireAt IS NOT NULL AND nextFireAt <= ?
                ORDER BY nextFireAt, rowid
                """,
            arguments: [now]).jobs
    }

    /// The jobs with a `pausedReason`, oldest first: the status item's pause counts (D6 decision
    /// 16). Does not publish `unreadableJobCount`, which only `jobs()` does, for `/jobs`.
    func pausedJobs() throws -> [Job] {
        try decodeAll(sql: "SELECT * FROM jobs WHERE pausedReason IS NOT NULL ORDER BY createdAt, rowid",
                      arguments: []).jobs
    }

    struct JobName: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
    }

    /// Every job's id and name, oldest first: the run log's job picker (R9). Reads two columns, so
    /// a job whose row no longer decodes is still listed and its runs can still be filtered. Does
    /// not publish `unreadableJobCount`, which only `jobs()` does, for `/jobs`.
    func jobNames() throws -> [JobName] {
        let rows = try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name FROM jobs ORDER BY createdAt, rowid")
        }
        return rows.compactMap { row in
            guard let idText: String = row["id"], let id = UUID(uuidString: idText),
                  let name: String = row["name"] else { return nil }
            return JobName(id: id, name: name)
        }
    }

    private func decodeAll(sql: String, arguments: StatementArguments) throws -> (jobs: [Job], skipped: Int) {
        let rows = try writer.read { db in try Row.fetchAll(db, sql: sql, arguments: arguments) }
        var jobs: [Job] = []
        var skipped = 0
        for row in rows {
            do { jobs.append(try Self.job(from: row)) } catch { skipped += 1 }
        }
        return (jobs, skipped)
    }

    /// Decodes one row, throwing `unreadableRow` for anything a `Job` cannot be built from.
    /// Identity and ordering fields (`id`, `name`, `trigger`, `createdAt`) are required: a row
    /// missing one of them would otherwise masquerade as an unnamed job at the epoch.
    private static func job(from row: Row) throws -> Job {
        let r = RowReader(row: row)
        let trigger = try JSONDecoder().decode(
            Trigger.self, from: Data(try r.required("trigger", String.self).utf8))
        // NULL on every row written before 5b (invariant 1): a prompt job. Unknown text is a
        // newer build's action, skipped rather than run as a model turn (see `JobAction`).
        guard let action = JobAction(stored: try r.read("action", String.self)) else {
            throw JobLedgerError.unreadableRow("unknown action")
        }
        return Job(
            id: try r.requiredUUID("id"),
            name: try r.required("name", String.self),
            prompt: try r.read("prompt", String.self) ?? "",
            trigger: trigger,
            profile: JobProfile(rawValue: try r.read("profile", String.self) ?? "") ?? .readOnly,
            destinationConversationId: try r.uuid("destinationConversationId"),
            createdInConversationId: try r.uuid("createdInConversationId"),
            createdAt: try r.required("createdAt", Date.self),
            enabled: try r.read("enabled", Bool.self) ?? true,
            nextFireAt: try r.read("nextFireAt", Date.self),
            lastRunAt: try r.read("lastRunAt", Date.self),
            pausedReason: try r.read("pausedReason", String.self),
            policy: Self.policy(from: row["policy"] as DatabaseValue?),
            retryAttempt: try r.read("retryAttempt", Int.self) ?? 0,
            queuedFire: try r.read("queuedFire", Date.self),
            action: action,
            // NULL on every row written before D6 (invariant 1): off.
            urlTrigger: try r.read("urlTrigger", Bool.self) ?? false,
            // NULL on every row written before #974 Task 12 (invariant 1): the owner's.
            accessProfileId: try r.read("accessProfileId", String.self))
    }

    /// A NULL column, a value that is not even text, and text that will not parse all read as the
    /// default policy — never as an unreadable row. Unlike `trigger`, a policy does not decide
    /// whether the job runs at all, only what it is allowed to spend, and the defaults are the
    /// conservative answer. Taken straight off the `DatabaseValue` rather than through
    /// `RowReader.read`, which throws `unreadableRow` on a non-text value and would make exactly
    /// the row this is here to save disappear.
    private static func policy(from value: DatabaseValue?) -> JobPolicy {
        guard let value, let json = String.fromDatabaseValue(value),
              let decoded = try? JSONDecoder().decode(JobPolicy.self, from: Data(json.utf8)) else {
            return JobPolicy()
        }
        return decoded
    }
}

// MARK: - Runs

/// Runs' half of the agency ledger (#187 deliverable 2): the `job_runs` table. A run is inserted
/// `running` by the background runner, closed once by `finish`, and read back by the event card,
/// `get_job_run` and `/jobs`.
///
/// Reads are as lenient as the job reads above: a row that cannot be decoded is skipped rather
/// than failing the listing, so one bad row cannot hide every other run. (A skipped row is also
/// invisible to `prune`, which is the safe direction: it is never deleted by mistake.)
extension JobLedger {
    // MARK: Writes

    /// Records a run that has just started. The `jobId` foreign key means a run cannot outlive its
    /// job: deleting the job cascades its runs away.
    func begin(run: JobRun) throws {
        let blockedCallJSON = try run.blockedCall.map { try Self.encodeBlockedCall($0) }
        let watchSummaryJSON = try run.watchSummary.map { try Self.encodeJSON($0) }
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO job_runs (
                    id, jobId, jobName, triggerKind, startedAt, finishedAt, status, outcome,
                    failureReason, blockedTool, promptTokens, candidateTokens, totalTokens,
                    costMicros, gateSignal, transcriptConversationId, acknowledgedAt,
                    blockedCall, approvedAt, parentRunId, watchSummary, provider, tier,
                    cacheReadTokens, cacheWriteTokens, cacheWrite1hTokens, model, delegatedCacheReadTokens)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    run.id.uuidString, run.jobId.uuidString, run.jobName, run.triggerKind,
                    run.startedAt, run.finishedAt, run.status.rawValue, run.outcome,
                    run.failureReason, run.blockedTool, run.promptTokens, run.candidateTokens,
                    run.totalTokens, run.costMicros, run.gateSignal,
                    run.transcriptConversationId?.uuidString, run.acknowledgedAt,
                    blockedCallJSON, run.approvedAt, run.parentRunId?.uuidString,
                    watchSummaryJSON, run.provider, run.tier,
                    run.cacheReadTokens, run.cacheWriteTokens, run.cacheWrite1hTokens, run.model,
                    run.delegatedCacheReadTokens,
                ])
        }
    }

    /// Closes a run: its terminal status, what came of it, and what it cost. `outcome` is one line
    /// on a card, so it is truncated to 200 characters here rather than trusting every caller to
    /// do it. Throws `JobLedgerError.unknownRun` when the row is gone (its job was deleted
    /// mid-run), for the same reason `setNextFire` does: a runner writing into nothing should hear
    /// about it.
    func finish(runId: UUID, status: JobRun.Status, outcome: String?, failureReason: String?,
                blockedTool: String?, tokens: TokenUsage, finishedAt: Date) throws {
        let trimmed = outcome.map { String($0.prefix(200)) }
        try writer.write { db in
            try db.execute(sql: """
                UPDATE job_runs SET
                    status = ?, outcome = ?, failureReason = ?, blockedTool = ?,
                    promptTokens = ?, candidateTokens = ?, totalTokens = ?,
                    cacheReadTokens = ?, cacheWriteTokens = ?, cacheWrite1hTokens = ?,
                    delegatedCacheReadTokens = ?, delegatedCharges = ?, finishedAt = ?
                WHERE id = ?
                """, arguments: [
                    status.rawValue, trimmed, failureReason, blockedTool,
                    tokens.promptTokenCount, tokens.candidatesTokenCount, tokens.totalTokenCount,
                    tokens.cacheReadTokenCount ?? 0, tokens.cacheWriteTokenCount ?? 0,
                    tokens.cacheWrite1hTokenCount ?? 0, tokens.delegatedCacheReadTokenCount,
                    DelegatedCharge.encode(tokens.delegatedCharges), finishedAt, runId.uuidString,
                ])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    /// Writes what a run has spent so far without closing it — called after every model round
    /// (`TurnUsageSink`). `weightedTokensToday` prices these figures, which `finish` used to be the only
    /// writer of, so a run the app quit in the middle of left an `interrupted` row costed at zero
    /// and its spend counted against nobody's budget.
    ///
    /// `status = 'running'` in the WHERE clause, and no `unknownRun` throw: a turn the deadline
    /// already gave up on goes on running, and its next round must not write over the `failed` row
    /// the timeout wrote. A no-op is the expected answer here, not an error.
    ///
    /// Never lowers a figure: several engines of one run (its own and its parallel subagents,
    /// #313) report the running total, and their writes can land out of order.
    /// Adds a guard call's tokens to a run that may already be closed (#689): Vibecop's verdict on
    /// a blocked run's card is taken after the run's row is finished, and is still the run's spend.
    /// #1676: a call routed to a provider of its own (`pricing`) is priced at that provider's rate and merged into the row's
    /// `delegatedCharges` per model, as `GuardSpend` prices a script run's; the row's own tokens are the primary's. It's
    /// weighed against the row's own provider and model (dev-3's #1692 review), the unit its tokens are weighed in, or the
    /// install's primary for a row that has none.
    func addUsage(runId: UUID, usage: UsageMetadata, pricing: DelegatedPricing? = nil, priceBook: PriceBook = .shared,
                  fallbackPrimary: (provider: String, model: String)? = nil) throws {
        if let pricing {
            try writer.write { db in
                let row = try Row.fetchOne(db, sql: "SELECT provider, model FROM job_runs WHERE id = ?", arguments: [runId.uuidString])
                let stamped: (provider: String, model: String)? = {
                    guard let provider: String = row?["provider"], let model: String = row?["model"] else { return nil }
                    return (provider, model)
                }()
                let charge = GuardSpend.charges([(usage, pricing)], priceBook: priceBook,
                                                primary: stamped ?? fallbackPrimary ?? GuardSpend.installPrimary())
                var stored = DelegatedCharge.decode(try String.fetchOne(db, sql: "SELECT delegatedCharges FROM job_runs WHERE id = ?",
                                                                       arguments: [runId.uuidString]))
                for c in charge {
                    if let i = stored.firstIndex(where: { $0.providerId == c.providerId && $0.model == c.model }) {
                        stored[i].prompt += c.prompt
                        stored[i].output += c.output
                        stored[i].cacheRead += c.cacheRead
                        stored[i].cacheWrite += c.cacheWrite
                        stored[i].weighted += c.weighted
                        stored[i].estimated = stored[i].estimated || c.estimated
                    } else {
                        stored.append(c)
                    }
                }
                try db.execute(sql: "UPDATE job_runs SET delegatedCharges = ? WHERE id = ?",
                               arguments: [DelegatedCharge.encode(stored), runId.uuidString])
            }
            return
        }
        try writer.write { db in
            try db.execute(sql: """
                UPDATE job_runs SET promptTokens = promptTokens + ?, candidateTokens = candidateTokens + ?,
                    totalTokens = totalTokens + ?,
                    cacheReadTokens = COALESCE(cacheReadTokens, 0) + ?,
                    cacheWriteTokens = COALESCE(cacheWriteTokens, 0) + ?,
                    cacheWrite1hTokens = COALESCE(cacheWrite1hTokens, 0) + ?
                WHERE id = ?
                """, arguments: [
                    usage.promptTokenCount ?? 0, usage.candidatesTokenCount ?? 0, usage.totalTokenCount ?? 0,
                    usage.cacheReadTokens ?? 0, usage.cacheWriteTokens ?? 0, usage.cacheWrite1hTokens ?? 0,
                    runId.uuidString,
                ])
        }
    }

    func recordUsage(runId: UUID, tokens: TokenUsage) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE job_runs SET promptTokens = MAX(promptTokens, ?),
                    candidateTokens = MAX(candidateTokens, ?), totalTokens = MAX(totalTokens, ?),
                    cacheReadTokens = MAX(COALESCE(cacheReadTokens, 0), ?),
                    cacheWriteTokens = MAX(COALESCE(cacheWriteTokens, 0), ?),
                    cacheWrite1hTokens = MAX(COALESCE(cacheWrite1hTokens, 0), ?),
                    delegatedCacheReadTokens = MAX(COALESCE(delegatedCacheReadTokens, 0), ?)
                WHERE id = ? AND status = ?
                """, arguments: [
                    tokens.promptTokenCount, tokens.candidatesTokenCount, tokens.totalTokenCount,
                    tokens.cacheReadTokenCount ?? 0, tokens.cacheWriteTokenCount ?? 0,
                    tokens.cacheWrite1hTokenCount ?? 0, tokens.delegatedCacheReadTokenCount,
                    runId.uuidString, JobRun.Status.running.rawValue,
                ])
            // The other models' charges, never lowered either: replaced only by a larger total.
            if !tokens.delegatedCharges.isEmpty {
                let stored = DelegatedCharge.decode(try String.fetchOne(db, sql: "SELECT delegatedCharges FROM job_runs WHERE id = ? AND status = ?",
                                                                       arguments: [runId.uuidString, JobRun.Status.running.rawValue]))
                if tokens.delegatedCharges.reduce(0, { $0 + $1.weighted }) >= stored.reduce(0, { $0 + $1.weighted }) {
                    try db.execute(sql: "UPDATE job_runs SET delegatedCharges = ? WHERE id = ? AND status = ?",
                                   arguments: [DelegatedCharge.encode(tokens.delegatedCharges), runId.uuidString,
                                               JobRun.Status.running.rawValue])
                }
            }
        }
    }

    /// Marks a failed or blocked run as seen, taking it out of `unacknowledgedFailures()` and out
    /// of retention's exemption. Throws `JobLedgerError.unknownRun` for an id that is not in the
    /// table.
    /// A run already acknowledged keeps its first time: the card's Dismiss and a banner's are
    /// often both pressed, and the second is a no-op.
    func acknowledge(runId: UUID, at: Date) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job_runs SET acknowledgedAt = COALESCE(acknowledgedAt, ?) WHERE id = ?",
                           arguments: [at, runId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    /// Persists (or clears, with `nil`) the exact call this run failed closed on, so the card can
    /// show every argument and "Approve and run" can dispatch it. Throws
    /// `JobLedgerError.unknownRun` for an id that is not in the table. `JobRunner` writes one when
    /// a run ends `blockedOnApproval`, whether nobody was there to approve the call or the job's
    /// `readOnly` profile forbade it outright.
    func setBlockedCall(runId: UUID, _ call: BlockedCall?) throws {
        let json = try call.map { try Self.encodeBlockedCall($0) }
        try writer.write { db in
            try db.execute(sql: "UPDATE job_runs SET blockedCall = ? WHERE id = ?",
                           arguments: [json, runId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    /// Claims this run's blocked call for exactly one dispatch. `true` means the caller won the
    /// claim and owns running the call; `false` means it was already approved, the row is gone, or
    /// the call is one no approval can authorise. The `approvedAt IS NULL` guard is in the
    /// `UPDATE` itself rather than a read-then-write, so two clicks on the same card — or two
    /// processes — cannot both see it unapproved and run the call twice.
    ///
    /// A `.profile` blocked call is refused outright (R13): it was not refused for want of a human
    /// but because the job is `readOnly`, and re-dispatching it would reopen the profile gate
    /// through the ledger. So is a stored call this build cannot read: "there is a blocked call
    /// and I do not know what it is" is not a thing to approve, and the same direction is what
    /// `ConversationStore` takes for an unreadable `jobProfile`. So, finally, is a row with no
    /// blocked call at all — a completed run, or one whose call failed to store — because burning
    /// `approvedAt` on a row with nothing to approve turns the one-shot into a wasted shot. The
    /// refusals live here rather than only in whatever UI offers the button, so a second caller
    /// cannot get them wrong.
    ///
    /// Winning the claim also acknowledges the row, in the same `UPDATE`: approving a blocked call
    /// is a stronger "I have seen this" than Dismiss is, and without it an approved-and-executed
    /// run would sit in `/jobs`'s failure list and stay exempt from retention forever, its card
    /// still offering a button that now answers "it has already been approved once". `COALESCE`
    /// so a row the user dismissed first keeps the time they dismissed it.
    func markApproved(runId: UUID, at: Date) throws -> Bool {
        try writer.write { db in
            let json = try String.fetchOne(db, sql: "SELECT blockedCall FROM job_runs WHERE id = ?",
                                           arguments: [runId.uuidString])
            guard let json else { return false }
            let call = try? JSONDecoder().decode(BlockedCall.self, from: Data(json.utf8))
            // docs/jobs.md: a call a read-only job's profile stopped is never offered the button.
            guard let call, call.reason != .profile else { return false }
            try db.execute(sql: """
                UPDATE job_runs SET approvedAt = ?, acknowledgedAt = COALESCE(acknowledgedAt, ?)
                WHERE id = ? AND approvedAt IS NULL
                """, arguments: [at, at, runId.uuidString])
            return db.changesCount > 0
        }
    }

    /// Records what this run's gate saw, for the next run to compare against — the built-in gates
    /// are handed it back as `previous` at the next tick, and the comparison is the verdict. Throws
    /// `JobLedgerError.unknownRun` for an id that is not in the table.
    func setGateSignal(runId: UUID, _ signal: String?) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job_runs SET gateSignal = ? WHERE id = ?",
                           arguments: [signal, runId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    private static func encodeBlockedCall(_ call: BlockedCall) throws -> String {
        try encodeJSON(call)
    }

    /// One JSON column's value, keys sorted the way `upsert` writes `trigger` and `policy` — so a
    /// column that did not change is byte-identical from one write to the next.
    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Closes out every run still marked `running` — at launch, those are runs the last process
    /// died in the middle of, and nothing will ever finish them. Returns how many were closed.
    func closeRunningRuns(reason: String, at: Date) throws -> Int {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE job_runs SET status = ?, failureReason = ?, finishedAt = ? WHERE status = ?
                """, arguments: [
                    JobRun.Status.interrupted.rawValue, reason, at, JobRun.Status.running.rawValue,
                ])
            return db.changesCount
        }
    }

    /// A script job's output and card decision (#330), written as its run finishes.
    /// A writing script job's mount figures on its row (#688).
    func recordMountFigures(runId: UUID, _ figures: [MountFigures]) throws {
        let json = try Self.encodeJSON(figures)
        try writer.write { db in
            try db.execute(sql: "UPDATE job_runs SET mountFigures = ? WHERE id = ?", arguments: [json, runId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    func recordScript(runId: UUID, stdout: String?, stderr: String?, posted: Bool) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE job_runs SET scriptOutput = ?, scriptStderr = ?, posted = ? WHERE id = ?",
                           arguments: [stdout, stderr, posted, runId.uuidString])
            guard db.changesCount > 0 else { throw JobLedgerError.unknownRun(runId) }
        }
    }

    /// When a job's run last posted a card (#330, `/jobs`' "last posted").
    func lastPosted(jobId: UUID) throws -> Date? {
        try writer.read { db in
            try Date.fetchOne(db, sql: "SELECT startedAt FROM job_runs WHERE jobId = ? AND posted = 1 ORDER BY startedAt DESC, rowid DESC LIMIT 1",
                              arguments: [jobId.uuidString])
        }
    }

    // MARK: Reads

    func run(id: UUID) throws -> JobRun? {
        try decodeRuns(sql: "SELECT * FROM job_runs WHERE id = ?", arguments: [id.uuidString]).first
    }

    /// One job's runs, newest first. `rowid` breaks ties so two runs that started in the same
    /// stored millisecond still list in the order they were inserted.
    func runs(jobId: UUID, limit: Int) throws -> [JobRun] {
        try decodeRuns(
            sql: "SELECT * FROM job_runs WHERE jobId = ? ORDER BY startedAt DESC, rowid DESC LIMIT ?",
            arguments: [jobId.uuidString, limit])
    }

    /// How many runs a job has, optionally only those in one status. A count, not a listing: the
    /// two callers (`/jobs delete`, which reports what is about to go and refuses while something
    /// is still running) want a number, and decoding every row of a long-lived job's history to
    /// take `.count` of it is work thrown away.
    func runCount(jobId: UUID, status: JobRun.Status? = nil) throws -> Int {
        try writer.read { db in
            if let status {
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job_runs WHERE jobId = ? AND status = ?",
                                        arguments: [jobId.uuidString, status.rawValue]) ?? 0
            }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job_runs WHERE jobId = ?",
                                    arguments: [jobId.uuidString]) ?? 0
        }
    }

    /// The runs whose id starts with `idPrefix`, hyphens ignored on both sides — what resolves the
    /// eight characters an event card prints (`JobsCommand.resolveRun`). A query rather than a
    /// filter over a recent-runs window: an unacknowledged failure is exempt from retention and
    /// can be arbitrarily old, so the one id a person is chasing is exactly the one such a window
    /// would hide.
    ///
    /// Capped at `prefixMatchLimit`, which is only ever used to tell "one" from "more than one".
    func runs(idPrefix: String) throws -> [JobRun] {
        let needle = JobsCommand.normalizedRunId(idPrefix)
        guard !needle.isEmpty else { return [] }
        // `LOWER` on the column rather than leaning on SQLite's ASCII-case-insensitive LIKE:
        // `normalizedRunId` has already lowercased the needle, and an id is stored uppercased, so
        // the match is only case-insensitive by a default a `PRAGMA case_sensitive_like` could
        // change under it.
        //
        // The prefix reaches here from a person's or a model's typing, so `%` and `_` in it must
        // be literals rather than wildcards that would match every run in the table.
        let escaped = needle
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return try decodeRuns(
            sql: """
                SELECT * FROM job_runs WHERE LOWER(REPLACE(id, '-', '')) LIKE ? ESCAPE '\\'
                ORDER BY startedAt DESC, rowid DESC LIMIT ?
                """,
            arguments: [escaped + "%", Self.prefixMatchLimit])
    }

    /// How many prefix matches are read back. More than one is already ambiguous, so the rest are
    /// rows nobody will look at.
    static let prefixMatchLimit = 8

    /// The runs still waiting on a person: failed or blocked and never acknowledged, oldest first
    /// so the longest-ignored one leads.
    func unacknowledgedFailures() throws -> [JobRun] {
        try decodeRuns(
            sql: """
                SELECT * FROM job_runs
                WHERE status IN (?, ?) AND acknowledgedAt IS NULL
                ORDER BY startedAt, rowid
                """,
            arguments: [JobRun.Status.failed.rawValue, JobRun.Status.blockedOnApproval.rawValue])
    }

    /// Every run but the ones in flight, newest first — the briefing's "recent" half (5b §0.3).
    /// Excludes:
    /// - `running` rows (not yet a story to tell);
    /// - gate-unchanged completions, matched by PREFIX (`JobRunner.gateUnchangedOutcome` + "%"):
    ///   a catch-up fire folds its count onto the same outcome ("gate: no change (27 earlier
    ///   occurrences skipped)"), so an exact match alone lets that variant through. A gate job
    ///   that fires every few minutes and finds nothing to do would otherwise crowd out every run
    ///   worth mentioning;
    /// - stillborn rows (fix round 1, review): `status == .interrupted` with no
    ///   `transcriptConversationId` is an overlap skip or an admission/gate row that never ran a
    ///   turn at all (`JobRunner.recordStillborn`, same marker `runsStarted` already keys on — see
    ///   its doc comment above). A *real* `.interrupted` row — the app quit mid-run
    ///   (`closeRunningRuns`, `closeInterrupted`) — keeps its transcript id and is still reported.
    func recentRuns(limit: Int) throws -> [JobRun] {
        try decodeRuns(
            sql: """
                SELECT * FROM job_runs
                WHERE status != ?
                  AND NOT (status = ? AND transcriptConversationId IS NULL)
                  AND (outcome IS NULL OR outcome NOT LIKE ?)
                  AND jobId NOT IN (SELECT id FROM jobs WHERE action LIKE 'builtin:%')
                ORDER BY startedAt DESC, rowid DESC LIMIT ?
                """,
            arguments: [JobRun.Status.running.rawValue, JobRun.Status.interrupted.rawValue,
                       JobRunner.gateUnchangedOutcome + "%", limit])
    }

    /// Where the next run-log page starts: the last row of the page before it (D6 decision 15).
    /// Both halves, because a catch-up burst writes several rows in one stored millisecond, and a
    /// cursor on `startedAt` alone would drop or repeat them at a page boundary.
    struct RunLogCursor: Equatable, Sendable {
        let startedAt: Date
        let rowid: Int64
    }

    struct RunLogPage: Equatable, Sendable {
        let runs: [JobRun]
        /// nil when this page reached the oldest matching row.
        let next: RunLogCursor?
    }

    /// The run log, newest first, with every kind of row: running rows, built-ins, and the
    /// stillborn skip and pause rows that `recentRuns` hides. Gate-unchanged completions are left
    /// out unless `includeGateUnchanged`, matched by prefix as `recentRuns` matches them.
    /// What the Run Log's Status filter offers: the stored statuses, with `blockedOnApproval` split
    /// the way the Status column words it (#553, #567), with no schema change.
    enum RunLogStatus: Hashable, CaseIterable, Sendable {
        case running, completed, failed, awaitingApproval, refusedByProfile, interrupted

        var stored: JobRun.Status {
            switch self {
            case .running: return .running
            case .completed: return .completed
            case .failed: return .failed
            case .awaitingApproval, .refusedByProfile: return .blockedOnApproval
            case .interrupted: return .interrupted
            }
        }

        var text: String { self == .refusedByProfile ? JobRun.Status.refusedByProfileText : stored.text }
    }

    func runLog(limit: Int, before: RunLogCursor? = nil, jobId: UUID? = nil,
                status: RunLogStatus? = nil, includeGateUnchanged: Bool = false) throws -> RunLogPage {
        // `prefix` traps on a negative count, and a page of nothing would never move on.
        let limit = max(limit, 1)
        var conditions: [String] = []
        var arguments = StatementArguments()
        if let before {
            conditions.append("(startedAt < ? OR (startedAt = ? AND rowid < ?))")
            arguments += [before.startedAt, before.startedAt, before.rowid]
        }
        if let jobId {
            conditions.append("jobId = ?")
            arguments += [jobId.uuidString]
        }
        if let status {
            conditions.append("status = ?")
            arguments += [status.stored.rawValue]
            // #567: a profile refusal is stored as `blockedOnApproval` and told apart by its call's
            // reason, read the way `BlockedCall` decodes it: anything but `approval` (missing or
            // unknown included) is a refusal. A row with no call, or one that isn't JSON, reads
            // `blocked on approval`, as its label does; so does JSON the decoder rejects outright, a
            // non-object or a `reason` that isn't a string (#718 review). A damaged row with another
            // field of the wrong type is the one corner left: labelled waiting, filtered refused.
            let refused = """
                (blockedCall IS NOT NULL AND json_valid(blockedCall) AND json_type(blockedCall) = 'object' \
                AND COALESCE(json_type(blockedCall, '$.reason'), 'text') = 'text' \
                AND COALESCE(json_extract(blockedCall, '$.reason'), '') != 'approval')
                """
            switch status {
            case .awaitingApproval: conditions.append("NOT \(refused)")
            case .refusedByProfile: conditions.append(refused)
            default: break
            }
        }
        if !includeGateUnchanged {
            conditions.append("NOT (status = ? AND outcome IS NOT NULL AND outcome LIKE ?)")
            arguments += [JobRun.Status.completed.rawValue, JobRunner.gateUnchangedOutcome + "%"]
        }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        arguments += [limit + 1]
        let rows = try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT rowid AS logRowid, * FROM job_runs \(filter)
                ORDER BY startedAt DESC, rowid DESC LIMIT ?
                """, arguments: arguments)
        }
        let kept = rows.prefix(limit)
        let runs = Self.decodeRuns(Array(kept))
        // The cursor comes from the raw row, not the decoded run: an unreadable last row must
        // still move the page on rather than end the log early.
        var next: RunLogCursor?
        if rows.count > limit, let last = kept.last,
           let startedAt = Date.fromDatabaseValue(last["startedAt"] as DatabaseValue),
           let rowid = Int64.fromDatabaseValue(last["logRowid"] as DatabaseValue) {
            next = RunLogCursor(startedAt: startedAt, rowid: rowid)
        }
        return RunLogPage(runs: runs, next: next)
    }

    /// The daily digest's window (5b §0.7): runs that started in `[since, until)`, oldest first,
    /// with `recentRuns`' exclusions — no running rows, no gate-unchanged completions, no stillborn
    /// skip rows and no built-in runs (the digest's own included). Unbounded on purpose: the digest
    /// counts, and a count over a capped listing is a wrong count. It reads rows, not text, and
    /// the card it builds is capped in bytes.
    func digestRuns(since: Date, until: Date) throws -> [JobRun] {
        try decodeRuns(
            sql: """
                SELECT * FROM job_runs
                WHERE startedAt >= ? AND startedAt < ?
                  AND status != ?
                  AND NOT (status = ? AND transcriptConversationId IS NULL)
                  AND (outcome IS NULL OR outcome NOT LIKE ?)
                  AND jobId NOT IN (SELECT id FROM jobs WHERE action LIKE 'builtin:%')
                ORDER BY startedAt, rowid
                """,
            arguments: [since, until, JobRun.Status.running.rawValue, JobRun.Status.interrupted.rawValue,
                       JobRunner.gateUnchangedOutcome + "%"])
    }

    /// When the newest *completed* run of any job whose action is `action` started, strictly
    /// before `before` — the previous digest, from inside the digest's own run (whose row is
    /// already `running` at `before`). A failed run posted nothing, so it does not close a window.
    func lastCompletedRunStart(action: JobAction, before: Date) throws -> Date? {
        try writer.read { db in
            try Date.fetchOne(db, sql: """
                SELECT startedAt FROM job_runs
                WHERE status = ? AND startedAt < ?
                  AND jobId IN (SELECT id FROM jobs WHERE action = ?)
                ORDER BY startedAt DESC, rowid DESC LIMIT 1
                """, arguments: [JobRun.Status.completed.rawValue, before, action.stored])
        }
    }

    /// How many of this job's runs started a turn at or after `since` — the breaker's question,
    /// asked with `since = now - 1h`. Inclusive at the boundary, like `dueJobs`.
    ///
    /// Only rows with a transcript count. A skip row and a pause row are runs that never happened
    /// (`recordStillborn` writes them with no conversation), and counting them would have the
    /// breaker trip on its own refusals: a `.skip` job overlapping itself six times, or a job
    /// resumed by hand after a breaker pause, would be paused again by the rows that recorded the
    /// pause. The breaker is a limit on work done, not on triggers received.
    func runsStarted(jobId: UUID, since: Date) throws -> Int {
        try writer.read { db in try Self.runsStarted(db, jobId: jobId, since: since) }
    }

    private static func runsStarted(_ db: Database, jobId: UUID, since: Date) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM job_runs
            WHERE jobId = ? AND startedAt >= ? AND transcriptConversationId IS NOT NULL
            """, arguments: [jobId.uuidString, since]) ?? 0
    }

    /// The `triggerKind` a URL fire's row records. Spelled once: `urlFires` counts it, and
    /// `FireOrigin.url` and every held re-fire carrying one write it.
    static let urlTriggerKind = "url"

    /// How many of this job's rows a URL fire wrote at or after `since`: decision 13's limit,
    /// asked with `since = now - 1h`. Every such row counts, a skip row and a held URL fire's
    /// re-fire (`FireOrigin.queuedWithURL`) included. The limit is on links that got as far as
    /// admission, and an over-limit link writes no row at all.
    /// With `before`, only rows that started earlier than it: the URL handler counts its own
    /// in-flight fires itself from that moment on.
    func urlFires(jobId: UUID, since: Date, before: Date? = nil) throws -> Int {
        try writer.read { db in
            if let before {
                return try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM job_runs
                    WHERE jobId = ? AND triggerKind = ? AND startedAt >= ? AND startedAt < ?
                    """, arguments: [jobId.uuidString, Self.urlTriggerKind, since, before]) ?? 0
            }
            return try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM job_runs WHERE jobId = ? AND triggerKind = ? AND startedAt >= ?
                """, arguments: [jobId.uuidString, Self.urlTriggerKind, since]) ?? 0
        }
    }

    /// The tokens spent on runs that *started* during the local calendar day containing `now`, for
    /// one job or (with `jobId: nil`) every job — the per-job and global daily budgets, spec §10.
    /// The day is `calendar`'s, so the boundary is the user's local midnight and a caller can pin
    /// the zone in a test.
    ///
    /// Attributed by start, not by finish: a run that began before midnight and ended after it
    /// belongs to the day it was admitted on, which is the day whose budget let it start.
    ///
    /// A run still in flight counts what it has reported: `recordUsage` writes the running total
    /// onto the row after every model round, so the day's figure is at worst one round behind
    /// rather than blind until the run ends — and a run the app quit during still costs the day
    /// what it spent. A burst of concurrent runs can still overshoot the daily figure by up to one
    /// round apiece, which the per-run budget bounds (§4, "during a run").
    ///
    /// In **weighted tokens** (5c §0.5): each row is priced by its own provider and model (#370),
    /// never the ones configured now, and in Swift rather than SQL so the weights stay a table that
    /// re-prices history at read time. A row with no provider (pre-5c) counts its plain total; one
    /// with no model (pre-v16) reads at its provider's ratio.
    func weightedTokensToday(jobId: UUID?, calendar: Calendar, now: Date) throws -> Int {
        try writer.read { db in try Self.weightedTokensToday(db, jobId: jobId, calendar: calendar, now: now) }
    }

    private static func weightedTokensToday(_ db: Database, jobId: UUID?, calendar: Calendar, now: Date) throws -> Int {
        let dayStart = calendar.startOfDay(for: now)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return 0 }
        let columns = """
            SELECT provider, model, promptTokens, candidateTokens, totalTokens,
                   cacheReadTokens, cacheWriteTokens, cacheWrite1hTokens, delegatedCacheReadTokens, delegatedCharges FROM job_runs
            """
        let rows: [Row]
        if let jobId {
            rows = try Row.fetchAll(db, sql: columns + " WHERE jobId = ? AND startedAt >= ? AND startedAt < ?",
                                    arguments: [jobId.uuidString, dayStart, dayEnd])
        } else {
            rows = try Row.fetchAll(db, sql: columns + " WHERE startedAt >= ? AND startedAt < ?",
                                    arguments: [dayStart, dayEnd])
        }
        var skipped = 0
        let total = rows.reduce(0) { sum, row in
            let r = RowReader(row: row)
            do {
                var run = JobRun(jobId: UUID(), jobName: "", triggerKind: "", startedAt: dayStart)
                run.promptTokens = try r.read("promptTokens", Int.self) ?? 0
                run.candidateTokens = try r.read("candidateTokens", Int.self) ?? 0
                run.totalTokens = try r.read("totalTokens", Int.self) ?? 0
                run.cacheReadTokens = try r.read("cacheReadTokens", Int.self) ?? 0
                run.cacheWriteTokens = try r.read("cacheWriteTokens", Int.self) ?? 0
                run.cacheWrite1hTokens = try r.read("cacheWrite1hTokens", Int.self) ?? 0
                run.delegatedCacheReadTokens = try r.read("delegatedCacheReadTokens", Int.self) ?? 0
                run.delegatedCharges = DelegatedCharge.decode(try r.read("delegatedCharges", String.self))
                run.provider = try r.read("provider", String.self)
                run.model = try r.read("model", String.self)
                return sum + run.weighted
            } catch {
                skipped += 1
                return sum
            }
        }
        if skipped > 0 { print("[JobLedger] priced \(skipped) unreadable job run row(s) at 0") }
        return total
    }

    /// Both of a job's live figures in one call: what admission decides on, what a budget or
    /// breaker pause names on the row, the reason and the card, and what `/jobs` and `list_jobs`
    /// print in their usage columns (spec §9). Nothing but the two queries above, so the numbers a
    /// person reads are the ones admission decided on rather than a second, drifting accounting.
    ///
    /// One `read`, so both figures come from one snapshot: a run finishing between two separate
    /// reads would otherwise let a card print a token total that the run count it sits beside does
    /// not include.
    func usage(jobId: UUID, now: Date, calendar: Calendar) throws -> JobUsage {
        try writer.read { db in
            JobUsage(weightedTokensToday: try Self.weightedTokensToday(db, jobId: jobId, calendar: calendar, now: now),
                     runsLastHour: try Self.runsStarted(db, jobId: jobId, since: now.addingTimeInterval(-3600)))
        }
    }

    /// The newest gate signal this job recorded, or `nil` if it has never recorded one — a job
    /// whose first tick has not happened yet, or one with no gate at all. Rows with
    /// no signal are skipped rather than answering `nil`: a gate that errored or a run that
    /// predates the gate writes nothing, and the question being asked is "what did we last see?",
    /// which such a row does not answer.
    func lastGateSignal(jobId: UUID) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT gateSignal FROM job_runs WHERE jobId = ? AND gateSignal IS NOT NULL
                ORDER BY startedAt DESC, rowid DESC LIMIT 1
                """, arguments: [jobId.uuidString])
        }
    }

    /// The newest watch summary the job has written — `/jobs`'s `last burst:` and `list_jobs`'s
    /// `lastBurst`. Rows without one are skipped rather than answering `nil`: a hand-started fire
    /// of a watch job writes a row and no summary, and the question is "what did the last burst
    /// see?", which such a row does not answer. `nil` only when no burst has ever fired. Same
    /// shape as `lastGateSignal`, and the same lenient decode as `run(from:)`: a blob this build
    /// cannot read is no burst, not an error — and not the answer either. The newest *readable*
    /// blob is returned, from a small window of the newest rows, so one bad byte in the latest
    /// row does not make `/jobs` claim "nothing fired yet" over a history that decodes fine.
    func lastWatchSummary(jobId: UUID) throws -> WatchSummary? {
        let blobs = try writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT watchSummary FROM job_runs WHERE jobId = ? AND watchSummary IS NOT NULL
                ORDER BY startedAt DESC, rowid DESC LIMIT 5
                """, arguments: [jobId.uuidString])
        }
        let decoder = JSONDecoder()
        return blobs.lazy
            .compactMap { try? decoder.decode(WatchSummary.self, from: Data($0.utf8)) }
            .first
    }

    private func decodeRuns(sql: String, arguments: StatementArguments) throws -> [JobRun] {
        let rows = try writer.read { db in try Row.fetchAll(db, sql: sql, arguments: arguments) }
        return Self.decodeRuns(rows)
    }

    private static func decodeRuns(_ rows: [Row]) -> [JobRun] {
        var runs: [JobRun] = []
        var skipped = 0
        for row in rows {
            do { runs.append(try Self.run(from: row)) } catch { skipped += 1 }
        }
        if skipped > 0 { print("[JobLedger] skipped \(skipped) unreadable job run row(s)") }
        return runs
    }

    /// Decodes one row the same way `job(from:)` does — every column through `DatabaseValue`,
    /// never the trapping typed subscript. `id`, `jobId`, `jobName`, `triggerKind`, `startedAt`
    /// and a recognized `status` are required: without them there is no run to show.
    private static func run(from row: Row) throws -> JobRun {
        let r = RowReader(row: row)
        let statusText = try r.required("status", String.self)
        guard let status = JobRun.Status(rawValue: statusText) else {
            throw JobLedgerError.unreadableRow("unreadable status")
        }
        var run = JobRun(
            id: try r.requiredUUID("id"),
            jobId: try r.requiredUUID("jobId"),
            jobName: try r.required("jobName", String.self),
            triggerKind: try r.required("triggerKind", String.self),
            startedAt: try r.required("startedAt", Date.self),
            status: status,
            transcriptConversationId: try r.uuid("transcriptConversationId"))
        run.finishedAt = try r.read("finishedAt", Date.self)
        run.outcome = try r.read("outcome", String.self)
        run.failureReason = try r.read("failureReason", String.self)
        run.blockedTool = try r.read("blockedTool", String.self)
        run.promptTokens = try r.read("promptTokens", Int.self) ?? 0
        run.candidateTokens = try r.read("candidateTokens", Int.self) ?? 0
        run.totalTokens = try r.read("totalTokens", Int.self) ?? 0
        // NULL on a pre-5c row (v15): 0 and unknown, which prices it at its plain total.
        run.cacheReadTokens = try r.read("cacheReadTokens", Int.self) ?? 0
        run.cacheWriteTokens = try r.read("cacheWriteTokens", Int.self) ?? 0
        run.cacheWrite1hTokens = try r.read("cacheWrite1hTokens", Int.self) ?? 0
        run.provider = try r.read("provider", String.self)
        run.tier = try r.read("tier", String.self)
        run.model = try r.read("model", String.self)
        run.delegatedCacheReadTokens = try r.read("delegatedCacheReadTokens", Int.self) ?? 0
        run.delegatedCharges = DelegatedCharge.decode(try r.read("delegatedCharges", String.self))
        run.costMicros = try r.read("costMicros", Int64.self)
        run.gateSignal = try r.read("gateSignal", String.self)
        run.acknowledgedAt = try r.read("acknowledgedAt", Date.self)
        // A blocked call that will not decode reads as absent, never as a reason to skip the row:
        // the run itself — that it happened, that it was blocked, what it cost — is the part a
        // person needs, and hiding it would hide the notification too. The card then shows a
        // blocked run it cannot offer an "Approve and run" for, which is the safe direction.
        if let json = try r.read("blockedCall", String.self) {
            run.blockedCall = try? JSONDecoder().decode(BlockedCall.self, from: Data(json.utf8))
        }
        run.approvedAt = try r.read("approvedAt", Date.self)
        run.parentRunId = try r.uuid("parentRunId")
        // Same idiom as `blockedCall`, and for the same reason: the figures a burst produced are
        // worth less than the run itself, so a summary that will not decode reads as absent and
        // the card simply shows no watch line.
        if let json = try r.read("watchSummary", String.self) {
            run.watchSummary = try? JSONDecoder().decode(WatchSummary.self, from: Data(json.utf8))
        }
        // #688: like `watchSummary`, figures that won't decode read as absent.
        if let json = try r.read("mountFigures", String.self) {
            run.mountFigures = try? JSONDecoder().decode([MountFigures].self, from: Data(json.utf8))
        }
        run.scriptOutput = try r.read("scriptOutput", String.self)
        run.scriptStderr = try r.read("scriptStderr", String.self)
        run.posted = try r.read("posted", Bool.self) ?? false
        return run
    }

    // MARK: Retention

    /// What a prune would remove. Transcripts are conversation ids: `prune` deletes the `job_runs`
    /// rows itself, and hands the transcripts to a caller that owns conversations.
    struct PruneDecision: Equatable, Sendable {
        let deleteRunIds: [UUID]
        let deleteTranscriptIds: [UUID]
    }

    /// The retention rule (spec §10), kept pure so it can be reasoned about and tested without a
    /// database: rows age out after `rowRetention`, and each job keeps only its `transcriptsPerJob`
    /// newest transcripts. Both are overridden by the same exemption — a failed or blocked run
    /// nobody has acknowledged keeps its row *and* its transcript, however old, because the
    /// evidence is the point of the notification. A `running` row is exempt on the same terms: it
    /// is either in flight right now or an orphan `closeRunningRuns` resolves at the next launch,
    /// and deleting it would either pull the transcript out from under a live run or leave the
    /// orphan permanently unresolvable.
    ///
    /// A deleted row's transcript goes with it unless a surviving row still names the same
    /// conversation, which today's writers never do; the check is there so a future one cannot
    /// pull a transcript out from under a run that is still listed.
    ///
    /// The order `runs` arrives in does not matter: everything is decided against `startedAt` with
    /// the run id breaking ties, and both returned arrays come back oldest first.
    static func pruneDecision(runs: [JobRun], now: Date, rowRetention: TimeInterval,
                              transcriptsPerJob: Int) -> PruneDecision {
        let cutoff = now.addingTimeInterval(-rowRetention)
        // Exempt from both halves of retention: a run still in flight (or an orphan awaiting
        // `closeRunningRuns`), and a failure nobody has acknowledged.
        func isExempt(_ run: JobRun) -> Bool {
            if run.status == .running { return true }
            return (run.status == .failed || run.status == .blockedOnApproval) && run.acknowledgedAt == nil
        }

        // Oldest first, ties broken by id, so the decision is a function of the rows alone: two
        // callers that fetched the same runs in different orders get the same arrays back.
        let ordered = runs.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        let deletedRunIds = Set(ordered.filter { $0.startedAt < cutoff && !isExempt($0) }.map(\.id))

        // Runs whose transcript is no longer worth keeping: the row is going away, or the run has
        // fallen out of its job's newest `transcriptsPerJob`.
        var doomedRunIds = Set(ordered
            .filter { deletedRunIds.contains($0.id) && $0.transcriptConversationId != nil }.map(\.id))
        let withTranscripts = ordered.filter { $0.transcriptConversationId != nil }
        for (_, jobRuns) in Dictionary(grouping: withTranscripts, by: \.jobId) {
            let newestFirst = jobRuns.reversed()
            for run in newestFirst.dropFirst(max(0, transcriptsPerJob)) where !isExempt(run) {
                doomedRunIds.insert(run.id)
            }
        }
        let stillReferenced = Set(ordered.filter { !doomedRunIds.contains($0.id) }
            .compactMap(\.transcriptConversationId))

        var deleteTranscriptIds: [UUID] = []
        var seen = Set<UUID>()
        for run in ordered {
            guard doomedRunIds.contains(run.id), let transcript = run.transcriptConversationId,
                  !stillReferenced.contains(transcript), seen.insert(transcript).inserted else { continue }
            deleteTranscriptIds.append(transcript)
        }
        return PruneDecision(deleteRunIds: ordered.filter { deletedRunIds.contains($0.id) }.map(\.id),
                             deleteTranscriptIds: deleteTranscriptIds)
    }

    /// Applies `pruneDecision` to the table in one transaction and returns it. Only `job_runs`
    /// rows are deleted here: the conversations named by `deleteTranscriptIds` belong to the
    /// caller, which deletes them (and can survive a crash in between — the rows are gone, and the
    /// orphaned transcripts are ordinary conversations).
    /// Ids bound per `DELETE`. Well under the 999 the oldest SQLite builds cap a statement at, so
    /// the chunking does not depend on which SQLite the app links.
    static let deleteChunkSize = 500

    func prune(now: Date, rowRetention: TimeInterval, transcriptsPerJob: Int) throws -> PruneDecision {
        try writer.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM job_runs ORDER BY startedAt, rowid")
            let decision = Self.pruneDecision(runs: Self.decodeRuns(rows), now: now,
                                              rowRetention: rowRetention,
                                              transcriptsPerJob: transcriptsPerJob)
            // Chunked, inside the one transaction: a single `IN (...)` over every expired row
            // binds one variable per id, and a Mac with a few months of run history past its
            // retention window — exactly the case this exists for — would blow
            // `SQLITE_MAX_VARIABLE_NUMBER` and prune nothing at all.
            for chunk in stride(from: 0, to: decision.deleteRunIds.count, by: Self.deleteChunkSize) {
                let ids = decision.deleteRunIds[chunk..<min(chunk + Self.deleteChunkSize,
                                                            decision.deleteRunIds.count)]
                let placeholders = databaseQuestionMarks(count: ids.count)
                try db.execute(sql: "DELETE FROM job_runs WHERE id IN (\(placeholders))",
                               arguments: StatementArguments(ids.map(\.uuidString)))
            }
            // #1921 part 2 (dev-1's review): a proposal outlives its run row until it is answered, never after. Gone once
            // decided (declined, run or failed) and past the same retention, a whole run's set at once (a set losing one row
            // would no longer match the version its item showed), or once its Inbox item is gone and its run row with it; a
            // pending or running one with its item still there stays.
            try db.execute(sql: """
                DELETE FROM job_run_proposals
                WHERE (state IN ('declined', 'ran', 'failed') AND decidedAt < ?
                       AND runId NOT IN (SELECT runId FROM job_run_proposals WHERE state IN ('pending', 'running')))
                   OR (runId NOT IN (SELECT runId FROM inbox_job_proposals) AND runId NOT IN (SELECT id FROM job_runs))
                """, arguments: [now.addingTimeInterval(-rowRetention)])
            try db.execute(sql: "DELETE FROM inbox_job_proposals WHERE runId NOT IN (SELECT runId FROM job_run_proposals)")
            return decision
        }
    }
}

/// Reads a row's columns through `DatabaseValue` rather than GRDB's typed subscript, which traps
/// on a value it cannot convert — a hand-edited or newer-schema row must skip the row, never crash
/// the app.
private struct RowReader {
    let row: Row

    func read<T: DatabaseValueConvertible>(_ column: String, _ type: T.Type = T.self) throws -> T? {
        guard let value = row[column] as DatabaseValue?, !value.isNull else { return nil }
        guard let decoded = T.fromDatabaseValue(value) else {
            throw JobLedgerError.unreadableRow("unreadable \(column)")
        }
        return decoded
    }

    func required<T: DatabaseValueConvertible>(_ column: String, _ type: T.Type = T.self) throws -> T {
        guard let value = try read(column, T.self) else {
            throw JobLedgerError.unreadableRow("missing \(column)")
        }
        return value
    }

    /// An optional id column: absent *or* unparseable reads as `nil`, because a stale reference is
    /// not worth dropping a whole row over.
    func uuid(_ column: String) throws -> UUID? {
        guard let text: String = try read(column, String.self) else { return nil }
        return UUID(uuidString: text)
    }

    /// An id the row cannot be understood without.
    func requiredUUID(_ column: String) throws -> UUID {
        guard let id = UUID(uuidString: try required(column, String.self)) else {
            throw JobLedgerError.unreadableRow("unreadable \(column)")
        }
        return id
    }
}

/// What one job has spent and how hard it has been running (#187 deliverable 3, spec §9): the two
/// figures admission decides on, and the two `/jobs` and `list_jobs` print beside every job.
struct JobUsage: Equatable, Sendable {
    /// In weighted tokens (5c §0.5), what the daily budgets compare.
    let weightedTokensToday: Int
    let runsLastHour: Int
}

enum JobLedgerError: Error, Equatable {
    /// A row that cannot be turned into a `Job`; the string names the offending column. Skipped by
    /// `jobs()` and counted into `unreadableJobCount`, never surfaced to a caller.
    case unreadableRow(String)
    /// An update named a job id that is not in the table.
    case unknownJob(UUID)
    /// An update named a run id that is not in the table.
    case unknownRun(UUID)
    /// `setURLTrigger` was handed an empty digest, which no token hashes to.
    case emptyURLTokenHash
}
