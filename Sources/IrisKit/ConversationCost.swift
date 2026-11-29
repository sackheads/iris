import Foundation

/// The toolbar's cost figure for a conversation (#985): its token usage at model rates. An
/// estimate, always. Rounds on a model the engine named are kept per model at the rate in force
/// when they ran (`TokenUsage.byModel`, #1057) and priced at that; the rest of the totals (a
/// conversation from before, a guard call) is priced at the model the conversation runs on now.
/// A subagent's tokens sit in its own conversation and are not added.
struct ConversationCost: Equatable {
    var dollars: Double
    var model: String
    var rate: ResolvedRate
    /// Whether the figure is the sum of per-model buckets, each at its own rate (#1057).
    var hasLedger = false

    /// `provider` is an `LLMProvider` raw value ("Anthropic"); the price list keys families in lower case.
    /// `openAIBaseURL`: where the OpenAI provider sends its calls, which decides its price family (#1355).
    static func estimate(usage: TokenUsage, provider: String, model: String, openAIBaseURL: String = "",
                         book: PriceBook = .shared) -> ConversationCost {
        let rate = book.resolve(family: PriceFamily.of(providerName: provider, openAIBaseURL: openAIBaseURL), model: model, side: .primary)
        return estimate(usage: usage, model: model, rate: rate)
    }

    /// `estimate`, at a rate already resolved: a profile's routed model's (#1429 slice 3).
    static func estimate(usage: TokenUsage, model: String, rate: ResolvedRate) -> ConversationCost {
        // #1057: what a model spent is priced at the rate it was spent at; the rest, at the current model.
        let dollars = usage.byModel.reduce(ModelPricing.dollars(usage.unattributed.components, rate.rates)) {
            $0 + ModelPricing.dollars($1.usage.components, $1.rates)
        }
        return ConversationCost(dollars: dollars, model: model, rate: rate, hasLedger: !usage.byModel.isEmpty)
    }

    /// "~$0.42", or "<$0.01" below a cent. The tilde stays on every figure: it is never exact.
    var label: String {
        if dollars <= 0 { return "$0.00" }
        return dollars < 0.01 ? "<$0.01" : String(format: "~$%.2f", dollars)
    }

    /// Where the rate came from, as the hover and the breakdown both say it.
    var rateSourceNote: String {
        switch rate.source {
        case .snapshot: return "price list of \(rate.asOf ?? "unknown date")"
        case .loopback: return "a server on this Mac: no charge"
        default: return rate.source.rawValue
        }
    }

    var help: String {
        var text = "Estimated cost: this conversation's tokens at \(model)'s rates (\(rateSourceNote))"
        text += hasLedger
            ? ". Each model's tokens are priced at its own rate when it spent them; any not attributed to a model are priced at the current model. Subagents are not included."
            : ". The whole conversation is priced at its current model, and subagents are not included."
        if rate.estimated { text += " No exact rate is known for this model: \(rate.note ?? "a fallback rate stands in")." }
        return text
    }
}

/// The toolbar figure taken apart by token type (#1011): the same four terms `ModelPricing.dollars`
/// adds, each as tokens x rate, so the lines sum to the figure and a person can set them beside an
/// invoice. A conversation with a per-model ledger breaks down into one section per model, then
/// one for what no model was recorded for; its per-turn costs are `CostByTurn` (#1146).
struct CostBreakdown: Equatable {
    struct Line: Equatable {
        enum Kind: Equatable { case input, cacheRead, cacheWrite, output }
        var kind: Kind
        var label: String
        /// nil when the provider reported no figure for this kind (not the same as zero).
        var tokens: Int?
        /// Dollars per million tokens, as billed for this line.
        var ratePerMTok: Double
        var dollars: Double
        /// Why this line's rate is not the plain one, when it is not.
        var note: String? = nil
    }

    /// One model's lines, at the rates it was spent at (#1057).
    struct Section: Equatable {
        var title: String
        var rateSourceNote: String
        var lines: [Line]
        var total: Double
        var note: String? = nil
    }

