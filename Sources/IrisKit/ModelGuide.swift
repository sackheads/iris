import Foundation
import CryptoKit
import os

/// Prime Radiant's model guide (#1696): letter grades per model, shown in Settings beside a model id.
/// Advisory only: nothing here is read by a setting, a default, a price, an effort, a max-token
/// value or a route, and its text is third-party, so it's shown as plain `Text` and never reaches a
/// prompt. The repo has no licence for the data, so there is no bundled copy: the app fetches it
/// daily, as `ModelPriceFeed` does, and with no trusted cache there are simply no grades.
struct ModelGuide: Codable, Equatable, Sendable {
    static let source = "https://primeradiant.com/model-capabilities/capabilities.json"
    static let sourceName = "Prime Radiant's model guide"
    static let sourcePage = "primeradiant.com/model-capabilities"
    static let sourcePageURL = URL(string: "https://primeradiant.com/model-capabilities/")!

    enum Grade: String, Codable, Sendable, Comparable {
        case s = "S", a = "A", b = "B", c = "C"
        static func < (l: Grade, r: Grade) -> Bool { l.rank < r.rank }
        private var rank: Int { switch self { case .s: 3; case .a: 2; case .b: 1; case .c: 0 } }
    }

    enum CostTier: String, Codable, Sendable { case one = "$", two = "$$", three = "$$$", four = "$$$$" }

    /// The axes Iris shows, in order: what its tiers do. Every turn is an agent loop of tool calls
    /// (tools), mostly on code (sw) and through the shell (term); goals and subagents run long
    /// (long); the easy tier and the guards do quick, repetitive jobs (quick). The feed's other
    /// axes are dropped when it's read.
    enum Axis: String, Codable, CodingKeyRepresentable, Sendable, CaseIterable {
        case softwareEng = "software_eng", terminalOps = "terminal_ops", toolUse = "tool_use"
        case longHorizon = "long_horizon", fastGrunt = "fast_grunt"

        var short: String {
            switch self {
            case .softwareEng: "sw"
            case .terminalOps: "shell"
            case .toolUse: "tools"
            case .longHorizon: "long"
            case .fastGrunt: "quick"
            }
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        var grades: [Axis: Grade]
        /// Axes the guide marks provisional (thin evidence), and whether the whole entry is.
        var provisional: Set<Axis>
        var provisionalEntry: Bool
        var cost: CostTier?
        var summary: String?
        var effortNote: String?
    }

    var generatedAt: Date
    var models: [String: Entry]
    var aliases: [String: String]

    static let maxModels = 5_000
    static let maxTextLength = 280

