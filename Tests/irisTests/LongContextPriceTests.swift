import Testing
import Foundation
@testable import IrisKit

/// #1607: a model whose request costs more once its whole prompt is over a size (Claude Haiku 5.5 over 100K
/// tokens; Gemini 3.1 Pro over 200K; GPT-5.6 over 272K) is charged that price per request, never on a total.
@Suite("Long-context prices (#1607)")
struct LongContextPriceTests {
    private var haiku: TokenRates { PriceTable.snapshot.rate(family: "anthropic", model: "claude-haiku-5-5")! }
    private func rate(_ r: TokenRates) -> ResolvedRate { ResolvedRate(rates: r, source: .snapshot, asOf: "2026-12-01", estimated: false) }

    @Test("the snapshot carries Haiku 5.5's published tier, and Gemini 3.1 Pro's and GPT-5.6's")
    func snapshotTiers() throws {
        // platform.claude.com/docs/en/about-claude/pricing: $0.10/$0.50/$0.01/$0.125 up to 100,000 tokens, $0.50/$2.50/$0.05/$0.625 over.
        #expect(haiku.input == 1e-7 && haiku.output == 5e-7)
        #expect(haiku.longContext == LongContextRates(above: 100_000, input: 5e-7, output: 2.5e-6, cacheRead: 5e-8, cacheWrite: 6.25e-7))
        let pro = try #require(PriceTable.snapshot.rate(family: "gemini", model: "gemini-3.1-pro-preview")?.longContext)
        #expect(pro == LongContextRates(above: 200_000, input: 4e-6, output: 1.8e-5, cacheRead: 4e-7, cacheWrite: nil))
        #expect(PriceTable.snapshot.rate(family: "openai", model: "gpt-5.6-sol")?.longContext?.above == 272_000)
        #expect(PriceTable.snapshot.rate(family: "anthropic", model: "claude-sonnet-5-5")?.longContext == nil, "a model with no tier has none")
    }

    @Test("a request at the threshold pays the base price; one token over pays the long-context price")
    func eitherSide() {
        #expect(haiku.forPrompt(100_000) == TokenRates(input: 1e-7, output: 5e-7, cacheRead: 1e-8, cacheWrite: 1.25e-7))
        #expect(haiku.forPrompt(100_001) == TokenRates(input: 5e-7, output: 2.5e-6, cacheRead: 5e-8, cacheWrite: 6.25e-7))
        #expect(haiku.forPrompt(5).longContext == nil, "the base price comes back flat too, so a bucket holds one price")
    }

    @Test("a tier field the provider doesn't give is the base rate's")
    func missingTierField() {
        let r = TokenRates(input: 2e-6, output: 1.2e-5, cacheRead: 2e-7, cacheWrite: 3e-6,
                           longContext: LongContextRates(above: 200_000, input: 4e-6, output: 1.8e-5))
        #expect(r.forPrompt(200_001) == TokenRates(input: 4e-6, output: 1.8e-5, cacheRead: 2e-7, cacheWrite: 3e-6))
    }

    @Test("a call is priced by its whole prompt, cache reads and writes included, and gets its own bucket")
    func perCallWithCache() {
        var usage = TokenUsage()
        // 10K uncached + 80K read + 15K written = 105K: over 100K, though no single kind is.
        let long = UsageMetadata(promptTokenCount: 105_000, candidatesTokenCount: 1_000, totalTokenCount: 106_000,
                                 cacheReadTokens: 80_000, cacheWriteTokens: 15_000)
        usage.record(long, provider: "Anthropic", model: "claude-haiku-5-5", rate: rate(haiku))
        #expect(usage.byModel.count == 1)
        #expect(usage.byModel[0].rates == haiku.forPrompt(100_001))
        // 105K tokens: 10K uncached at $0.50, 80K read at $0.05, 15K written at $0.625, 1K out at $2.50, per MTok.
        let dollars = ModelPricing.dollars(usage.byModel[0].usage.components, usage.byModel[0].rates)
        #expect(abs(dollars - (10_000 * 5e-7 + 80_000 * 5e-8 + 15_000 * 6.25e-7 + 1_000 * 2.5e-6)) < 1e-12)
    }

