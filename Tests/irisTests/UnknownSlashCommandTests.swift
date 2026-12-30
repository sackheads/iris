import Testing
import Foundation
@testable import IrisKit

/// #1808: a mistyped command is answered locally and never sent to the model.
@MainActor
@Suite("Unknown slash commands", .timeLimit(.minutes(1)))
struct UnknownSlashCommandTests {
    @Test("a near miss suggests the command it was close to")
    func nearMiss() {
        #expect(SlashCommandItem.unknownCommandReply(for: "/awa iris what time is it?")
                == "Unknown command /awa. Did you mean /a2a? Or put a word before it to send it as a message.")
        #expect(SlashCommandItem.unknownCommandReply(for: "/job")?.contains("Did you mean /jobs?") == true)
        #expect(SlashCommandItem.unknownCommandReply(for: "  /vibecp show")?.contains("Did you mean /vibecop?") == true)
    }

    @Test("an unknown word with no close command says so and where to look")
    func unknownWithoutSuggestion() {
        let reply = SlashCommandItem.unknownCommandReply(for: "/frobnicate now")
        #expect(reply == "Unknown command /frobnicate. Type / to see the commands, or put a word before it to send it as a message.")
        // Three letters allow one edit, so /tmp (two from /mcp) is not called a near miss.
        #expect(SlashCommandItem.unknownCommandReply(for: "/tmp")?.contains("Did you mean") == false)
    }

    @Test("a path, a capitalised word or a slash mid-message isn't a command attempt")
    func notCommandAttempts() {
        for text in ["/usr/bin is where it lives", "/Users/me/notes.md", "/tmp/", "/Hello there",
                     "/ alone", "/", "look at /awa", "/a2a2/x", "/éa"] {
            #expect(SlashCommandItem.unknownCommandReply(for: text) == nil, "\(text)")
        }
    }

    @Test("every known command word, and the /stats alias, is left alone")
    func knownCommandsUnaffected() {
        for word in SlashCommandItem.knownWords() {
            #expect(SlashCommandItem.unknownCommandReply(for: word) == nil, "\(word)")
            #expect(SlashCommandItem.unknownCommandReply(for: "\(word) some argument") == nil, "\(word)")
        }
        #expect(SlashCommandItem.knownWords().contains("/vibecop"))
        #expect(SlashCommandItem.knownWords().contains("/stats"))
    }

    private func app() -> (AppState, UUID) {
        let app = AppState(); app.conversations.removeAll()
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        return (app, id)
    }

    @Test("sendMessage answers a mistyped command locally, sends nothing, and reports it unsent")
    func sendMessageRefuses() {
        let (app, id) = app()
        let sent = app.sendMessage("/awa iris what time is it?")
        let messages = app.conversations.first { $0.id == id }?.messages ?? []
        #expect(sent == false)
        #expect(!messages.contains { $0.role == .user })
        #expect(messages.last?.role == .system)
        #expect(messages.last?.content == "Unknown command /awa. Did you mean /a2a? Or put a word before it to send it as a message.")
        #expect(!app.hasTurnInFlight(for: id))
    }

    @Test("sendMessage still runs a known command and reports it taken")
    func sendMessageKnownCommand() {
        let (app, id) = app()
        #expect(app.sendMessage("/role") == true)
        let last = app.conversations.first { $0.id == id }?.messages.last?.content ?? ""
        #expect(last.contains("No role"))
    }
}
