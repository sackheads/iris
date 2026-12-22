import Foundation

/// #314 decision 3: what each Anthropic model is known to do, keyed on its id with any date
/// dropped. It grows with its readers: each field arrives with the first code that reads it.
/// PR 1 ships only the binding beta's own gate; no stored field exists yet because nothing but
/// `takesBindingBeta` reads this table.
enum AnthropicCapabilities {
    /// Where the binding beta may go, on the API and Vertex alike. Vertex validates
    /// `anthropic-beta` and answers 400 "Unexpected value(s)" for a beta it does not accept; all
    /// three took it there, and Sonnet 5.5 took adaptive thinking and drop_block too (work's
    /// probe, 2026-10-06). The API is unprobed and follows Vertex.
    static let bindingBetaModels: Set<String> = ["claude-opus-5-5", "claude-fable-5-1", "claude-sonnet-5-5"]

    /// #1597: models probed through Anthropic's API only (#1609's run, 2026-12-08), not on Vertex. A Vertex refusal of the
    /// binding beta, adaptive thinking or an effort would be a 400 on every request (only the display has a retry), so on
    /// Vertex they're sent none of the three, as before their rows existed (`unprobedOnRoute`, dev-1's review).
    /// Opus and Sonnet 5.6 joined from Brian's API probe (2026-12-22, scripts/anthropic-capability-probe.sh at 1a65f403):
    /// all 14 calls 200. Vertex wasn't probed: the Vertex project tried answered 404 for Opus 5.6 mid-rollout, and Sonnet 5.6 wasn't
    /// enabled there.
    static let apiProbedModels: Set<String> = ["claude-haiku-5-5", "claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6"]

    /// Whether `model` was probed only on Anthropic's API and `transport` is Vertex: such a request gets no binding beta,
    /// no thinking object and no effort.
    static func unprobedOnRoute(model: String, transport: AnthropicTransport) -> Bool {
        if case .vertex = transport { return apiProbedModels.contains(key(model)) }
        return false
    }

    static let bindingBeta = "thinking-binding-controls-2026-08-01"

    /// The Vertex spelling with its `@date` dropped, so the API's dated id, Vertex's and the bare
    /// alias find the same row. One normaliser with #385's `maxTokensKey`: this just calls it.
    static func key(_ model: String) -> String {
        AnthropicClient.maxTokensKey(model)
    }

    /// Whether the binding beta may go to this model on this route (decision 4, plan note 4). A
    /// beta a route rejects is a 400 on every request, so unknown ids never get it. A custom
    /// `baseURL` is unprobed: a gateway in front of it may validate `anthropic-beta` the way
    /// Vertex does and 400 every request, so it gets no header regardless of model.
    static func takesBindingBeta(model: String, transport: AnthropicTransport) -> Bool {
        switch transport {
        case .direct(_, let baseURL):
            return baseURL.isEmpty && (bindingBetaModels.contains(key(model)) || apiProbedModels.contains(key(model)))
        case .vertex: return bindingBetaModels.contains(key(model))
        }
    }

    /// What a model does with reasoning effort and thinking display (#314 PR 7). Both read from
    /// one place: the request builder, the Settings picker and the setting's own validation.
    ///
    /// Measured by work's Vertex (global) probe, 2026-11-07: all three models accept exactly
    /// low, medium, high, xhigh and max for `output_config.effort` and answer 400 to anything else,
    /// and all three accept `thinking: {type: adaptive, display: "summarized"}` with no beta. The
    /// direct API route was NOT probed; it follows Vertex here, as `bindingBetaModels` does. An
    /// empty `effortLevels` means the model takes no effort, and a nil `display` means none is sent.
    ///
    /// `defaultEffort` is what the model runs at when no effort is sent, and `alwaysThinks` whether its thinking can't be
    /// turned off, only down. Both are Anthropic's published values, read only by the picker's help (#923):
    /// platform.claude.com/docs/en/build-with-claude/effort and /docs/en/models/overview, fetched 2026-12-07.
    ///
    /// #1597: Haiku 5.5 and Fable 5.2 were probed through Anthropic's API (#1609's run, 2026-12-08), not Vertex. Both took
    /// all five efforts with adaptive thinking and `display: "summarized"`. Fable 5.2 answered 400 to disabled thinking at
    /// any effort; Haiku 5.5 took it at high and answered 400 at xhigh, which the docs (fetched 2026-12-08) state too, with
    /// Haiku 5.5's default medium and Fable 5.2's high. Iris never sends disabled thinking, so that limit doesn't arise. On
    /// Vertex these two are sent no thinking object and no effort (`unprobedOnRoute`): the docs list their effort levels for
    /// all platforms but don't state adaptive thinking or the display on Vertex.
    struct ThinkingSupport: Equatable, Sendable {
        var effortLevels: [String]
        var display: String?
        var defaultEffort: String
        var alwaysThinks: Bool
    }

