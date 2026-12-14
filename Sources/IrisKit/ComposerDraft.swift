import Observation

/// The composer's text (#1723), held where `ChatView.body` never reads it. As `@State` on `ChatView` every keystroke
/// re-ran that body, which rebuilt the transcript `List` and re-diffed every row's ID: about half the main thread's
/// busy time per key in a 3,000-message chat. The views that show it (the text view, the send button, the thinking
/// bubble) read it in their own bodies, and submit and stash read it when they run.
@Observable @MainActor final class ComposerDraft {
    var text = ""

    var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
