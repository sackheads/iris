import Foundation

/// A conversation's `/loop` (#190): its own prompt re-run on a cadence, in the same visible
/// conversation, on `/goal`'s reprompt machinery. Not a job: no `Job` row, no scheduler
/// (`docs/specs/2026-10-19-loop.md`). Attended unless marked `unattended` (#1425), and even then the person's
/// own typed turns are.
struct ConversationLoop: Codable, Equatable, Sendable {
    /// This loop's own id: a tick scheduled for one loop never fires into a later one.
    var id: UUID
    /// What each tick asks, in the person's own words.
    var prompt: String
    var intervalSeconds: Double
    /// Ticks still to run before the loop stops; `cap` is what `/loop` started it with.
    var ticksLeft: Int
    var cap: Int
    /// Paused loops schedule nothing. Every loop comes back paused after a relaunch; one marked `resumeOnLaunch` is
    /// then resumed by the app's launch (`AppState.resumeLoopsAfterLaunch`, #1424).
    var paused: Bool
    /// Self-paced (#190 PR 2): the model sets each next delay with `schedule_next_tick`;
    /// `intervalSeconds` is then the first tick's delay only.
    var selfPaced: Bool
    /// A one-shot wait the model set with `set_alarm` (#1022): one tick, `prompt` is its note,
    /// `intervalSeconds` its delay. Not a loop the person started.
    var isAlarm: Bool
    /// #1425 (Brian, 11-27): every turn in this conversation that the person didn't type (a tick, an alarm, a peer's
    /// message, an event) runs unattended: it never shows an approval dialog, and a call that needs one isn't run
    /// (`UnattendedLoop`). The person's own typed turns stay attended.
    var unattended: Bool
    /// #1425 B (Brian, 11-27: "make the spend cap configurable or overridable. it will be spiky from time to time"):
    /// the weighted tokens a day (as a job budget counts them) past which the loop warns once in the Inbox. A warning
    /// only: it never pauses or ends the loop. Set by the person's `/loop cap` or his answer to that item, never a turn.
    var dailyCap: Int
    /// What this loop's ticks spent on `spentDay` (a local midnight), in the same weighted tokens.
    var spentToday: Int
    var spentDay: Date?
    /// The local day this loop has already warned on: one item a day, until a raise lets the new cap warn again.
    var warnedDay: Date?

    /// The planner's provisional default (#1425 B): 50 ticks, the default tick cap, at about 48k cold tokens each.
    /// Retuned from #1439's log once a pilot has ticks.
    static let defaultDailyCap = 2_500_000

    /// #1424: after a relaunch this loop resumes by itself instead of coming back paused (#190's default), its first
    /// tick staggered, unless Iris quit uncleanly during its last turn (`LoopLaunchGuard`). Set only by the person.
    var resumeOnLaunch: Bool

