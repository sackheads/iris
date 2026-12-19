import Testing
import Foundation
@testable import IrisKit

/// #933: Cmd-S stashes the composer's current text and clears the input; the next send refills
/// it. One slot, in-memory (matches the Claude Code behavior the issue describes) — pure logic
/// so `ChatView`'s handlers are thin dispatchers onto it.
@Suite("Prompt stash (#933)")
struct PromptStashTests {
    @Test("stashing non-empty input clears the field and fills the slot")
    func stashesNonEmptyInput() {
        let result = PromptStash.stashing(input: "finish the refactor", existingStash: nil)
        #expect(result.newInput == "")
        #expect(result.newStash == "finish the refactor")
    }

    @Test("stashing empty (or whitespace-only) input is a no-op: nothing to stash, nothing cleared")
    func emptyInputIsNoOp() {
        let result = PromptStash.stashing(input: "   \n  ", existingStash: "already stashed")
        #expect(result.newInput == "   \n  ", "unchanged: no-op leaves the input exactly as it was")
        #expect(result.newStash == "already stashed", "the existing stash is untouched, never cleared by an empty press")
    }

    @Test("stashing while a stash already exists overwrites it: single slot, last one wins")
    func overwritesExistingStash() {
        let result = PromptStash.stashing(input: "a second thing", existingStash: "the first thing")
        #expect(result.newInput == "")
        #expect(result.newStash == "a second thing")
    }

    @Test("refilling a pending stash fills the input and consumes the slot")
    func refillsPendingStash() {
        let result = PromptStash.refilling(stash: "finish the refactor")
        #expect(result.newInput == "finish the refactor")
        #expect(result.newStash == nil, "a stash is used once")
    }

    @Test("refilling with no stash pending is a no-op: no input is produced")
    func noStashIsNoOp() {
        let result = PromptStash.refilling(stash: nil)
        #expect(result.newInput == nil)
        #expect(result.newStash == nil)
    }

    @Test("submitting with a pending stash sends the typed text and refills from the stash (#933 review finding 2)")
    func submittingRefillsFromPendingStash() {
        var sent: [String] = []
        let result = PromptStash.submitting(input: "an interim question", stash: "finish the refactor") { sent.append($0); return true }
        #expect(sent == ["an interim question"], "what's sent is the field's own text, never the stash")
        #expect(result.sent)
        #expect(result.newInput == "finish the refactor")
        #expect(result.newStash == nil, "consumed by this send")
    }

    @Test("submitting with no pending stash sends the typed text and leaves the field empty")
    func submittingWithNoStashClearsTheField() {
        var sent: [String] = []
        let result = PromptStash.submitting(input: "an interim question", stash: nil) { sent.append($0); return true }
        #expect(sent == ["an interim question"])
        #expect(result.newInput == "", "nothing to refill, so the field stays cleared")
        #expect(result.newStash == nil)
    }

    @Test("a refused send keeps the typed text in the field and the stash pending (#1808)")
    func refusedSendKeepsTheComposer() {
        var sent: [String] = []
        let result = PromptStash.submitting(input: "/awa iris hi", stash: "finish the refactor") { sent.append($0); return false }
        #expect(sent == ["/awa iris hi"], "it was offered once")
        #expect(!result.sent)
        #expect(result.newInput == "/awa iris hi", "the text stays to be fixed")
        #expect(result.newStash == "finish the refactor", "a refused send doesn't consume the stash")
    }

    @Test("a real AppState refusal flows through: an unknown command stays in the field")
    @MainActor
    func appStateRefusalKeepsTheField() {
        let app = AppState(); app.conversations.removeAll()
        let id = UUID(); app.createNewConversation(id: id); app.selectedConversationId = id
        let result = PromptStash.submitting(input: "/awa iris hi", stash: nil) { app.sendMessage($0) }
        #expect(!result.sent)
        #expect(result.newInput == "/awa iris hi")
        let taken = PromptStash.submitting(input: "/role", stash: nil) { app.sendMessage($0) }
        #expect(taken.sent && taken.newInput == "")
    }
}
