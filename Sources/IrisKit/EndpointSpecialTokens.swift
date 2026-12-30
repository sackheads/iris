import Foundation

/// A custom OpenAI-compatible endpoint (llama.cpp server, Ollama, vLLM: `OPENAI_BASE_URL` or a routed provider) renders the
/// chat template into one prompt and tokenizes it with special tokens parsed, so a `<|im_start|>` in a tool result can be
/// a real turn boundary there. On the way out, a WORD JOINER (U+2060) goes inside each special-token spelling in what
/// that request sends, so no tokenizer matches it and the model still reads the text; on the way back the joiner is taken
/// out of exactly those spellings again, so a model echoing one into a `write_file` writes the original bytes. Nothing
/// stored or displayed changes. OpenAI's own API, Gemini and Anthropic parse no special tokens from content, so they
/// never get it. `<think>` is left out: it opens no turn, and our own transcripts hold it as ordinary text.
enum EndpointSpecialTokens {
    static let joiner = "\u{2060}"

    /// Each family's spelling, its opener captured alone so the joiner goes straight after it. No class holds `<` or `[`,
    /// so a spelling never contains another's opener (what `StreamRestorer` relies on).
    private static let spellings: [NSRegularExpression] = [
        #"(<)(\|[A-Za-z0-9_.:\-]{1,64}\|>)"#,      // ChatML, Llama 3, Phi, Qwen: <|im_start|>, <|eot_id|>
        #"(<)(｜[^｜<>\[\s]{1,64}｜>)"#,            // DeepSeek: <｜begin▁of▁sentence｜>
        #"(<)((?:start|end)_of_turn>)"#,           // Gemma
        #"(\[)(/?INST\])"#,                        // Mistral
        #"(<)(/?s>)"#,                             // the sentence markers; HTML's <s> too, mended exactly on the way back
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let neutralized: [NSRegularExpression] = [
        #"(<)\#u{2060}(\|[A-Za-z0-9_.:\-]{1,64}\|>)"#,
        #"(<)\#u{2060}(｜[^｜<>\[\s]{1,64}｜>)"#,
        #"(<)\#u{2060}((?:start|end)_of_turn>)"#,
        #"(\[)\#u{2060}(/?INST\])"#,
        #"(<)\#u{2060}(/?s>)"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// The longest spelling, joiner included: what a stream holds back at most.
    static let longestSpelling = 70

    /// Whether a request to `baseURL` gets this: any custom base URL, loopback included, but not OpenAI's own API.
    static func applies(baseURL: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return URL(string: trimmed)?.host?.lowercased() != "api.openai.com"
    }

    static func neutralize(_ text: String) -> String { rewrite(text, spellings, template: "$1\(joiner)$2") }

    /// `neutralize` undone: the joiner removed from exactly the spellings it was put into. A joiner a file really had
    /// in that one spot (`<`, U+2060, `|im_start|>`) would go too; no real text is known to hold one.
    static func restore(_ text: String) -> String {
        text.contains(joiner) ? rewrite(text, neutralized, template: "$1$2") : text
    }

    static func neutralize(_ value: JSONValue) -> JSONValue { map(value, neutralize) }
    static func restore(_ value: JSONValue) -> JSONValue { map(value, restore) }

    private static func rewrite(_ text: String, _ patterns: [NSRegularExpression], template: String) -> String {
        guard text.contains("<") || text.contains("[") else { return text }
        return patterns.reduce(text) { result, pattern in
            pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
    }

    private static func map(_ value: JSONValue, _ transform: (String) -> String) -> JSONValue {
        switch value {
        case .string(let s): return .string(transform(s))
        case .object(let o): return .object(o.mapValues { map($0, transform) })
        case .array(let a): return .array(a.map { map($0, transform) })
        default: return value
        }
    }

    /// `restore` over a stream of text deltas, where a spelling can be split between two of them: the tail from the last
    /// `<` or `[` is held back while it is short enough to still be one, and let go at the end.
    struct StreamRestorer {
        private var pending = ""

        mutating func take(_ delta: String) -> String {
            pending += delta
            guard let opener = pending.lastIndex(where: { $0 == "<" || $0 == "[" }),
                  pending.distance(from: opener, to: pending.endIndex) <= EndpointSpecialTokens.longestSpelling else {
                defer { pending = "" }
                return EndpointSpecialTokens.restore(pending)
            }
            let ready = String(pending[..<opener])
            pending = String(pending[opener...])
            return EndpointSpecialTokens.restore(ready)
        }

        mutating func flush() -> String {
            defer { pending = "" }
            return EndpointSpecialTokens.restore(pending)
        }
    }
}
