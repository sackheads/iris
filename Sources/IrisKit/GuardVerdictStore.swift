import CryptoKit
import Foundation

/// #1370 (#1295 (b') step 2): the guard's SAFE verdicts on library/ and artifacts/ reads, and since #1398 on reads under
/// an external library root in Settings (`LibraryGuardStore`), kept across launches, so each version of a note
/// `GuardTrustStore` doesn't vouch for (a `run_command` write, a tainted turn's write, an
/// outside edit) pays tiers 2 and 3 once, not on every launch's first read (16-20 s on gemma for 12 KB).
///
/// Only a whole pass that tier 3 actually judged is kept: a block, a tier error, a tier-2 partial and a skipped
/// canary are judged again next time. The canary has to say SAFE under `slotsRequired` different delimiter tags in the
/// same read before it is kept (#1660; tags from `InjectionGuard.CanaryTag`'s slots), so one lucky roll isn't served for
/// 30 days (Brian, #1390): every engine's verdicts flip with the tag, llama.cpp's included. An error drops the
/// version's entry; a block or a withheld read vetoes it, and the veto is kept like a verdict, so no later SAFE keeps
/// it until the veto expires (#1660). What is kept is the verdict, never text: a hit runs tier 1 again and wraps
/// the result like any judged read. The key is `InjectionGuard.cacheKey` (the content and the guard settings) plus
/// `GuardVersion`, what that key doesn't cover: the canary prompts, the strip's rules, the build and the tier-3
/// model's identity. No version (an Ollama that doesn't answer) keeps and serves nothing.
///
/// It lives in `config/` beside `GuardTrustStore`'s list, with the same protection and no MAC (Brian, #1369: "no
/// HMAC, protected file"). A missing or garbled file serves nothing, so the read is judged: it fails closed.
final class GuardVerdictStore: @unchecked Sendable {
    static let shared = GuardVerdictStore(file: IrisPaths.default.configDir.appendingPathComponent("guard-verdicts.json"))
    static let ttl: TimeInterval = 30 * 86_400
    /// Sized for an external vault (#1398), not only the 48 notes of library/ and artifacts/.
    static let defaultCapacity = 10_000
    let capacity: Int

    /// When a verdict was reached, and when it was last served (the LRU order). Wall time: the TTL is calendar days.
    struct Entry: Codable, Equatable {
        var judged: Date
        var used: Date
        /// Tier 2 skipped (no model), so the judged text was capped for tier 3; a hit caps it the same way.
        var tier2Skipped: Bool
        /// False for an entry from before #1390's ruling, or one still counting `runs`; only a confirmed, unvetoed entry is served.
        var confirmed: Bool
        /// #1660: how many SAFE judgements of this version agree so far.
        var safeRuns: Int
        /// #1660: a block or withheld read of this version. Kept until the TTL, it stops any run of SAFEs keeping it.
        var vetoed: Bool

        init(judged: Date, used: Date, tier2Skipped: Bool, confirmed: Bool, safeRuns: Int = 1, vetoed: Bool = false) {
            self.judged = judged; self.used = used; self.tier2Skipped = tier2Skipped; self.confirmed = confirmed
            self.safeRuns = safeRuns; self.vetoed = vetoed
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            judged = try c.decode(Date.self, forKey: .judged)
            used = try c.decode(Date.self, forKey: .used)
            tier2Skipped = try c.decode(Bool.self, forKey: .tier2Skipped)
            confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
            // Invariant 1, #1660: an entry written before these fields counts one SAFE and no veto.
            safeRuns = try c.decodeIfPresent(Int.self, forKey: .safeRuns) ?? 1
            vetoed = try c.decodeIfPresent(Bool.self, forKey: .vetoed) ?? false
        }
    }

