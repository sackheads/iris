import Foundation

enum ModelTier: String, Codable, CaseIterable {
    case easy
    case medium
    case hard
}

struct GeminiRequest: Codable {
    var contents: [Content]
    var systemInstruction: Content?
    var tools: [Tool]?
    /// 5c: provider-side cache hints (TTL by position, OpenAI's cache key). Never encoded: this
    /// type's JSON is Gemini's request body and the hook payload, and neither knows the field.
    var cacheHints: CacheHints? = nil
    /// The most output a budgeted run can still afford (`TurnBudget.outputTokenCap`). Never
    /// encoded, for the same reason; Anthropic's client clamps its `max_tokens` to it.
    var maxOutputTokens: Int? = nil
    /// #314 decision 6: the conversation's binding choice. Sent only with its header, and only to
    /// a model and route the table says take the beta (plan note 3). Never encoded.
    var prefixMismatchBehavior: PrefixMismatchBehavior? = nil
    /// #314 decision 4: set only on the client's own retry after a binding 400, which proves the
    /// model checks, so the header and field go out whatever the table says. Never encoded.
    var forceBindingBeta: Bool = false
    /// #1018: set only on the client's own retry after a 400 that names `thinking.display`, which an
    /// unprobed route can reject. Never encoded.
    var omitThinkingDisplay: Bool = false
    /// #1675: set by an auxiliary call (`CloudAuxiliaryEngine`: the guard, Vibecop, the fleet judge), which reads only the
    /// reply's text, so a model that would be asked for a `"summarized"` thinking display is asked for `"omitted"`, the
    /// API's default: thinking stays adaptive, only the summary nobody reads goes. Never encoded.
    var thinkingSummaryUnread: Bool = false
    /// #1705: a one-shot auxiliary call (`CloudAuxiliaryEngine`: the guard, Vibecop, the fleet judge; and its health probe)
    /// whose prompt no later call reads back, so on the Gemini API-key route it asks Google not to write it to the
    /// implicit cache (`LLMClient.cacheWritesOffRoute`). Never encoded.
    var oneShot: Bool = false
    /// #800: Gemini's `generationConfig.thinkingConfig.thinkingLevel`, set by a cloud tier 3 that
    /// has one, else by the tier's own setting (#1019). `LLMClient.encodeGeminiBody` adds it to the
    /// wire body; no other provider reads it. Never encoded here.
    var thinkingLevel: String? = nil
    /// #1019: Gemini's `thinkingConfig.includeThoughts`, set on a streamed chat call so the model's
    /// thought summaries come back as `thought: true` parts for the status line. Never encoded here.
    var includeThoughts: Bool = false
    /// #1019, #1020: a guard's cloud call (`CloudAuxiliaryEngine`) sets this so the user's per-tier
    /// thinking level (Gemini) or reasoning effort (OpenAI) never reaches it, whatever model it falls
    /// back to. Never encoded.
    var ignoresTierThinkingLevel: Bool = false
    /// #314 PR 7: Anthropic's `output_config.effort` (and, #1020, OpenAI's `reasoning_effort`), the user's reasoning-effort setting for the
    /// call's tier. Nil sends none, so the model keeps its own default. The client sends it only to
    /// a model whose `AnthropicCapabilities` row lists the level. Never encoded.
    var reasoningEffort: String? = nil
    /// #1043: the principal of the engine whose round this is, set where the engine streams it. Only a
    /// `.main` turn takes OpenAI's Responses route; an evaluator, a subagent or any other principal stays
    /// on Chat Completions. Nil (a call not made by an engine round) is not `.main`. Never encoded.
    var principal: Principal? = nil

    private enum CodingKeys: String, CodingKey { case contents, systemInstruction, tools }
}

/// #314 decision 6: `thinking.block_binding.prefix_mismatch_behavior`. Iris only ever sends
/// `drop_block`, and only after a binding 400; `"error"` belongs to the probe's CI runs (plan note 9).
enum PrefixMismatchBehavior: String, Codable, Sendable { case dropBlock = "drop_block" }

struct Content: Codable, Sendable {
    var role: String?
    var parts: [Part]
    /// #314 decision 1: Anthropic's assistant `content` array exactly as it arrived, as JSON text,
    /// so a later request can send the thinking blocks back unchanged. `parts` stays the source for
    /// the UI and every other provider. nil for other providers, for a reply with no thinking
    /// block, for a reply an AfterModel hook rewrote, and for every row written before #314.
    var anthropicBlocks: String? = nil
    /// #1452: the provider whose reply this is (`LLMClientProtocol.producerId`), so a request to another provider
    /// drops what only this one can read (`HistoryProvenance`). nil for anything else and for rows written before.
    var producedBy: String? = nil
}

