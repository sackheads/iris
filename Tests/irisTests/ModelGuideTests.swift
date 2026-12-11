import Foundation
import SwiftUI
import Testing
@testable import IrisKit

/// #1696 slice 1: Prime Radiant's model guide, read to a fixed shape, fetched like the price list,
/// and shown as an advisory line that changes nothing.
@Suite("Model guide grades", .timeLimit(.minutes(1)))
struct ModelGuideTests {
    private func keychain() -> KeychainManager { KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true) }

    private func home() throws -> (IrisPaths, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-modelguide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (IrisPaths(root: root), { try? FileManager.default.removeItem(at: root) })
    }

    /// The feed's shape, cut down from the 2026-12-11 copy, with fields Iris must drop.
    static let sample = Data("""
        {"schema_version": 1, "taxonomy_version": "2026-12", "generated_at": "2026-12-11T06:41:49Z",
         "aliases": {"anthropic/claude-haiku-4-5-20251001": "anthropic/claude-haiku-4-5",
                     "openai/gpt-old": "openai/gpt-6.1-sol", "bad key": "openai/gpt-6.1-sol"},
         "models": {
           "google/gemini-4-hydrogen": {"confidence": "established",
              "domains": {"software_eng": "A", "terminal_ops": "A", "fast_grunt": "B", "writing_creative": "S"},
              "execution": {"long_horizon": "A", "orchestration": "S", "tool_use": "A"},
              "provisional_domains": ["fast_grunt", "long_horizon"], "traits": {"cost_tier": "$$"},
              "summary": "Line one\\nline two [link](https://example.com)", "effort_notes": "Keep it high."},
           "anthropic/claude-haiku-4-5": {"confidence": "established", "domains": {"software_eng": "C", "fast_grunt": "Z"},
              "execution": {}, "provisional_domains": [], "traits": {"cost_tier": "$$$$$"}},
           "anthropic/claude-opus-5-5": {"confidence": "established", "domains": {"software_eng": "S"}, "execution": {"tool_use": "A"},
              "provisional_domains": [], "traits": {"cost_tier": "$$$"}},
           "openai/gpt-6.1-sol": {"confidence": "provisional", "domains": {"software_eng": "A"}, "execution": {},
              "provisional_domains": [], "traits": {"cost_tier": "$$$"}},
           "deepseek/deepseek-v4-pro": {"confidence": "established", "domains": {"fast_grunt": "A"}, "execution": {},
              "provisional_domains": []}
         }}
        """.utf8)

    @Test("parsing keeps only the shown axes, known grades and cost tiers, and one capped line of text")
    func parseFixedShape() throws {
        let guide = try #require(ModelGuide.parse(Self.sample))
        let hydrogen = try #require(guide.models["google/gemini-4-hydrogen"])
        #expect(hydrogen.grades == [.softwareEng: .a, .terminalOps: .a, .fastGrunt: .b, .longHorizon: .a, .toolUse: .a])
        #expect(hydrogen.provisional == [.fastGrunt, .longHorizon] && hydrogen.cost == .two)
        #expect(hydrogen.summary == "Line one line two [link](https://example.com)", "one line; shown as plain text, never Markdown")
        let haiku = try #require(guide.models["anthropic/claude-haiku-4-5"])
        #expect(haiku.grades == [.softwareEng: .c] && haiku.cost == nil, "an unknown grade or cost tier is dropped")
        #expect(guide.aliases == ["anthropic/claude-haiku-4-5-20251001": "anthropic/claude-haiku-4-5", "openai/gpt-old": "openai/gpt-6.1-sol"])
        let long = try #require(ModelGuide.plain(String(repeating: "x", count: 1_000)))
        #expect(long.count == ModelGuide.maxTextLength && long.hasSuffix("…"))
    }

    @Test("a feed that isn't schema 1 with models is unreadable")
    func parseRefuses() {
        #expect(ModelGuide.parse(Data("{}".utf8)) == nil)
        #expect(ModelGuide.parse(Data("not json".utf8)) == nil)
        #expect(ModelGuide.parse(Data(#"{"schema_version": 2, "generated_at": "2026-12-11T06:41:49Z", "models": {"a/b": {}}}"#.utf8)) == nil)
        #expect(ModelGuide.parse(Data(#"{"schema_version": 1, "generated_at": "2026-12-11T06:41:49Z", "models": {}}"#.utf8)) == nil)
        #expect(ModelGuide.parse(Data(#"{"schema_version": 1, "models": {"a/b": {}}}"#.utf8)) == nil)
    }

    @Test("ids map explicitly: Claude's dated and Vertex ids, aliases, the provider's vendor; anything else is nil")
    func mapping() throws {
        let guide = try #require(ModelGuide.parse(Self.sample))
        #expect(guide.entry(family: "gemini", model: "gemini-4-hydrogen") != nil)
        #expect(guide.entry(family: "anthropic", model: "claude-opus-5-5") != nil)
        #expect(guide.entry(family: "anthropic", model: "claude-haiku-4-5@20251001") != nil, "Vertex's @date")
        #expect(guide.entry(family: "anthropic", model: "claude-haiku-4-5-20251001") != nil, "Anthropic's dated id")
        #expect(guide.entry(family: "openai", model: "gpt-old") == guide.models["openai/gpt-6.1-sol"], "an alias")
        #expect(guide.entry(family: "deepseek", model: "deepseek-v4-pro") != nil)
        #expect(guide.entry(family: "gemini", model: "gemini-4-hydrogen-preview") == nil, "no neighbour")
        #expect(guide.entry(family: "gemini", model: "gemini-4") == nil, "no prefix")
        #expect(guide.entry(family: "anthropic", model: "gemini-4-hydrogen") == nil, "another vendor's id")
        #expect(guide.entry(family: "openrouter", model: "google/gemini-4-hydrogen") == nil, "a family with no vendor")
        // Ids the guide has under openai/ and google/, so a family with no vendor that fell back to one would match (dev-1's review).
        #expect(guide.entry(family: "openrouter", model: "gpt-6.1-sol") == nil && guide.entry(family: nil, model: "gpt-6.1-sol") == nil)
        #expect(guide.entry(family: "openrouter", model: "gemini-4-hydrogen") == nil && guide.entry(family: nil, model: "gemini-4-hydrogen") == nil)
    }

    @Test("the line names the shown axes in order, marks provisional grades, and ends with the cost tier")
    func line() throws {
        let guide = try #require(ModelGuide.parse(Self.sample))
        #expect(ModelGuide.line(try #require(guide.models["google/gemini-4-hydrogen"])) == "sw A · shell A · tools A · long A? · quick B? · $$")
        #expect(ModelGuide.line(try #require(guide.models["openai/gpt-6.1-sol"])) == "sw A? · $$$", "a provisional entry marks every grade")
        let detail = ModelGuide.detail(try #require(guide.models["google/gemini-4-hydrogen"]))
        #expect(detail.hasPrefix(ModelGuide.legend), "the legend first, where the line is hovered (the minder's review)")
        #expect(detail.contains("Effort: Keep it high.") && ModelGuide.legend.contains("S (best) to C"))
    }

    @Test("only the app fetches; a fetch caches and is fresh for a day")
    func appOnly() async throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let calls = LockedCounter()
        let feed = ModelGuideFeed(paths: paths, keychain: keychain(), download: { _ in calls.bump(); return Self.sample })
        #expect(try await feed.refresh(role: .runJob) == nil)
        #expect(try await feed.refresh(role: nil) == nil)
        #expect(calls.value == 0 && feed.cached() == nil)
        let now = Date()
        let cached = try #require(try await feed.refresh(now: now, role: .app))
        #expect(feed.cached() == cached && !feed.isStale(now: now))
        #expect(feed.isStale(now: now.addingTimeInterval(ModelPriceFeed.refreshInterval)))
    }

    @Test("a malformed, oversized or failed fetch keeps the last good cache")
    func keepsLastGood() async throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let item = keychain()
        let good = try #require(try await ModelGuideFeed(paths: paths, keychain: item, download: { _ in Self.sample }).refresh(role: .app))
        struct Down: Error {}
        let cases: [(@Sendable (URL) async throws -> Data, ModelPriceFeed.FetchError?)] = [
            ({ _ in Data(#"{"schema_version": 1}"#.utf8) }, .unparseable),
            ({ _ in Data(count: ModelGuideFeed.maxBytes + 1) }, .tooLarge),
            ({ _ in throw Down() }, nil),
        ]
        for (download, expected) in cases {
            let bad = ModelGuideFeed(paths: paths, keychain: item, download: download)
            do { try await bad.refresh(role: .app); Issue.record("the fetch should have failed") } catch {
                if let expected { #expect(error as? ModelPriceFeed.FetchError == expected) }
            }
            #expect(bad.cached() == good)
        }
    }

    @Test("a cache whose checksum doesn't match, or with no Keychain to check it, is ignored")
    func checksum() async throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let feed = ModelGuideFeed(paths: paths, keychain: keychain(), download: { _ in Self.sample })
        try await feed.refresh(role: .app)
        #expect(feed.cached() != nil)
        #expect(ModelGuideFeed(paths: paths, keychain: nil).cached() == nil)
        var bytes = try Data(contentsOf: feed.cacheURL)
        bytes.append(contentsOf: Array(" ".utf8))
        try bytes.write(to: feed.cacheURL)
        #expect(feed.cached() == nil && feed.isStale())
        #expect(ModelGuideBook(feed: feed).guide == nil)
    }

    @Test("a failed refresh leaves the book's guide; a good one replaces it")
    func bookRefresh() async throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let item = keychain()
        let empty = ModelGuideBook(feed: ModelGuideFeed(paths: paths, keychain: item, download: { _ in Data("{}".utf8) }))
        await empty.refreshNow(role: .app)
        #expect(empty.guide == nil)
        let book = ModelGuideBook(feed: ModelGuideFeed(paths: paths, keychain: item, download: { _ in Self.sample }))
        await book.refreshNow(role: .app)
        #expect(book.entry(family: "gemini", model: "gemini-4-hydrogen") != nil)
        let after = ModelGuideBook(feed: ModelGuideFeed(paths: paths, keychain: item, download: { _ in throw CancellationError() }))
        await after.refreshNow(role: .app)
        #expect(after.entry(family: "gemini", model: "gemini-4-hydrogen") != nil, "the cache written before still reads")
    }

    @Test("loading and refreshing the guide writes no setting")
    func changesNoSetting() async throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let name = "iris-modelguide-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        let config = ConfigManager(store: store)
        config.geminiModelEasy = "gemini-4-hydrogen"
        let before = store.dictionaryRepresentation().keys.sorted()
        let beforeModel = config.geminiModelEasy
        let book = ModelGuideBook(feed: ModelGuideFeed(paths: paths, keychain: keychain(), download: { _ in Self.sample }))
        await book.refreshNow(role: .app)
        _ = book.entry(family: "gemini", model: config.geminiModelEasy)
        #expect(store.dictionaryRepresentation().keys.sorted() == before && config.geminiModelEasy == beforeModel)
    }
}

