import Foundation
import LlamaSwift

enum LlamaError: Error {
    case initializationFailed
    case modelLoadFailed
    case contextCreationFailed
    case tokenizationFailed
    case decodingFailed
}

final class LlamaCPPEngine: AuxiliaryInferenceEngine, @unchecked Sendable {
    private var model: OpaquePointer?
    private var vocab: OpaquePointer?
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
        return try tokenize("", vocab: v, addSpecial: true, parseSpecial: false) + plainTokens(prompt, vocab: v)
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
        self.model = loadedModel
        let v = llama_model_get_vocab(loadedModel)
        self.vocab = v
        if let v { markerSpellings = Self.markerSpellings(vocab: v) }
        
        print("LlamaCPPEngine loaded model at \(path)")
    }
    
    func unloadModel() async {
        if let m = model {
            llama_model_free(m)
            model = nil
        }
        vocab = nil
    }
    
    func generate(prompt: String, jsonSchema: String?) async throws -> String {
        guard let m = model, let v = vocab else {
            throw LlamaError.modelLoadFailed
        }
        
        let tokens = try promptTokens(prompt)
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
        
        var generatedText = ""
        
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
            
            if nextToken == llama_vocab_eos(v) { break }
            
            var buffer = [CChar](repeating: 0, count: 16)
            let length = llama_token_to_piece(v, nextToken, &buffer, Int32(buffer.count), 0, false)
            if length > 0 {
                let nullTruncated = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                generatedText += String(decoding: nullTruncated, as: UTF8.self)
            }
            
            var tokenArr = [nextToken]
            let singleBatch = llama_batch_get_one(&tokenArr, 1)
            
            guard llama_decode(ctx, singleBatch) == 0 else { throw LlamaError.decodingFailed }
        }
        
        return generatedText
    }
}