    /// The feed, read to this fixed shape: grades and cost tiers are enums, only `Axis`'s keys are
    /// kept, free text is one plain line, capped. Nil for anything that isn't schema 1 with models.
    static func parse(_ data: Data) -> ModelGuide? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["schema_version"] as? NSNumber)?.intValue == 1,
              let raw = object["models"] as? [String: Any], !raw.isEmpty, raw.count <= maxModels,
              let stamp = object["generated_at"] as? String, let generatedAt = ISO8601DateFormatter().date(from: stamp) else { return nil }
        var models: [String: Entry] = [:]
        for (key, value) in raw {
            guard isKey(key), let v = value as? [String: Any] else { continue }
            var grades: [Axis: Grade] = [:]
            for group in ["domains", "execution"] {
                for (name, grade) in v[group] as? [String: Any] ?? [:] {
                    if let axis = Axis(rawValue: name), let g = (grade as? String).flatMap(Grade.init(rawValue:)) { grades[axis] = g }
                }
            }
            let provisional = Set((v["provisional_domains"] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(Axis.init(rawValue:)) })
            let cost = ((v["traits"] as? [String: Any])?["cost_tier"] as? String).flatMap(CostTier.init(rawValue:))
            models[key] = Entry(grades: grades, provisional: provisional, provisionalEntry: v["confidence"] as? String == "provisional",
                                cost: cost, summary: plain(v["summary"]), effortNote: plain(v["effort_notes"]))
        }
        guard !models.isEmpty else { return nil }
        var aliases: [String: String] = [:]
        for (from, to) in object["aliases"] as? [String: Any] ?? [:] {
            if isKey(from), let to = to as? String, isKey(to) { aliases[from] = to }
        }
        return ModelGuide(generatedAt: generatedAt, models: models, aliases: aliases)
    }

    /// `vendor/model`, printable ASCII without spaces, as the feed keys models.
    private static func isKey(_ s: String) -> Bool {
        s.count <= 200 && s.split(separator: "/", omittingEmptySubsequences: false).count == 2
            && s.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7f }
    }

    /// One line of plain text: control characters and newlines become spaces, capped with an ellipsis.
    static func plain(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let line = String(String.UnicodeScalarView(s.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count > maxTextLength ? String(line.prefix(maxTextLength - 1)) + "…" : line
    }

    /// The guide's vendor for a price family (`PriceFamily`). A family with none (an OpenRouter
    /// endpoint, an unknown host) shows no grades.
    static func vendor(family: String?) -> String? {
        switch family {
        case "anthropic": "anthropic"
        case "gemini": "google"
        case "openai": "openai"
        case "deepseek": "deepseek"
        default: nil
        }
    }

    /// The entry for an Iris model id on a price family: Claude's dated or Vertex `@date` id is
    /// stripped as `AnthropicClient.maxTokensKey` does, then the guide's aliases apply. No match is
    /// nil; nothing is matched to a neighbour.
    func entry(family: String?, model: String) -> Entry? {
        guard let vendor = Self.vendor(family: family) else { return nil }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let id = vendor == "anthropic" ? AnthropicClient.maxTokensKey(trimmed) : trimmed
        let key = "\(vendor)/\(id)"
        return models[aliases[key] ?? key]
    }

    /// The compact line Settings shows, such as `sw A · shell A · tools S · long A · quick B · $$`. A
    /// provisional grade is marked `?`; an axis the guide doesn't grade is left out.
    static func line(_ e: Entry) -> String? {
        var parts = Axis.allCases.compactMap { axis in
            e.grades[axis].map { "\(axis.short) \($0.rawValue)" + (e.provisional.contains(axis) || e.provisionalEntry ? "?" : "") }
        }
        if let cost = e.cost { parts.append(cost.rawValue) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the line's words mean, for the hover wherever a line appears (the minder's review): the source line
    /// isn't on screen beside every one.
    static let legend = "Software · shell · tool use · long tasks · quick jobs, graded S (best) to C; then cost, $ to $$$$. A grade ending in ? is provisional."

    /// The hover text: the legend, then the guide's summary and effort note.
    static func detail(_ e: Entry) -> String {
        var lines = [legend] + [e.summary, e.effortNote.map { "Effort: \($0)" }].compactMap { $0 }
        lines.append("From \(sourceName); advisory only, it changes no setting.")
        return lines.joined(separator: "\n")
    }
}

/// The guide's fetch and cache, as `ModelPriceFeed`'s: the app only, at most daily, https with no
/// redirect and a size cap, the cache under `staging/` and its sha256 in the guarded secrets item. A
/// failed or malformed fetch leaves the last good cache in place, and a cache that doesn't match the
/// fingerprint is ignored.
struct ModelGuideFeed: Sendable {
    static let url = URL(string: ModelGuide.source)!
    /// About 415 KB on 2026-12-11.
    static let maxBytes = 4 * 1_024 * 1_024
    static let fingerprintKey = "MODEL_GUIDE_SHA256"

    struct Cached: Codable, Equatable, Sendable {
        var fetchedAt: Date
        var guide: ModelGuide
    }

    var paths: IrisPaths
    var keychain: KeychainManager?
    var download: @Sendable (URL) async throws -> Data = ModelPriceFeed.boundedDownload

    var cacheURL: URL { paths.stagingDir.appendingPathComponent("model-guide.json") }

    func cached() -> Cached? {
        guard let data = try? Data(contentsOf: cacheURL), let keychain,
              let secrets = try? keychain.secretsOrThrow(service: KeychainManager.legacyService),
              let stored = secrets[Self.fingerprintKey], stored == ModelPriceFeed.fingerprint(data) else { return nil }
        return try? JSONDecoder().decode(Cached.self, from: data)
    }

    func isStale(now: Date = Date()) -> Bool {
        guard let c = cached() else { return true }
        return now.timeIntervalSince(c.fetchedAt) >= ModelPriceFeed.refreshInterval
    }

    @discardableResult
    func refresh(now: Date = Date(), role: ProcessRole? = ProcessRole.current) async throws -> Cached? {
        guard role == .app else { return nil }
        let data = try await withTimeout(seconds: ModelPriceFeed.timeoutSeconds) { [download] in try await download(Self.url) }
        guard data.count <= Self.maxBytes else { throw ModelPriceFeed.FetchError.tooLarge }
        guard let guide = ModelGuide.parse(data) else { throw ModelPriceFeed.FetchError.unparseable }
        guard let keychain, !keychain.areWritesBlocked else { throw ModelPriceFeed.FetchError.cannotFingerprint }
        let cached = Cached(fetchedAt: now, guide: guide)
        try FileManager.default.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        // The bytes written are the ones fingerprinted (#625), and the fingerprint follows the file.
        let bytes = try JSONEncoder().encode(cached)
        try bytes.write(to: cacheURL, options: .atomic)
        let fingerprint = ModelPriceFeed.fingerprint(bytes)
        try keychain.updateSecretsOrThrow { $0[Self.fingerprintKey] = fingerprint }
        return cached
    }
}

/// The guide the Settings views read, loaded from the trusted cache and refreshed by the app once at
/// launch, then on an hourly check when a day has passed (as `ModelPriceRefresher`).
final class ModelGuideBook: Sendable {
    static let shared = ModelGuideBook(feed: ModelGuideFeed(paths: .default, keychain: KeychainManager.shared))

    private let feed: ModelGuideFeed?
    private let queue = DispatchQueue(label: "iris.model-guide-refresh")
    private let state: OSAllocatedUnfairLock<(guide: ModelGuide?, loaded: Bool, timer: DispatchSourceTimer?, running: Bool)>

    /// `feed` nil, or a `guide` given: a fixed book for a test or a preview.
    init(feed: ModelGuideFeed?, guide: ModelGuide? = nil) {
        self.feed = feed
        state = OSAllocatedUnfairLock(initialState: (guide, guide != nil || feed == nil, nil, false))
    }

    var guide: ModelGuide? {
        if let loaded = state.withLock({ $0.loaded ? Optional($0.guide) : nil }) { return loaded }
        let read = feed?.cached()?.guide
        return state.withLock { s in
            if !s.loaded { s.guide = read; s.loaded = true }
            return s.guide
        }
    }

    func entry(family: String?, model: String) -> ModelGuide.Entry? { guide?.entry(family: family, model: model) }

    func start(checkEvery seconds: Double = 3_600) {
        guard let feed else { return }
        let timer = state.withLock { s -> DispatchSourceTimer? in
            guard s.timer == nil else { return nil }
            s.timer = DispatchSource.makeTimerSource(queue: queue)
            return s.timer
        }
        guard let timer else { return }
        timer.schedule(deadline: .now(), repeating: seconds)
        timer.setEventHandler { [weak self] in
            guard let self, feed.isStale() else { return }
            Task { await self.refreshNow() }
        }
        timer.resume()
    }

    /// Fetches now unless a fetch is running. A failure keeps the guide the book has.
    func refreshNow(role: ProcessRole? = ProcessRole.current) async {
        guard let feed, state.withLock({ s -> Bool in let free = !s.running; s.running = true; return free }) else { return }
        let fetched = try? await feed.refresh(role: role)
        state.withLock { s in
            if let fetched { s.guide = fetched.guide; s.loaded = true }
            s.running = false
        }
    }
}
