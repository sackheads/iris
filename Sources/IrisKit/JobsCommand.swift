import Foundation

/// `/jobs` (#187 §9): the deterministic view of the agency ledger. It works in every
/// conversation, pinned or not, and never wakes a model turn — a person who wants to know what
/// their jobs are doing should not have to pay for inference to find out, and a person looking at
/// a failed run needs a way to clear it that cannot itself fail.
///
/// Parsing and rendering live here, apart from `AppState`, because they are the whole surface:
/// what the table says, how a run id is matched, and what an unacknowledged failure reads like are
/// all decidable from their inputs. `AppState.handleJobsCommand` is then only the ledger calls
/// between them.
enum JobsCommand: Equatable {
    case list
    case ack(runId: String)
    case pause(name: String)
    case resume(name: String)
    case run(name: String)
    case delete(name: String)
    /// Turns a job's `enabled` flag on or off (#590). Separate from a pause: a pause is a reason
    /// the table shows and `resume` clears; a disabled job is simply off until enabled.
    case enable(name: String)
    case disable(name: String)
    /// A new cron for a scheduled or polled job; `timeZone` nil keeps the job's own.
    case reschedule(name: String, cron: String, timeZone: String?)
    /// `setting` nil asks whether the job's URL trigger is on; true turns it on (minting a new
    /// link), false turns it off (D6 decision 9).
    case url(name: String, setting: Bool?)
    /// #812: adds or removes one outbound tool from the job's exemptions. Typed by the person:
    /// a slash command is read only from the composer (`ChatView` → `AppState.sendMessage`).
    case exempt(name: String, tool: String)
    case unexempt(name: String, tool: String)
    /// #1683: one in-place narrowing of a job's grant (I-313 (c)). Typed by the person, like `exempt`: no tool and no
    /// model path reaches a slash command.
    case narrow(name: String, move: JobGrant.Narrowing)
    /// A `/jobs narrow` line that isn't one of the three narrowings: refused, never guessed at. `name` when one reads.
    case narrowRefused(name: String?)
    /// A `/jobs narrow` line with no move in it that reads: said so, with the forms, never taken for a widening.
    case narrowUnread
    case usage

    static let usageText = "Usage: /jobs · /jobs ack <run id> · /jobs pause <name> · "
        + "/jobs resume <name> · /jobs enable <name> · /jobs disable <name> · /jobs run <name> · /jobs delete <name> · "
        + "/jobs reschedule <name> <cron> [timezone] · /jobs url <name> [on|off] · "
        + "/jobs exempt <name> <tool> · /jobs unexempt <name> <tool> · "
        + "/jobs narrow <name> unmount|readonly <path> · /jobs narrow <name> network off"

    /// What `/jobs enable` answers (#590). Enabling does not lift a pause: that is `/jobs resume`'s.
    static func enabledText(_ job: Job, now: Date) -> String {
        if let reason = job.pausedReason {
            return "Enabled **\(job.name)**, but it is still paused (\(reason)): `/jobs resume \(job.name)` lets it fire."
        }
        return "Enabled **\(job.name)** · next \(nextText(for: job, now: now))."
    }

    /// What `/jobs disable` answers (#590). A run already going is the runner's, not the flag's.
    static func disabledText(_ job: Job) -> String {
        "Disabled **\(job.name)**: it will not fire on its schedule, a watch, a link or `/jobs run` until "
            + "`/jobs enable \(job.name)`. A run already in progress is not stopped."
    }

    /// What `/jobs pause` writes, and what `/jobs` then prints in the Next column. Spelled once so
    /// the command that clears it and the table that shows it cannot drift.
    static let pausedByUserReason = "paused by user"

    /// The shortest run-id prefix `/jobs ack` will consider. Eight characters is what an event
    /// card prints (`EventCard.historyLine`), so it is the shortest id a person can actually have
    /// been shown; anything shorter is a typo, and matching it would risk acknowledging a failure
    /// nobody has read.
    static let minimumRunIdPrefix = 8

    // MARK: Parsing