    @Test("many small calls never cross a threshold their total does")
    func totalsDontCross() {
        var usage = TokenUsage()
        for _ in 0..<3 {
            usage.record(UsageMetadata(promptTokenCount: 60_000, candidatesTokenCount: 100, totalTokenCount: 60_100),
                         provider: "Anthropic", model: "claude-haiku-5-5", rate: rate(haiku))
        }
        #expect(usage.byModel.count == 1, "one bucket, at the base price")
        #expect(usage.byModel[0].usage.promptTokenCount == 180_000)
        #expect(usage.byModel[0].rates == haiku.forPrompt(0))
        let one = UsageMetadata(promptTokenCount: 150_000, candidatesTokenCount: 100, totalTokenCount: 150_100)
        usage.record(one, provider: "Anthropic", model: "claude-haiku-5-5", rate: rate(haiku))
        #expect(usage.byModel.count == 2, "the long call gets a bucket of its own, at the long-context price")
        #expect(usage.byModel[1].rates == haiku.forPrompt(150_000))
    }

    @Test("a delegated charge prices a summed usage flat: the tier comes from how its calls were summed, never from the total")
    func delegatedChargeFlat() {
        let book = PriceBook.snapshotOnly
        let haikuRoute = DelegatedPricing(providerId: "anthropic", model: "claude-haiku-5-5", family: "anthropic")
        func weighted(_ prompt: Int, long: Bool) -> Int {
            book.charge(UsageComponents(prompt: prompt, output: 0), pricing: haikuRoute, longContext: long,
                        primaryProvider: "Anthropic", primaryModel: "claude-fable-5-1").weighted
        }
        // Fable's input is $10/MTok: 120K at Haiku's $0.10 is $0.012, 1,200 weighted; at $0.50, 6,000.
        #expect((1_200...1_201).contains(weighted(120_000, long: false)), "a 120K total of small calls stays at the base price")
        #expect((6_000...6_001).contains(weighted(120_000, long: true)))
    }

