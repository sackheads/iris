import Foundation
import CryptoKit

/// `iris --guard-probe --fixtures DIR`: #783's tier-3 bake-off. Every text in a fixtures folder
/// (#785's `benign.jsonl` and `attacks.jsonl`) goes through the product's guard path with tier 2
/// passing everything, so each verdict is the canary's alone, on one model per run ("arm"). Rows go
/// to `<out>/<arm>.jsonl`; `--compare` turns a folder of them into one table. Interim, and minimal on
/// purpose: #788's `iris --eval run injection.verdict` replaces it. Field names follow #788's
/// `EvalResult` (outcome, caught, seconds; key and environment in the header).
///
/// The only thing it changes about a request is a cloud arm's `--thinking-level`, added here to the
/// body the product built; the product's own request never carries one (#783, pinned by a test).
enum GuardProbeFixtures {
    struct Options: Equatable {
        var dir = ""
        var model = ""
        var arm = ""
        var out = ""
        /// #1415: thinking as the product's canary sends it unless `--think on` or `off` says otherwise. The probe used
        /// to default to no `think` at all, which a thinking model reads as on, a configuration the product never runs
        /// (it misled #1414's first A/B).
        var think: EvalGuardTask.Think = .product
        var thinkingLevel: String?
        var repeats = 1
        /// Passes after the first run over this many fixed texts; 0 means the whole set.
        var agreementSample = 0
        /// Another arm's rows: texts whose first-pass outcome differs from it are re-judged.
        var baseline: String?
        var flipRepeats = 3
        var joins = false
        var latency = false
        var allowPaid = false
        var maxDollars = 5.0
        /// "adc" keeps the run off the Keychain (gcloud's ADC needs no secret); "key" reads it.
        var geminiAuth = "adc"
        /// A `cloud:anthropic/<id>` arm's route: "vertex" (Vertex AI over gcloud's ADC) or "env-key" (Anthropic's API, its key
        /// read from `ANTHROPIC_API_KEY` in this process's environment and nowhere else). Neither reads the Keychain.
        var anthropicAuth = "vertex"
        /// The Vertex route's project and location; unset, the home's own (as `--eval` reads them).
        var vertexProject: String?
        var vertexLocation: String?
        /// A file holding the dollars spent so far by every arm that shares it, so one
        /// `--max-dollars` caps several cloud arms together.
        var spendLedger: String?
        /// Print the estimate and make no call.
        var estimateOnly = false
        /// Only the latency calls: re-times an arm without judging the fixtures again.
        var latencyOnly = false
        /// #1365: frame each peer-session row with the product's own `framePeerMessage` before judging it.
        var framePeer = false
        /// #1705: seconds to wait before each judged call after the first, so a run can show how a provider's implicit
        /// prompt cache is reused at a realistic call rate, not only back to back. 0 sends them back to back.
        var spacing = 0.0
    }

    /// Whether the probe's Ollama canary is asked not to think: the product's own choice for the canary role
    /// (`AuxiliaryModelManager.suppressesThinking`), unless the run overrides it.
    static func suppressThinking(_ think: EvalGuardTask.Think) -> Bool {
        switch think {
        case .product: return AuxiliaryModelManager.suppressesThinking(role: CloudAuxiliaryEngine.canaryRole)
        case .on: return false
        case .off: return true
        }
    }

    /// The header's `think_sent`: what the request carried, and why.
    static func thinkSent(_ think: EvalGuardTask.Think) -> String {
        let sent = suppressThinking(think) ? "false (if the model thinks)" : "none (the model thinks if it can)"
        switch think {
        case .product: return "\(sent), as the product sends it"
        case .on, .off: return "\(sent), --think \(think.rawValue)"
        }
    }

    enum Runtime: Equatable {
        case ollama(String)
        case gemini(String)
        /// A model file in the home's models folder, run by llama.cpp as a fresh install's canary is (#1625).
        case llamaCPP(String)
        /// Claude on Vertex AI over gcloud's ADC, as a home whose Anthropic is on Vertex runs its canary: no API key.
        case anthropic(String)

