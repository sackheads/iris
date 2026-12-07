import Foundation
import CryptoKit
import os

/// LiteLLM's public price map, fetched by the app at most daily and cached in Iris's home (#239 3b).
/// The cache is under `staging/`, not `config/`: its bytes come from the network, and a read of
/// `config/` is first-party and never taints, while one of `staging/` does (#1515, as #1514 moved the
/// staged notes). Both are protected write directories, so a model's `write_file` can't plant prices;
/// an approved shell command still could, so the cache's sha256 is kept in
/// the guarded secrets item, written only after a fetch, and a cache that doesn't match it is
/// ignored (#705 review, planner): the snapshot applies until the next fetch. A headless run reads
/// the cache or the bundled snapshot and never fetches.
struct ModelPriceFeed: Sendable {
    static let url = URL(string: ModelPriceSnapshot.source)!
    static let maxBytes = 10 * 1_024 * 1_024
    static let timeoutSeconds = 30.0
    static let refreshInterval: TimeInterval = 24 * 60 * 60
    static let families: Set<String> = ["anthropic", "gemini", "openai", "deepseek"]
    /// OpenRouter's own price list (#701): LiteLLM has no `openrouter` family, so without it a
    /// subagent on OpenRouter is charged the highest known rate of any family.
    static let openRouterURL = URL(string: "https://openrouter.ai/api/v1/models")!
    static let openRouterFamily = "openrouter"

    struct Cached: Codable, Equatable, Sendable {
        var asOf: String
        var fetchedAt: Date
        var rows: [String: [String: TokenRates]]
    }

    enum FetchError: Error, Equatable { case notHTTPS, status(Int), tooLarge, unparseable, cannotFingerprint }

    /// Where the cache's fingerprint is kept. Nil (#678's legacy mode, a test's own config) trusts
    /// no cache at all.
    static let fingerprintKey = "MODEL_PRICES_SHA256"
    private static let loggedUntrusted = OSAllocatedUnfairLock(initialState: false)

    var paths: IrisPaths
    var keychain: KeychainManager?
    /// The download, injectable for tests: the URL's bytes, at most `maxBytes`. Both lists go
    /// through it.
    var download: @Sendable (URL) async throws -> Data = ModelPriceFeed.boundedDownload

    var cacheURL: URL { paths.stagingDir.appendingPathComponent("model-prices.json") }
    /// Where the cache lived before #1515. The app's first fetch attempt after the move deletes it,
    /// whether or not the fetch succeeds, so no fetched bytes stay in `config/`; it is never read.
    var legacyCacheURL: URL { paths.configDir.appendingPathComponent("model-prices.json") }