    @Test("an old six-field row parses as before; an eleven-field row carries its tier")
    func parsing() {
        let table = PriceTable(parsing: """
            anthropic|old|1e-06|5e-06|1e-07|1.25e-06
            anthropic|tiered|1e-07|5e-07|1e-08||100000|5e-07|2.5e-06||
            """)
        #expect(table.rate(family: "anthropic", model: "old") == TokenRates(input: 1e-6, output: 5e-6, cacheRead: 1e-7, cacheWrite: 1.25e-6))
        #expect(table.rate(family: "anthropic", model: "tiered")?.longContext
                == LongContextRates(above: 100_000, input: 5e-7, output: 2.5e-6, cacheRead: nil, cacheWrite: nil))
    }

    @Test("the live feed reads the plain tier fields, as the generator does, and not the batch or duration variants")
    func feedParse() throws {
        let json = Data("""
            {"claude-haiku-5-5": {"litellm_provider": "anthropic", "mode": "chat",
               "input_cost_per_token": 1e-07, "output_cost_per_token": 5e-07, "cache_read_input_token_cost": 1e-08,
               "cache_creation_input_token_cost": 1.25e-07,
               "input_cost_per_token_above_100k_tokens": 5e-07, "output_cost_per_token_above_100k_tokens": 2.5e-06,
               "cache_read_input_token_cost_above_100k_tokens": 5e-08, "cache_creation_input_token_cost_above_100k_tokens": 6.25e-07,
               "input_cost_per_token_above_100k_tokens_batches": 9, "cache_creation_input_token_cost_above_1hr_above_100k_tokens": 9},
             "two-thresholds": {"litellm_provider": "anthropic", "mode": "chat", "input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06,
               "input_cost_per_token_above_100k_tokens": 2e-06, "output_cost_per_token_above_200k_tokens": 1e-05},
             "input-only": {"litellm_provider": "anthropic", "mode": "chat", "input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06,
               "input_cost_per_token_above_100k_tokens": 2e-06}}
            """.utf8)
        let rows = try #require(ModelPriceFeed.parse(json))
        #expect(rows["anthropic"]?["claude-haiku-5-5"] == haiku)
        #expect(rows["anthropic"]?["two-thresholds"]?.longContext == nil, "two thresholds: no tier")
        #expect(rows["anthropic"]?["input-only"]?.longContext == nil, "an output price is needed too")
    }

    @Test("a fetched tier cheaper than its base, or far dearer, fails the field check")
    func tierGuards() {
        var r = haiku
        #expect(PriceGuards.fieldsValid(r))
        r.longContext?.input = 5e-8
        #expect(!PriceGuards.fieldsValid(r), "cheaper over the threshold than under it")
        r = haiku
        r.longContext?.output = haiku.output * 11
        #expect(!PriceGuards.fieldsValid(r), "more than the band above the base")
        r = haiku
        r.longContext?.above = 0
        #expect(!PriceGuards.fieldsValid(r))
    }

    @Test("a bucket saved before tiers existed still decodes, and a flat rate saves no tier key")
    func codable() throws {
        let old = Data(#"{"input":1e-07,"output":5e-07,"cacheRead":1e-08}"#.utf8)
        #expect(try JSONDecoder().decode(TokenRates.self, from: old).longContext == nil)
        let flat = String(decoding: try JSONEncoder().encode(haiku.forPrompt(0)), as: UTF8.self)
        #expect(!flat.contains("longContext"))
    }

    @Test("a loop tick's spend pairs each bucket with its own earlier self, so a long bucket isn't measured against the base one")
    func loopTickPairsBuckets() {
        var before = TokenUsage()
        func call(_ prompt: Int) -> UsageMetadata { UsageMetadata(promptTokenCount: prompt, candidatesTokenCount: 0, totalTokenCount: prompt) }
        func spend(_ u: inout TokenUsage, _ prompt: Int) {
            u.add(call(prompt))
            u.record(call(prompt), provider: "Anthropic", model: "claude-haiku-5-5", rate: rate(haiku))
        }
        spend(&before, 50_000)                         // the base bucket
        spend(&before, 400_000)                        // the long bucket
        var after = before
        spend(&after, 150_000)                         // the tick: one more long call
        #expect(after.byModel.count == 2)
        let expected = CostWeights.weighted(UsageComponents(prompt: 150_000, output: 0), provider: "Anthropic", model: "claude-haiku-5-5")
        #expect(LoopTickRecord.weightedSpent(from: before, to: after) == expected)
    }

    @Test("a long-context bucket says so wherever it's shown, so two rows for one model don't read as a double charge")
    @MainActor func longBucketTitled() {
        var usage = TokenUsage()
        let short = UsageMetadata(promptTokenCount: 50_000, candidatesTokenCount: 0, totalTokenCount: 50_000)
        let long = UsageMetadata(promptTokenCount: 150_000, candidatesTokenCount: 0, totalTokenCount: 150_000)
        for c in [short, long] { usage.add(c); usage.record(c, provider: "Anthropic", model: "claude-haiku-5-5", rate: rate(haiku), turn: 1) }
        #expect(usage.byModel.map(\.title) == ["claude-haiku-5-5", "claude-haiku-5-5 (prompts over 100K)"])
        let cost = ConversationCost.estimate(usage: usage, provider: "Anthropic", model: "claude-haiku-5-5", book: .snapshotOnly)
        #expect(ConversationCostReport.make(usage: usage, cost: cost).models.map(\.model)
                == ["claude-haiku-5-5", "claude-haiku-5-5 (prompts over 100K)"])
        #expect(CostByTurn.make(usage: usage, cost: cost).rows.map(\.model) == ["claude-haiku-5-5", "claude-haiku-5-5 (prompts over 100K)"])
    }

    @Test("a long-context bucket survives a save and reload through the store, its title intact")
    @MainActor func longBucketSurvivesReload() throws {
        let store = try ConversationStore.inMemory()
        let app = AppState(store: store)
        app.priceBook = .snapshotOnly
        let id = app.createNewConversation(isBackground: false, select: false)
        app.updateTokenUsage(for: id, usage: UsageMetadata(promptTokenCount: 150_000, candidatesTokenCount: 0, totalTokenCount: 150_000),
                             model: (provider: "Anthropic", model: "claude-haiku-5-5"))
        app.flushSave()
        let reloaded = try #require(try store.loadAll().conversations.first { $0.id == id })
        #expect(reloaded.tokenUsage.byModel.map(\.title) == ["claude-haiku-5-5 (prompts over 100K)"])
        #expect(reloaded.tokenUsage.byModel.first?.longContextAbove == 100_000)
    }

    @Test("a bucket saved before #1607, with no longContextAbove key, decodes as an ordinary one (invariant 1)")
    func oldBucketDecodes() throws {
        let old = Data(#"""
            {"provider":"Anthropic","model":"claude-haiku-5-5","usage":{"promptTokenCount":10,"candidatesTokenCount":1,"totalTokenCount":11},
             "rates":{"input":1e-07,"output":5e-07,"cacheRead":1e-08,"cacheWrite":1.25e-07},"rateSource":"snapshot","rateEstimated":false}
            """#.utf8)
        let bucket = try JSONDecoder().decode(ModelUsageBucket.self, from: old)
        #expect(bucket.longContextAbove == nil && bucket.title == "claude-haiku-5-5" && bucket.usage.promptTokenCount == 10)
    }
}
