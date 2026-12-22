import Foundation
import Testing
@testable import IrisKit

/// #1829: the person names a session from its sidebar row: its title (what the sidebar shows) and its card's name (what
/// peers address with `name:`), never its role.
@MainActor
@Suite("Renaming a session from the sidebar (#1829)")
struct SessionRenameTests {
    private func app() throws -> AppState {
        AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
    }

    private func conv(_ app: AppState, _ id: UUID) throws -> Conversation {
        try #require(app.conversations.first { $0.id == id })
    }

    private func notes(_ app: AppState, _ id: UUID) -> [String] {
        app.conversations.first { $0.id == id }?.messages.filter { $0.role == .system }.map(\.content) ?? []
    }

    @Test("a rename sets the title and the card's name, keeps the role and the rest of the card, and is addressable")
    func renames() throws {
        let app = try app()
        let id = app.createNewConversation(select: false)
        let idx = try #require(app.conversations.firstIndex { $0.id == id })
        app.conversations[idx].role = "developer-2"
        app.setSessionCard(for: id, SessionCard(name: "dev", description: "builds #1856", lane: "roles"))
        #expect(app.renameSession(id, to: "  review-minder \n"))
        let c = try conv(app, id)
        #expect(c.title == "review-minder" && c.sessionCard?.name == "review-minder")
        #expect(c.role == "developer-2", "the role is the address peers already use")
        #expect(c.sessionCard?.description == "builds #1856" && c.sessionCard?.lane == "roles")
        #expect((try? SessionDirectory.resolve("name:review-minder", in: app.conversations, excluding: UUID()).get()) == id)
        #expect((try? SessionDirectory.resolve("role:developer-2", in: app.conversations, excluding: UUID()).get()) == id)

        let bare = app.createNewConversation(select: false)
        #expect(app.renameSession(bare, to: "planner"))
        #expect(try conv(app, bare).sessionCard?.name == "planner" && conv(app, bare).sessionCard?.description == "")
    }

    @Test("refused, with a note in the session and nothing changed: Iris, an empty name, another session's name")
    func refusals() throws {
        let app = try app()
        let iris = app.createNewConversation(select: false)
        let idx = try #require(app.conversations.firstIndex { $0.id == iris })
        app.conversations[idx].isPinned = true
        app.conversations[idx].title = "Iris"
        #expect(!app.renameSession(iris, to: "boss"))
        #expect(try conv(app, iris).title == "Iris" && notes(app, iris).last == "[session] Not renamed: Iris keeps its name.")

        let a = app.createNewConversation(title: "Release notes", select: false)
        #expect(!app.renameSession(a, to: " \n "))
        #expect(try conv(app, a).title == "Release notes" && conv(app, a).sessionCard == nil)
        #expect(notes(app, a).last == "[session] Not renamed: a session's name can't be empty.")

        let b = app.createNewConversation(select: false)
        #expect(app.renameSession(b, to: "planner"))
        #expect(!app.renameSession(a, to: "PLANNER"), "names compare as peers address them")
        #expect(try conv(app, a).title == "Release notes")
        #expect(notes(app, a).last?.contains("another session is already named") == true)
        #expect(app.renameSession(b, to: "planner"), "its own name again is fine")

        // dev-1's review: another session's role is refused too, so a bare word never names two sessions.
        let holder = app.createNewConversation(select: false)
        app.conversations[try #require(app.conversations.firstIndex { $0.id == holder })].role = "review-minder"
        #expect(!app.renameSession(a, to: "Review-Minder"))
        #expect(notes(app, a).last == "[session] Not renamed: `Review-Minder` is another session's role, and peers address sessions by role too.")
        #expect(app.renameSession(holder, to: "review-minder"), "its own role is fine")
    }

    @Test("a refusal from another row's menu is shown in the conversation on screen too, and only once in its own")
    func refusalShownWhereThePersonIs() throws {
        let app = try app()
        let shown = app.createNewConversation(select: false)
        let other = app.createNewConversation(title: "Release notes", select: false)
        app.selectedConversationId = shown
        #expect(!app.renameSession(other, to: " "))
        #expect(notes(app, other).last == "[session] Not renamed: a session's name can't be empty.")
        #expect(notes(app, shown).last == "[session] `Release notes` not renamed: a session's name can't be empty.")

        app.selectedConversationId = other
        let before = notes(app, other).count
        #expect(!app.renameSession(other, to: " "))
        #expect(notes(app, other).count == before + 1, "the selected session itself gets one note, not two")
    }
}