    /// `/jobs`, `/jobs ack <run id>`, `/jobs pause|resume|enable|disable|run|delete <name>`; anything else is
    /// `.usage`. A run id is exactly one token — a second word means the user meant something the
    /// command cannot do, and acting on the first token alone would be a guess. A job name, by
    /// contrast, is the rest of the line: names come from `schedule_job` and may contain spaces.
    static func parse(_ text: String) -> JobsCommand {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == "/jobs" || trimmed.hasPrefix("/jobs ") else { return .usage }
        let args = trimmed.dropFirst("/jobs".count).trimmingCharacters(in: .whitespacesAndNewlines)
        if args.isEmpty { return .list }

        if args == "ack" || args.hasPrefix("ack ") {
            let rest = args.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = rest.split(whereSeparator: \.isWhitespace)
            guard tokens.count == 1 else { return .usage }
            return .ack(runId: String(tokens[0]))
        }
        if args == "reschedule" || args.hasPrefix("reschedule ") {
            return parseReschedule(String(args.dropFirst("reschedule".count)))
        }
        if args == "url" || args.hasPrefix("url ") {
            return parseURL(String(args.dropFirst("url".count)))
        }
        if args == "narrow" || args.hasPrefix("narrow ") {
            return parseNarrow(String(args.dropFirst("narrow".count)))
        }
        for (verb, adding) in [("exempt", true), ("unexempt", false)] where args == verb || args.hasPrefix(verb + " ") {
            // The tool is the last word (tool names have no spaces); the name is the rest.
            var tokens = quotedTokens(String(args.dropFirst(verb.count)))
            guard tokens.count >= 2, let tool = tokens.popLast() else { return .usage }
            let name = tokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return .usage }
            return adding ? .exempt(name: name, tool: tool) : .unexempt(name: name, tool: tool)
        }
        for (verb, form) in named {
            guard args == verb || args.hasPrefix(verb + " ") else { continue }
            let rest = args.dropFirst(verb.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? .usage : form(rest)
        }
        return .usage
    }

    /// `<name> unmount|readonly <path>` or `<name> network off`. The move is read from the left: the first `unmount`,
    /// `readonly` (`read-only`) or `network` after the name splits the line, so the name is whatever comes before it and
    /// the path is everything after it, spaces included, as `/jobs` prints it unquoted (the minder's review). Quoting
    /// still works, and a name holding one of those words is quoted. A line with none of them is refused as a widening
    /// when it reads as `<name> <verb> <word>`, and otherwise `.narrowUnread`, never guessed at.
    static func parseNarrow(_ rest: String) -> JobsCommand {
        let tokens = quotedTokens(rest)
        if let at = tokens.indices.dropFirst().first(where: { ["unmount", "readonly", "read-only", "network"].contains(tokens[$0].lowercased()) }) {
            let name = tokens[..<at].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let argument = tokens[(at + 1)...].joined(separator: " ")
            guard !name.isEmpty, !argument.isEmpty else { return .narrowUnread }
            switch tokens[at].lowercased() {
            case "network": return argument.lowercased() == "off" ? .narrow(name: name, move: .networkOff) : .narrowRefused(name: name)
            case "unmount": return .narrow(name: name, move: .unmount(argument))
            default: return .narrow(name: name, move: .readOnly(argument))
            }
        }
        guard tokens.count >= 3 else { return .narrowUnread }
        let name = tokens.dropLast(2).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? .narrowUnread : .narrowRefused(name: name)
    }

    static let narrowUnreadText = "Couldn't read that as a narrowing. Write `/jobs narrow <name> unmount <path>`, "
        + "`/jobs narrow <name> readonly <path>` or `/jobs narrow <name> network off`, with the path as `/jobs` prints it; "
        + "quote a name that has a space or one of those words in it."