/// With no guide (none cached, a failed fetch, a malformed feed) the line paints nothing, so the
/// picker and the tier fields look as they did before #1696; with one it paints the grades.
@MainActor
@Suite("Model guide line rendering", .timeLimit(.minutes(1)))
struct ModelGradeLineRenderTests {
    /// A field as Settings stacks it, with and without the line beneath, so the comparison is the
    /// layout the person sees and not the line alone (an empty one takes no space at all).
    private func field(_ line: some View) -> Int {
        ViewHost(size: CGSize(width: 420, height: 80)) {
            VStack(alignment: .leading) { Text("Easy Subagent Model"); line }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.snapshot()
    }

    @Test("no guide or an unknown id leaves the field exactly as before; a known id adds the line")
    func paints() throws {
        let guide = try #require(ModelGuide.parse(ModelGuideTests.sample))
        let none = ModelGuideBook(feed: nil)
        let known = ModelGuideBook(feed: nil, guide: guide)
        let before = field(EmptyView())
        #expect(field(ModelGradeLine(family: "gemini", model: "gemini-4-hydrogen", book: none)) == before)
        #expect(field(ModelGuideSourceLine(book: none)) == before)
        #expect(field(ModelGradeLine(family: "gemini", model: "gemini-9", book: known)) == before)
        #expect(field(ModelGradeLine(family: "gemini", model: "gemini-4-hydrogen", book: known)) != before)
        #expect(field(ModelGuideSourceLine(book: known)) != before)
    }
}
