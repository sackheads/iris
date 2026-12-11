import SwiftUI

/// The guide's grade line for one model (#1696), or nothing when the guide doesn't know the id or
/// there is no trusted guide. Plain `Text` only: the guide's words are third-party.
struct ModelGradeLine: View {
    let family: String?
    let model: String
    /// Starts the line with the model's id, for a list of several.
    var named = false
    var book: ModelGuideBook = .shared

    var body: some View {
        if let entry = book.entry(family: family, model: model), let line = ModelGuide.line(entry) {
            Text(verbatim: named ? "\(model): \(line)" : line)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .help(ModelGuide.detail(entry))
        }
    }
}

/// Where the grades come from, for Settings' Models tab. Nothing when there is no trusted guide.
struct ModelGuideSourceLine: View {
    var book: ModelGuideBook = .shared

    var body: some View {
        if let guide = book.guide {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Self.text(generatedAt: guide.generatedAt))
                    .fixedSize(horizontal: false, vertical: true)
                // Our own constant, not the guide's text, so a link is safe (the minder's review).
                Link(ModelGuide.sourcePage, destination: ModelGuide.sourcePageURL)
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
    }

    static func text(generatedAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return "Grades under a model are from \(ModelGuide.sourceName), which Iris fetches daily; this copy was compiled \(formatter.string(from: generatedAt)). They're advice only and change no setting. \(ModelGuide.legend)"
    }
}