    /// The conversation's lines at one rate: all of it when no ledger was kept, else empty and `sections` speaks.
    var lines: [Line]
    /// Per model, then what no model was recorded for; empty for a conversation with no ledger.
    var sections: [Section] = []
    var total: Double
    var model: String
    var rateSourceNote: String
    /// What the figure does not say, in the words the popover shows. Never empty: it is an estimate.
    var caveats: [String]

    /// The four lines `ModelPricing.dollars` adds, for `usage` at `r`.
    static func lines(usage: TokenUsage, rates r: TokenRates) -> [Line] {
        let u = usage.components
        // The same arithmetic as `ModelPricing.dollars`, term by term.
        let uncached = max(0, u.prompt - u.cacheRead - u.cacheWrite)
        let writeRate = r.cacheWrite ?? r.input
        return [
            Line(kind: .input, label: "Input (not cached)", tokens: uncached, ratePerMTok: r.input * 1e6,
                 dollars: Double(uncached) * r.input),
            Line(kind: .cacheRead, label: "Cache read", tokens: usage.cacheReadTokenCount, ratePerMTok: r.cacheRead * 1e6,
                 dollars: Double(u.cacheRead) * r.cacheRead),
            Line(kind: .cacheWrite, label: "Cache write", tokens: usage.cacheWriteTokenCount, ratePerMTok: writeRate * 1e6,
                 dollars: Double(u.cacheWrite) * writeRate,
                 note: r.cacheWrite == nil ? "No cache-write rate is known, so these are priced as input." : nil),
            Line(kind: .output, label: "Output", tokens: u.output, ratePerMTok: r.output * 1e6,
                 dollars: Double(u.output) * r.output,
                 note: u.output > usage.candidatesTokenCount
                     ? "Includes \(tokens(u.output - usage.candidatesTokenCount)) thinking tokens (the provider's total minus the prompt), billed as output." : nil),
        ]
    }

