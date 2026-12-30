import Foundation

/// The thought bubble's Markdown (#1935): bold, italics and `inline code`, with Foundation's inline parser, and a
/// fenced block's lines as code. Not MarkdownUI or Textual: Brian, 12-30, "the markdown emitted in the thinking bubble
/// is generally pretty simple". Text still streaming in, with a `**` or a backtick not yet closed, shows as written,
/// so a span doesn't flicker in and out of bold token by token.
enum ThinkingMarkdown {
    static func render(_ text: String) -> AttributedString {
        var result = AttributedString()
        var prose = ""
        var inFence = false
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            let end = i < lines.count - 1 ? "\n" : ""
            // A fence line itself isn't shown; what's between two (or after an unclosed one, mid-stream) is code.
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                result += inline(prose)
                prose = ""
                inFence.toggle()
                continue
            }
            if inFence {
                var code = AttributedString(line + end)
                code.inlinePresentationIntent = .code
                result += code
            } else {
                prose += line + end
            }
        }
        result += inline(prose)
        return result
    }

    /// One run of prose: inline Markdown, or the text as written when it doesn't parse. The parser itself leaves an
    /// unclosed `**` or backtick as written, and still renders the closed spans before it.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
