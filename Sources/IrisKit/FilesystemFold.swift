import Foundation

/// How the Mac's filesystem compares names: canonical decomposition, then Unicode case folding, as a case-insensitive
/// APFS volume does. A host command's program names and paths are matched against Iris's denylists (the code-host
/// programs, Iris's protected stores, the files a program runs later) through this, never through `==` or
/// `lowercased()` alone. The filesystem opens and runs spellings those don't equal, so either one fails open.
/// Allowlists keep their exact match, since a variant there only fails closed.
enum FilesystemFold {
    static func fold(_ text: String) -> String {
        text.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    static func fold<S: StringProtocol>(_ text: S) -> String { fold(String(text)) }

    /// Whether `scalar` is a non-ASCII scalar whose folding yields ASCII text: a spelling the filesystem treats as an
    /// ASCII name.
    static func foldsOntoASCII(_ scalar: Unicode.Scalar) -> Bool {
        guard !scalar.isASCII else { return false }
        let folded = fold(String(scalar))
        return !folded.isEmpty && folded.unicodeScalars.allSatisfy(\.isASCII)
    }
}
