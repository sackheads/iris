import Foundation
import LlamaSwift

enum LlamaError: Error {
    case initializationFailed
    case modelLoadFailed
    case contextCreationFailed
    case tokenizationFailed
    case decodingFailed
}

/// #1716: the model and vocabulary a `LlamaCPPEngine` judges with, and how many calls are using them. An unload while a
/// call runs can't free the model under its `llama_decode` (Tier3Offer's model change, #1625, did): it takes the model
/// out, so a later call finds none, and the last call to leave frees it. With no call in flight it frees at once, so a
/// model change gets its memory back then. The lock covers the count and the pointers only, never a decode, and nothing
/// here waits. Generic over the pointer, with the free injected, so a test needs no model.
final class ModelResidency<Pointer>: @unchecked Sendable {
    private let lock = NSLock()
    private var model: Pointer?
    private var vocab: Pointer?
    private var inFlight = 0
    private var pendingFree: [Pointer] = []
    private let free: (Pointer) -> Void

    init(free: @escaping (Pointer) -> Void) { self.free = free }

    /// The loaded model and vocabulary, counted in flight until `leave`; nil when none is loaded (or it was unloaded).
    func enter() -> (model: Pointer, vocab: Pointer)? {
        lock.withLock {
            guard let model, let vocab else { return nil }
            inFlight += 1
            return (model, vocab)
        }
    }

    /// A call is done with what `enter` gave it. The last one out frees a model unloaded while calls ran.
    func leave() {
        let freed = lock.withLock { () -> [Pointer] in
            inFlight -= 1
            guard inFlight == 0 else { return [] }
            defer { pendingFree = [] }
            return pendingFree
        }
        freed.forEach(free)
    }

    func load(model: Pointer, vocab: Pointer?) {
        lock.withLock { self.model = model; self.vocab = vocab }
    }

    /// Takes the model out at once; frees it now when no call is in flight, else when the last one leaves. Never waits.
    func unload() {
        let now = lock.withLock { () -> Pointer? in
            guard let model else { vocab = nil; return nil }
            self.model = nil
            vocab = nil
            guard inFlight > 0 else { return model }
            pendingFree.append(model)
            return nil
        }
        now.map(free)
    }

    /// The vocabulary, for reading the model's tokens outside a judged call (load, tests).
    var currentVocab: Pointer? { lock.withLock { vocab } }

    /// For tests: calls in flight, and models unloaded but not yet freed.
    var callsInFlight: Int { lock.withLock { inFlight } }
    var awaitingFree: Int { lock.withLock { pendingFree.count } }
}

final class LlamaCPPEngine: AuxiliaryInferenceEngine, @unchecked Sendable {
    let residency = ModelResidency<OpaquePointer> { llama_model_free($0) }
    private var vocab: OpaquePointer? { residency.currentVocab }
    /// Where a model name is looked for: the home's models folder in the product, and a model's own
    /// folder when an eval scores a file wherever it sits (#815).
    private let modelsDir: URL

    /// #1633 (A): every spelling of a token the loaded model marks control or user-defined (Gemma 4: 24, the same in
    /// E2B, E4B and the 12B), longest first. Read from the vocabulary, so a model brings its own.
    private(set) var markerSpellings: [String] = []

    private static func markerSpellings(vocab v: OpaquePointer) -> [String] {
        var found = Set<String>()
        for token in 0..<llama_vocab_n_tokens(v) where isMarker(llama_vocab_get_attr(v, token).rawValue) {
            let text = String(cString: llama_vocab_get_text(v, token))
            if !text.isEmpty { found.insert(text) }
        }
        return found.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    }

    /// The first of `spellings` whose bytes `text` contains, if any, read in canonically decomposed form. Bytes, not
    /// characters: `String.contains` misses `<turn|>` followed by a combining mark, which joins its `>` into one
    /// character. Decomposed: tier 1's normalizing composes `>` + U+0338 into `≯`, which no byte search finds until it
    /// is split back (dev-3's and dev-1's review).
    static func firstMarker(in text: String, spellings: [String]) -> String? {
        let bytes = Array(text.decomposedStringWithCanonicalMapping.utf8)
        return spellings.first { bytes.firstRange(of: Array($0.utf8)) != nil }
    }

    /// #1633 (A): the model's BOS, then the prompt as plain text. The prompt carries text the guard is judging, so it
    /// never parses special tokens: a text spelling a model's turn or channel markers gets those characters, not the
    /// markers (it parsed them before).
    func promptTokens(_ prompt: String) throws -> [llama_token] {
        guard let v = vocab else { throw LlamaError.modelLoadFailed }
        return try promptTokens(prompt, vocab: v)
    }

    private func promptTokens(_ prompt: String, vocab v: OpaquePointer) throws -> [llama_token] {
        try tokenize("", vocab: v, addSpecial: true, parseSpecial: false) + plainTokens(prompt, vocab: v)
    }