    static let effortScale = ["low", "medium", "high", "xhigh", "max"]

    static let thinkingSupport: [String: ThinkingSupport] = [
        "claude-opus-5-5": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "medium", alwaysThinks: true),
        "claude-fable-5-1": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "high", alwaysThinks: true),
        "claude-sonnet-5-5": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "high", alwaysThinks: false),
        "claude-haiku-5-5": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "medium", alwaysThinks: false),
        "claude-fable-5-2": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "high", alwaysThinks: true),
        // Probe 2026-12-22, 1a65f403, Brian's key, API only: adaptive with display summarized, the binding beta and all
        // five efforts answered 200; summarized blocks came back at the higher efforts (a trivial question at low effort
        // isn't thought about). Default medium and always on, per the docs (thinking can't be disabled, only turned down).
        "claude-opus-5-6": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "medium", alwaysThinks: true),
        "claude-sonnet-5-6": ThinkingSupport(effortLevels: effortScale, display: "summarized", defaultEffort: "medium", alwaysThinks: true),
    ]

    /// The effort levels this model accepts, in the order the picker lists them. Empty for a
    /// model with none and for an id the table does not know: a level a model rejects is a 400
    /// on every request, so an unknown id is sent nothing.
    static func effortLevels(model: String) -> [String] {
        thinkingSupport[key(model)]?.effortLevels ?? []
    }

    /// The reasoning-effort picker's help for this model, from its row, or nil for a model the table doesn't know (which
    /// gets no picker). It names no model, so a new row brings its own default with it (#923).
    static func effortHelp(model: String) -> String? {
        guard let row = thinkingSupport[key(model)] else { return nil }
        return "How hard the model thinks before it answers. Model default sends no effort, so the model keeps its own, "
            + "which is \(row.defaultEffort) on this model; the thinking summary still shows."
            + (row.alwaysThinks ? " Its thinking can't be turned off, only turned down." : "")
            + " Changing this makes the next request re-read the prompt cache once. Unattended jobs, goal loops and "
            + "subagents use the same setting, so a higher effort costs more and takes longer there too."
    }

    /// The `thinking.display` mode to request, or nil to send none: the table's, for a model it
    /// lists, whether or not an effort was picked (#1018). The stream carries thinking text only
    /// when the request asks for a display, because the API's default is "omitted"; gating it on
    /// a picked effort left every user at "Model default" with no live thinking. It rides an
    /// adaptive `thinking` object, which is what those models run anyway. A model the table does
    /// not list gets nil, so nothing new goes to it.
    static func thinkingDisplay(model: String) -> String? {
        thinkingSupport[key(model)]?.display
    }

    /// Endpoints that rejected `thinking.display` (#1018): the 400 named it, and the retry without it
    /// then succeeded. Kept for the life of the process so only the first request to one ever fails.
    /// Per endpoint, not per model: a gateway that rejects it for one model drops it for the others
    /// there too, which fails soft. The route table cannot
    /// say which custom base URLs take the field, so the answer is learned, per endpoint. In memory
    /// on purpose: a relaunch costs one retried request, and nothing is persisted that a route
    /// fixing itself would leave stale.
    private final class DisplayRejections: @unchecked Sendable {
        private let lock = NSLock()
        private var endpoints: Set<String> = []
        func contains(_ key: String) -> Bool { lock.withLock { endpoints.contains(key) } }
        func insert(_ key: String) { lock.withLock { _ = endpoints.insert(key) } }
    }
    private static let displayRejections = DisplayRejections()

    private static func endpointKey(_ transport: AnthropicTransport) -> String {
        switch transport {
        case .direct(_, let baseURL): return "direct|\(baseURL)"
        case .vertex(let project, let location, _): return "vertex|\(project)|\(location)"
        }
    }

    static func rejectsDisplay(_ transport: AnthropicTransport) -> Bool {
        displayRejections.contains(endpointKey(transport))
    }

    static func rememberDisplayRejection(_ transport: AnthropicTransport) {
        displayRejections.insert(endpointKey(transport))
    }
}
