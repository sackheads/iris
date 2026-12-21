import Testing
import Foundation
@testable import IrisKit

/// #187 §9 — `/jobs` is the deterministic surface: it works in every conversation, never wakes a
/// model turn, and is a way to acknowledge a failure or delete a job by hand. Parsing and
/// rendering are pure so the table, the failure lines and the run-id matching can be pinned
/// exactly; the handlers are driven through a real in-memory `AppState`.
@MainActor
@Suite("/jobs (#187)", .timeLimit(.minutes(1)))
struct JobsCommandTests {

    // MARK: Fixtures

    private func job(_ name: String = "pr-sweep",
                     trigger: Trigger = .schedule(.interval(seconds: 60)),
                     nextFireAt: Date? = nil,
                     enabled: Bool = true,
                     pausedReason: String? = nil) -> Job {
        Job(name: name, prompt: "do the thing", trigger: trigger, enabled: enabled,
            nextFireAt: nextFireAt, pausedReason: pausedReason)
    }

    private func run(_ job: Job, id: UUID = UUID(), status: JobRun.Status = .completed,
                     startedAt: Date = Date(), outcome: String? = nil,
                     failureReason: String? = nil, acknowledgedAt: Date? = nil) -> JobRun {
        var run = JobRun(id: id, jobId: job.id, jobName: job.name, triggerKind: job.trigger.kind,
                         startedAt: startedAt, status: status)
        run.outcome = outcome
        run.failureReason = failureReason
        run.acknowledgedAt = acknowledgedAt
        return run
    }

    // MARK: parse

    @Test("a bare /jobs lists")
    func parseList() {
        #expect(JobsCommand.parse("/jobs") == .list)
        #expect(JobsCommand.parse("  /jobs  ") == .list)
    }

    @Test("ack takes one run id")
    func parseAck() {
        #expect(JobsCommand.parse("/jobs ack 1a2b3c4d") == .ack(runId: "1a2b3c4d"))
        let full = UUID().uuidString
        #expect(JobsCommand.parse("/jobs ack \(full)") == .ack(runId: full))
    }

    @Test("delete takes the rest of the line as the job name")
    func parseDelete() {
        #expect(JobsCommand.parse("/jobs delete pr-sweep") == .delete(name: "pr-sweep"))
        #expect(JobsCommand.parse("/jobs delete  nightly digest ") == .delete(name: "nightly digest"))
    }

    @Test("pause, resume and run each take the rest of the line as the job name")
    func parsePauseResumeRun() {
        #expect(JobsCommand.parse("/jobs pause pr-sweep") == .pause(name: "pr-sweep"))
        #expect(JobsCommand.parse("/jobs resume pr-sweep") == .resume(name: "pr-sweep"))
        #expect(JobsCommand.parse("/jobs enable Daily digest") == .enable(name: "Daily digest"))
        #expect(JobsCommand.parse("/jobs disable pr-sweep") == .disable(name: "pr-sweep"))
        #expect(JobsCommand.parse("/jobs enable") == .usage)
        #expect(JobsCommand.parse("/jobs disable  ") == .usage)
        #expect(JobsCommand.parse("/jobs run pr-sweep") == .run(name: "pr-sweep"))
        #expect(JobsCommand.parse("/jobs run  nightly digest ") == .run(name: "nightly digest"))
        #expect(JobsCommand.parse("/jobs pause") == .usage)
        #expect(JobsCommand.parse("/jobs resume  ") == .usage)
        #expect(JobsCommand.parse("/jobs run") == .usage)
    }

    @Test("an incomplete or unknown subcommand is a usage line, never a silent no-op")
    func parseUsage() {
        #expect(JobsCommand.parse("/jobs ack") == .usage)
        #expect(JobsCommand.parse("/jobs ack  ") == .usage)
        #expect(JobsCommand.parse("/jobs ack a b") == .usage, "a run id is one token")
        #expect(JobsCommand.parse("/jobs delete") == .usage)
        #expect(JobsCommand.parse("/jobs delete   ") == .usage)
        #expect(JobsCommand.parse("/jobs frobnicate") == .usage)
        #expect(JobsCommand.parse("/jobsy") == .usage)
        #expect(JobsCommand.parse("not a command") == .usage)
    }