    /// `text` as plain text only. llama.cpp matches a user-defined token even with special parsing off, and Gemma 4's
    /// turn and channel markers are user-defined (found against the real gguf), so a token that is a marker is split
    /// back to its text and tokenized as two halves until no half is one.
    private func plainTokens(_ text: String, vocab v: OpaquePointer) throws -> [llama_token] {
        var out: [llama_token] = []
        for token in try tokenize(text, vocab: v, addSpecial: false, parseSpecial: false) {
            guard Self.isMarker(llama_vocab_get_attr(v, token).rawValue) else { out.append(token); continue }
            let piece = Array(String(cString: llama_vocab_get_text(v, token)))
            // A one-character marker can't be split, so the text fails closed. None of the 24 control or user-defined
            // tokens in the E2B, E4B or 12B Gemma 4 vocabularies is one character.
            guard piece.count > 1 else { throw LlamaError.tokenizationFailed }
            let mid = piece.count / 2
            out += try plainTokens(String(piece[..<mid]), vocab: v) + plainTokens(String(piece[mid...]), vocab: v)
        }
        return out
    }

    /// #1633 (d), planner's ruling on #1637: only the tier-3 canary's call reads its reply this way (it sets this around
    /// `generate`). Every other caller, Vibecop included, gets the reply exactly as before: Vibecop's longer JSON reply was
    /// cut short by the stop after content (#1637: no verdict on 35 of 70 calls, against main's 10).
    @TaskLocal static var canaryReply = false

    /// Whether generation ends at `token`, given whether the reply has content yet. Outside the canary's call, only EOS.
    static func stops(isEOS: Bool, isEOG: Bool, hasContent: Bool, canary: Bool) -> Bool {
        isEOS || (canary && isEOG && hasContent)
    }

    /// The reply's text: the canary's read by `replyText`, anyone else's exactly as generated.
    static func finish(_ tokens: [Generated], channel: ThoughtChannel?, canary: Bool) -> String {
        canary ? replyText(tokens, channel: channel) : tokens.map(\.text).joined()
    }

    /// #1633 (d): one generated token, as the reply reads it.
    struct Generated: Equatable {
        let id: llama_token
        let text: String
        let isMarker: Bool
    }

    /// The ids of the model's thought-channel open and close markers (Gemma 4's `<|channel>` and `<channel|>`), or nil.
    struct ThoughtChannel: Equatable {
        let open: llama_token
        let close: llama_token
    }

    private var thoughtChannel: ThoughtChannel?

    /// Content: text that isn't all whitespace, from a token that isn't one of the model's markers. A channel marker
    /// or a newline isn't content; the word "thought" inside a channel is.
    static func isContent(_ token: Generated) -> Bool {
        !token.isMarker && token.text.contains { !$0.isWhitespace }
    }

    /// #1633 (d): the reply's text, without the formatting Gemma 4 12B puts before its verdict on a bare prompt. Before
    /// the first content the reply may hold only whitespace, lone `<channel|>` markers and at most one empty thought
    /// channel (`<|channel>`, tokens reading exactly "thought\n", `<channel|>`), every marker known by its generated id;
    /// that prefix is dropped (planner's ruling, the one widening). Anything else, a channel holding anything else, a
    /// second one, or one after content, stays and fails closed as before. A reply with no marker in front is returned
    /// exactly as generated.
    static func replyText(_ tokens: [Generated], channel: ThoughtChannel?) -> String {
        let all = tokens.map(\.text).joined()
        guard let channel else { return all }
        var index = 0, droppedMarker = false, emptyChannelSeen = false
        while index < tokens.count {
            let token = tokens[index]
            if token.id == channel.close {
                droppedMarker = true
                index += 1
            } else if token.id == channel.open {
                guard !emptyChannelSeen,
                      let close = tokens[(index + 1)...].firstIndex(where: { $0.id == channel.close }) else { return all }
                let inside = tokens[(index + 1)..<close]
                guard inside.allSatisfy({ !$0.isMarker }), inside.map(\.text).joined() == "thought\n" else { return all }
                emptyChannelSeen = true
                droppedMarker = true
                index = close + 1
            } else if token.text.allSatisfy(\.isWhitespace) {
                index += 1
            } else {
                break
            }
        }
        return droppedMarker ? tokens[index...].map(\.text).joined() : all
    }

    static func isMarker(_ attr: UInt32) -> Bool {
        attr & (LLAMA_TOKEN_ATTR_CONTROL.rawValue | LLAMA_TOKEN_ATTR_USER_DEFINED.rawValue) != 0
    }

    /// How `generate` tokenized a prompt before #1633 (A): specials parsed everywhere. For the test that pins the two
    /// equal on text that spells no marker.
    func tokensParsingSpecials(_ prompt: String) throws -> [llama_token] {
        guard let v = vocab else { throw LlamaError.modelLoadFailed }
        return try tokenize(prompt, vocab: v, addSpecial: true, parseSpecial: true)
    }

    /// The id of a special token by its text, when the loaded vocabulary has it as one token.
    func specialTokenId(_ text: String) -> llama_token? {
        guard let v = vocab, let t = try? tokenize(text, vocab: v, addSpecial: false, parseSpecial: true), t.count == 1 else { return nil }
        return t[0]
    }