public struct Part: Codable, Sendable {
    public var text: String?
    public var functionCall: FunctionCall?
    public var functionResponse: FunctionResponse?
    public var inlineData: InlineData? = nil
    public var thought_signature: String?
    public var thoughtSignature: String?
    /// #1019: Gemini marks a thought-summary part `thought: true`. Such a part is shown live and
    /// never joins the reply; a request never carries one (nil is not encoded).
    public var thought: Bool?

    public init(
        text: String? = nil,
        functionCall: FunctionCall? = nil,
        functionResponse: FunctionResponse? = nil,
        inlineData: InlineData? = nil,
        thought_signature: String? = nil,
        thoughtSignature: String? = nil,
        thought: Bool? = nil
    ) {
        self.text = text
        self.functionCall = functionCall
        self.functionResponse = functionResponse
        self.inlineData = inlineData
        self.thought_signature = thought_signature
        self.thoughtSignature = thoughtSignature
        self.thought = thought
    }

    /// Lenient decoder (invariant 1, #204 round 2): every field here was already `Optional`, so the
    /// synthesized decoder already treated a missing key as nil — this makes that explicit rather
    /// than incidental, and protects a decode error inside a present-but-malformed nested value
    /// (`functionCall`/`functionResponse`/`inlineData`) the same way. `decodeIfPresent` on an
    /// Optional nested type still throws if the key IS present but its value fails to decode;
    /// nothing here can make that safe without silently discarding a real tool call, so that case
    /// is unchanged.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        functionCall = try c.decodeIfPresent(FunctionCall.self, forKey: .functionCall)
        functionResponse = try c.decodeIfPresent(FunctionResponse.self, forKey: .functionResponse)
        inlineData = try c.decodeIfPresent(InlineData.self, forKey: .inlineData)
        thought_signature = try c.decodeIfPresent(String.self, forKey: .thought_signature)
        thoughtSignature = try c.decodeIfPresent(String.self, forKey: .thoughtSignature)
        thought = try c.decodeIfPresent(Bool.self, forKey: .thought)
    }
}

public struct FunctionCall: Codable, Sendable {
    public var name: String
    public var args: [String: JSONValue]
    public var id: String?
    public var thought_signature: String?
    public var thoughtSignature: String?

    public init(name: String, args: [String: JSONValue], id: String? = nil, thought_signature: String? = nil, thoughtSignature: String? = nil) {
        self.name = name
        self.args = args
        self.id = id
        self.thought_signature = thought_signature
        self.thoughtSignature = thoughtSignature
    }

    /// Lenient decoder (invariant 1, #204 round 2). `name` stays required: it selects which tool
    /// dispatches, so there is no default that would not either silently no-op or call the wrong
    /// tool — an old row is degraded but honest by failing this one `Part` rather than
    /// misrepresenting a call. `args` defaults to `[:]`, matching a tool invoked with no arguments.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) ?? [:]
        id = try c.decodeIfPresent(String.self, forKey: .id)
        thought_signature = try c.decodeIfPresent(String.self, forKey: .thought_signature)
        thoughtSignature = try c.decodeIfPresent(String.self, forKey: .thoughtSignature)
    }
}

/// Synthesized in this file (same-file requirement for auto `==`); used by `LLMStreamEvent`
/// (LLMStream.swift) to compare replayed events.
extension FunctionCall: Equatable {}

public struct FunctionResponse: Codable, Sendable {
    public var name: String
    public var response: [String: JSONValue]
    public var id: String?

    public init(name: String, response: [String: JSONValue], id: String? = nil) {
        self.name = name
        self.response = response
        self.id = id
    }

    /// Lenient decoder (invariant 1, #204 round 2), same rationale as `FunctionCall`: `name`
    /// correlates the response back to the call it answers, so it stays required; `response`
    /// defaults to `[:]`, matching a tool that returned nothing.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        response = try c.decodeIfPresent([String: JSONValue].self, forKey: .response) ?? [:]
        id = try c.decodeIfPresent(String.self, forKey: .id)
    }
}

struct Tool: Codable {
    var functionDeclarations: [FunctionDeclaration]
}

struct FunctionDeclaration: Codable {
    var name: String
    var description: String
    var parameters: Schema?
}

struct Schema: Codable {
    var type: String
    var properties: [String: Schema]?
    var required: [String]?
    var description: String?

    /// Element schema for `type: "ARRAY"`. Gemini rejects an array property that omits this
    /// (HTTP 400 "items: missing field"), so every ARRAY schema MUST set it.
    ///
    /// Backed by a single-element array: a value type can't store `Schema?` inline (infinite
    /// size), but `Array` boxes its contents on the heap — the same indirection `properties`
    /// already relies on. Exposed as a scalar and encoded as a single `items` object.
    private var itemsStorage: [Schema]?
    var items: Schema? {
        get { itemsStorage?.first }
        set { itemsStorage = newValue.map { [$0] } }
    }