    private static func section(title: String, usage: TokenUsage, rate: ResolvedRate, note: String? = nil) -> Section {
        let lines = lines(usage: usage, rates: rate.rates)
        var notes = [note].compactMap { $0 }
        if rate.estimated { notes.append("No exact rate is known: \(rate.note ?? "a fallback rate stands in").") }
        if (usage.cacheWrite1hTokenCount ?? 0) > 0 {
            notes.append("\(tokens(usage.cacheWrite1hTokenCount)) cache-write tokens were 1-hour writes, which bill above the rate used here.")
        }
        let source = rate.source == .snapshot ? "price list of \(rate.asOf ?? "unknown date")"
            : rate.source == .loopback ? "a server on this Mac: no charge" : rate.source.rawValue
        return Section(title: title, rateSourceNote: source, lines: lines, total: lines.reduce(0) { $0 + $1.dollars },
                       note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    static func make(usage: TokenUsage, cost: ConversationCost) -> CostBreakdown {
        let r = cost.rate.rates
        var caveats = ["Subagents' tokens sit in their own conversations and are not included."]
        if !usage.byModel.isEmpty {
            // #1057: each model at the rate it was spent at; what was never attributed at the current model.
            var sections = usage.byModel.map { section(title: $0.model, usage: $0.usage, rate: $0.rate) }
            let rest = usage.unattributed
            if rest.totalTokenCount > 0 || rest.promptTokenCount > 0 {
                sections.append(section(title: "Not attributed to a model", usage: rest, rate: cost.rate,
                                        note: "Earlier usage, or usage with no model recorded (guard checks), priced at \(cost.model)'s rates."))
            }
            caveats.insert("An estimate, not a bill. Each model's tokens are priced at the rate in force when they were spent.", at: 0)
            if cost.rate.estimated { caveats.append("No exact rate is known for \(cost.model): \(cost.rate.note ?? "a fallback rate stands in").") }
            return CostBreakdown(lines: [], sections: sections, total: sections.reduce(0) { $0 + $1.total }, model: cost.model,
                                 rateSourceNote: cost.rateSourceNote, caveats: caveats)
        }
        let lines = lines(usage: usage, rates: r)
        caveats.insert("An estimate, not a bill. The whole conversation is priced at \(cost.model)'s rates, its current model: a tier switched mid-conversation reprices all of it.", at: 0)
        if (usage.cacheWrite1hTokenCount ?? 0) > 0 {
            caveats.append("\(tokens(usage.cacheWrite1hTokenCount)) of the cache-write tokens were 1-hour writes, which bill above the rate used here.")
        }
        if cost.rate.estimated {
            caveats.append("No exact rate is known for this model: \(cost.rate.note ?? "a fallback rate stands in").")
        }
        return CostBreakdown(lines: lines, total: lines.reduce(0) { $0 + $1.dollars }, model: cost.model,
                             rateSourceNote: cost.rateSourceNote, caveats: caveats)
    }

    // Fixed formatting, so the figures read the same on every Mac and a test can pin them.
    private static func number(_ value: Double, minFraction: Int, maxFraction: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.minimumFractionDigits = minFraction
        f.maximumFractionDigits = maxFraction
        return f.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// A line's cost as shown: a dash where the provider reported no tokens for it (not the same
    /// as a reported zero), so "not reported" never sits beside a "$0.00" that reads as a measurement.
    static func cost(of line: Line) -> String { line.tokens == nil ? "\u{2014}" : money(line.dollars) }

    static func tokens(_ n: Int?) -> String { n.map { number(Double($0), minFraction: 0, maxFraction: 0) } ?? "not reported" }

    static func rate(_ perMTok: Double) -> String { "$" + number(perMTok, minFraction: 2, maxFraction: 4) + "/MTok" }

    /// Dollars to the precision a line needs: four decimals under a dollar, so a cache read worth
    /// a hundredth of a cent still shows; a zero is "$0.00".
    static func money(_ d: Double) -> String {
        if d <= 0 { return "$0.00" }
        if d < 0.0001 { return "<$0.0001" }
        return "$" + (d < 1 ? number(d, minFraction: 4, maxFraction: 4) : number(d, minFraction: 2, maxFraction: 2))
    }
}

extension AppState {
    /// The toolbar's cost for `conversationId`, at the model it runs on now: its profile's, priced as its route
    /// (#1429 slice 3), else its tier's.
    func conversationCost(for conversationId: UUID, config: ConfigManager = .shared) -> ConversationCost? {
        guard let conv = conversations.first(where: { $0.id == conversationId }), conv.tokenUsage.totalTokenCount > 0 else { return nil }
        if let ref = profileModel(for: conversationId)?.model, case .success(let route) = config.route(for: ref) {
            let pricing = DelegatedPricing(route: route, endpoints: config.subagentEndpoints, openAIBaseURL: config.openAIBaseURL)
            return ConversationCost.estimate(usage: conv.tokenUsage, model: ref.text, rate: priceBook.routedRate(pricing))
        }
        let model = config.getModel(for: effectiveTier(for: conversationId).tier)
        return ConversationCost.estimate(usage: conv.tokenUsage, provider: config.primaryProvider, model: model,
                                         openAIBaseURL: config.openAIBaseURL, book: priceBook)
    }
}

/// A conversation's cost per user turn (#1146): each turn at the stored rate of the bucket it was
/// charged to, never today's price list. `notShown` is the rest of the figure: turns the cap
/// dropped and what no model was recorded for, so `shown + notShown` is `cost.dollars`.
struct CostByTurn: Equatable {
    struct Row: Equatable {
        var turn: Int
        var at: Date
        var provider: String
        var model: String
        var usage: TokenUsage
        var dollars: Double
    }
    var rows: [Row]
    var shown: Double
    var notShown: Double

    static func make(usage: TokenUsage, cost: ConversationCost) -> CostByTurn {
        let rows = usage.turns.compactMap { entry -> Row? in
            guard usage.byModel.indices.contains(entry.bucket) else { return nil }
            let bucket = usage.byModel[entry.bucket]
            return Row(turn: entry.turn, at: entry.at, provider: bucket.provider, model: bucket.model, usage: entry.usage,
                       dollars: ModelPricing.dollars(entry.usage.components, bucket.rates))
        }
        let shown = rows.reduce(0) { $0 + $1.dollars }
        return CostByTurn(rows: rows, shown: shown, notShown: max(0, cost.dollars - shown))
    }
}
