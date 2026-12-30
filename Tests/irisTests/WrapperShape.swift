import Foundation
@testable import IrisKit

/// Read fidelity 1a: every `<untrusted_context>` wrapper carries its own random id, so a test that compares wrapped text
/// to a literal, or two wraps to each other, takes the ids out first. A test about the wrapper itself checks the id.
enum WrapperShape {
    private static let id = try! NSRegularExpression(pattern: #" id="[0-9a-f]{32}""#)

    /// `text` with every wrapper id removed: `<untrusted_context source="x">` … `</untrusted_context>`, the shape before 1a.
    static func normalized(_ text: String) -> String {
        id.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }

    /// `wrapped` with only its own wrapper's id taken out, never anything in the content: for a test that unwraps one
    /// text by the old shape's arithmetic.
    static func ownTags(_ wrapped: String) -> String {
        guard let id = InjectionGuard.wrapperId(of: wrapped) else { return wrapped }
        return wrapped.replacingOccurrences(of: " id=\"\(id)\"", with: "")
    }
}