    init(type: String,
         properties: [String: Schema]? = nil,
         required: [String]? = nil,
         description: String? = nil,
         items: Schema? = nil) {
        self.type = type
        self.properties = properties
        self.required = required
        self.description = description
        self.items = items
    }

    enum CodingKeys: String, CodingKey { case type, properties, required, description, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        properties = try c.decodeIfPresent([String: Schema].self, forKey: .properties)
        required = try c.decodeIfPresent([String].self, forKey: .required)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        items = try c.decodeIfPresent(Schema.self, forKey: .items)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(properties, forKey: .properties)
        try c.encodeIfPresent(required, forKey: .required)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(items, forKey: .items)
    }

    /// Recursively collects the paths of any `ARRAY` schema missing `items`. Gemini rejects
    /// such a schema (HTTP 400 "items: missing field"), so this must return empty for every
    /// tool actually sent. Empty result = valid.
    func arrayItemsViolations(path: String) -> [String] {
        var out: [String] = []
        if type.uppercased() == "ARRAY" && items == nil { out.append(path) }
        if let items { out += items.arrayItemsViolations(path: "\(path)[]") }
        if let properties {
            for (key, sub) in properties { out += sub.arrayItemsViolations(path: "\(path).\(key)") }
        }
        return out
    }
}

extension Array where Element == FunctionDeclaration {
    /// Every `ARRAY` property (at any depth) across these tools that is missing `items`.
    /// Non-empty means Gemini will reject the request.
    func arrayItemsViolations() -> [String] {
        flatMap { $0.parameters?.arrayItemsViolations(path: $0.name) ?? [] }
    }
}

struct GeminiResponse: Codable {
    var candidates: [Candidate]?
    var usageMetadata: UsageMetadata?
    var promptFeedback: PromptFeedback? = nil
    /// #314 decision 7: Anthropic's `input_transformations` and diagnosis header. Never encoded:
    /// this type is the AfterModel payload and Gemini's response shape.
    var anthropicInputTransformations: [InputTransformation]? = nil
    var anthropicPrefixDiagnosis: String? = nil
    /// #314: this reply came from a drop_block retry that succeeded; the engine raises the turn's
    /// replay floor and persists drop_block on the conversation. Never encoded.
    var anthropicBindingFallback: Bool = false

    private enum CodingKeys: String, CodingKey { case candidates, usageMetadata, promptFeedback }

    /// Why the reply carries no content, or nil when the first candidate has parts. Gemini
    /// omits `parts` on an early stop (safety, recitation, empty answer) and reports the cause
    /// on the candidate or, for a blocked prompt, on `promptFeedback` (#136).
    var emptyReason: String? {
        if let content = candidates?.first?.content, !content.parts.isEmpty { return nil }
        if let finish = candidates?.first?.finishReason { return "finishReason: \(finish)" }
        if let block = promptFeedback?.blockReason { return "blockReason: \(block)" }
        return (candidates?.isEmpty == false) ? "empty candidate" : "no candidates"
    }

    /// Each provider's way of declining to answer (#1560): Gemini's safety finish reasons and Anthropic's `refusal`.
    static let refusalReasons: Set<String> = ["SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "RECITATION", "refusal"]

    /// Why the provider declined, when an empty reply is a refusal or a blocked prompt rather than a plain empty answer.
    var refusalReason: String? {
        guard emptyReason != nil else { return nil }
        if let block = promptFeedback?.blockReason { return "blockReason: \(block)" }
        if let finish = candidates?.first?.finishReason, Self.refusalReasons.contains(finish) { return "finishReason: \(finish)" }
        return nil
    }

    /// Each provider's finish reason for "stopped at the output-token limit": Anthropic,
    /// Gemini, OpenAI.
    static let outputLimitReasons: Set<String> = ["max_tokens", "MAX_TOKENS", "length"]
    /// Anthropic's stop at the context window (4.5+): the reply is cut off just the same.
    static let contextWindowReason = "model_context_window_exceeded"

    /// The reply has content but was cut off, at the output-token limit or the context window.
    /// An empty one is `emptyReason`'s to report.
    var truncatedReason: String? {
        guard emptyReason == nil, let finish = candidates?.first?.finishReason,
              Self.outputLimitReasons.contains(finish) || finish == Self.contextWindowReason else { return nil }
        return finish
    }
}

struct Candidate: Codable {
    var content: Content?
    var finishReason: String? = nil
}

struct PromptFeedback: Codable, Sendable {
    var blockReason: String?
}

extension Content {
    private enum CodingKeys: String, CodingKey { case role, parts, anthropicBlocks, producedBy }

