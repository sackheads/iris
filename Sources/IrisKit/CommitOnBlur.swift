import SwiftUI

/// #1663: a Settings text field whose draft is saved on Return, when the field loses focus, and when it goes away, so a
/// value typed or pasted and left there is saved rather than only looking saved.
struct CommitOnBlur: ViewModifier {
    let commit: () -> Void
    @FocusState private var isFocused: Bool

    func body(content: Self.Content) -> some View {
        content
            .focused($isFocused)
            .onSubmit(commit)
            .onChange(of: isFocused) { _, now in if !now { commit() } }
            .onDisappear(perform: commit)
    }
}

extension View {
    func commitsOnBlur(_ commit: @escaping () -> Void) -> some View { modifier(CommitOnBlur(commit: commit)) }
}

/// #1663: the line under a field whose draft differs from what's saved; nil when they match.
enum UnsavedDraft {
    static func note(draft: String, saved: String) -> String? {
        draft.trimmingCharacters(in: .whitespacesAndNewlines) == saved ? nil : "Not saved yet: press Return or leave the field to save it."
    }
}