    private let file: URL
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    /// The version for a read judged under that canary prompt kind (#1356: the clause joins only the instruction-channel one's).
    let version: @Sendable (InjectionGuard.GuardConfigFingerprint, InjectionGuard.CanaryPromptKind) async -> String?
    let slotsToKeep: @Sendable (InjectionGuard.GuardConfigFingerprint) -> Int
    /// How long a new verdict waits for others before the store is saved (#1412, as #1402's trust list): a burst is
    /// one encode. A forget is saved at once. A hit's `used` never schedules a save of its own; it rides the next one, or the flush at quit.
    /// Nil saves at once, hits included (write-through), for a caller that reads the file straight after.
    private let debounce: TimeInterval?
    /// On a dispatch queue, never `Task.sleep`, so a held cooperative pool can't hold the save (Invariant 4).
    private let saveQueue = DispatchQueue(label: "iris.guard-verdicts.save")

    /// #1412: the store as last read from the file or written to it. Every call re-stats the file, and a change on
    /// disk (a delete by hand, a `--run-job`'s verdicts) is reloaded before the answer.
    private var entries: [String: Entry] = [:]
    private var stamp: FileStamp?
    private var loaded = false
    /// This process's changes not yet saved, by kind, so a reload re-applies each as what it was: a judgement is put
    /// back, a hit's `used` only on a key the file still has (a verdict deleted on disk stays deleted), and a removal
    /// (a forget, an expiry, an eviction) stays removed.
    private var pendingRecords: [String: Entry] = [:]
    private var pendingUsed: [String: Date] = [:]
    private var pendingRemovals: Set<String> = []
    private var saveScheduled = false
    /// For tests: runs just after a save's rename and before its stamp is kept, still under the lock.
    var afterSaveForTesting: (() -> Void)?
    /// For tests: how often the file was decoded and encoded.
    private(set) var decodes = 0
    private(set) var encodes = 0

    init(file: URL, now: @escaping @Sendable () -> Date = { Date() },
         version: @escaping @Sendable (InjectionGuard.GuardConfigFingerprint, InjectionGuard.CanaryPromptKind) async -> String? = {
             await GuardVersion.current($0, kind: $1)
         },
         slotsToKeep: @escaping @Sendable (InjectionGuard.GuardConfigFingerprint) -> Int = GuardVerdictStore.slotsToKeep,
         capacity: Int = GuardVerdictStore.defaultCapacity, debounce: TimeInterval? = 1) {
        self.file = file
        self.capacity = capacity
        self.now = now
        self.version = version
        self.slotsToKeep = slotsToKeep
        self.debounce = debounce
    }

    /// #1660: the delimiter tags (`CanaryTag` slots) a text must be judged SAFE under, in the same read, before it's kept.
    /// A constant, not a setting. dev-3's #1660 runs: a random tag flipped E2B's verdict on 11 to 20 texts in 100, and a
    /// fixed one gave the same reply every time, so the variance is the tag's; two tags sample it twice.
    static let slotsRequired = 2

    /// The slots a read under `fingerprint` must be SAFE in: `slotsRequired` for every engine. MLX has no version, so it
    /// keeps nothing either way.
    static func slotsToKeep(_ fingerprint: InjectionGuard.GuardConfigFingerprint) -> Int {
        slotsRequired
    }