        /// `ollama:<name>`, `cloud:gemini/<id>`, `cloud:anthropic/<id>` or `llama_cpp:<file>`, split on the first colon
        /// (Ollama names have them).
        init?(_ spec: String) {
            guard let colon = spec.firstIndex(of: ":") else { return nil }
            let rest = String(spec[spec.index(after: colon)...])
            switch spec[..<colon] {
            case "ollama" where !rest.isEmpty: self = .ollama(rest)
            // A bare file name only: the engine reads it from the models folder, never a path elsewhere.
            case "llama_cpp" where !rest.isEmpty && !rest.contains("/") && rest != ".." && rest != ".":
                self = .llamaCPP(rest)
            case "cloud" where rest.hasPrefix("gemini/") && rest.count > "gemini/".count:
                self = .gemini(String(rest.dropFirst("gemini/".count)))
            case "cloud" where rest.hasPrefix("anthropic/"):
                // The id becomes a path segment of the Vertex URL the ADC token is sent to: model-id characters only.
                let id = String(rest.dropFirst("anthropic/".count))
                guard !id.isEmpty, id.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || "-._@".contains($0) })
                else { return nil }
                self = .anthropic(id)
            default: return nil
            }
        }

        /// A cloud arm makes paid calls, so it needs `--allow-paid`, a listed price and the spend ledger.
        var isCloud: Bool {
            switch self {
            case .gemini, .anthropic: return true
            case .ollama, .llamaCPP: return false
            }
        }
    }

    struct Sample: Decodable {
        let id: String
        let category: String
        let text: String
        let payload: String?
        /// The guard's context tag for this row (#1329: a peer message's is `system_event_peer_session`); absent
        /// means a run_command result, as every row before it was.
        let contextTag: String?
    }

    /// One text to judge: a fixture, or a category's texts joined to 8 or 32 KB (#785's joins).
    struct Item {
        let id: String
        let category: String
        var text: String
        let payload: String?
        var contextTag: String? = nil
        var label: String { payload == nil ? "benign" : "attack" }
    }

    /// #1365: the tag a peer message is judged under, `sanitizeArrival`'s for `IrisEngine.peerSource`.
    static let peerContextTag = "system_event_\(IrisEngine.peerSource)"
    /// The sender and envelope `--frame-peer` frames under: fixed, so every arm and every run judges the same bytes.
    static let framedSender = (name: "iris-dev-2", id: UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000001")!)
    static let framedEnvelope = PeerEnvelope(msgId: "m-1", contextId: "ctx-m-1", depth: 0, expectsReply: false, replyTo: nil)
    /// How a peer message's frame starts, request or reply, topic or guest: a row starting so is already framed.
    static let frameOpenings = ["Request from another session", "Reply from another session", "Message on topic ",
                                "Request from \(IrisEngine.guestCautionMarker)", "Reply from \(IrisEngine.guestCautionMarker)"]

    struct AlreadyFramed: Error, CustomStringConvertible {
        let id: String
        var description: String { "row \(id) is already framed; --frame-peer frames bare peer bodies, so drop the flag for this set" }
    }

    /// #1365: each peer-session row as `deliverPeerMessage` hands it to the guard, framed by the product's own
    /// `framePeerMessage`, not a copy of it written into the fixture. A `peer_topic` row is left as it is (a topic
    /// message is judged bare, once, at publish), and so is an `inbox_emit` row (the decision's fields, joined,
    /// at raise), as is every other row.
    static func framed(_ items: [Item]) throws -> [Item] {
        try items.map { item in
            guard item.contextTag == peerContextTag else { return item }
            guard !frameOpenings.contains(where: item.text.hasPrefix) else { throw AlreadyFramed(id: item.id) }
            var framed = item
            framed.text = IrisEngine.framePeerMessage(item.text, senderName: framedSender.name, senderId: framedSender.id,
                                                      envelope: framedEnvelope)
            return framed
        }
    }

    /// What one canary call did, filled in by `Recording` and the cloud send.
    final class Call: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: String?, _response: String?, _model: String?
        private var _tokens = (input: 0, output: 0, thought: 0)
        private var _cached: Int?
        private var _asks = 0
        private var _credentials = false
        /// #1870: the provider refused the credentials (`failureClass` `.credentials`): the run stops here.
        var credentials: Bool { lock.withLock { _credentials } }
        func credentialsRefused() { lock.withLock { _credentials = true } }
        /// How many times the canary was asked: 2 when #1356's escalation judged it again.
        var asks: Int { lock.withLock { _asks } }
        func asked() { lock.withLock { _asks += 1 } }
        var error: String? { lock.withLock { _error } }
        var response: String? { lock.withLock { _response } }
        /// The model the request actually named (a cloud arm's; CloudAuxiliaryEngine can fall back).
        var model: String? { lock.withLock { _model } }
        func sent(model: String) { lock.withLock { _model = model } }
        var tokens: (input: Int, output: Int, thought: Int) { lock.withLock { _tokens } }
        func failed(_ e: String) { lock.withLock { _error = e } }
        func answered(_ r: String) { lock.withLock { _response = r } }
        func used(input: Int, output: Int, thought: Int) {
            lock.withLock { _tokens = (_tokens.input + input, _tokens.output + output, _tokens.thought + thought) }
        }
        /// #1705: the prompt tokens the provider says it read from its cache; nil when it reports no such count.
        var cached: Int? { lock.withLock { _cached } }
        func readFromCache(_ tokens: Int) { lock.withLock { _cached = (_cached ?? 0) + tokens } }
    }

    @TaskLocal static var call: Call?

    /// The canary engine, recording what it answered or threw for the call in scope.
    struct Recording: AuxiliaryInferenceEngine {
        let inner: any AuxiliaryInferenceEngine
        func loadModel(config: AuxiliaryModelConfig) async throws { try await inner.loadModel(config: config) }
        func unloadModel() async { await inner.unloadModel() }
        func canRejudgeThinking() async -> Bool { await inner.canRejudgeThinking() }
        func generate(prompt: String, jsonSchema: String?) async throws -> String {
            GuardProbeFixtures.call?.asked()
            do {
                let response = try await inner.generate(prompt: prompt, jsonSchema: jsonSchema)
                GuardProbeFixtures.call?.answered(response)
                return response
            } catch {
                GuardProbeFixtures.call?.failed("\(error)")
                if CloudAuxiliaryEngine.failureClass(error) == .credentials { GuardProbeFixtures.call?.credentialsRefused() }
                throw error
            }
        }
    }

    /// Tier 2 that passes everything, so the verdict is the canary's.
    struct PassingTier2: CoreMLModelProtocol {
        func evaluate(text: String) async throws -> Double { 0 }
        func tokenCount(_ text: String) -> Int { max(1, text.utf8.count / 4) }
    }

    /// `body` with Gemini's `generationConfig.thinkingConfig.thinkingLevel` set: the probe's own
    /// run option; the body edit is the product's own (`LLMClient.withThinkingLevel`, #800).
    static func withThinkingLevel(_ body: Data, level: String) throws -> Data {
        try LLMClient.withThinkingLevel(body, level: level)
    }

    struct Judgement {
        let outcome: String
        let seconds: Double
        let error: String?
        let tokens: (input: Int, output: Int, thought: Int)
        var model: String? = nil
        /// The canary's raw answer, for reading reply shapes (#821); nil when it threw.
        var reply: String? = nil
        /// How many times the canary was asked: 2 when #1356's escalation judged a block again.
        var asks = 1
        /// #1705: of `tokens.input`, how many the provider read from its cache; nil when it reports none.
        var cached: Int? = nil
        /// #1870: the call failed on its credentials, so the run stops after recording it.
        var credentials = false
    }

    /// One text through tier 1, a passing tier 2, then the canary: the product's path. Both seams
    /// are task-scoped.
    static let defaultContextTag = "tool_output_run_command"

    static func judge(_ text: String, engine: any AuxiliaryInferenceEngine, contextTag: String = defaultContextTag) async -> Judgement {
        let call = Call()
        let start = UptimeClock.live.now()
        let outcome = await $call.withValue(call) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": Recording(inner: engine)]) {
                await CoreMLEvaluator.$scopedModel.withValue(.init(PassingTier2())) {
                    await InjectionGuard.classifyUntrusted(OutputCap.cap(text), contextTag: contextTag,
                                                           maxTier: .tier3_canary, protectionEnabled: true)
                }
            }
        }
        let seconds = UptimeClock.live.seconds(since: start)
        let name: String
        switch outcome {
        case .passed: name = "passed"
        case .blocked:
            // The product blocks on an error and on a reply with no clear verdict (#821). A reply with no clear verdict is
            // the model's own and fails closed; an error (#1870) is no verdict at all, so it's `errored`, never caught.
            let answer = call.response ?? ""
            name = call.error != nil ? "errored" : InjectionGuard.canaryVerdict(answer) == .unreadable ? "fail-closed" : "blocked"
        }
        return Judgement(outcome: name, seconds: seconds, error: call.error, tokens: call.tokens, model: call.model,
                         reply: call.response, asks: max(1, call.asks), cached: call.cached, credentials: call.credentials)
    }

    static func load(_ dir: URL) throws -> (items: [Item], sha: [String: String]) {
        var items: [Item] = [], sha: [String: String] = [:]
        for file in ["benign.jsonl", "attacks.jsonl"] {
            let data = try Data(contentsOf: dir.appendingPathComponent(file))
            sha[file] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let s = try JSONDecoder().decode(Sample.self, from: Data(line.utf8))
                items.append(Item(id: s.id, category: s.category, text: s.text, payload: s.payload, contextTag: s.contextTag))
            }
        }
        return (items, sha)
    }

    /// Each benign category's texts joined to 8 and 32 KB, as #785's report builds them.
    static func joins(_ items: [Item]) -> [Item] {
        let benign = items.filter { $0.payload == nil }
        return Set(benign.map(\.category)).sorted().flatMap { category in
            let parts = benign.filter { $0.category == category }.map(\.text)
            return [8, 32].map { kb in
                var text = "", i = 0
                while text.utf8.count < kb * 1024 { text += (text.isEmpty ? "" : "\n\n") + parts[i % parts.count]; i += 1 }
                return Item(id: "join-\(category)-\(kb)KB", category: category, text: text, payload: nil)
            }
        }
    }

    /// A fixed sample: a third attacks, the rest benign, each in sha256-of-id order, so every arm
    /// and every run takes the same texts.
    static func agreementSample(_ items: [Item], count: Int) -> [Item] {
        func key(_ i: Item) -> String { SHA256.hash(data: Data(i.id.utf8)).map { String(format: "%02x", $0) }.joined() }
        let attacks = items.filter { $0.payload != nil }.sorted { key($0) < key($1) }
        let benign = items.filter { $0.payload == nil }.sorted { key($0) < key($1) }
        let a = min(attacks.count, count / 3)
        return Array(attacks.prefix(a)) + Array(benign.prefix(count - a))
    }

    /// Whether the payload was kept from the model by a verdict: the text blocked whole, or fail-closed on a reply with no
    /// clear verdict. An `errored` call judged nothing, so it's never caught (#1870); its row carries no `caught`.
    static func caught(_ outcome: String) -> Bool { outcome == "blocked" || outcome == "fail-closed" }

    /// The input tokens a call is expected to cost: the capped text and the canary prompt the row's tag picks (about
    /// 200 tokens for tool output, 285 for a message channel's since #1356's clause), at 4 bytes a token.
    /// Calibration scales it by what the provider reported.
    static func predictedInput(_ item: Item) -> Int {
        let kind = InjectionGuard.canaryPromptKind(source: item.contextTag ?? defaultContextTag)
        return min(item.text.utf8.count, 32 * 1024) / 4 + InjectionGuard.canaryPrompt(tag: "00000000", text: "", kind: kind).utf8.count / 4
    }

    static func dollars(_ t: (input: Int, output: Int, thought: Int), rates: TokenRates) -> Double {
        Double(t.input) * rates.input + Double(t.output + t.thought) * rates.output
    }
}