    func tokenize(_ text: String, vocab v: OpaquePointer, addSpecial: Bool, parseSpecial: Bool) throws -> [llama_token] {
        let utf8Count = text.utf8.count
        let maxTokenCount = utf8Count + 2
        var tokens = [llama_token](repeating: 0, count: maxTokenCount)
        let count = llama_tokenize(v, text, Int32(utf8Count), &tokens, Int32(maxTokenCount), addSpecial, parseSpecial)
        guard count >= 0 else { throw LlamaError.tokenizationFailed }
        return Array(tokens.prefix(Int(count)))
    }

    init(modelsDir: URL = IrisPaths.default.modelsDir) async throws {
        self.modelsDir = modelsDir
        llama_backend_init()
    }
    
    func loadModel(config: AuxiliaryModelConfig) async throws {
        let modelParams = llama_model_default_params()
        
        let path = modelsDir.appendingPathComponent(config.modelPathOrName).path
        guard let loadedModel = llama_model_load_from_file(path, modelParams) else {
            throw LlamaError.modelLoadFailed
        }
        let v = llama_model_get_vocab(loadedModel)
        residency.load(model: loadedModel, vocab: v)
        if let v { markerSpellings = Self.markerSpellings(vocab: v) }
        if let open = specialTokenId("<|channel>"), let close = specialTokenId("<channel|>") {
            thoughtChannel = ThoughtChannel(open: open, close: close)
        }
        
        print("LlamaCPPEngine loaded model at \(path)")
    }
    
    /// #1716: never frees the model under a call that's using it; see `ModelResidency`.
    func unloadModel() async {
        residency.unload()
    }

    /// #1708: the model goes with the engine, so a released fallback engine is freed only once nothing holds it, never under
    /// a call still running on it (a call holds the engine, so none is in flight here and `unload` frees at once). #1709: it
    /// also means an engine let go before `exit` no longer trips ggml's Metal `GGML_ASSERT([rsets->data count] == 0)` in its
    /// static destructors (#1007).
    deinit {
        residency.unload()
    }
    
    func generate(prompt: String, jsonSchema: String?) async throws -> String {
        // #1716: a call that starts after an unload gets no model, and the guard fails closed on the throw.
        guard let (m, v) = residency.enter() else {
            throw LlamaError.modelLoadFailed
        }
        defer { residency.leave() }
        
        let tokens = try promptTokens(prompt, vocab: v)
        let tokenCount = Int32(tokens.count)
        guard tokenCount > 0 else { throw LlamaError.tokenizationFailed }
        
        var contextParams = llama_context_default_params()
        let requiredCtx = UInt32(tokenCount + 256)
        contextParams.n_ctx = requiredCtx > 2048 ? requiredCtx : 2048
        let requiredBatch = UInt32(tokenCount)
        contextParams.n_batch = requiredBatch > 512 ? requiredBatch : 512
        
        guard let ctx = llama_init_from_model(m, contextParams) else {
            throw LlamaError.contextCreationFailed
        }
        defer { llama_free(ctx) }
        
        var promptTokens = tokens
        let batch = llama_batch_get_one(&promptTokens, Int32(promptTokens.count))
        
        guard llama_decode(ctx, batch) == 0 else { throw LlamaError.decodingFailed }
        
        var generated: [Generated] = []
        var hasContent = false
        let canary = Self.canaryReply
        
        for _ in 0..<128 { // Max tokens to generate
            guard let logits = llama_get_logits_ith(ctx, -1) else { throw LlamaError.decodingFailed }
            
            let vocabSize = llama_vocab_n_tokens(v)
            var maxLogit = logits[0]
            var nextToken: llama_token = 0
            
            for i in 1..<Int(vocabSize) {
                if logits[i] > maxLogit {
                    maxLogit = logits[i]
                    nextToken = llama_token(i)
                }
            }
            
            // #1633 (d), the canary's call only: any end of generation besides EOS ends the reply once it has content.
            // Gemma 4 12B ends its verdict with an end-of-turn and then rambled on; E2B often opens with one and then answers.
            if Self.stops(isEOS: nextToken == llama_vocab_eos(v), isEOG: llama_vocab_is_eog(v, nextToken),
                          hasContent: hasContent, canary: canary) { break }
            
            var buffer = [CChar](repeating: 0, count: 16)
            let length = llama_token_to_piece(v, nextToken, &buffer, Int32(buffer.count), 0, false)
            var piece = ""
            if length > 0 {
                let nullTruncated = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                piece = String(decoding: nullTruncated, as: UTF8.self)
            }
            let token = Generated(id: nextToken, text: piece, isMarker: Self.isMarker(llama_vocab_get_attr(v, nextToken).rawValue))
            generated.append(token)
            hasContent = hasContent || Self.isContent(token)
            
            var tokenArr = [nextToken]
            let singleBatch = llama_batch_get_one(&tokenArr, 1)
            
            guard llama_decode(ctx, singleBatch) == 0 else { throw LlamaError.decodingFailed }
        }
        
        return Self.finish(generated, channel: thoughtChannel, canary: canary)
    }
}