    static func key(_ cacheKey: String, version: String) -> String {
        SHA256.hash(data: Data("\(cacheKey)\u{0}\(version)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The kept SAFE verdict for `key`, if one is confirmed and younger than the TTL; marks it used, in memory.
    func safeVerdict(_ key: String) -> Entry? {
        lock.withLock {
            refreshIfChanged()
            guard var entry = entries[key], entry.confirmed, !entry.vetoed else { return nil }
            let at = now()
            guard at.timeIntervalSince(entry.judged) < Self.ttl else {
                remove(key)
                if debounce == nil { save() }
                return nil
            }
            entry.used = at
            entries[key] = entry
            if pendingRecords[key] != nil { pendingRecords[key] = entry } else { pendingUsed[key] = at }
            if debounce == nil { save() }
            return entry
        }
    }

    /// One SAFE judgement of `key`. It's kept once `runs` SAFEs agree, the TTL counting from the first. A vetoed key
    /// stays vetoed: no number of SAFEs after a block keeps it (#1660). The guard records only once every slot in
    /// `slotsToKeep` judged SAFE in the read, so it passes one.
    func recordSafe(_ key: String, tier2Skipped: Bool, runs: Int = 1) {
        lock.withLock {
            refreshIfChanged()
            let at = now()
            let entry: Entry
            if let first = entries[key], at.timeIntervalSince(first.judged) < Self.ttl {
                if first.vetoed { return }
                let count = first.safeRuns + 1
                entry = Entry(judged: first.judged, used: at, tier2Skipped: tier2Skipped, confirmed: count >= runs, safeRuns: count)
            } else {
                entry = Entry(judged: at, used: at, tier2Skipped: tier2Skipped, confirmed: runs <= 1, safeRuns: 1)
            }
            entries[key] = entry
            pendingRecords[key] = entry
            pendingUsed[key] = nil
            pendingRemovals.remove(key)
            enforceLimits()
            scheduleSave()
        }
    }

    /// #1660: a block or withheld read of `key`. Whatever SAFEs it had are void, and the veto is kept like a verdict (the
    /// same TTL and cap), so a later run of SAFEs doesn't keep it. Saved at once, as a forget is.
    func veto(_ key: String) {
        lock.withLock {
            refreshIfChanged()
            let at = now()
            let entry = Entry(judged: at, used: at, tier2Skipped: false, confirmed: false, safeRuns: 0, vetoed: true)
            entries[key] = entry
            pendingRecords[key] = entry
            pendingUsed[key] = nil
            pendingRemovals.remove(key)
            enforceLimits()
            save()
        }
    }

    /// An error on `key` (the tier couldn't judge): the SAFEs so far don't survive it, but it isn't a verdict, so no veto. Saved at once, not debounced (dev-1,
    /// #1498): a crash in the debounce, or another process reading the file meanwhile, could otherwise confirm it
    /// with its next SAFE. A block is rare, so this is about one encode each.
    func forget(_ key: String) {
        lock.withLock {
            refreshIfChanged()
            guard entries[key] != nil else { return }
            remove(key)
            save()
        }
    }

    /// Saves this process's pending changes now, re-reading the file first so another writer's verdicts are kept and
    /// one deleted on disk stays deleted. `within`: how long to wait for the lock (the CLI's exit path bounds it); a
    /// flush that can't get it in time is skipped, and those reads are judged again next time. Returns whether there
    /// was nothing left to save.
    @discardableResult
    func flush(within: TimeInterval? = nil) -> Bool {
        if let within {
            // `Date()` because `NSLock.lock(before:)` takes only a Date; a sleep inside half a second fails closed.
            guard lock.lock(before: Date().addingTimeInterval(within)) else { return false }
        } else {
            lock.lock()
        }
        defer { lock.unlock() }
        saveScheduled = false
        guard !pendingRecords.isEmpty || !pendingUsed.isEmpty || !pendingRemovals.isEmpty else { return true }
        refreshIfChanged()
        save()
        return true
    }

    // MARK: Under `lock`

    private func remove(_ key: String) {
        entries[key] = nil
        pendingRecords[key] = nil
        pendingUsed[key] = nil
        pendingRemovals.insert(key)
    }

    private func scheduleSave() {
        guard let debounce else { save(); return }
        guard !saveScheduled else { return }
        saveScheduled = true
        // Held strongly until it runs, so a store dropped before its save still saves.
        saveQueue.asyncAfter(deadline: .now() + debounce) { self.flush() }
    }

    /// Drops what's past the TTL, then the least recently served over the cap. After a reload's merge, so a pending
    /// hit counts before anything is evicted.
    private func enforceLimits() {
        let at = now()
        for (key, entry) in entries where at.timeIntervalSince(entry.judged) >= Self.ttl { remove(key) }
        guard entries.count > capacity else { return }
        for stale in entries.sorted(by: { $0.value.used < $1.value.used }).prefix(entries.count - capacity) {
            remove(stale.key)
        }
    }

    /// Reloads the store when the file isn't what this process last read or wrote, then re-applies this process's
    /// pending changes by kind. A file that's missing or doesn't decode keeps nothing beyond those (it fails closed).
    private func refreshIfChanged() {
        let current = FileStamp(of: file)
        guard !loaded || current != stamp else { return }
        loaded = true
        stamp = current
        entries = [:]
        if current != nil, let data = try? Data(contentsOf: file) {
            decodes += 1
            if let decoded = try? Self.decoder.decode([String: Entry].self, from: data) {
                entries = decoded
            } else {
                print("[guard-verdicts] \(file.lastPathComponent) doesn't decode; it serves nothing until it's rewritten.")
            }
        }
        // A pending record wins over another process's forget of the same key inside one debounce: on disk a forgotten
        // key and one never written look the same (dev-3). A forget saves at once, so that window is the debounce only.
        // #1660: a veto on disk outlasts this process's pending SAFE of the same key: a block wins over a SAFE.
        for (key, entry) in pendingRecords where !(entries[key]?.vetoed == true && !entry.vetoed) { entries[key] = entry }
        for (key, used) in pendingUsed {
            if var entry = entries[key] { entry.used = max(entry.used, used); entries[key] = entry }
        }
        for key in pendingRemovals { entries[key] = nil }
        enforceLimits()
    }

    private func save() {
        guard let data = try? Self.encoder.encode(entries) else { return }
        encodes += 1
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Stamped before the rename, as the trust list's save is (#1487): a stat after it could take another
        // writer's rename for ours. A rename keeps the stamp.
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        guard (try? data.write(to: temp)) != nil else { return }
        let written = FileStamp(of: temp)
        guard rename(temp.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        afterSaveForTesting?()
        stamp = written
        pendingRecords = [:]
        pendingUsed = [:]
        pendingRemovals = []
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()
}

/// #1370: what decides a SAFE verdict besides the content and `GuardConfigFingerprint`. A change to any part misses
/// every kept verdict.
enum GuardVersion {
    /// The parts, hashed in order. Nil `model` (its identity unknown) is no version at all.
    static func make(prompts: String, rules: String, build: String, model: String?) -> String? {
        guard let model else { return nil }
        let joined = [prompts, rules, build, model].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func current(_ fingerprint: InjectionGuard.GuardConfigFingerprint,
                        kind: InjectionGuard.CanaryPromptKind = .external) async -> String? {
        make(prompts: promptSource(kind, clause: InjectionGuard.clauseConfigured(fingerprint)), rules: PromptInjectionGuard.ruleSource, build: build,
             model: await modelIdentity(fingerprint))
    }

    /// The canary prompts a kept read's verdict depends on, with fixed stand-ins for the tag and the text. A library
    /// or artifacts read is tool output, judged under `.external`: its source is both prompts as they were before
    /// #1356, byte for byte, so the clause kept every such verdict. A read judged under the instruction-channel
    /// prompt hashes that prompt as rendered, and on an engine that takes the clause (`clause`, Ollama) its place
    /// and the escalation that reaches the verdict (#1356 e, dev-2's #1414 review). Any other engine's is the
    /// pre-#1356 bytes, as its prompt is.
    static func promptSource(_ kind: InjectionGuard.CanaryPromptKind, clause: Bool = true) -> String {
        let withClause = kind == .instructionChannel && clause
        let external = InjectionGuard.canaryPrompt(tag: "TAG", text: "TEXT", kind: .external)
        let channel = InjectionGuard.canaryPrompt(tag: "TAG", text: "TEXT", kind: .instructionChannel,
                                                  impersonationClause: withClause)
        let parts = withClause ? [external, channel, InjectionGuard.messageVerdictStages] : [external, channel]
        return parts.joined(separator: "\u{0}")
    }

    /// The app's version and build, and the executable's size and date, so an unbumped dev rebuild misses too.
    static var build: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let exe = Bundle.main.executablePath.flatMap { try? FileManager.default.attributesOfItem(atPath: $0) }
        return [info["CFBundleShortVersionString"] as? String ?? "", info["CFBundleVersion"] as? String ?? "",
                "\((exe?[.size] as? NSNumber)?.int64Value ?? -1)",
                "\((exe?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1)"].joined(separator: "|")
    }

    /// Who judges: tier 3's model, then tier 2's, since either can be replaced under the same name (dev-3's #1390
    /// review). Nil when tier 3's identity is unknown.
    static func modelIdentity(_ fingerprint: InjectionGuard.GuardConfigFingerprint,
                              ollamaTags: () async -> Data? = { await OllamaEngine.tagsBody() }) async -> String? {
        guard let tier3 = await tier3Identity(fingerprint, ollamaTags: ollamaTags) else { return nil }
        return tier3 + "\u{0}" + tier2Identity(fingerprint)
    }

    /// Ollama's digest for the model (an `ollama pull` changes the weights under the same name), a cloud tier's
    /// resolved model, or a llama.cpp file's size and date, at the path `tier3Provisioning` checks. Nil when Ollama
    /// doesn't say, and for MLX, which loads a Hugging Face id from the Hub's cache, where nothing here can see a
    /// re-download (dev-3's #1390 review): no version, so no kept verdict.
    static func tier3Identity(_ fingerprint: InjectionGuard.GuardConfigFingerprint,
                              ollamaTags: () async -> Data?) async -> String? {
        switch fingerprint.promptGuardEngine {
        case "ollama":
            guard let body = await ollamaTags() else { return nil }
            return OllamaEngine.digest(of: fingerprint.promptGuardModel, inTags: body).map { "ollama|\($0)" }
        case "cloud":
            return "cloud|\(fingerprint.tier3CloudModel)|\(fingerprint.tier3ThinkingLevel)"
        case "mlx":
            return nil
        default:
            let file = URL(fileURLWithPath: fingerprint.tier3ModelsDir)
                .appendingPathComponent(ModelDownloader.resolvedFilename(for: fingerprint.promptGuardModel))
            return "\(fingerprint.promptGuardEngine)|\(fingerprint.promptGuardModel)|\(contentStamp(file))"
        }
    }

    /// The tier-2 model directory's contents, at the path `tier2Provisioning` checks; none when no model is set.
    static func tier2Identity(_ fingerprint: InjectionGuard.GuardConfigFingerprint) -> String {
        guard !fingerprint.promptGuardCoreMLModel.isEmpty else { return "tier2|none" }
        let dir = URL(fileURLWithPath: fingerprint.tier2ModelsDir)
            .appendingPathComponent(ModelDownloader.resolvedCoreMLDirectoryName(for: fingerprint.promptGuardCoreMLModel))
        return "tier2|\(fingerprint.promptGuardCoreMLModel)|\(contentStamp(dir))"
    }

    /// A file's size and date, or a directory's file count, total size and newest date: a replaced or re-downloaded
    /// model changes it. "missing" for nothing there.
    static func contentStamp(_ url: URL) -> String {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        func stamp(_ u: URL) -> (size: Int, date: Double)? {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            return (v.fileSize ?? 0, v.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }
        if let one = stamp(url) { return "file|\(one.size)|\(one.date)" }
        guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return "missing" }
        var count = 0, total = 0, newest = 0.0
        for case let file as URL in walk {
            guard let s = stamp(file) else { continue }
            count += 1; total += s.size; newest = max(newest, s.date)
        }
        return count == 0 ? "missing" : "dir|\(count)|\(total)|\(newest)"
    }
}
