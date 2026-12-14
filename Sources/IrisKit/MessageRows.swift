import AppKit
import SwiftUI

/// The transcript's rows, split out of `ChatView` so a body re-run there does not re-run all of them: at
/// 3,000 messages every composer key re-ran every row's closure, about 65 ms of main thread a key (#1472).
/// A key no longer re-runs `ChatView.body` at all (`ComposerDraft`, #1723). SwiftUI skips this body when `==`
/// holds. It takes the conversation's id, never the `Conversation` (whose `==` is identity), and reads
/// the live value from `state` here, so an in-place edit still repaints its row (#223, #224).
struct MessageRows: View, Equatable {
    let conversationId: UUID
    let state: AppState
    let selectedMessageIDs: Set<UUID>

    nonisolated static func == (a: MessageRows, b: MessageRows) -> Bool {
        a.state === b.state && a.conversationId == b.conversationId && a.selectedMessageIDs == b.selectedMessageIDs
    }

    #if DEBUG
    /// Body runs per conversation, for the test that a composer keystroke skips them.
    @MainActor static var bodyRuns: [UUID: Int] = [:]
    #endif

    var body: some View {
        #if DEBUG
        let _ = Self.bodyRuns[conversationId, default: 0] += 1
        #endif
        if let conv = state.conversations.first(where: { $0.id == conversationId }) {
            rows(conv)
        }
    }

    private func rows(_ conv: Conversation) -> some View {
        ForEach(MessageItem.group(conv.messages)) { item in
            Group {
                switch item {
                case .single(let message):
                    MessageView(message: message, state: state,
                                transcriptAvailable: EventCard.transcriptAvailable(
                                    for: message, in: state.conversations),
                                conversationId: conv.id,
                                conversationTitle: conv.title,
                                isTainted: conv.hasUntrustedToolOutput,
                                isSelected: selectedMessageIDs.contains(item.id))
                case .systemGroup(_, let messages):
                    SystemGroupView(messages: messages, appState: state)
                }
            }
            .tag(item.id)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .contextMenu {
                Button("Copy as Markdown") {
                    Self.copyToClipboard(ids: selectedMessageIDs.contains(item.id) ? selectedMessageIDs : [item.id],
                                         from: conv, state: state, asMarkdown: true)
                }
                Button("Copy as Text") {
                    Self.copyToClipboard(ids: selectedMessageIDs.contains(item.id) ? selectedMessageIDs : [item.id],
                                         from: conv, state: state, asMarkdown: false)
                }
            }
        }
    }

    @MainActor
    static func copyToClipboard(ids: Set<UUID>, from conv: Conversation, state: AppState, asMarkdown: Bool) {
        var selectedMessages: [ChatMessage] = []
        for item in MessageItem.group(conv.messages) {
            if ids.contains(item.id) {
                switch item {
                case .single(let msg): selectedMessages.append(msg)
                case .systemGroup(_, let msgs): selectedMessages.append(contentsOf: msgs)
                }
            }
        }

        guard !selectedMessages.isEmpty else { return }

        let format: ChatMessage.ExportFormat = asMarkdown ? .markdown : .plainText
        let text = selectedMessages
            .map { state.liveMessage($0).exportLine(format: format) }
            .joined(separator: "\n\n") + "\n\n"

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