    /// `<name> <cron> [timezone]`. Unlike the other verbs the name cannot simply be the rest of the
    /// line, so the line is read from the right: an optional IANA zone, then the cron — one quoted
    /// token or the last five words — and whatever is left is the name, quoted or not. So
    /// `"Daily digest" "0 9 * * *"` and `Daily digest 0 9 * * * Europe/Paris` both read. Straight
    /// and curly quotes both count: the composer may turn one into the other. Too few words to
    /// hold a name and five cron fields is `.usage`; a cron that has five fields but is wrong is
    /// for the handler to refuse, in a sentence naming the field.
    static func parseReschedule(_ rest: String) -> JobsCommand {
        var tokens = quotedTokens(rest)
        var zone: String?
        // Any real zone is taken, slash or not (`CET`, `GMT+2`, `Japan`). A token with a `/` that
        // is not a cron field (`*/15`, `0-30/5`) is taken too even when it is not a real zone —
        // `Europe/Pairs`, `europe/paris` — so the handler can refuse it by name instead of folding
        // it into the cron and the job name. A cron field is never a zone.
        if let last = tokens.last, !isCronFieldLike(last),
           last.contains("/") || TimeZone(identifier: last) != nil {
            zone = last
            tokens.removeLast()
        }
        let cron: String
        if let last = tokens.last, last.contains(where: \.isWhitespace) {
            cron = last
            tokens.removeLast()
        } else {
            guard tokens.count >= 6 else { return .usage }
            cron = tokens.suffix(5).joined(separator: " ")
            tokens.removeLast(5)
        }
        let name = tokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .usage }
        return .reschedule(name: name, cron: cron, timeZone: zone)
    }

    /// The other reading of a `/jobs reschedule` line whose job was not found: a six-field cron
    /// read from the right leaves its first field on the end of the name (`nightly 0` for
    /// `nightly 0 0 9 * * *`). Returns the name without that field and the six fields, or nil when
    /// the name's last word is not a cron field. Pure; the handler asks whether that job exists.
    static func sixFieldReading(name: String, cron: String) -> (name: String, cron: String)? {
        var words = name.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2, let last = words.last, isCronFieldLike(last) else { return nil }
        words.removeLast()
        return (words.joined(separator: " "), last + " " + cron)
    }

    /// What `/jobs reschedule` says to a cron of six fields.
    static func sixFieldRefusal(name: String, cron: String) -> String {
        "A cron needs exactly five fields (minute hour day-of-month month day-of-week); `\(cron)` has six. '\(name)' is unchanged."
    }

    /// Whether `token` is made only of what a numeric cron field is made of. A zone always has
    /// letters in it, so this tells `*/15` from `Europe/Paris` without knowing either.
    static func isCronFieldLike(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { "0123456789*/,-?".contains($0) }
    }

    /// Whitespace-separated words, with a quoted run — `"…"` or `“…”` — kept as one word.
    static func quotedTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuote = false
        var quoted = false
        for ch in text {
            if ch == "\"" || ch == "\u{201C}" || ch == "\u{201D}" {
                inQuote.toggle()
                quoted = true
            } else if ch.isWhitespace && !inQuote {
                if !current.isEmpty || quoted { tokens.append(current) }
                current = ""
                quoted = false
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty || quoted { tokens.append(current) }
        return tokens.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The trigger `/jobs reschedule` would store, or the sentence saying why not. Pure. A watch
    /// has no cadence to move; an interval job becomes a cron job; a polled job keeps its gate.
    /// With no zone given, a cron job keeps its own and anything else takes `defaultTimeZone`.
    static func rescheduledTrigger(for job: Job, cron: String, timeZone: String?,
                                   defaultTimeZone: String) -> Result<Trigger, ToolMessage> {
        let existing: Schedule
        switch job.trigger {
        case .fsEvent:
            return .failure("'\(job.name)' is a directory watch, which runs when its folder changes rather than on a schedule; there is nothing to reschedule.")
        case .schedule(let schedule): existing = schedule
        case .poll(let spec): existing = spec.schedule
        }
        if case .failure(let error) = CronSchedule.parse(cron) {
            return .failure("Cron expression rejected: \(ScheduleJobArguments.cronMessage(error)) '\(job.name)' is unchanged.")
        }
        if let timeZone, TimeZone(identifier: timeZone) == nil {
            return .failure("Unknown time zone '\(timeZone)'. '\(job.name)' is unchanged.")
        }
        let zone: String
        if let timeZone { zone = timeZone }
        else if case .cron(let old) = existing { zone = old.timeZone }
        else { zone = defaultTimeZone }
        let schedule = Schedule.cron(CronSchedule(expression: cron, timeZone: zone))
        if case .poll(var spec) = job.trigger {
            spec.schedule = schedule
            return .success(.poll(spec))
        }
        return .success(.schedule(schedule))
    }

    /// What `/jobs reschedule` answers once the job is stored.
    static func rescheduledText(_ job: Job) -> String {
        let schedule: Schedule?
        switch job.trigger {
        case .schedule(let s): schedule = s
        case .poll(let spec): schedule = spec.schedule
        case .fsEvent: schedule = nil
        }
        guard case .cron(let cron)? = schedule else { return "Rescheduled **\(job.name)**." }
        var text = "Rescheduled **\(job.name)** to `\(cron.expression)` (\(cron.timeZone))"
        if let next = job.nextFireAt {
            text += " · next fire \(ScheduleJobArguments.formatFire(next, zone: cron.timeZone))."
        } else {
            text += "."
        }
        if let reason = job.pausedReason {
            text += " It is paused (\(reason)); `/jobs resume \(job.name)` starts it on the new schedule."
        }
        return text
    }

    // MARK: /jobs url

    /// `<name> [on|off]`, read from the right (D6 decision 9): the last word is `on` or `off`, and
    /// the rest of the line is the name, quoted or not. A name of one word that is itself `on` or
    /// `off` is a name, since there is nothing left of the line to be one. So `/jobs url "turn on"`
    /// asks about a job called "turn on".
    static func parseURL(_ rest: String) -> JobsCommand {
        var tokens = quotedTokens(rest)
        var setting: Bool?
        if tokens.count >= 2, let last = tokens.last?.lowercased(), last == "on" || last == "off" {
            setting = last == "on"
            tokens.removeLast()
        }
        let name = tokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .usage }
        return .url(name: name, setting: setting)
    }

    static func urlStatusText(_ job: Job) -> String {
        job.urlTrigger
            ? "The URL trigger for **\(job.name)** is on. Its link was shown once, when it was turned on, and is not saved anywhere; `/jobs url \(job.name) on` makes a new one and retires the old."
            : "The URL trigger for **\(job.name)** is off. `/jobs url \(job.name) on` turns it on and shows its link."
    }

    /// The line the conversation keeps (plan note 17): it never holds the link, because every
    /// message is persisted in plain text in `conversations.sqlite`, where an approved host
    /// `run_command` could read it.
    static func urlOnText(_ job: Job) -> String {
        "URL trigger on for **\(job.name)**: the link was shown once and is not saved. `/jobs url \(job.name) on` makes a new one."
    }

    /// What the transient sheet says around the link. Plain words, no markdown: the sheet shows
    /// it with `Text(String)`, which is verbatim, and a job name is not markdown either.
    static func urlSheetText(_ jobName: String) -> String {
        "Opening this link fires \(jobName) now, as /jobs run would, at most \(RunJobURL.maxFiresPerHour) times an hour. "
            + "Iris keeps only a hash of it: copy it now, because it cannot be shown again. Turning the trigger on again "
            + "replaces it, /jobs url \(jobName) off retires it, and changing the job's prompt, profile or policy, or a "
            + "model lifting your pause, turns it off."
    }

    static func urlOffText(_ job: Job) -> String {
        "The URL trigger for **\(job.name)** is off. Any link made for it no longer works."
    }

    /// What `/jobs url … on|off` says when the ledger write fails. Fixed words only: the error
    /// itself can be a raw SQLite message, which says nothing the owner can act on.
    static func urlChangeFailedText(_ job: Job) -> String {
        "Could not change the URL trigger for **\(job.name)**: the jobs table could not be written. Nothing changed."
    }

    /// The forms that take a job name. A table rather than four near-identical branches, since the
    /// only thing that differs between them is which case the name goes into.
    private static let named: [(String, @Sendable (String) -> JobsCommand)] = [
        ("pause", { .pause(name: $0) }),
        ("resume", { .resume(name: $0) }),
        ("enable", { .enable(name: $0) }),
        ("disable", { .disable(name: $0) }),
        ("run", { .run(name: $0) }),
        ("delete", { .delete(name: $0) }),
    ]

    // MARK: Run-id matching

    /// What `/jobs ack <id>` and `get_job_run` found for what the caller typed.
    enum RunMatch: Equatable {
        case none
        /// More than one run's id starts with the query — refusing beats acknowledging whichever
        /// one happened to be first.
        case ambiguous
        case found(UUID)
    }

    /// A run id as it is compared: lower-cased with the hyphens taken out, so an id copied from a
    /// card (`1a2b3c4d`), from a log (`1A2B3C4D-0000-…`) and from a paste that lost its hyphens
    /// (`1a2b3c4d0000`) are all the same id. The prefix length is counted in these characters.
    static func normalizedRunId(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "-", with: "")
    }

    /// Matches a full UUID or a unique prefix of at least `minimumRunIdPrefix` characters against
    /// candidates already in hand. A full id is matched exactly first, so an id that is also the
    /// prefix of another is never ambiguous.
    static func matchRun(_ query: String, in runs: [JobRun]) -> RunMatch {
        let needle = normalizedRunId(query)
        guard !needle.isEmpty else { return .none }
        if let exact = runs.first(where: { normalizedRunId($0.id.uuidString) == needle }) {
            return .found(exact.id)
        }
        guard needle.count >= minimumRunIdPrefix else { return .none }
        let hits = runs.filter { normalizedRunId($0.id.uuidString).hasPrefix(needle) }
        if hits.isEmpty { return .none }
        return hits.count == 1 ? .found(hits[0].id) : .ambiguous
    }

    /// The one resolver `/jobs ack` and `get_job_run` share — the only part of this type that
    /// touches the database, kept here so the two surfaces cannot drift on what an id means.
    ///
    /// A full UUID is a primary-key read: no window, no scan, so a run stays reachable by its own
    /// id forever. A prefix is a prefix query (`runs(idPrefix:)`) rather than a filter over the
    /// most recent N runs, because the run a person most needs to acknowledge — an unacknowledged
    /// failure, exempt from retention — is precisely the one that can have aged out of any window.
    static func resolveRun(_ query: String, in ledger: JobLedger) throws -> RunMatch {
        let needle = normalizedRunId(query)
        guard !needle.isEmpty else { return .none }
        if let id = UUID(uuidString: query.trimmingCharacters(in: .whitespaces)),
           try ledger.run(id: id) != nil {
            return .found(id)
        }
        guard needle.count >= minimumRunIdPrefix else { return .none }
        return matchRun(query, in: try ledger.runs(idPrefix: query))
    }

    // MARK: Rendering

    /// The whole `/jobs` listing: a table of jobs, then one line per unacknowledged failure, then
    /// the count of job rows the ledger could not read. `lastRuns` is each job's newest run, keyed
    /// by job id. `now` is a parameter rather than `Date()` so the relative next-fire text is
    /// testable.
    ///
    /// `usage` is what the job has spent and how hard it has been running, against the numbers
    /// admission decides on (§0.1). A listing whose ledger reads failed passes `.empty` and still
    /// prints the table, with a dash where a figure would be — inventing a zero there would read as
    /// "this job has spent nothing today", which is a different and wrong claim. Required rather
    /// than defaulted for exactly that reason: a caller that forgot the figures would render a
    /// table of dashes and claim the ledger could not be read.
    ///
    /// `lastBursts` and `absorbed` are the watch figures (#187 deliverable 4, spec §6): the newest
    /// `watchSummary` per job from the ledger, and what each watch has absorbed since launch from
    /// the coordinator's memory. `absorbed == nil` means there is no live coordinator in this
    /// process — `iris --run-job` — and the line says `—` rather than a zero it cannot vouch for.
    static func render(jobs: [Job], lastRuns: [UUID: JobRun], usage: UsageSnapshot,
                       unacknowledged: [JobRun], unreadableJobs: Int, now: Date,
                       lastBursts: [UUID: WatchSummary] = [:],
                       absorbed: [UUID: AbsorbedCounts]? = nil,
                       lastPosted: [UUID: Date] = [:]) -> String {
        var blocks: [String] = []

        if jobs.isEmpty {
            blocks.append("No jobs.")
        } else {
            var rows = ["| Job | Trigger | Policy | Next | Last | Weighted tokens today | Runs/h |",
                        "| --- | --- | --- | --- | --- | --- | --- |"]
            for job in jobs {
                let last = lastRuns[job.id]?.statusText ?? "never"
                let figures = usage.perJob[job.id]
                rows.append("| \(cell(job.name)) | \(cell(job.trigger.summary)) | "
                            + "\(cell(policySummary(for: job))) | "
                            + "\(cell(nextText(for: job, now: now))) | \(cell(last)) | "
                            + "\(figures.map(tokensCell) ?? missingFigure) | "
                            + "\(figures.map(runsCell) ?? missingFigure) |")
            }
            // One line per watch, directly beneath the table and in its order: a markdown table
            // row cannot carry a second line, and the figures are too long for a column. The grant
            // paragraphs (spec §5) follow, one per granted job, in the jobs' own order.
            let watchLines = jobs.compactMap { job -> String? in
                guard case .fsEvent = job.trigger else { return nil }
                return watchLine(job: job, lastBurst: lastBursts[job.id],
                                 absorbed: absorbed?[job.id], hasCoordinator: absorbed != nil)
            }
            // #330: a script job posts only on a change, so it says when it last ran and when it
            // last posted separately; a quiet one doesn't look dead.
            let scriptLines = jobs.compactMap { job -> String? in
                guard let spec = job.action.scriptSpec else { return nil }
                let ran = lastRuns[job.id].map { $0.statusText } ?? "never"
                let posted = lastPosted[job.id].map { relativeText($0, now: now) } ?? "never"
                return "**\(cell(job.name))** is a script job (no model turn, network \(spec.network ? "on" : "off")): last ran \(ran), last posted \(posted)."
            }
            let extraLines = watchLines + scriptLines + jobs.compactMap(grantLine(job:))
            // One paragraph per line: the block is markdown, where a single newline is a space,
            // so two lines joined by one would read as a single sentence.
            for line in extraLines {
                rows.append("")
                rows.append(line)
            }
            if let global = usage.global {
                rows.append("")
                rows.append("Weighted tokens today, all jobs: \(budgetText(used: global.weightedTokensToday, budget: global.dailyBudget))")
            }
            blocks.append(rows.joined(separator: "\n"))
        }

        if !unacknowledged.isEmpty {
            // Blank line between entries, same as the watch and grant lines above (#294):
            // the block is markdown, where a single newline renders as a space, so joining
            // with "\n" ran every failure line into one paragraph.
            blocks.append(unacknowledged.map(failureLine).joined(separator: "\n\n"))
        }
        // Said out loud rather than swallowed: a job silently missing from the table is the one
        // case where the listing is actively misleading about what is scheduled.
        if unreadableJobs > 0 {
            blocks.append("\(unreadableJobs) unreadable job row(s)")
        }
        return blocks.joined(separator: "\n\n")
    }

    /// What one job has spent today and how hard it has been running, beside the numbers it is
    /// judged against (§0.1). The figures come from the ledger sums admission itself decides on
    /// (`JobLedger.usage`) and the limits from `JobLimits.resolve`, so what a person reads in the
    /// table is the same arithmetic that would pause the job — not a second, drifting accounting.
    struct JobFigures: Equatable, Sendable {
        let weightedTokensToday: Int
        let runsLastHour: Int
        let limits: JobLimits
    }

    /// The whole unattended system's weighted tokens spent for the local day, against the one ceiling no job
    /// can raise for itself.
    struct GlobalUsage: Equatable, Sendable {
        let weightedTokensToday: Int
        let dailyBudget: Int
    }

    /// Every figure one listing needs. Absent entries are the point: a ledger read that failed is
    /// reported as a dash rather than as a zero.
    struct UsageSnapshot: Equatable, Sendable {
        var perJob: [UUID: JobFigures] = [:]
        var global: GlobalUsage?
        static let empty = UsageSnapshot()
    }

    /// The figures for a listing, read through the same two ledger seams admission uses. Each read
    /// is allowed to fail on its own: one unreadable job costs that job its two columns, not the
    /// table, and a global sum that will not read costs the footer.
    static func usageSnapshot(jobs: [Job], ledger: JobLedger, config: ConfigManager,
                              now: Date, calendar: Calendar = .current) -> UsageSnapshot {
        var snapshot = UsageSnapshot()
        for job in jobs {
            guard let usage = try? ledger.usage(jobId: job.id, now: now, calendar: calendar) else { continue }
            snapshot.perJob[job.id] = JobFigures(weightedTokensToday: usage.weightedTokensToday,
                                                 runsLastHour: usage.runsLastHour,
                                                 limits: JobLimits.resolve(job: job, config: config))
        }
        // `globalDailyTokens` is deliberately not overridable per job, so the first job's
        // resolution answers for all of them; with no jobs at all there is no table to foot.
        let globalBudget = jobs.first.map { JobLimits.resolve(job: $0, config: config).globalDailyTokens }
        if let globalBudget, let total = try? ledger.weightedTokensToday(jobId: nil, calendar: calendar, now: now) {
            snapshot.global = GlobalUsage(weightedTokensToday: total, dailyBudget: globalBudget)
        }
        return snapshot
    }

    /// What this job does differently from every other job (§3), in the order a person asks about
    /// it: what it may touch, whether it may run beside itself, and what it does with occurrences
    /// it slept through. A job that departs from none of the defaults says `default` rather than
    /// repeating them in every row.
    ///
    /// The gate is deliberately not here. `Trigger.summary` already ends a polled job's cell with
    /// `(url gate)`, and in the widest table Iris prints the one word worth cutting is the one
    /// printed twice on the same row; `list_jobs` carries `gateKind` as a field of its own,
    /// because it has no trigger column to read it out of.
    static func policySummary(for job: Job) -> String {
        var parts: [String] = []
        if job.profile == .mutating { parts.append("mutating") }
        if job.effectiveGrant != nil { parts.append("grant") }
        if job.policy.overlap == .queue { parts.append("overlap queue") }
        if let timeout = job.policy.runTimeoutOverride { parts.append("timeout \(JobPolicy.durationText(timeout))") }
        // #283 review: the column shows what a job's policy does differently from the defaults, and
        // a removed breaker is the most different thing in it — `0` is the one value that takes the
        // bound off a self-write loop entirely, so it must not read as `default`.
        if let runs = job.policy.maxRunsPerHour {
            parts.append(runs == 0 ? "no breaker" : "breaker \(runs)/h")
        }
        // #812: named, since each one lets the job send without asking after untrusted content.
        if !job.policy.outboundExemptions.isEmpty {
            parts.append("exempt: " + job.policy.outboundExemptions.joined(separator: ", "))
        }
        switch job.policy.catchUp {
        case .coalesce: break
        case .skip: parts.append("catch-up skip")
        case .replay(let cap): parts.append("catch-up replay \(cap)")
        }
        // A watch's own knobs (spec §6): the quiet window when it is not the default, and how
        // many globs it ignores — the count, since the globs themselves are too long for a cell.
        if case .fsEvent(let watch) = job.trigger {
            if watch.quietWindowSeconds != FSWatch.defaultQuietWindowSeconds {
                parts.append("quiet \(watch.quietWindowSeconds) s")
            }
            if !watch.ignore.isEmpty { parts.append("\(watch.ignore.count) ignore") }
        }
        return parts.isEmpty ? "default" : parts.joined(separator: " · ")
    }

    /// The watch line beneath the table (spec §6), two halves from two sources:
    /// `` `notes` — last burst: 12 changes · 3 noise · 1 own writes (cut at 30 s) · absorbed since
    /// launch: 41 noise · 7 own writes · 3 while paused ``. The first half is the ledger's newest
    /// summary for the job and survives a relaunch; the second is the coordinator's memory and
    /// starts again at zero. The job is at hand here, so the ceiling is printed as the number the
    /// window makes it — the card, which has no window, says `(cut at the ceiling)` instead.
    ///
    /// `hasCoordinator == false` prints `—` for the second half: with no coordinator in the
    /// process (the `--run-job` process) a zero would claim the watch absorbed nothing, which is
    /// not known. With one, a watch it has no entry for has absorbed nothing, and says so.
    static func watchLine(job: Job, lastBurst: WatchSummary?, absorbed: AbsorbedCounts?,
                          hasCoordinator: Bool) -> String {
        let ceiling: Int?
        if case .fsEvent(let watch) = job.trigger { ceiling = watch.ceilingSeconds } else { ceiling = nil }
        let burst = lastBurst?.figuresText(ceilingSeconds: ceiling) ?? "nothing fired yet"
        let since: String
        if hasCoordinator {
            let counts = absorbed ?? AbsorbedCounts()
            since = "\(counts.noise) noise · \(counts.ownWrites) own writes · \(counts.whilePaused) while paused"
        } else {
            since = missingFigure
        }
        return "`\(job.name)` — last burst: \(burst) · absorbed since launch: \(since)"
    }

    /// The grant paragraph beneath the table (spec §5): what a granted job may touch, in the words
    /// the result sentence used when it was created, so the two never disagree. A read-only row's
    /// grant is inert (L1) and gets no line.
    static func grantLine(job: Job) -> String? {
        guard let grant = job.effectiveGrant else { return nil }
        return "`\(job.name)` — \(grant.describe(hostNote: true))"
    }

    /// What a column says when the figure behind it could not be read.
    static let missingFigure = "—"

    private static func tokensCell(_ figures: JobFigures) -> String {
        budgetText(used: figures.weightedTokensToday, budget: figures.limits.dailyTokens)
    }

    private static func runsCell(_ figures: JobFigures) -> String {
        figures.limits.maxRunsPerHour > 0
            ? "\(figures.runsLastHour) / \(figures.limits.maxRunsPerHour)"
            : "\(figures.runsLastHour) / unlimited"
    }

    /// `620k / 1M (62%)`. A zero budget is not a ceiling of nothing — it is how a hand-written
    /// policy says "unbounded" (§0.1) — so it prints the word rather than a percentage of zero.
    static func budgetText(used: Int, budget: Int) -> String {
        guard budget > 0 else { return "\(compactTokens(used)) / unlimited" }
        let pct = Int((Double(used) / Double(budget) * 100).rounded())
        return "\(compactTokens(used)) / \(compactTokens(budget)) (\(pct)%)"
    }

    /// Token counts as a person reads them in a table: `620k`, `1M`, `1.2M`. Exact figures are
    /// what `get_job_run` and `list_jobs` are for; a column that has to fit beside four others is
    /// for noticing that a job is at 90% of its day.
    static func compactTokens(_ value: Int) -> String {
        let n = max(0, value)
        if n < 1_000 { return "\(n)" }
        if n < 999_500 { return "\(Int((Double(n) / 1_000).rounded()))k" }
        let millions = (Double(n) / 1_000_000 * 10).rounded() / 10
        return millions == millions.rounded()
            ? "\(Int(millions))M"
            : String(format: "%.1fM", millions)
    }

    /// `⚠️ pr-sweep · failed · 1a2b3c4d · could not reach the API` — the run's own account of
    /// itself, named by the same eight characters `/jobs ack` takes back.
    static func failureLine(_ run: JobRun) -> String {
        let shortId = run.id.uuidString.lowercased().prefix(8)
        var line = "⚠️ \(run.jobName) · \(run.statusText) · \(shortId)"
        if let detail = run.detailText { line += " · \(flatten(detail))" }
        return line
    }

    /// When this job fires next, as a person reads it. A paused job says why instead; a watch has
    /// no cadence to report. A job part-way up the retry ladder says so beside its next fire (§9),
    /// because "in 1 m" on a five-minute job is otherwise unexplained.
    static func nextText(for job: Job, now: Date) -> String {
        if let reason = job.pausedReason { return "paused: \(reason)" }
        if !job.enabled { return "disabled" }
        var text = "—"
        if case .fsEvent = job.trigger {
            text = "—"
        } else if let next = job.nextFireAt {
            text = relative(from: now, to: next)
        }
        guard job.retryAttempt > 0 else { return text }
        return "\(text) · retry \(job.retryAttempt)/\(JobRunner.backoff.count)"
    }

    /// One unit, rounded down: "in 3 m" is read as "not for a few minutes", and a fire that is
    /// already overdue (the scheduler is between ticks, or the app was asleep) is "due" rather than
    /// a negative interval.
    /// How long ago `date` was, for a past moment (#330's "last posted").
    static func relativeText(_ date: Date, now: Date) -> String {
        let delta = now.timeIntervalSince(date)
        if delta < 60 { return "just now" }
        if delta < 3_600 { return "\(Int(delta / 60)) m ago" }
        if delta < 86_400 { return "\(Int(delta / 3_600)) h ago" }
        return "\(Int(delta / 86_400)) d ago"
    }

    private static func relative(from now: Date, to date: Date) -> String {
        let delta = date.timeIntervalSince(now)
        if delta <= 0 { return "due" }
        if delta < 60 { return "in \(Int(delta)) s" }
        if delta < 3_600 { return "in \(Int(delta / 60)) m" }
        if delta < 86_400 { return "in \(Int(delta / 3_600)) h" }
        return "in \(Int(delta / 86_400)) d"
    }

    /// A table cell: job names, trigger paths and pause reasons are not written by the harness, and
    /// an unescaped `|` in any of them would open a column of its own.
    private static func cell(_ text: String) -> String {
        flatten(text).replacingOccurrences(of: "|", with: "\\|")
    }

    private static func flatten(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