    /// `parts` is absent on a candidate Gemini stopped early. This type is also the persisted
    /// conversation history, so absence must decode, never throw (#136). `anthropicBlocks` is
    /// absent on every row older than #314 (invariant 1).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        parts = try c.decodeIfPresent([Part].self, forKey: .parts) ?? []
        anthropicBlocks = try c.decodeIfPresent(String.self, forKey: .anthropicBlocks)
        // #1452: absent on every row older than it (invariant 1).
        producedBy = try c.decodeIfPresent(String.self, forKey: .producedBy)
    }
}

struct UsageMetadata: Codable, Sendable {
    var promptTokenCount: Int?
    var candidatesTokenCount: Int?
    var totalTokenCount: Int?
    /// Tokens served from the provider's prompt cache. nil means the provider did not say, which
    /// is not the same as a miss (5a §0.4).
    var cacheReadTokens: Int? = nil
    /// Tokens written to the cache this call (Anthropic only). nil when not reported.
    var cacheWriteTokens: Int? = nil
    /// The 1-hour share of `cacheWriteTokens` (Anthropic only, 5c §0.6). nil when the response
    /// had no `cache_creation` split: an unknown split is not a zero one.
    var cacheWrite1hTokens: Int? = nil

    // Gemini's own key for the read count, so its usage decodes directly.
    enum CodingKeys: String, CodingKey {
        case promptTokenCount, candidatesTokenCount, totalTokenCount
        case cacheReadTokens = "cachedContentTokenCount"
        case cacheWriteTokens
        // Ours, not Gemini's: Gemini never sends it.
        case cacheWrite1hTokens
    }

    /// `totalTokenCount` as prompt + output when the provider left it out. The job budgets read
    /// the total, and Anthropic never sends one, so its runs were charged nothing (5a).
    func withTotal() -> UsageMetadata {
        guard totalTokenCount == nil, let p = promptTokenCount, let c = candidatesTokenCount else { return self }
        var u = self; u.totalTokenCount = p + c; return u
    }

    /// Anthropic's prompt-side usage is split across three fields (`input_tokens`,
    /// `cache_read_input_tokens`, `cache_creation_input_tokens`); the sum is the real prompt
    /// count. nil only when all three are absent — treating a missing `input_tokens` as 0 would
    /// turn "unknown" into a confident (and wrong) prompt count, which `withTotal()` would then
    /// bake into a confident total too (5a review F6/F8). Shared by the non-stream parser
    /// (`AnthropicClient`) and the stream mapper (`AnthropicStreamMapper`) so both apply the same
    /// rule.
    static func anthropicPromptTokenCount(input: Int?, cacheRead: Int?, cacheWrite: Int?) -> Int? {
        guard input != nil || cacheRead != nil || cacheWrite != nil else { return nil }
        return (input ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0)
    }

    /// The 1-hour share of the cache writes (5c §0.6), from the nested `usage.cache_creation`
    /// object. nil when the object is absent: an unknown split is not a zero one.
    static func anthropicOneHourWrites(_ usage: [String: Any]) -> Int? {
        (usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"] as? Int
    }
}

/// Synthesized in this file (same-file requirement for auto `==`); used by `LLMStreamEvent`
/// (LLMStream.swift) to compare replayed events.
extension UsageMetadata: Equatable {}

public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let x = try? container.decode(String.self) { self = .string(x); return }
        if let x = try? container.decode(Int.self) { self = .int(x); return }
        if let x = try? container.decode(Double.self) { self = .double(x); return }
        if let x = try? container.decode(Bool.self) { self = .bool(x); return }
        if let x = try? container.decode([String: JSONValue].self) { self = .object(x); return }
        if let x = try? container.decode([JSONValue].self) { self = .array(x); return }
        if container.decodeNil() { self = .null; return }
        throw DecodingError.typeMismatch(JSONValue.self, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Wrong type for JSONValue"))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let x): try container.encode(x)
        case .int(let x): try container.encode(x)
        case .double(let x): try container.encode(x)
        case .bool(let x): try container.encode(x)
        case .object(let x): try container.encode(x)
        case .array(let x): try container.encode(x)
        case .null: try container.encodeNil()
        }
    }
    
    public var stringValue: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return String(b)
        case .object: return "{...}"
        case .array: return "[...]"
        case .null: return "null"
        }
    }
    
    public var anyValue: Any {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .object(let dict): return dict.mapValues { $0.anyValue }
        case .array(let arr): return arr.map { $0.anyValue }
        case .null: return NSNull()
        }
    }
}
