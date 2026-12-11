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
            Text(verbatim: Self.text(generatedAt: guide.generatedAt))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func text(generatedAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return "Grades under a model (software, terminal, tool use, long tasks, quick work, cost) are from \(ModelGuide.sourceName) (\(ModelGuide.sourcePage)), which Iris fetches daily; this copy was compiled \(formatter.string(from: generatedAt)). They're advice only and change no setting. ? marks a provisional grade."
    }
}
