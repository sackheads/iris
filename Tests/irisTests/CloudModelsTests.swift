import Testing
import Foundation
@testable import IrisKit

/// #1346: `CloudModels` is the one list a paid run reads, and a paid row needs a current listed price. The expiry and
/// age rules run on a catalog of their own; the shipped table is checked for structure only, never against a clock,
/// so a re-pin can't break these tests and CI can't go red by the calendar (planner, #1346 review).
@Suite("CloudModels: one row per paid model, each with a current listed price (#1346)")
struct CloudModelsTests {
    private static func day(_ s: String) -> Date { CloudModels.parse(s)!.addingTimeInterval(12 * 3600) }

    /// A table of its own: one dated row, one undated, a price list from 2030-06-01.
    private static let fake = CloudModels.Catalog(
        rows: [CloudModels.Row(provider: .gemini, id: "gemini-3.8-flash", priceValidUntil: "2030-06-30"),
               CloudModels.Row(provider: .anthropic, id: "claude-opus-5-5")],
        asOf: "2030-06-01", prices: .snapshot)

    // MARK: the shipped table, structure only

    @Test("every shipped row resolves a price, its date parses, and each provider has exactly one bench primary")
    func shippedStructure() {
        for row in CloudModels.rows {
            #expect(EvalCost.rates(provider: row.provider, model: row.id) != nil, "\(row.id) has no snapshot price")
            if let until = row.priceValidUntil { #expect(CloudModels.parse(until) != nil, "\(row.id): \(until) is not yyyy-MM-dd") }
        }
        #expect(Set(CloudModels.rows.map { "\($0.provider)/\($0.id)" }).count == CloudModels.rows.count, "one row per model")
        for provider in Set(CloudModels.rows.map(\.provider)) where CloudModels.rows.contains(where: { $0.provider == provider && $0.bench != .no }) {
            #expect(CloudModels.rows.filter { $0.provider == provider && $0.bench == .primary }.count == 1, "\(provider)")
        }
        #expect(CloudModels.parse(ModelPriceSnapshot.asOf) != nil)
    }

    /// #1351 and dev-2's #1468 review: the probe measures the guard at the level the product's tier 3 would send.
    @Test("the probe's canary: a named level wins, else the row's guard level, else none; never the bench agent's")
    func probeThinkingLevel() {
        #expect(GuardProbeFixtures.probeThinkingLevel(named: nil, model: "gemini-4-hydrogen") == "low")
        #expect(GuardProbeFixtures.probeThinkingLevel(named: "medium", model: "gemini-4-hydrogen") == "medium")
        let benchOnly = CloudModels.Catalog(rows: [CloudModels.Row(provider: .gemini, id: "gemini-x", bench: .primary, thinkingLevel: "medium")],
                                            asOf: CloudModels.shipped.asOf, prices: CloudModels.shipped.prices)
        #expect(GuardProbeFixtures.probeThinkingLevel(named: nil, model: "gemini-x", catalog: benchOnly) == nil)
        #expect(GuardProbeFixtures.probeThinkingLevel(named: nil, model: "not-listed") == nil)
    }

    @Test("the bench takes gemini-helium (primary, at medium), gemini-4-hydrogen and gemini-3.8-flash (baselines), claude-opus-5-6 (primary) and claude-opus-5-5 (its baseline)")
    func benchModels() {
        #expect(BenchCloudTarget.allowed == ["gemini-helium": .gemini, "gemini-4-hydrogen": .gemini, "gemini-3.8-flash": .gemini,
                                             "claude-opus-5-6": .anthropic, "claude-opus-5-5": .anthropic])
        // Brian, 2026-12-21: Helium is the primary, at Hydrogen's levels; Hydrogen stays a bench arm.
        #expect(CloudModels.row(provider: .gemini, id: "gemini-helium")?.bench == .primary)
        #expect(CloudModels.row(provider: .gemini, id: "gemini-helium")?.thinkingLevel == "medium")
        #expect(CloudModels.row(provider: .gemini, id: "gemini-helium")?.guardThinkingLevel == "low")
        #expect(CloudModels.row(provider: .gemini, id: "gemini-4-hydrogen")?.bench == .allowed)
        #expect(CloudModels.row(provider: .anthropic, id: "claude-opus-5-6")?.bench == .primary)
        #expect(CloudModels.row(provider: .anthropic, id: "claude-opus-5-5")?.bench == .allowed)
        #expect(CloudModels.row(provider: .gemini, id: "gemini-4-hydrogen")?.thinkingLevel == "medium")
        // #1351: as a guard, low; the bench's agent above keeps medium.
        #expect(CloudModels.row(provider: .gemini, id: "gemini-4-hydrogen")?.guardThinkingLevel == "low")
        #expect(CloudModels.row(provider: .gemini, id: "gemini-3.8-flash")?.bench == .allowed)
    }

    /// The snapshot is LiteLLM's table; Google's own page is the authority. "$1.50" input, "$7.50" output (thinking
    /// included), "$0.075" context caching, per 1M tokens, Standard paid tier: https://aistudio.google.com/docs/pricing,
    /// fetched 2026-11-23. A drift in a later re-pin shows up here, in review.
    /// Brian, 2026-12-21: Helium is priced as Hydrogen is, "$1.50" input, "$7.50" output, "$0.075" caching, per 1M
    /// tokens, Standard paid tier (https://aistudio.google.com/docs/pricing, via the planner). The snapshot is LiteLLM's.
    @Test("the snapshot's gemini-helium price is Google's listed one, and a paid run on it isn't refused")
    func heliumMatchesTheDocs() throws {
        let r = try #require(EvalCost.rates(provider: .gemini, model: "gemini-helium"))
        #expect(r.input == 1.5e-06 && r.output == 7.5e-06 && r.cacheRead == 7.5e-08, "\(r)")
        let asOf = try #require(CloudModels.parse(ModelPriceSnapshot.asOf))
        #expect(CloudModels.paidRefusal(provider: .gemini, id: "gemini-helium", now: asOf) == nil)
    }

    @Test("the snapshot's gemini-4-hydrogen price is Google's listed one")
    func hydrogenMatchesTheDocs() throws {
        let r = try #require(EvalCost.rates(provider: .gemini, model: "gemini-4-hydrogen"))
        #expect(r.input == 1.5e-06 && r.output == 7.5e-06 && r.cacheRead == 7.5e-08, "\(r)")
    }

    /// #1592: the easy tier's default canaries have rows, so a paid run of either is allowed, and the snapshot carries
    /// the providers' listed prices (Anthropic's pricing page, "$1 / MTok" and "$5 / MTok"; Google's Standard paid tier,
    /// "$0.25" and "$1.50" per 1M tokens, fetched 2026-12-07). Checked on the snapshot's own day, never the calendar.
    @Test("the shipped easy-tier defaults, the cloud canary's fallback, are listed at the providers' prices (#1592)")
    func easyTierDefaultsListed() throws {
        let day = Self.day(ModelPriceSnapshot.asOf)
        for (provider, id) in [(LLMProvider.anthropic, "claude-haiku-4-5-20251001"), (.gemini, "gemini-3.1-flash-lite")] {
            #expect(CloudModels.row(provider: provider, id: id) != nil, "\(id)")
            #expect(CloudModels.paidRefusal(provider: provider, id: id, now: day) == nil, "\(id)")
        }
        let haiku = try #require(EvalCost.rates(provider: .anthropic, model: "claude-haiku-4-5-20251001"))
        #expect(haiku.input == 1e-06 && haiku.output == 5e-06, "\(haiku)")
        let lite = try #require(EvalCost.rates(provider: .gemini, model: "gemini-3.1-flash-lite"))
        #expect(lite.input == 2.5e-07 && lite.output == 1.5e-06, "\(lite)")
    }

    /// #1350: Google's list price for gemini-4-carbon and -argon doubled on 2026-12-01, "$4.00" input and "$20.00" output
    /// per 1M tokens (https://aistudio.google.com/docs/pricing, Standard paid tier, as quoted in #1350), and the snapshot
    /// pinned at LiteLLM 5dc614df5a14 carries it, cache reads included. Neither row is dated any more, so a paid run on
    /// either goes ahead with the shipped list.
    @Test("gemini-4-carbon and -argon are at Google's doubled price and run again (#1350)")
    func carbonArgonRepinned() throws {
        for id in ["gemini-4-carbon", "gemini-4-argon"] {
            let r = try #require(EvalCost.rates(provider: .gemini, model: id))
            #expect(r.input == 4e-06 && r.output == 2e-05 && r.cacheRead == 2e-07, "\(id): \(r)")
            #expect(CloudModels.row(provider: .gemini, id: id)?.priceValidUntil == nil, "\(id)")
            #expect(CloudModels.paidRefusal(provider: .gemini, id: id, now: Self.day("2026-12-02"), catalog: CloudModels.shipped) == nil, "\(id)")
        }
        #expect(CloudModels.row(provider: .gemini, id: "gemini-3.8-flash")?.priceValidUntil == "2026-12-31",
                "the Flashes' rise is 2027-01-01, still ahead")
    }

    /// #1350: the OpenAI rows the 2026-12-01 pin moved, as LiteLLM 5dc614df5a14 lists them (not checked against OpenAI's
    /// own page): $5 input, $30 output, $0.50 cache read, $6.25 cache write per 1M tokens, up from $4/$20/$0.40/$5.
    @Test("the OpenAI rows the 2026-12-01 pin raised carry LiteLLM's new price (#1350)")
    func openAIRowsRepinned() throws {
        for id in ["gpt-5.6", "gpt-5.6-sol", "daybreak-blue-latest", "gpt-daybreak-blue-latest"] {
            let r = try #require(EvalCost.rates(provider: .openai, model: id, openAIBaseURL: "https://api.openai.com/v1"))
            #expect(r.input == 5e-06 && r.output == 3e-05 && r.cacheRead == 5e-07 && r.cacheWrite == 6.25e-06, "\(id): \(r)")
        }
    }

    // MARK: the rules, on a table of their own

    @Test("a listed model with a current price and a fresh list runs, through the last valid day")
    func currentRuns() {
        #expect(CloudModels.paidRefusal(provider: .gemini, id: "gemini-3.8-flash", now: Self.day("2030-06-02"), catalog: Self.fake) == nil)
        #expect(CloudModels.paidRefusal(provider: .gemini, id: "gemini-3.8-flash", now: Self.day("2030-06-30"), catalog: Self.fake) == nil)
        #expect(CloudModels.paidRefusal(provider: .anthropic, id: "claude-opus-5-5", now: Self.day("2030-07-16"), catalog: Self.fake) == nil,
                "day 45 of the list still runs")
    }

    @Test("refused: a model with no row, a price past its date, a list more than 45 days old")
    func refusals() throws {
        let noRow = try #require(CloudModels.paidRefusal(provider: .gemini, id: "gemini-made-up-9", now: Self.day("2030-06-02"), catalog: Self.fake))
        #expect(noRow.contains("not in CloudModels.rows") && noRow.contains("--max-dollars can't be enforced"))
        let dated = try #require(CloudModels.paidRefusal(provider: .gemini, id: "gemini-3.8-flash", now: Self.day("2030-07-01"), catalog: Self.fake))
        #expect(dated.contains("valid through 2030-06-30"), "\(dated)")
        let stale = try #require(CloudModels.paidRefusal(provider: .anthropic, id: "claude-opus-5-5", now: Self.day("2030-07-17"), catalog: Self.fake))
        #expect(stale.contains("more than 45 days ago"), "\(stale)")
    }

    @Test("a row the price list lacks is refused, not charged at a guess")
    func unpricedRowRefused() throws {
        let unpriced = CloudModels.Catalog(rows: Self.fake.rows, asOf: "2030-06-01", prices: PriceTable(parsing: ""))
        let why = try #require(CloudModels.paidRefusal(provider: .gemini, id: "gemini-3.8-flash", now: Self.day("2030-06-02"), catalog: unpriced))
        #expect(why.contains("no listed price for gemini/gemini-3.8-flash"))
    }

    @Test("a bench run past its row's date is refused before the ledger reserves anything")
    func benchReserveRefusesPastTheDate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1346b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("ledger.jsonl").path
        let ledger = try SpendLedger(path: path, arm: "a", cap: 3)
        let target = BenchCloudTarget(provider: .gemini, model: "gemini-3.8-flash", canary: .bypassed, maxDollars: 3, ledgerPath: path)
        guard case .refused(let why) = try BenchCloudTarget.reserveRun(target, in: ledger, now: Self.day("2030-07-01"), catalog: Self.fake) else {
            Issue.record("a run past its price date reserved"); return
        }
        #expect(why.contains("valid through 2030-06-30"))
        #expect(try ledger.total() == 0, "nothing reserved")
        guard case .reserved = try BenchCloudTarget.reserveRun(target, in: ledger, now: Self.day("2030-06-02"), catalog: Self.fake) else {
            Issue.record("a current run was refused"); return
        }
    }
}
