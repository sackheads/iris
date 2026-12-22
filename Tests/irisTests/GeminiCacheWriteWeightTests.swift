import Testing
import Foundation
@testable import IrisKit

/// #1701: from 2027-01-12T00:00Z Google bills Gemini 4's implicit cache writes at 1.25x input, and Gemini reports no
/// write count, so a Gemini 4 model's uncached prompt tokens weigh 1.25 from that instant. Nothing else moves.
@Suite("Gemini 4 cache-write weight (#1701)")
struct GeminiCacheWriteWeightTests {
    private let start = CostWeights.geminiCacheWriteChargeStart
    // 10k uncached, 10k read, 100 output.
    private let usage = UsageComponents(prompt: 20_000, output: 100, cacheRead: 10_000)

    @Test("the charge starts at 2027-01-12T00:00:00Z")
    func startInstant() {
        #expect(ISO8601DateFormatter().string(from: start) == "2027-01-12T00:00:00Z")
    }

    @Test("a Gemini 4 model's uncached input weighs 1 before the date and 1.25 from it")
    func gemini4AcrossTheDate() {
        let before = CostWeights.weighted(usage, provider: "Gemini", model: "gemini-4-hydrogen", now: start.addingTimeInterval(-1))
        let from = CostWeights.weighted(usage, provider: "Gemini", model: "gemini-4-hydrogen", now: start)
        #expect(before == 10_000 + 1_000 + 500)
        #expect(from == 12_500 + 1_000 + 500)
    }

    @Test("Gemini 3.x, other providers and a lookalike id are unchanged after the date",
          arguments: [("Gemini", "gemini-3.1-flash-lite"), ("Gemini", "gemini-3.5-flash"), ("Gemini", "gemini-40-x"),
                      ("Gemini", nil), ("OpenAI", "gemini-4-hydrogen"), ("Anthropic", "claude-opus-5-5")] as [(String, String?)])
    func othersUnchanged(provider: String, model: String?) {
        let later = start.addingTimeInterval(86_400 * 30)
        #expect(CostWeights.weighted(usage, provider: provider, model: model, now: later)
                == CostWeights.weighted(usage, provider: provider, model: model, now: start.addingTimeInterval(-1)))
        #expect(CostWeights.uncachedWeight(provider: provider, model: model, now: later) == 1)
    }

    @Test("every spelling of a Gemini 4 id counts, none of a 3.x one does")
    func gemini4Ids() {
        for id in ["gemini-4-hydrogen", "GEMINI-4-NEON", "models/gemini-4-carbon", "publishers/google/models/gemini-4-neon@001",
                   "gemini-4.1-flash", "gemini-4",
                   // Google lists Helium under Gemini 4, though its id doesn't say so.
                   "gemini-helium", "models/gemini-helium", "GEMINI-HELIUM"] {
            #expect(CostWeights.isGemini4(id), "\(id)")
        }
        for id in ["gemini-3.8-flash", "gemini-40", "gemini-4x", "models/gemini-3.1-pro-preview", "gemma-4-it", "",
                   // Named exactly, never by a prefix: no neighbour of Helium's, and no other unnumbered Gemini.
                   "gemini-helium-preview", "gemini-heliumx", "gemini-flash-latest"] {
            #expect(!CostWeights.isGemini4(id), "\(id)")
        }
    }

    /// dev-3's review: a routed call (subagent, profile turn, the guard's or Vibecop's route) is charged through
    /// `PriceBook.charge`'s dollars, not `weighted`, so the weight has to reach that path too.
    @Test("a routed Gemini 4 call is charged 1.25x on uncached input from the date; a routed 3.x call is not")
    func routedCharge() {
        let fable = (provider: LLMProvider.anthropic.rawValue, model: "claude-fable-5-1")
        let million = UsageComponents(prompt: 1_000_000)
        func weighted(_ model: String, _ now: Date) -> Int {
            PriceBook.snapshotOnly.charge(million, pricing: DelegatedPricing(providerId: "gemini", model: model, family: "gemini"),
                                          primaryProvider: fable.provider, primaryModel: fable.model, now: now).weighted
        }
        // Hydrogen's $1.50 per 1M input over Fable's $10: 150,000 weighted, then 187,500.
        #expect(weighted("gemini-4-hydrogen", start.addingTimeInterval(-1)) == 150_000)
        #expect(weighted("gemini-4-hydrogen", start) == 187_500)
        #expect(weighted("gemini-3.5-flash", start) == weighted("gemini-3.5-flash", start.addingTimeInterval(-1)))
    }

    @Test("the provider rate table is untouched: Gemini writes stay 0")
    func ratesUntouched() {
        #expect(CostWeights.rates(for: "Gemini") == .init(read: 0.1, write5m: 0, write1h: 0))
    }
}