    init(prompt: String, intervalSeconds: Double, cap: Int, paused: Bool = false, selfPaced: Bool = false, isAlarm: Bool = false,
         unattended: Bool = false, resumeOnLaunch: Bool = false) {
        self.id = UUID()
        self.unattended = unattended
        self.resumeOnLaunch = resumeOnLaunch
        self.selfPaced = selfPaced
        self.isAlarm = isAlarm
        self.prompt = prompt
        self.intervalSeconds = intervalSeconds
        self.ticksLeft = cap
        self.cap = cap
        self.paused = paused
        self.dailyCap = Self.defaultDailyCap
        self.spentToday = 0
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        prompt = try c.decode(String.self, forKey: .prompt)
        intervalSeconds = try c.decode(Double.self, forKey: .intervalSeconds)
        cap = try c.decodeIfPresent(Int.self, forKey: .cap) ?? ConfigManager.defaultLoopTickCap
        ticksLeft = try c.decodeIfPresent(Int.self, forKey: .ticksLeft) ?? cap
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? true
        selfPaced = try c.decodeIfPresent(Bool.self, forKey: .selfPaced) ?? false
        isAlarm = try c.decodeIfPresent(Bool.self, forKey: .isAlarm) ?? false
        unattended = try c.decodeIfPresent(Bool.self, forKey: .unattended) ?? false
        dailyCap = try c.decodeIfPresent(Int.self, forKey: .dailyCap) ?? Self.defaultDailyCap
        spentToday = try c.decodeIfPresent(Int.self, forKey: .spentToday) ?? 0
        spentDay = try c.decodeIfPresent(Date.self, forKey: .spentDay)
        warnedDay = try c.decodeIfPresent(Date.self, forKey: .warnedDay)
        resumeOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .resumeOnLaunch) ?? false
    }

    /// #1424: the k-th loop resumed at launch first ticks 1 min + 30 s × k in (none at launch, so a fleet's sessions
    /// don't all tick at once), never later than its own interval; a self-paced loop's is its default.
    func firstTickAfterLaunch(index: Int) -> Double {
        let interval = selfPaced ? Self.selfPacedDefault : intervalSeconds
        return min(Self.minimumInterval + 30 * Double(max(0, index)), interval)
    }

    /// "1.2M of 2.5M today", for the chip and `/loop`'s status.
    func spendLine(now: Date = Date(), calendar: Calendar = .current) -> String { spendLine(on: calendar.startOfDay(for: now)) }

    /// The same, for `day` (a local midnight): the chip passes `LocalDay.start`, so it repaints when the day turns (#1934).
    func spendLine(on day: Date) -> String {
        "\(Self.describe(tokens: spent(on: day))) of \(Self.describe(tokens: dailyCap)) today"
    }

    /// Today's spend: nothing yet when the last tick was on an earlier day.
    func spent(on day: Date) -> Int { spentDay == day ? spentToday : 0 }

    /// `2500000` as "2.5M", for the chip and the Inbox item.
    static func describe(tokens: Int) -> String {
        func short(_ value: Double, _ unit: String) -> String {
            let text = String(format: "%.1f", value)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + unit
        }
        if tokens >= 1_000_000 { return short(Double(tokens) / 1_000_000, "M") }
        if tokens >= 1_000 { return short(Double(tokens) / 1_000, "k") }
        return String(tokens)
    }

    /// `2.5M`, `800k` or `1200000` as a token count, or nil. Bounded, so no cap overflows when doubled.
    static func tokens(_ text: String) -> Int? {
        let text = text.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
        let (digits, scale): (Substring, Double) = text.hasSuffix("m") ? (text.dropLast(), 1_000_000)
            : text.hasSuffix("k") ? (text.dropLast(), 1_000) : (Substring(text), 1)
        guard let number = Double(digits), number.isFinite, number > 0 else { return nil }
        let value = number * scale
        guard value >= Double(minimumDailyCap), value <= Double(maximumDailyCap) else { return nil }
        return Int(value.rounded())
    }

    /// `/loop cap`'s bounds: below 10k a single tick warns, and past 10B nothing would.
    static let minimumDailyCap = 10_000
    static let maximumDailyCap = 10_000_000_000

    static func alarm(note: String, delaySeconds: Double) -> ConversationLoop {
        ConversationLoop(prompt: note, intervalSeconds: delaySeconds, cap: 1, isAlarm: true)
    }

    /// `set_alarm`'s bounds. The floor is under a loop's minute: an alarm stands in for a short
    /// `sleep`.
    static let alarmMinimum: Double = 15
    static let alarmMaximum: Double = 3600
    /// The longest note kept: it is stored with the loop and resent in the tick.
    static let alarmNoteLimit = 300

    /// Clamps an alarm's delay and says what was applied. A non-number is the shortest wait.
    static func clampedAlarmDelay(_ requested: Double) -> (seconds: Double, result: String) {
        let value = requested.isFinite ? requested.rounded() : alarmMinimum
        let applied = min(max(value, alarmMinimum), alarmMaximum)
        let set = "Alarm set for \(describe(seconds: applied))."
        guard requested.isFinite else { return (applied, "\(set) No usable delay was given, so the shortest was used.") }
        guard applied != value else { return (applied, set) }
        let asked = value < alarmMinimum ? "less than \(Int(alarmMinimum)) s" : "more than \(Int(alarmMaximum)) s"
        return (applied, "\(set) You asked for \(asked); the delay is \(Int(alarmMinimum)) to \(Int(alarmMaximum)) s, so it was clamped.")
    }

    /// The shortest and longest interval `/loop` accepts.
    static let minimumInterval: Double = 60
    static let maximumInterval: Double = 24 * 3600
    /// A self-paced loop's bounds for `schedule_next_tick`, and the delay when a turn ends with no
    /// call: the loop carries on rather than stopping, since a missed call is a lapse, not a
    /// request to end, and the tick cap still bounds it. The first tick comes at the minimum, so
    /// the model sets its own pace from the start.
    static let selfPacedMinimum: Double = 60
    static let selfPacedMaximum: Double = 3600
    static let selfPacedDefault: Double = 20 * 60

    /// `/loop`'s arguments: an interval (`30s`, `5m`, `2h`, `1d`) then the prompt, or the prompt
    /// alone for a self-paced loop.
    enum Parsed: Equatable {
        /// `ticks`: `--ticks N` (#1422), else the Loop tick limit setting.
        case start(intervalSeconds: Double, prompt: String, unattended: Bool = false, ticks: Int? = nil, resumeOnLaunch: Bool = false)
        case startSelfPaced(prompt: String, unattended: Bool = false, ticks: Int? = nil, resumeOnLaunch: Bool = false)
        /// #1422: `/loop ticks N` gives a running loop N more ticks from now.
        case setTicks(Int)
        case stop, pause, resume, status
        case setUnattended(Bool)
        /// #1424: `/loop resume-on-launch on|off`.
        case setResumeOnLaunch(Bool)
        /// #1425 B: `/loop cap 3M` sets the loop's daily spend cap.
        case setDailyCap(Int)
        case invalid(String)
    }

    static let usage = "Usage: `/loop <interval> <prompt>`, for example `/loop 10m check my open PRs`, or `/loop <prompt>` to let Iris pick each next tick. Put `--unattended` first to run its ticks without approval dialogs, `--ticks N` (1 to 10000) to set how many it runs, and `--resume` to have it resume by itself after Iris relaunches. Also `/loop stop`, `/loop pause`, `/loop resume`, `/loop unattended on|off`, `/loop resume-on-launch on|off`, `/loop ticks N` for N more ticks, `/loop cap 3M` for the spend a day past which it warns you, and `/loop` alone for its status."

    /// #1425: the word that starts a loop unattended (`/loop --unattended 10m check the board`).
    static let unattendedFlag = "--unattended"
    /// #1422: `/loop --ticks 2000 10m …` sets this loop's tick limit, instead of the setting's (planner: no unlimited).
    static let ticksFlag = "--ticks"
    /// #1424: the word that has a loop resume by itself after a relaunch (`/loop --resume 10m check the board`).
    static let resumeFlag = "--resume"

    /// A word meant as a number, right or wrong (`3M`, `-5`, `.5`), so `cap`/`ticks` before it is the command, not a prompt.
    static func looksLikeAmount(_ word: String) -> Bool {
        guard let first = word.first else { return false }
        return first.isNumber || ((first == "-" || first == "+" || first == ".") && word.dropFirst().first?.isNumber == true)
    }
    static let ticksUsage = "The tick limit is a whole number from 1 to 10000: `/loop --ticks 2000 10m check the board`, or `/loop ticks 500` for a running loop."
    static let maximumTicks = 10_000

    static func parse(_ arguments: String) -> Parsed {
        var trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "unattended on": return .setUnattended(true)
        case "unattended off": return .setUnattended(false)
        case "resume-on-launch on": return .setResumeOnLaunch(true)
        case "resume-on-launch off": return .setResumeOnLaunch(false)
        default: break
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        // `cap` alone, or `cap` then something that starts with a digit, is the command (an extra word after the amount is
        // refused); `cap` then a word is a prompt (`/loop cap the bottles first`).
        if words.first?.lowercased() == "cap", words.count == 1 || Self.looksLikeAmount(words[1]) {
            guard words.count == 2, let tokens = tokens(words[1]) else {
                return .invalid("The cap is the weighted tokens a day past which the loop warns you, from 10k to 10000M: for example `/loop cap 3M`. " + usage)
            }
            return .setDailyCap(tokens)
        }
        // `ticks N` is the command (alone, or `ticks` then something that starts with a digit; more words are refused);
        // `ticks` then a word is a prompt that starts with it (dev-3's #1474 review): `/loop ticks and fleas: check the traps`.
        if words.first?.lowercased() == "ticks", words.count == 1 || Self.looksLikeAmount(words[1]) {
            guard words.count == 2, let n = Int(words[1]), (1...maximumTicks).contains(n) else { return .invalid(ticksUsage) }
            return .setTicks(n)
        }
        // The flags, in either order, before the interval or prompt.
        var unattended = false, resumeOnLaunch = false
        var ticks: Int?
        while true {
            let lower = trimmed.lowercased()
            if !unattended, lower == unattendedFlag || lower.hasPrefix(unattendedFlag + " ") {
                unattended = true
                trimmed = String(trimmed.dropFirst(unattendedFlag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !resumeOnLaunch, lower == resumeFlag || lower.hasPrefix(resumeFlag + " ") {
                resumeOnLaunch = true
                trimmed = String(trimmed.dropFirst(resumeFlag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if ticks == nil, lower == ticksFlag || lower.hasPrefix(ticksFlag + " ") {
                let words = trimmed.split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
                guard words.count >= 2, let n = Int(words[1]), (1...maximumTicks).contains(n) else { return .invalid(ticksUsage) }
                ticks = n
                trimmed = words.count == 3 ? words[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            } else {
                break
            }
            guard !trimmed.isEmpty else { return .invalid("Say what the loop should do after its flags. " + usage) }
        }
        // A flag given twice, or one `/loop` doesn't know, isn't the start of a prompt.
        if trimmed.hasPrefix("--") { return .invalid("`\(trimmed.split(separator: " ").first ?? "")` isn't a `/loop` flag here: it takes `--unattended`, `--resume` and `--ticks N`, once each. " + usage) }
        // `Stop.` and `stop!` are the command with punctuation (#684 review).
        switch trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:")) {
        case "", "status": return .status
        case "stop": return .stop
        case "pause": return .pause
        case "resume": return .resume
        default: break
        }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let seconds = interval(parts[0]) else {
            // A first word that starts with a digit, signed or not, was meant as an interval
            // (`10mn`, `5x`, `-5m`), so it is a typo, not the start of a self-paced prompt.
            if parts[0].drop(while: { $0 == "-" || $0 == "+" }).first?.isNumber == true {
                return .invalid("The interval is a number and a unit: `30s`, `5m`, `2h` or `1d`. " + usage)
            }
            let first = parts[0].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!?,;:"))
            // A command word first is a command, whatever follows (`/loop stop now`); the wider
            // list only alone, since `end of day summary` or `list open issues` is a real task.
            if stopWords.contains(first) || (parts.count == 1 && controlWords.contains(first)) {
                return .invalid("`/loop \(trimmed)` reads as a command, so no loop was started. `/loop stop` ends a loop and `/loop pause` pauses it. " + usage)
            }
            return .startSelfPaced(prompt: trimmed, unattended: unattended, ticks: ticks, resumeOnLaunch: resumeOnLaunch)
        }
        guard parts.count == 2, !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalid("Say what each tick should do after the interval. " + usage)
        }
        guard seconds >= minimumInterval, seconds <= maximumInterval else {
            return .invalid("A loop runs at most once a minute and at least once a day; \(parts[0]) is outside that.")
        }
        return .start(intervalSeconds: seconds, prompt: parts[1].trimmingCharacters(in: .whitespacesAndNewlines), unattended: unattended,
                      ticks: ticks, resumeOnLaunch: resumeOnLaunch)
    }

    /// `5m` as seconds, or nil.
    static func interval(_ text: String) -> Double? {
        let text = text.lowercased()
        guard let unit = text.last, let number = Double(text.dropLast()), number > 0, number.isFinite else { return nil }
        switch unit {
        case "s": return number
        case "m": return number * 60
        case "h": return number * 3600
        case "d": return number * 86400
        default: return nil
        }
    }

    /// `600` as "10m", for the chip and the replies.
    static func describe(seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s % 86400 == 0 { return "\(s / 86400)d" }
        if s % 3600 == 0 { return "\(s / 3600)h" }
        if s % 60 == 0 { return "\(s / 60)m" }
        return "\(s)s"
    }

    var every: String { selfPaced ? "self-paced" : Self.describe(seconds: intervalSeconds) }
    /// "every 10m", or "self-paced": for the chip, the sidebar and the replies.
    var cadence: String { isAlarm ? "alarm in \(every)" : selfPaced ? "self-paced" : "every \(every)" }

    /// What a tick sends the model, as source `IrisEngine.loopSource`: its own frame, without the
    /// system-event "briefly acknowledge it" suffix, and never starting with a trigger prefix.
    func tickText(number: Int) -> String {
        if isAlarm {
            return "Alarm: the wait you set has ended. Carry on from here: \(prompt)"
        }
        let pacing = selfPaced
            ? "\n\nThis loop is self-paced: call `schedule_next_tick` with how long to wait before the next tick (\(Self.describe(seconds: Self.selfPacedMinimum)) to \(Self.describe(seconds: Self.selfPacedMaximum))). Without a call, the next tick runs in \(Self.describe(seconds: Self.selfPacedDefault))."
            : ""
        return "Loop tick \(number) of \(cap) (\(cadence)). Do this loop's task again now: \(prompt)\n\nIf nothing has changed since the last tick, say so in one line.\(pacing)"
    }

    /// Clamps a requested delay to the self-paced bounds, and says what was applied (#190 PR 2).
    static func clampedDelay(_ requested: Double) -> (seconds: Double, result: String) {
        let applied = min(max(requested.rounded(), selfPacedMinimum), selfPacedMaximum)
        let next = "Next loop tick in \(describe(seconds: applied))."
        guard applied != requested.rounded() else { return (applied, next) }
        // Never `Int(requested)`: the model can send any finite number, and 1e30 traps (#684 review).
        let asked = requested < selfPacedMinimum ? "less than \(Int(selfPacedMinimum)) s" : "more than \(Int(selfPacedMaximum)) s"
        return (applied, "\(next) You asked for \(asked); the delay is \(Int(selfPacedMinimum)) to \(Int(selfPacedMaximum)) s, so it was clamped.")
    }

    /// One-word prompts that read as a command to the loop rather than a task for it (#684
    /// review): `/loop off` must not start a 50-tick loop whose task is "off".
    /// First words that make `/loop …` a command attempt whatever follows them.
    static let stopWords: Set<String> = [
        "stop", "pause", "resume", "status", "off", "cancel", "quit", "exit", "halt", "kill", "abort", "unpause",
    ]
    static let controlWords: Set<String> = [
        "off", "on", "end", "cancel", "quit", "exit", "halt", "kill", "abort", "start", "restart",
        "help", "list", "show", "info", "enable", "disable", "unpause", "continue", "clear", "reset",
    ]
}

/// #1425 B: a loop's daily spend cap, warn-only (Brian, 11-27). Its Inbox item's text and options.
enum LoopSpendCap {
    static let keepGoingOption = "keep_going"
    static let raiseOption = "raise_cap"

    /// What "raise" sets: double the cap that warned, within `/loop cap`'s bounds.
    static func raised(_ cap: Int) -> Int { min(cap.multipliedReportingOverflow(by: 2).partialValue, ConversationLoop.maximumDailyCap) }

    static func situation(loop: String, cadence: String, prompt: String, spent: String, cap: String, raised: String) -> String {
        "The loop in \"\(loop)\" (\(cadence): \(prompt)) has spent \(spent) weighted tokens today, past its daily cap of \(cap).\n\n"
            + "It's still running: the cap only warns, and never stops it. Keep it going today with no more warnings, or raise "
            + "its cap to \(raised) a day (it warns again today if it passes that). `/loop cap` in its conversation sets any cap."
    }
}

/// A one-shot wait on `DispatchTime`, which is uptime: time the Mac spends asleep does not count
/// (#608), and nothing waits on the cooperative pool (Invariant 4). Ends early when the waiting
/// task is cancelled, so a cancelled tick never runs.
enum UptimeWait {
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var done = false
        func set(_ c: CheckedContinuation<Void, Never>) {
            let resumeNow = lock.withLock { () -> Bool in
                if done { return true }
                continuation = c
                return false
            }
            if resumeNow { c.resume() }
        }
        func fire() {
            let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard !done else { return nil }
                done = true
                defer { continuation = nil }
                return continuation
            }
            c?.resume()
        }
    }

    static func seconds(_ seconds: Double) async {
        let once = Once()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                once.set(c)
                DispatchQueue.global().asyncAfter(deadline: .now() + max(0, seconds)) { once.fire() }
            }
        } onCancel: {
            once.fire()
        }
    }
}
