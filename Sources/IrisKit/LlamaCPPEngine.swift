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

    /// #1633: how a prompt is framed for the loaded model, read from its own `tokenizer.chat_template`.
    private var format: PromptFormat = .raw

    enum PromptFormat: Equatable { case raw, gemma4 }

    /// One run of the prompt's tokens: `parseSpecial` only for the format's own markers, never for the prompt's text.
    struct Segment: Equatable {
        let text: String
        let parseSpecial: Bool
    }

    /// #1633: Gemma 4's canonical template (thinking off) is the one this frames by hand; llama.cpp's built-in
    /// templates don't include it and there's no Jinja here. Any other template keeps the raw prompt.
    static func promptFormat(chatTemplate: String?) -> PromptFormat {
        guard let t = chatTemplate, t.contains("<|turn>model"), t.contains("<|channel>thought") else { return .raw }
        return .gemma4
    }

    /// The prompt as the model's template frames it. Gemma 4's generation prompt with thinking off ends in an empty
    /// thought channel, which is why a raw prompt got that channel (and an end-of-turn) back in place of a verdict.
    /// The prompt's own text never parses special tokens, so a guarded text can't forge a turn or a channel.
    static func segments(prompt: String, format: PromptFormat) -> [Segment] {
        switch format {
        case .raw:
            return [Segment(text: prompt, parseSpecial: false)]
        case .gemma4:
            return [Segment(text: "<|turn>user\n", parseSpecial: true), Segment(text: prompt, parseSpecial: false),
                    Segment(text: "<turn|>\n<|turn>model\n<|channel>thought\n<channel|>", parseSpecial: true)]
        }
    }

    private func tokenize(_ text: String, vocab v: OpaquePointer, addSpecial: Bool, parseSpecial: Bool) throws -> [llama_token] {
        let utf8Count = text.utf8.count
        let maxTokenCount = utf8Count + 2
        var tokens = [llama_token](repeating: 0, count: maxTokenCount)
        let count = llama_tokenize(v, text, Int32(utf8Count), &tokens, Int32(maxTokenCount), addSpecial, parseSpecial)
        guard count >= 0 else { throw LlamaError.tokenizationFailed }
        return Array(tokens.prefix(Int(count)))
    }

    /// The loaded model's tokens for `prompt`, framed by its template: the model's BOS, then each segment.
    func promptTokens(_ prompt: String) throws -> [llama_token] {
        guard let v = vocab else { throw LlamaError.modelLoadFailed }
        var tokens = try tokenize("", vocab: v, addSpecial: true, parseSpecial: false)
        for segment in Self.segments(prompt: prompt, format: format) {
            tokens += segment.parseSpecial ? try tokenize(segment.text, vocab: v, addSpecial: false, parseSpecial: true)
                : try plainTokens(segment.text, vocab: v)
        }
        return tokens
    }

    /// `text` as plain text only. llama.cpp matches a user-defined token even with special parsing off, and Gemma 4's
    /// turn and channel markers are user-defined, so a guarded text spelling one got the marker itself (#1633, found
    /// against the real gguf). Such a token's text is split and tokenized as two halves until no half is a marker.
    private func plainTokens(_ text: String, vocab v: OpaquePointer) throws -> [llama_token] {
        var out: [llama_token] = []
        for token in try tokenize(text, vocab: v, addSpecial: false, parseSpecial: false) {
            guard Self.isMarker(llama_vocab_get_attr(v, token).rawValue) else { out.append(token); continue }
            let piece = Array(String(cString: llama_vocab_get_text(v, token)))
            // A one-character marker can't be split, so the text fails closed. None of the 24 control or user-defined
            // tokens in the E2B, E4B or 12B Gemma 4 vocabularies is one character (dev-3's review).
            guard piece.count > 1 else { throw LlamaError.tokenizationFailed }
            let mid = piece.count / 2
            out += try plainTokens(String(piece[..<mid]), vocab: v) + plainTokens(String(piece[mid...]), vocab: v)
        }
        return out
    }

    static func isMarker(_ attr: UInt32) -> Bool {
        attr & (LLAMA_TOKEN_ATTR_CONTROL.rawValue | LLAMA_TOKEN_ATTR_USER_DEFINED.rawValue) != 0
    }

    /// The id of a special token by its text, when the loaded vocabulary has it as one token.
    func specialTokenId(_ text: String) -> llama_token? {
        guard let v = vocab, let t = try? tokenize(text, vocab: v, addSpecial: false, parseSpecial: true), t.count == 1 else { return nil }
        return t[0]
    }

    var promptFormatForTesting: PromptFormat { format }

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
        self.vocab = llama_model_get_vocab(loadedModel)
        self.format = Self.promptFormat(chatTemplate: llama_model_chat_template(loadedModel, nil).map { String(cString: $0) })
        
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
            
            // #1633: any end-of-generation token, not only EOS: Gemma 4 12B ends its answer with end-of-turn, which renders
            // as nothing, and generating past it appended junk that made a SAFE unreadable (every text blocked).
            if llama_vocab_is_eog(v, nextToken) { break }
            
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