    /// The cache, only when its bytes match the fingerprint the last fetch stored. A missing,
    /// changed or unverifiable cache is nil, said once per process.
    func cached() -> Cached? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        guard let keychain, let secrets = try? keychain.secretsOrThrow(service: KeychainManager.legacyService),
              let stored = secrets[Self.fingerprintKey], stored == Self.fingerprint(data) else {
            if Self.loggedUntrusted.withLock({ let first = !$0; $0 = true; return first }) {
                print("Model price cache ignored: it doesn't match the fingerprint Iris stored when it fetched it, so the bundled snapshot applies until the next fetch (#705).")
            }
            return nil
        }
        return try? JSONDecoder().decode(Cached.self, from: data)
    }

    static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Whether to fetch: the cache is older than a day, missing, or not trusted. Wall time on
    /// purpose: it's a schedule.
    func isStale(now: Date = Date()) -> Bool {
        guard let c = cached() else { return true }
        return now.timeIntervalSince(c.fetchedAt) >= Self.refreshInterval
    }

    /// Fetches, parses and caches. Only the app fetches (#679's rule); anything else gets nil.
    @discardableResult
    func refresh(now: Date = Date(), role: ProcessRole? = ProcessRole.current) async throws -> Cached? {
        guard role == .app else { return nil }
        // Before the download, so a failed fetch doesn't leave it (dev-2's #1600 review).
        try? FileManager.default.removeItem(at: legacyCacheURL)
        let data = try await withTimeout(seconds: Self.timeoutSeconds) { [download] in try await download(Self.url) }
        guard var rows = Self.parse(data), !rows.isEmpty else { throw FetchError.unparseable }
        // #701: OpenRouter's own list, best effort: a failure leaves its models on the fallback
        // (the highest known rate, estimated), never fails the LiteLLM fetch.
        if let openRouter = try? await withTimeout(seconds: Self.timeoutSeconds, { [download] in try await download(Self.openRouterURL) }),
           let models = Self.parseOpenRouter(openRouter), !models.isEmpty {
            rows[Self.openRouterFamily] = models
        }
        // The local date: the GUI check showed the next day's (UTC) date on an evening fetch.
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withFullDate]; formatter.timeZone = .current
        let cached = Cached(asOf: formatter.string(from: now), fetchedAt: now, rows: rows)
        guard let keychain, !keychain.areWritesBlocked else { throw FetchError.cannotFingerprint }
        try FileManager.default.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        // The bytes written are the ones fingerprinted, never a second encode (#625).
        let bytes = try JSONEncoder().encode(cached)
        try bytes.write(to: cacheURL, options: .atomic)
        // Only after the file is in place, so a fingerprint never vouches for a file that isn't.
        let fingerprint = Self.fingerprint(bytes)
        try keychain.updateSecretsOrThrow { $0[Self.fingerprintKey] = fingerprint }
        return cached
    }

    /// The families Iris prices, each row matched on its own `litellm_provider`, as the generator does.
    static func parse(_ data: Data) -> [String: [String: TokenRates]]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var rows: [String: [String: TokenRates]] = [:]
        for (key, value) in object {
            guard let v = value as? [String: Any], let family = v["litellm_provider"] as? String, families.contains(family) else { continue }
            if let mode = v["mode"] as? String, mode != "chat", mode != "responses" { continue }
            guard let input = (v["input_cost_per_token"] as? NSNumber)?.doubleValue, input > 0,
                  let output = (v["output_cost_per_token"] as? NSNumber)?.doubleValue, output > 0 else { continue }
            let model = key.hasPrefix(family + "/") ? String(key.dropFirst(family.count + 1)) : key
            guard !model.contains("/"), !model.contains("|") else { continue }
            let read = (v["cache_read_input_token_cost"] as? NSNumber)?.doubleValue ?? input
            let write = (v["cache_creation_input_token_cost"] as? NSNumber).map(\.doubleValue).flatMap { $0 > 0 ? $0 : nil }
            var rates = TokenRates(input: input, output: output, cacheRead: read, cacheWrite: write)
            rates.longContext = longContext(v)
            rows[family, default: [:]][model] = rates
        }
        return rows
    }

    /// A row's long-context prices (#1607), as the generator reads them: the plain `*_above_<N>k_tokens` fields
    /// (never the batch, priority, flex or cache-duration variants), all with one threshold, input and output
    /// both present. Nil otherwise.
    static func longContext(_ v: [String: Any]) -> LongContextRates? {
        let fields = ["input_cost_per_token", "output_cost_per_token", "cache_read_input_token_cost", "cache_creation_input_token_cost"]
        var thresholds: Set<Int> = []
        var found: [String: Double] = [:]
        for (key, value) in v {
            guard let field = fields.first(where: { key.hasPrefix($0 + "_above_") }), key.hasSuffix("k_tokens"),
                  let n = Int(key.dropFirst(field.count + "_above_".count).dropLast("k_tokens".count)),
                  let price = (value as? NSNumber)?.doubleValue else { continue }
            thresholds.insert(n)
            found[field] = price
        }
        guard thresholds.count == 1, let n = thresholds.first, n > 0,
              let input = found[fields[0]], let output = found[fields[1]] else { return nil }
        return LongContextRates(above: n * 1000, input: input, output: output, cacheRead: found[fields[2]],
                                cacheWrite: found[fields[3]].flatMap { $0 > 0 ? $0 : nil })
    }

    /// OpenRouter's `/api/v1/models`: `data[].id` with `pricing.prompt`, `pricing.completion` and
    /// `pricing.input_cache_read`, dollars per token as strings. A model priced at zero or below
    /// (free, or `-1` for "varies") is left out, so it takes the fallback; `PriceGuards`' absolute
    /// bounds then hold what's left (#701, planner).
    static func parseOpenRouter(_ data: Data) -> [String: TokenRates]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["data"] as? [[String: Any]] else { return nil }
        func price(_ value: Any?) -> Double? {
            if let s = value as? String { return Double(s) }
            return (value as? NSNumber)?.doubleValue
        }
        var rows: [String: TokenRates] = [:]
        for model in models {
            guard let id = model["id"] as? String, !id.isEmpty, !id.contains("|"),
                  let pricing = model["pricing"] as? [String: Any],
                  let input = price(pricing["prompt"]), input > 0,
                  let output = price(pricing["completion"]), output > 0 else { continue }
            let read = price(pricing["input_cache_read"]).flatMap { $0 > 0 ? $0 : nil } ?? input
            let write = price(pricing["input_cache_write"]).flatMap { $0 > 0 ? $0 : nil }
            rows[id] = TokenRates(input: input, output: output, cacheRead: read, cacheWrite: write)
        }
        return rows
    }

    /// https only, no redirect followed, at most `maxBytes` read.
    static func boundedDownload(_ url: URL) async throws -> Data {
        guard url.scheme == "https" else { throw FetchError.notHTTPS }
        let (bytes, response) = try await NoRedirectSessionDelegate.session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw FetchError.status((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if http.expectedContentLength > Int64(maxBytes) { throw FetchError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes { throw FetchError.tooLarge }
        }
        return data
    }
}