    @Test("the usage text names every form")
    func usageTextSpellsEveryForm() {
        #expect(JobsCommand.usageText == "Usage: /jobs · /jobs ack <run id> · /jobs pause <name> · "
                + "/jobs resume <name> · /jobs enable <name> · /jobs disable <name> · /jobs run <name> · "
                + "/jobs delete <name> · /jobs reschedule <name> <cron> [timezone] · /jobs url <name> [on|off] · "
                + "/jobs exempt <name> <tool> · /jobs unexempt <name> <tool> · "
                + "/jobs narrow <name> unmount|readonly <path> · /jobs narrow <name> network off")
    }

    // MARK: reschedule

    @Test("reschedule reads a quoted or bare name, a quoted or five-word cron, and an optional zone")
    func parseReschedule() {
        #expect(JobsCommand.parse(#"/jobs reschedule "Daily digest" "0 9 * * *""#)
                == .reschedule(name: "Daily digest", cron: "0 9 * * *", timeZone: nil))
        #expect(JobsCommand.parse("/jobs reschedule \u{201C}Daily digest\u{201D} \u{201C}0 9 * * *\u{201D}")
                == .reschedule(name: "Daily digest", cron: "0 9 * * *", timeZone: nil), "the composer's curly quotes")
        #expect(JobsCommand.parse("/jobs reschedule Daily digest 30 8 * * 1-5 Europe/Paris")
                == .reschedule(name: "Daily digest", cron: "30 8 * * 1-5", timeZone: "Europe/Paris"))
        #expect(JobsCommand.parse(#"/jobs reschedule pr-sweep "*/15 * * * *" UTC"#)
                == .reschedule(name: "pr-sweep", cron: "*/15 * * * *", timeZone: "UTC"))
        #expect(JobsCommand.parse("/jobs reschedule pr-sweep 0 9 * *") == .usage, "four fields leave no name")
        #expect(JobsCommand.parse("/jobs reschedule 0 9 * * *") == .usage, "a cron with no name")
        #expect(JobsCommand.parse("/jobs reschedule") == .usage)
        // A misspelled or lower-case zone is still a zone, for the handler to refuse by name.
        #expect(JobsCommand.parse("/jobs reschedule pr-sweep 0 9 * * * Europe/Pairs")
                == .reschedule(name: "pr-sweep", cron: "0 9 * * *", timeZone: "Europe/Pairs"))
        #expect(JobsCommand.parse("/jobs reschedule pr-sweep 0 9 * * * europe/paris")
                == .reschedule(name: "pr-sweep", cron: "0 9 * * *", timeZone: "europe/paris"))
        // A step field is a cron field, not a zone.
        #expect(JobsCommand.parse("/jobs reschedule pr-sweep 0 9 * * */2")
                == .reschedule(name: "pr-sweep", cron: "0 9 * * */2", timeZone: nil))
        // A real zone without a slash is a zone; a bare number is still the last cron field.
        for zone in ["CET", "GMT+2", "Japan", "EST5EDT"] {
            #expect(JobsCommand.parse("/jobs reschedule nightly 0 9 * * * \(zone)")
                    == .reschedule(name: "nightly", cron: "0 9 * * *", timeZone: zone), "\(zone)")
        }
        #expect(JobsCommand.parse("/jobs reschedule nightly 0 9 * * 5")
                == .reschedule(name: "nightly", cron: "0 9 * * 5", timeZone: nil))
    }

    @Test("the new trigger: a cron job keeps its zone, an interval job becomes cron in the default zone, a poll keeps its gate, a watch is refused")
    func rescheduledTriggers() throws {
        let tokyo = job(trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "Asia/Tokyo"))))
        #expect(try JobsCommand.rescheduledTrigger(for: tokyo, cron: "0 9 * * *", timeZone: nil, defaultTimeZone: "UTC").get()
                == .schedule(.cron(CronSchedule(expression: "0 9 * * *", timeZone: "Asia/Tokyo"))))
        #expect(try JobsCommand.rescheduledTrigger(for: tokyo, cron: "0 9 * * *", timeZone: "Europe/Paris", defaultTimeZone: "UTC").get()
                == .schedule(.cron(CronSchedule(expression: "0 9 * * *", timeZone: "Europe/Paris"))))
        #expect(try JobsCommand.rescheduledTrigger(for: job(), cron: "0 9 * * *", timeZone: nil, defaultTimeZone: "UTC").get()
                == .schedule(.cron(CronSchedule(expression: "0 9 * * *", timeZone: "UTC"))))
        let polled = job(trigger: .poll(PollSpec(schedule: .interval(seconds: 300), gate: .urlChanged(url: "https://example.com"))))
        #expect(try JobsCommand.rescheduledTrigger(for: polled, cron: "*/30 * * * *", timeZone: nil, defaultTimeZone: "UTC").get()
                == .poll(PollSpec(schedule: .cron(CronSchedule(expression: "*/30 * * * *", timeZone: "UTC")),
                                  gate: .urlChanged(url: "https://example.com"))))
        let watch = job(trigger: .fsEvent(FSWatch(path: "/tmp/w")))
        guard case .failure(let refusal) = JobsCommand.rescheduledTrigger(for: watch, cron: "0 9 * * *", timeZone: nil, defaultTimeZone: "UTC")
        else { Issue.record("a watch has no schedule to move"); return }
        #expect(refusal.text.contains("directory watch"))
        guard case .failure(let zone) = JobsCommand.rescheduledTrigger(for: tokyo, cron: "0 9 * * *", timeZone: "Mars/Olympus", defaultTimeZone: "UTC")
        else { Issue.record("an unknown zone is refused"); return }
        #expect(zone.text.contains("Unknown time zone 'Mars/Olympus'"))
    }

    // MARK: matchRun

    @Test("a full uuid matches exactly, in any case")
    func matchFullUUID() {
        let j = job()
        let a = run(j), b = run(j)
        #expect(JobsCommand.matchRun(a.id.uuidString, in: [a, b]) == .found(a.id))
        #expect(JobsCommand.matchRun(a.id.uuidString.lowercased(), in: [a, b]) == .found(a.id))
    }

    @Test("an 8-character prefix is enough when it is unique")
    func matchPrefix() {
        let j = job()
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!)
        let b = run(j, id: UUID(uuidString: "99999999-0000-0000-0000-000000000002")!)
        #expect(JobsCommand.matchRun("1a2b3c4d", in: [a, b]) == .found(a.id))
        #expect(JobsCommand.matchRun("1A2B3C4D-0000", in: [a, b]) == .found(a.id))
    }

    @Test("a prefix shorter than eight characters matches nothing, however unique it looks")
    func matchTooShort() {
        let j = job()
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!)
        #expect(JobsCommand.matchRun("1a2b3c", in: [a]) == .none)
        #expect(JobsCommand.matchRun("", in: [a]) == .none)
    }

    @Test("two runs sharing a prefix are ambiguous rather than acknowledging the wrong one")
    func matchAmbiguous() {
        let j = job()
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!)
        let b = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000002")!)
        #expect(JobsCommand.matchRun("1a2b3c4d", in: [a, b]) == .ambiguous)
        #expect(JobsCommand.matchRun(a.id.uuidString, in: [a, b]) == .found(a.id),
                "a full id is never ambiguous, even when a shorter prefix would be")
    }

    @Test("an unknown id matches nothing")
    func matchNone() {
        let j = job()
        #expect(JobsCommand.matchRun(UUID().uuidString, in: [run(j)]) == .none)
    }

    @Test("hyphens are ignored on both sides, so a paste that lost them still matches")
    func matchIgnoresHyphens() {
        let j = job()
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!)
        #expect(JobsCommand.matchRun("1a2b3c4d0000", in: [a]) == .found(a.id))
        #expect(JobsCommand.matchRun("1a2b3c4d000000000000000000000001", in: [a]) == .found(a.id))
        #expect(JobsCommand.normalizedRunId(" 1A2B-3C4D ") == "1a2b3c4d")
    }

    // MARK: resolveRun — the shared, window-free lookup

    @Test("a full id resolves by primary key, whatever else is in the table")
    func resolveFullId() throws {
        let store = try ConversationStore.inMemory()
        let j = job()
        try store.ledger.upsert(j)
        let target = run(j, status: .running, startedAt: Date(timeIntervalSince1970: 1))
        try store.ledger.begin(run: target)
        #expect(try JobsCommand.resolveRun(target.id.uuidString, in: store.ledger) == .found(target.id))
        #expect(try JobsCommand.resolveRun(UUID().uuidString, in: store.ledger) == .none)
    }

    /// An unacknowledged failure is exempt from retention, so it can be older than anything a
    /// recency window would return — and it is exactly the run somebody needs to acknowledge. The
    /// resolver reads by prefix instead, so how much has happened since cannot hide it.
    @Test("a failure older than any recent-runs window is still resolvable and ackable")
    func resolveBeyondAnyWindow() throws {
        let store = try ConversationStore.inMemory()
        let j = job()
        try store.ledger.upsert(j)
        let old = run(j, status: .running, startedAt: Date(timeIntervalSince1970: 1))
        try store.ledger.begin(run: old)
        try store.ledger.finish(runId: old.id, status: .failed, outcome: nil, failureReason: "boom",
                                blockedTool: nil, tokens: TokenUsage(),
                                finishedAt: Date(timeIntervalSince1970: 2))
        // Comfortably past the 500-row window the first cut of this read used.
        for i in 1...600 {
            try store.ledger.begin(run: run(j, status: .completed,
                                            startedAt: Date(timeIntervalSince1970: 1_000 + Double(i))))
        }
        #expect(try !store.ledger.runs(jobId: j.id, limit: 500).contains { $0.id == old.id })

        let prefix = String(old.id.uuidString.lowercased().prefix(8))
        #expect(try JobsCommand.resolveRun(prefix, in: store.ledger) == .found(old.id))
        #expect(try JobsCommand.resolveRun(old.id.uuidString, in: store.ledger) == .found(old.id))
    }

    @Test("a prefix that is too short, or that two runs share, resolves to nothing actionable")
    func resolveShortAndAmbiguous() throws {
        let store = try ConversationStore.inMemory()
        let j = job()
        try store.ledger.upsert(j)
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!, status: .running)
        let b = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000002")!, status: .running)
        for r in [a, b] { try store.ledger.begin(run: r) }

        #expect(try JobsCommand.resolveRun("1a2b3c", in: store.ledger) == .none)
        #expect(try JobsCommand.resolveRun("1a2b3c4d", in: store.ledger) == .ambiguous)
        #expect(try JobsCommand.resolveRun(a.id.uuidString, in: store.ledger) == .found(a.id))
    }

    // MARK: render

    @Test("no jobs says so")
    func renderEmpty() {
        let out = JobsCommand.render(jobs: [], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: Date())
        #expect(out == "No jobs.")
    }

    @Test("one job renders a table row with its trigger, next fire and last status")
    func renderOneJob() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(180))
        let last = run(j, status: .completed)
        let out = JobsCommand.render(jobs: [j], lastRuns: [j.id: last], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| Job | Trigger | Policy | Next | Last | Weighted tokens today | Runs/h |"))
        #expect(out.contains("| pr-sweep | every 60 s | default | in 3 m | completed | — | — |"))
    }

    @Test("a job that has never run says never")
    func renderNeverRun() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(7_200))
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| pr-sweep | every 60 s | default | in 2 h | never | — | — |"))
    }

    @Test("a job part-way up the retry ladder says where it is")
    func renderRetryAttempt() {
        let now = Date()
        var j = job(nextFireAt: now.addingTimeInterval(300))
        j.retryAttempt = 2
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("in 5 m · retry 2/3"))
        // And a job that is not retrying says nothing about retries at all.
        let clean = JobsCommand.render(jobs: [job(nextFireAt: now.addingTimeInterval(300))],
                                       lastRuns: [:], usage: .empty, unacknowledged: [],
                                       unreadableJobs: 0, now: now)
        #expect(!clean.contains("retry"))
    }

    @Test("a paused job shows its reason in place of a next fire")
    func renderPaused() {
        let now = Date()
        let j = job(nextFireAt: nil, pausedReason: "no matching time in the next year")
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("paused: no matching time in the next year"))
    }

    @Test("a disabled job says so rather than promising a fire")
    func renderDisabled() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(60), enabled: false)
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| pr-sweep | every 60 s | default | disabled | never | — | — |"))
    }

    @Test("a filesystem watch has no next fire")
    func renderFSEvent() {
        let now = Date()
        let j = job("inbox", trigger: .fsEvent(FSWatch(path: "/tmp/in")))
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| inbox | watch /tmp/in | default | — | never | — | — |"))
        // The watch line sits beneath the table (a table row cannot carry a second line): no
        // row with a summary yet, and no coordinator handed in, so both halves say so.
        #expect(out.contains("`inbox` — last burst: nothing fired yet · absorbed since launch: —"))
    }

    // MARK: The watch line and the policy column (#187 deliverable 4, spec §6)

    @Test("the watch line reads the last burst from the ledger and the absorbed totals from the coordinator")
    func watchLineWithBothHalves() throws {
        let now = Date()
        let j = job("notes", trigger: .fsEvent(FSWatch(path: "/tmp/notes")))
        let burst = WatchSummary(delivered: 12, changed: 12, coalesced: 30, noise: 3, ownWrites: 1,
                                 ceilingFired: true)
        let absorbed = AbsorbedCounts(noise: 41, ownWrites: 7, whilePaused: 3)
        let expected = "`notes` — last burst: 12 changes · 3 noise · 1 own writes (cut at 30 s) · "
            + "absorbed since launch: 41 noise · 7 own writes · 3 while paused"
        #expect(JobsCommand.watchLine(job: j, lastBurst: burst, absorbed: absorbed,
                                      hasCoordinator: true) == expected)

        // Through `render`, the line follows the table and precedes the daily footer.
        let usage = JobsCommand.UsageSnapshot(
            perJob: [:], global: JobsCommand.GlobalUsage(weightedTokensToday: 10, dailyBudget: 100))
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: usage, unacknowledged: [],
                                     unreadableJobs: 0, now: now,
                                     lastBursts: [j.id: burst], absorbed: [j.id: absorbed])
        let table = try #require(out.range(of: "| notes |"))
        let line = try #require(out.range(of: expected))
        let footer = try #require(out.range(of: "Weighted tokens today, all jobs:"))
        #expect(table.lowerBound < line.lowerBound && line.lowerBound < footer.lowerBound)

        // A live coordinator that has absorbed nothing says zero; with no coordinator at all
        // the half is a dash, since "0" would be a claim the process cannot make.
        #expect(JobsCommand.watchLine(job: j, lastBurst: nil, absorbed: nil, hasCoordinator: true)
                == "`notes` — last burst: nothing fired yet · absorbed since launch: "
                   + "0 noise · 0 own writes · 0 while paused")
        #expect(JobsCommand.watchLine(job: j, lastBurst: nil, absorbed: nil, hasCoordinator: false)
                == "`notes` — last burst: nothing fired yet · absorbed since launch: —")
    }

    // MARK: The grant line and column (#282 §5)

    private func granted(_ name: String = "deploy", network: Bool = true) -> Job {
        var j = job(name)
        j.profile = .mutating
        j.policy.grants = JobGrant(mounts: [ContainerMount(source: "/Users/me/proj"),
                                            ContainerMount(source: "/Users/me/deploy-key", readOnly: true)], network: network)
        return j
    }

    @Test("a granted job shows `grant` in the policy column and one paragraph beneath the table")
    func grantLineAndColumn() throws {
        let j = granted()
        #expect(JobsCommand.policySummary(for: j) == "mutating · grant")
        let expected = "`deploy` — read-write /Users/me/proj (working directory) · read-only /Users/me/deploy-key · network on"
        #expect(JobsCommand.grantLine(job: j) == expected)
        #expect(JobsCommand.grantLine(job: job()) == nil)

        let usage = JobsCommand.UsageSnapshot(perJob: [:], global: JobsCommand.GlobalUsage(weightedTokensToday: 10, dailyBudget: 100))
        let out = JobsCommand.render(jobs: [j, granted("second", network: false)], lastRuns: [:], usage: usage,
                                     unacknowledged: [], unreadableJobs: 0, now: Date())
        let table = try #require(out.range(of: "| deploy |"))
        let line = try #require(out.range(of: expected))
        let second = try #require(out.range(of: "`second` — read-write /Users/me/proj (working directory) · read-only /Users/me/deploy-key · network off (host reachable)"),
                                  "the listing says what an isolated container can still reach (§0.7)")
        let footer = try #require(out.range(of: "Weighted tokens today, all jobs:"))
        #expect(table.lowerBound < line.lowerBound && line.lowerBound < second.lowerBound && second.lowerBound < footer.lowerBound)
        #expect(out.contains("\n\n" + expected + "\n\n"), "its own paragraph, not a run-on line")
    }

    @Test("a hand-edited read-only row carrying a grant shows none: the runner treats it as inert (L1), so the listing does too")
    func readOnlyRowShowsNoGrant() {
        var j = granted("edited")
        j.profile = .readOnly
        #expect(JobsCommand.policySummary(for: j) == "default")
        #expect(JobsCommand.grantLine(job: j) == nil)
    }

    @Test("the two fire-time refusals reach the failure line as written")
    func grantReasonsOnTheFailureLine() {
        let j = granted()
        let drift = run(j, status: .failed, failureReason: JobRunner.grantSourceUnavailableReason("/Users/me/proj"))
        let net = run(j, status: .failed, failureReason: JobRunner.isolatedNetworkUnavailableReason("permission denied"))
        #expect(JobsCommand.failureLine(drift).hasSuffix(" · grant source unavailable: /Users/me/proj"))
        #expect(JobsCommand.failureLine(net).hasSuffix(" · isolated network unavailable: permission denied"))
    }

    @Test("two watch lines are separate paragraphs, not one run-on line")
    func twoWatchLinesStayApart() throws {
        // Seen on screen: the block is markdown, and a single newline between two watch lines
        // renders as a space, so `/jobs` showed "… 0 while paused `sub` — last burst: …" as one
        // sentence. Each watch gets its own paragraph.
        let a = job("alpha", trigger: .fsEvent(FSWatch(path: "/tmp/alpha")))
        let b = job("beta", trigger: .fsEvent(FSWatch(path: "/tmp/beta")))
        let out = JobsCommand.render(jobs: [a, b], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: Date())
        let first = try #require(out.range(of: "`alpha` — last burst:"))
        let second = try #require(out.range(of: "`beta` — last burst:"))
        let between = out[first.upperBound..<second.lowerBound]
        #expect(between.contains("\n\n"), "the two lines were joined by a single newline:\n\(out)")
    }

    @Test("a wider quiet window shows in the policy column and in the ceiling the line prints")
    func watchLineWithAWiderWindow() {
        let j = job("notes", trigger: .fsEvent(FSWatch(path: "/tmp/notes", quietWindowSeconds: 10)))
        #expect(JobsCommand.policySummary(for: j) == "quiet 10 s")
        let line = JobsCommand.watchLine(job: j, lastBurst: WatchSummary(changed: 2, ceilingFired: true),
                                         absorbed: nil, hasCoordinator: false)
        #expect(line.contains("last burst: 2 changes (cut at 100 s)"))
        // The default window is the default: nothing to say in the policy column.
        #expect(JobsCommand.policySummary(for: job("x", trigger: .fsEvent(FSWatch(path: "/tmp/x"))))
                == "default")
    }

    @Test("the policy column counts the watch's own ignore globs")
    func ignoreCountInThePolicyColumn() {
        var j = job("notes", trigger: .fsEvent(FSWatch(path: "/tmp/notes", ignore: ["*.log", "build/"])))
        #expect(JobsCommand.policySummary(for: j) == "2 ignore")
        j.profile = .mutating
        j.trigger = .fsEvent(FSWatch(path: "/tmp/notes", quietWindowSeconds: 10, ignore: ["*.log", "build/"]))
        #expect(JobsCommand.policySummary(for: j) == "mutating · quiet 10 s · 2 ignore")
    }

    @Test("a fire already due, and one days out, both read as time")
    func renderDueAndDistant() {
        let now = Date()
        let due = job("due", nextFireAt: now.addingTimeInterval(-5))
        let far = job("far", nextFireAt: now.addingTimeInterval(3 * 86_400))
        let out = JobsCommand.render(jobs: [due, far], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| due | every 60 s | default | due | never | — | — |"))
        #expect(out.contains("| far | every 60 s | default | in 3 d | never | — | — |"))
    }

    @Test("an unacknowledged failure gets its own line under the table")
    func renderFailureLine() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(60))
        let failed = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
                         status: .failed, outcome: "could not reach the API")
        let out = JobsCommand.render(jobs: [j], lastRuns: [j.id: failed], usage: .empty, unacknowledged: [failed],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("⚠️ pr-sweep · failed · 1a2b3c4d · could not reach the API"))
    }

    @Test("two unacknowledged failures render as separate lines, not one run-on paragraph")
    func renderTwoFailureLinesAreSeparateParagraphs() {
        let now = Date()
        let j1 = job("pr-sweep")
        let j2 = job("backup")
        let failed1 = run(j1, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
                          status: .failed, outcome: "could not reach the API")
        let failed2 = run(j2, id: UUID(uuidString: "DEADBEEF-0000-0000-0000-000000000002")!,
                          status: .failed, outcome: "disk full")
        let out = JobsCommand.render(jobs: [j1, j2], lastRuns: [:], usage: .empty,
                                     unacknowledged: [failed1, failed2], unreadableJobs: 0, now: now)
        // Markdown renders a single "\n" as a space, so the lines must be joined by a blank
        // line (like the watch/grant lines) rather than run together into one paragraph.
        #expect(out.contains("⚠️ pr-sweep · failed · 1a2b3c4d · could not reach the API\n\n⚠️ backup · failed · deadbeef · disk full"))
        #expect(!out.contains("could not reach the API\n⚠️"))
    }

    @Test("a blocked run names the failure reason when it produced no outcome")
    func renderBlockedLine() {
        let now = Date()
        let j = job()
        let blocked = run(j, id: UUID(uuidString: "DEADBEEF-0000-0000-0000-000000000001")!,
                          status: .blockedOnApproval, failureReason: "run_command needed approval")
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [blocked],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("⚠️ pr-sweep · blocked on approval · deadbeef · run_command needed approval"))
    }

    @Test("a failure with neither outcome nor reason still lists, without a dangling separator")
    func renderBareFailureLine() {
        let j = job()
        let failed = run(j, id: UUID(uuidString: "0BADF00D-0000-0000-0000-000000000001")!, status: .failed)
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [failed],
                                     unreadableJobs: 0, now: Date())
        #expect(out.contains("⚠️ pr-sweep · failed · 0badf00d"))
        #expect(!out.contains("0badf00d · \n") && !out.hasSuffix("· "))
    }

    @Test("unreadable rows are counted out loud rather than silently dropped")
    func renderUnreadableCount() {
        let out = JobsCommand.render(jobs: [], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 2, now: Date())
        #expect(out.contains("2 unreadable job row(s)"))
        let clean = JobsCommand.render(jobs: [], lastRuns: [:], usage: .empty, unacknowledged: [],
                                       unreadableJobs: 0, now: Date())
        #expect(!clean.contains("unreadable"))
    }

    @Test("a pipe in a job name cannot forge an extra table column")
    func renderEscapesPipes() {
        let now = Date()
        let j = job("evil | name", nextFireAt: now.addingTimeInterval(60))
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("evil \\| name"))
        let row = out.split(separator: "\n").first { $0.contains("evil") } ?? ""
        #expect(row.components(separatedBy: " | ").count == 7, "still seven columns: \(row)")
    }

    // MARK: observability (§0.1, §9)

    /// Fixed figures, so the columns are pinned to numbers rather than to whatever this machine's
    /// settings and ledger happen to hold (invariant 7).
    private func figures(tokens: Int = 620_000, runs: Int = 2, dailyTokens: Int = 1_000_000,
                         maxRunsPerHour: Int = 6, globalDailyTokens: Int = 3_000_000)
        -> JobsCommand.JobFigures {
        JobsCommand.JobFigures(
            weightedTokensToday: tokens, runsLastHour: runs,
            limits: JobLimits(maxRunsPerHour: maxRunsPerHour, dailyTokens: dailyTokens,
                              globalDailyTokens: globalDailyTokens, perRunTokens: 200_000,
                              runTimeoutSeconds: 600))
    }

    @Test("a job prints what it has spent today and how hard it has been running")
    func renderUsageColumns() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(180))
        let out = JobsCommand.render(
            jobs: [j], lastRuns: [:],
            usage: JobsCommand.UsageSnapshot(perJob: [j.id: figures()], global: nil),
            unacknowledged: [], unreadableJobs: 0, now: now)
        #expect(out.contains("| Job | Trigger | Policy | Next | Last | Weighted tokens today | Runs/h |"))
        #expect(out.contains("| 620k / 1M (62%) | 2 / 6 |"))
    }

    @Test("a job whose figures could not be read still lists, with nothing invented")
    func renderUsageMissing() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(180))
        let out = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| pr-sweep | every 60 s | default | in 3 m | never | — | — |"))
    }

    @Test("a zero budget or breaker reads as unlimited rather than as a percentage of nothing")
    func renderUnlimitedFigures() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(180))
        let out = JobsCommand.render(
            jobs: [j], lastRuns: [:],
            usage: JobsCommand.UsageSnapshot(
                perJob: [j.id: figures(tokens: 500, runs: 3, dailyTokens: 0, maxRunsPerHour: 0)],
                global: nil),
            unacknowledged: [], unreadableJobs: 0, now: now)
        #expect(out.contains("| 500 / unlimited | 3 / unlimited |"))
    }

    @Test("the footer carries the whole unattended system's spend for the day")
    func renderGlobalFooter() {
        let now = Date()
        let j = job(nextFireAt: now.addingTimeInterval(180))
        let out = JobsCommand.render(
            jobs: [j], lastRuns: [:],
            usage: JobsCommand.UsageSnapshot(
                perJob: [j.id: figures()],
                global: JobsCommand.GlobalUsage(weightedTokensToday: 1_200_000, dailyBudget: 3_000_000)),
            unacknowledged: [], unreadableJobs: 0, now: now)
        #expect(out.contains("Weighted tokens today, all jobs: 1.2M / 3M (40%)"))
        // And no footer at all when the ledger could not answer.
        let quiet = JobsCommand.render(jobs: [j], lastRuns: [:], usage: .empty, unacknowledged: [],
                                       unreadableJobs: 0, now: now)
        #expect(!quiet.contains("all jobs"))
    }

    @Test("a job on the default policy says so, and every departure from it is named")
    func renderPolicyColumn() {
        let now = Date()
        #expect(JobsCommand.policySummary(for: job()) == "default")

        var loud = Job(name: "loud", prompt: "go",
                       trigger: .poll(PollSpec(schedule: .interval(seconds: 60),
                                               gate: .urlChanged(url: "https://example.com"))),
                       profile: .mutating)
        loud.policy.overlap = .queue
        loud.policy.catchUp = .replay(cap: 5)
        // The gate is the Trigger column's to print — `poll every 60 s (url gate)` — so the policy
        // cell does not print it a second time.
        #expect(JobsCommand.policySummary(for: loud) == "mutating · overlap queue · catch-up replay 5")

        var quiet = job()
        quiet.policy.catchUp = .skip
        #expect(JobsCommand.policySummary(for: quiet) == "catch-up skip")

        let out = JobsCommand.render(jobs: [loud], lastRuns: [:], usage: .empty, unacknowledged: [],
                                     unreadableJobs: 0, now: now)
        #expect(out.contains("| mutating · overlap queue · catch-up replay 5 |"))
        #expect(out.contains("| poll every 60 s (url gate) |"), "and the gate is named once, by the trigger")
    }

    @Test("the snapshot's figures are the ledger's own sums, read through the same seams admission uses")
    func usageSnapshotReadsTheLedger() throws {
        let store = try ConversationStore.inMemory()
        let name = "iris-jobs-usage-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer {
            defaults.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: defaults)
        config.jobDailyTokenBudget = 50_000
        config.jobMaxRunsPerHour = 9
        config.jobGlobalDailyTokenBudget = 400_000

        let now = Date()
        let j = job()
        try store.ledger.upsert(j)
        for tokens in [1_000, 2_500] {
            let r = JobRun(jobId: j.id, jobName: j.name, triggerKind: "schedule", startedAt: now,
                           transcriptConversationId: UUID())
            try store.ledger.begin(run: r)
            try store.ledger.finish(runId: r.id, status: .completed, outcome: "did it",
                                    failureReason: nil, blockedTool: nil,
                                    tokens: TokenUsage(promptTokenCount: tokens, candidatesTokenCount: 0,
                                                       totalTokenCount: tokens),
                                    finishedAt: now)
        }

        let snapshot = JobsCommand.usageSnapshot(jobs: [j], ledger: store.ledger, config: config,
                                                 now: now, calendar: .current)
        let figures = try #require(snapshot.perJob[j.id])
        #expect(figures.weightedTokensToday == 3_500)
        #expect(figures.runsLastHour == 2)
        #expect(figures.limits.dailyTokens == 50_000)
        #expect(figures.limits.maxRunsPerHour == 9)
        #expect(snapshot.global == JobsCommand.GlobalUsage(weightedTokensToday: 3_500, dailyBudget: 400_000))

        let rendered = JobsCommand.render(jobs: [j], lastRuns: [:], usage: snapshot,
                                          unacknowledged: [], unreadableJobs: 0, now: now)
        #expect(rendered.contains("| 4k / 50k (7%) | 2 / 9 |"))
    }

    @Test("the usage line names every form the command takes")
    func usageTextNamesEveryForm() {
        for form in ["/jobs ack", "/jobs pause", "/jobs resume", "/jobs enable", "/jobs disable", "/jobs run",
                     "/jobs delete", "/jobs reschedule", "/jobs url"] {
            #expect(JobsCommand.usageText.contains(form), "usage text is missing \(form)")
        }
    }

    // MARK: handlers

    private func makeApp(with jobs: [Job]) -> (AppState, UUID) {
        let app = AppState()
        app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        for job in jobs { _ = try? app.store.ledger.upsert(job) }
        return (app, id)
    }

    private func output(_ app: AppState, _ id: UUID) -> String {
        (app.conversations.first { $0.id == id }?.messages ?? [])
            .filter { $0.role == .command }.map(\.content).joined(separator: "\n")
    }

    @Test("/jobs lists the ledger's jobs in the current conversation, without a model turn")
    func listCommand() async throws {
        let j = job(nextFireAt: Date().addingTimeInterval(120))
        let (app, id) = makeApp(with: [j])

        app.sendMessage("/jobs")

        // The listing is one hop away: it awaits the watch coordinator for the absorbed totals
        // before it renders (spec §6). Await that hop rather than a wall clock (#366).
        if let listing = app.jobsListingTask { try await value(of: listing) }
        #expect(output(app, id).contains("pr-sweep"))
        #expect(app.conversations.first { $0.id == id }?.history.isEmpty == true,
                "a deterministic command never enters the model's history")
    }

    // MARK: enable / disable (#590)

    @Test("/jobs disable turns a job off in the ledger, takes it out of the due set, and says a run in flight goes on")
    func disableCommand() throws {
        let j = job(nextFireAt: Date().addingTimeInterval(-60))
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        #expect(try ledger.dueJobs(at: Date()).map(\.id) == [j.id], "precondition: due")

        app.sendMessage("/jobs disable pr-sweep")

        #expect(try ledger.job(named: "pr-sweep")?.enabled == false)
        #expect(try ledger.dueJobs(at: Date()).isEmpty, "a disabled job never fires on its schedule")
        #expect(output(app, id).contains("Disabled **pr-sweep**"))
        #expect(output(app, id).contains("A run already in progress is not stopped"))

        app.sendMessage("/jobs disable pr-sweep")
        #expect(output(app, id).contains("**pr-sweep** is already disabled."))
    }

    @Test("/jobs enable turns a job back on with its next fire computed from now, not the time it missed")
    func enableCommand() throws {
        let stale = Date().addingTimeInterval(-86_400)
        let j = job(nextFireAt: stale, enabled: false)
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger

        app.sendMessage("/jobs enable pr-sweep")

        let after = try #require(try ledger.job(named: "pr-sweep"))
        #expect(after.enabled)
        let next = try #require(after.nextFireAt)
        #expect(next > Date(), "not the stale time, which would fire at once")
        #expect(next <= Date().addingTimeInterval(61), "its own cadence from now")
        #expect(output(app, id).contains("Enabled **pr-sweep** · next"))

        app.sendMessage("/jobs enable pr-sweep")
        #expect(output(app, id).contains("**pr-sweep** is already enabled."))
    }

    @Test("/jobs enable leaves a pause alone and says so, and a watch keeps having no next fire")
    func enableKeepsPauseAndWatch() throws {
        let paused = job("paused-one", enabled: false, pausedReason: JobsCommand.pausedByUserReason)
        let watch = job("a-watch", trigger: .fsEvent(FSWatch(path: "/tmp/w")), enabled: false)
        let (app, id) = makeApp(with: [paused, watch])
        let ledger = app.store.ledger

        app.sendMessage("/jobs enable paused-one")
        #expect(try ledger.job(named: "paused-one")?.pausedReason == JobsCommand.pausedByUserReason)
        #expect(output(app, id).contains("still paused (paused by user): `/jobs resume paused-one`"))

        app.sendMessage("/jobs enable a-watch")
        let w = try #require(try ledger.job(named: "a-watch"))
        #expect(w.enabled && w.nextFireAt == nil)

        app.sendMessage("/jobs enable nobody")
        #expect(output(app, id).contains("No job named 'nobody'."))
    }

    @Test("/jobs ack clears the failure from the unacknowledged list")
    func ackCommand() throws {
        let j = job()
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        let failed = run(j, status: .running)
        try ledger.begin(run: failed)
        try ledger.finish(runId: failed.id, status: .failed, outcome: "boom", failureReason: nil,
                          blockedTool: nil, tokens: TokenUsage(), finishedAt: Date())

        app.sendMessage("/jobs ack \(failed.id.uuidString.prefix(8))")

        #expect(try ledger.unacknowledgedFailures().isEmpty)
        #expect(try ledger.run(id: failed.id)?.acknowledgedAt != nil)
        #expect(output(app, id).lowercased().contains("acknowledged"))
    }

    @Test("an ack naming no run says so rather than reporting success")
    func ackUnknownRun() {
        let (app, id) = makeApp(with: [job()])

        app.sendMessage("/jobs ack abc")

        #expect(output(app, id).contains("No run matching 'abc'."))
    }

    @Test("an ambiguous prefix acknowledges neither run")
    func ackAmbiguousPrefix() throws {
        let j = job()
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        let a = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!, status: .running)
        let b = run(j, id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000002")!, status: .running)
        for r in [a, b] {
            try ledger.begin(run: r)
            try ledger.finish(runId: r.id, status: .failed, outcome: nil, failureReason: "boom",
                              blockedTool: nil, tokens: TokenUsage(), finishedAt: Date())
        }

        app.sendMessage("/jobs ack 1a2b3c4d")

        #expect(output(app, id).contains("Ambiguous run id prefix."))
        #expect(try ledger.unacknowledgedFailures().count == 2)
    }

    @Test("/jobs delete removes the job and cascades its runs")
    func deleteCommand() throws {
        let j = job()
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        let r = run(j, status: .running)
        try ledger.begin(run: r)
        try ledger.finish(runId: r.id, status: .completed, outcome: nil, failureReason: nil,
                          blockedTool: nil, tokens: TokenUsage(), finishedAt: Date())

        app.sendMessage("/jobs delete pr-sweep")

        #expect(try ledger.job(named: "pr-sweep") == nil)
        #expect(try ledger.run(id: r.id) == nil, "a run cannot outlive its job")
        #expect(output(app, id).contains("pr-sweep"))
        #expect(output(app, id).contains("1 run(s)"), "say how much evidence went with it")
    }

    /// Deleting the job under a run in flight cascades away the very row that run is about to
    /// `finish`, which fails with `unknownRun` and tells the person nothing about the work they
    /// interrupted. Refusing is the recoverable half: the run ends, or the next launch interrupts
    /// it, and then the delete goes through.
    @Test("/jobs delete refuses while a run is still in flight")
    func deleteRefusedWhileRunning() throws {
        let j = job()
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        let inFlight = run(j, status: .running)
        try ledger.begin(run: inFlight)

        app.sendMessage("/jobs delete pr-sweep")

        #expect(output(app, id).contains("'pr-sweep' is running; wait for it to finish or let it be interrupted at next launch."))
        #expect(try ledger.job(named: "pr-sweep") != nil, "nothing was deleted")
        #expect(try ledger.run(id: inFlight.id) != nil)
    }

    @Test("once that run has finished the same delete goes through")
    func deleteAllowedAfterRunFinishes() throws {
        let j = job()
        let (app, id) = makeApp(with: [j])
        let ledger = app.store.ledger
        let r = run(j, status: .running)
        try ledger.begin(run: r)
        try ledger.finish(runId: r.id, status: .completed, outcome: "done", failureReason: nil,
                          blockedTool: nil, tokens: TokenUsage(), finishedAt: Date())

        app.sendMessage("/jobs delete pr-sweep")

        #expect(try ledger.job(named: "pr-sweep") == nil)
        #expect(output(app, id).contains("1 run(s)"))
    }

    @Test("deleting a job that is not there names it rather than reporting a deletion")
    func deleteUnknownJob() throws {
        let (app, id) = makeApp(with: [job()])

        app.sendMessage("/jobs delete nightly")

        #expect(output(app, id).contains("No job named 'nightly'."))
        #expect(try app.store.ledger.job(named: "pr-sweep") != nil)
    }

    @Test("/jobs reschedule moves the digest's next fire, says when it is, and starts no model turn")
    func rescheduleDigest() throws {
        let digest = DailyDigest.job(timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        var stored = digest
        stored.nextFireAt = JobScheduler.nextFire(for: digest.trigger, after: Date())
        stored.retryAttempt = 2
        let (app, id) = makeApp(with: [stored])

        app.sendMessage(#"/jobs reschedule "Daily digest" "0 9 * * *" UTC"#)

        let after = try #require(try app.store.ledger.job(named: "Daily digest"))
        let trigger = Trigger.schedule(.cron(CronSchedule(expression: "0 9 * * *", timeZone: "UTC")))
        #expect(after.trigger == trigger)
        #expect(after.action == .builtin(DailyDigest.name), "still the built-in")
        let next = try #require(after.nextFireAt)
        #expect(next != stored.nextFireAt)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(utc.component(.hour, from: next) == 9 && utc.component(.minute, from: next) == 0)
        #expect(next > Date() && next <= Date().addingTimeInterval(86_400))
        #expect(after.retryAttempt == 0, "a pending retry belonged to the old schedule")
        let said = output(app, id)
        #expect(said.contains("Rescheduled **Daily digest** to `0 9 * * *` (UTC) · next fire \(ScheduleJobArguments.formatFire(next, zone: "UTC"))."))
        #expect(app.conversations.first { $0.id == id }?.history.isEmpty == true, "no model request")
        #expect(app.conversations.first { $0.id == id }?.messages.contains { $0.role == .agent } == false)
    }

    @Test("an invalid cron is refused with a sentence and changes nothing")
    func rescheduleInvalidCron() throws {
        let j = job(trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))),
                    nextFireAt: Date().addingTimeInterval(3_600))
        let (app, id) = makeApp(with: [j])
        let before = try app.store.ledger.job(named: "pr-sweep")

        app.sendMessage("/jobs reschedule pr-sweep 0 25 * * *")

        #expect(try app.store.ledger.job(named: "pr-sweep") == before)
        #expect(output(app, id).contains("Cron expression rejected: 25 is out of range for hour."))
        #expect(output(app, id).contains("'pr-sweep' is unchanged."))
    }

    @Test("a misspelled zone is refused by name, not read as part of the job's name")
    func rescheduleMisspelledZone() throws {
        let j = job(trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))),
                    nextFireAt: Date().addingTimeInterval(3_600))
        let (app, id) = makeApp(with: [j])
        let before = try app.store.ledger.job(named: "pr-sweep")

        app.sendMessage("/jobs reschedule pr-sweep 0 9 * * * Europe/Pairs")

        #expect(try app.store.ledger.job(named: "pr-sweep") == before)
        #expect(output(app, id).contains("Unknown time zone 'Europe/Pairs'. 'pr-sweep' is unchanged."))
        #expect(!output(app, id).contains("No job named"))
    }

    @Test("a slash-less zone reschedules the job in that zone")
    func rescheduleSlashlessZone() throws {
        let j = job("nightly", trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))),
                    nextFireAt: Date().addingTimeInterval(3_600))
        let (app, id) = makeApp(with: [j])

        app.sendMessage("/jobs reschedule nightly 0 9 * * * CET")

        let after = try #require(try app.store.ledger.job(named: "nightly"))
        #expect(after.trigger == .schedule(.cron(CronSchedule(expression: "0 9 * * *", timeZone: "CET"))))
        #expect(!output(app, id).contains("No job named"))
    }

    @Test("a six-field cron is refused with a sentence, not folded into the job's name")
    func rescheduleSixFields() throws {
        let j = job("nightly", trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))),
                    nextFireAt: Date().addingTimeInterval(3_600))
        let (app, id) = makeApp(with: [j])
        let before = try app.store.ledger.job(named: "nightly")

        app.sendMessage("/jobs reschedule nightly 0 0 9 * * *")

        #expect(try app.store.ledger.job(named: "nightly") == before)
        #expect(output(app, id).contains("A cron needs exactly five fields"))
        #expect(output(app, id).contains("`0 0 9 * * *` has six. 'nightly' is unchanged."))
        #expect(!output(app, id).contains("No job named"))
        #expect(JobsCommand.sixFieldReading(name: "nightly", cron: "0 9 * * *") == nil, "one word: nothing to shift")
    }

    @Test("a cron that can never match pauses the job; one that can lifts that pause and only that one")
    func rescheduleUnmatchablePause() throws {
        let never = job("never", trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))),
                        nextFireAt: Date().addingTimeInterval(3_600))
        var stuck = job("stuck", trigger: .schedule(.cron(CronSchedule(expression: "0 0 30 2 *", timeZone: "UTC"))))
        stuck.pausedReason = JobScheduler.unmatchableReason
        var held = job("held", trigger: .schedule(.cron(CronSchedule(expression: "0 10 * * *", timeZone: "UTC"))))
        held.pausedReason = JobsCommand.pausedByUserReason
        let (app, _) = makeApp(with: [never, stuck, held])

        app.sendMessage("/jobs reschedule never 0 0 30 2 *")
        app.sendMessage("/jobs reschedule stuck 0 9 * * *")
        app.sendMessage("/jobs reschedule held 0 9 * * *")

        let a = try #require(try app.store.ledger.job(named: "never"))
        #expect(a.pausedReason == JobScheduler.unmatchableReason)
        #expect(a.nextFireAt == nil)
        let b = try #require(try app.store.ledger.job(named: "stuck"))
        #expect(b.pausedReason == nil, "the unmatchable pause is lifted by a cron that matches")
        #expect(b.nextFireAt != nil)
        let c = try #require(try app.store.ledger.job(named: "held"))
        #expect(c.pausedReason == JobsCommand.pausedByUserReason, "a pause of the user's stays")
    }

    @Test("a watch job is refused, and an unknown job is named")
    func rescheduleRefusals() throws {
        let watch = job("inbox", trigger: .fsEvent(FSWatch(path: "/tmp/w")))
        let (app, id) = makeApp(with: [watch])
        let before = try app.store.ledger.job(named: "inbox")

        app.sendMessage("/jobs reschedule inbox 0 9 * * *")
        app.sendMessage("/jobs reschedule nightly 0 9 * * *")

        #expect(try app.store.ledger.job(named: "inbox") == before)
        #expect(output(app, id).contains("'inbox' is a directory watch"))
        #expect(output(app, id).contains("No job named 'nightly'."))
        #expect(app.conversations.first { $0.id == id }?.history.isEmpty == true)
    }

    @Test("a malformed /jobs prints the usage line")
    func usageCommand() {
        let (app, id) = makeApp(with: [])

        app.sendMessage("/jobs ack")

        #expect(output(app, id).contains(JobsCommand.usageText))
    }

    @Test("/jobs is offered in the slash-command palette")
    func inPalette() {
        #expect(SlashCommandItem.allCommands.map(\.command).contains("/jobs"))
    }
}
