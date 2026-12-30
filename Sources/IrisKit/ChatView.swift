import SwiftUI
import MarkdownUI
import UniformTypeIdentifiers

struct ChatView: View {
    @State var state: AppState
    /// #1723: read only by the composer's own views, never by this body.
    @State private var draft: ComposerDraft
    @State private var composerHeight: CGFloat = 24
    @State private var showCostBreakdown = false
    @State private var emojiModel = EmojiTokenModel()
    @State private var slashModel = SlashCommandModel()
    @State private var draftAttachments: [FileAttachment] = []
    /// #933: Cmd-S's single stash slot. In-memory, like `draft`/`draftAttachments` above —
    /// never persisted, and not reset on a conversation switch either, matching how those two
    /// already behave.
    @State private var stashedPrompt: String? = nil
    @State private var isDraggingOver = false
    @State private var selectedMessageIDs = Set<UUID>()
    /// Guards `scrollAfterUpdate` so one SwiftUI update pass enqueues at most one scroll (#183 fix
    /// round 2), whether that scroll follows to the bottom, and the person's pending send (#1882).
    /// See that function's doc comment for why: several `onChange` handlers can fire in the same
    /// pass, and only coalescing to a single, later-evaluated scroll makes the pending search-reveal
    /// target reliably win regardless of which handler happened to run first.
    @State private var scrollPass = TranscriptFollow.Pass()
    /// Toggled by the toolbar "cpu" badge; drives `ActivityStripView`'s collapsed/expanded state.
    /// Replaces the old `SubagentPopoverView` popover (#217 + #19). Not persisted. Starts `true`:
    /// fix round 1's ruling is that the strip defaults to expanded whenever a subagent/evaluator
    /// run exists (a manual collapse is remembered only until the strip empties out, at which
    /// point `ActivityStripView` resets this back to `true` itself).
    @State private var activityStripExpanded = true
    /// The cpu button's other job: with no run on the strip it shows a one-line "No active runs" note (#982).
    @State private var activityStripIdleNote = false
    /// The goal progress popover (#882), opened from the toolbar.
    @State private var showGoalProgress = false
    /// Whether the Archived disclosure group is open. The single source of truth: the group
    /// binds to it directly, so the disclosure triangle always does what it looks like it does.
    @State private var archivedExpanded = false
    /// #960: which teams are collapsed. Absent means expanded — a newly created team, which is
    /// never in this set, opens expanded by default.
    @State private var collapsedTeams: Set<UUID> = []
    /// #960: the team being renamed, and the text field's live value.
    @State private var renamingTeam: SidebarGroup?
    @State private var renamingTeamText = ""
    /// #1829: the session being renamed from its row, and the name being typed.
    @State private var renamingSession: Conversation?
    @State private var renamingSessionText = ""
    /// #960: the team pending the delete confirmation (non-destructive: ungroups its members).
    @State private var deletingTeam: SidebarGroup?
    /// #960: the "New Team" prompt's live text.
    @State private var showNewTeamPrompt = false
    @State private var newTeamName = ""
    /// #611: the conversation whose "let the sandbox write this folder" confirmation is showing.
    @State private var homeOptInTarget: Conversation?
    @State private var outsideOptOutTarget: Conversation?   // #925 F3
    /// #625: the conversation whose workspace rules are being reviewed.
    @State private var rulesReviewTarget: Conversation?
    /// #962: the conversation whose additional-directories list is open for review/removal.
    @State private var manageDirectoriesTarget: Conversation?
    /// What the sheet shows: read once when it opens, and again only when a trust is refused
    /// because a file changed, so the text never changes under the person mid-read (#625 review).
    @State private var rulesReviewFiles: [(file: String, data: Data)] = []
    @State private var rulesReviewChanged = false

    /// #182 §9: the group auto-expands when the selected conversation *becomes* one of its rows.
    /// Two ways in, and both are a change of the same one value — "the selection, while it is
    /// archived": the selection moves onto an archived row (search reveal, delete re-point,
    /// launch fallback), or the selected conversation is archived where it stands (§8's
    /// `/archive` and the context menu, which change no selection at all). A selected row nobody
    /// can see is the hazard the same-list design exists to dissolve, so both have to open it.
    ///
    /// It is an expand, not a pin: toggling the disclosure triangle does not move the selection
    /// and does not archive anything, so it changes nothing this rule reads and an explicit
    /// collapse sticks until the next genuine trigger. Pulled out of the view so the rule is
    /// testable; the `onChange` that applies it is not.
    static func archivedGroupExpansion(current: Bool, archived: [Conversation],
                                       previousArchivedSelection: UUID?, selection: UUID?) -> Bool {
        guard let selection, selection != previousArchivedSelection,
              archived.contains(where: { $0.id == selection }) else { return current }
        return true
    }

    @State private var showSetupWizard = false
    /// Sidebar conversation search (#183). `sidebarSearchGroups` is republished by the debounced
    /// `.task(id: sidebarQuery)` below rather than computed inline, because the store read it
    /// depends on (`searchConversations`) is synchronous SQLite I/O, not a `View` computation.
    @State private var sidebarQuery = ""
    @State private var sidebarSearchGroups: [SidebarSearchResults.Group] = []
    /// The trimmed query `sidebarSearchGroups` was actually computed for (review finding 3).
    /// While the 200ms debounce is pending for a newer keystroke, this lags behind `sidebarQuery`;
    /// the view uses the mismatch to show nothing rather than an empty-state message for the
    /// query being typed now, or stale groups that belong to the previous one.
    @State private var sidebarSearchedQuery = ""
    @Bindable var config = ConfigManager.shared
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    /// Toggled to true when the composer should grab keyboard focus (e.g. after
    /// creating a new conversation). ComposerTextView reads this in updateNSView
    /// and resets it after making itself first responder.
    @State private var composerShouldFocus = false
    
    private var archivedConversations: [Conversation] {
        SidebarOrdering.archived(state.conversations)
    }

    /// The selected conversation's id, but only while that conversation is archived — nil
    /// otherwise. The single value `archivedGroupExpansion` keys on: it changes when the
    /// selection moves into the group *and* when the selected conversation is archived in place,
    /// and not when the user works the disclosure triangle.
    private var archivedSelection: UUID? {
        guard let id = state.selectedConversationId,
              archivedConversations.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// `state` defaults when called, so `WaitingView`'s branch that never builds a `ChatView` never reads `AppState.shared`.
    /// `draft` is a test's, to type into the composer without the window.
    init(state: AppState = .shared, draft: ComposerDraft = ComposerDraft()) {
        _state = State(initialValue: state)
        _draft = State(initialValue: draft)
    }

    #if DEBUG
    /// Body runs, and builds of the transcript's `List` (its own closure, inside the split view's detail), for the test
    /// that a composer keystroke skips both (#1723).
    @MainActor static var bodyRuns = 0
    @MainActor static var transcriptBuilds = 0
    #endif

    var body: some View {
        #if DEBUG
        let _ = Self.bodyRuns += 1
        #endif
        NavigationSplitView {
            VStack {
                List(selection: $state.selectedConversationId) {
                    let trimmedQuery = sidebarQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedQuery.isEmpty {
                        Section(header: Text("Conversations").font(.caption.weight(.bold)).foregroundColor(.secondary).padding(.bottom, 4)) {
                            let visible = SidebarOrdering.visible(state.conversations)
                            ForEach(visible.filter(\.isPinned)) { conv in
                                conversationRow(conv)
                            }
                            // #920 Task 5: not a `Conversation`, so it does not go through the
                            // List's `selectedConversationId` binding — no `.tag`, a tap selects
                            // the mailbox directly instead.
                            inboxRow
                            let ungrouped = SidebarOrdering.ungrouped(state.conversations)
                            ForEach(ungrouped) { conv in
                                conversationRow(conv)
                                    .draggable(SidebarDragConversationId(id: conv.id))
                            }
                            .onMove { indices, destination in
                                var ids = ungrouped.map(\.id)
                                ids.move(fromOffsets: indices, toOffset: destination)
                                state.reorderConversations(ids, within: nil)
                            }
                        }
                        // #960: lets a conversation dragged from a team land back in the flat list.
                        .dropDestination(for: SidebarDragConversationId.self) { items, _ in
                            for item in items { state.moveConversation(item.id, toGroup: nil) }
                            return true
                        }

                        // #960: persistent teams — each a DisclosureGroup, members and the teams
                        // themselves both drag-reorderable, and a drop target for moving a
                        // conversation in from elsewhere in the sidebar.
                        let teams = SidebarOrdering.teams(state.conversations, groups: state.sidebarGroups)
                        if !teams.isEmpty {
                            ForEach(teams, id: \.group.id) { team in
                                sidebarTeamSection(team.group, members: team.members)
                            }
                            .onMove { indices, destination in
                                var ids = teams.map(\.group.id)
                                ids.move(fromOffsets: indices, toOffset: destination)
                                state.reorderSidebarGroups(ids)
                            }
                        }

                        let archived = archivedConversations
                        if !archived.isEmpty {
                            // A plain binding: the auto-expand is applied by the
                            // `archivedSelection` `onChange` below, not by the getter, so a
                            // collapse is never undone on the next render (#182 §9).
                            DisclosureGroup(isExpanded: $archivedExpanded) {
                                ForEach(archived) { conv in
                                    conversationRow(conv)
                                }
                            } label: {
                                Text("Archived").font(.caption.weight(.bold)).foregroundColor(.secondary)
                            }
                        }
                    } else {
                        Section(header: Text("Results").font(.caption.weight(.bold)).foregroundColor(.secondary).padding(.bottom, 4)) {
                            // While the 200ms debounce is still pending for `trimmedQuery`,
                            // `sidebarSearchGroups` was computed for whatever the *previous*
                            // query was. Showing it (or an empty-state message worded for the
                            // query being typed now) would be wrong in different ways on every
                            // keystroke, so render nothing until they agree (review finding 3).
                            if sidebarSearchedQuery != trimmedQuery {
                                EmptyView()
                            } else if sidebarSearchGroups.isEmpty {
                                Text("No conversations matching \"\(trimmedQuery)\"")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .padding(.vertical, 4)
                            } else {
                                ForEach(sidebarSearchGroups) { group in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            Text(group.title)
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(1)
                                            // Results replaces both the Conversations and Archived
                                            // sections while a query is active (#212), so this is the
                                            // only place a hit's archive state is visible before the
                                            // user clicks into it.
                                            if state.conversations.first(where: { $0.id == group.conversationId })?.isArchived == true {
                                                Text("Archived")
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        ForEach(group.hits, id: \.ordinal) { hit in
                                            Button(action: { state.reveal(hit: hit) }) {
                                                HStack(alignment: .top, spacing: 6) {
                                                    Image(systemName: hit.role == .user ? "person.fill" : "sparkles")
                                                        .font(.caption2)
                                                        .foregroundColor(.secondary)
                                                        .padding(.top, 2)
                                                    Text(hit.snippet)
                                                        .font(.caption)
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                }
                                            }
                                            .buttonStyle(.plain)
                                            .padding(.leading, 8)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                // Attached to the List rather than the group: the group only exists while
                // something is archived, and the selection can land in it in the same pass that
                // creates it. `onAppear` covers launch, where the restored selection never
                // "changes" (#182 §9). Watching `archivedSelection` rather than the selection
                // alone is what catches archiving the conversation you are looking at, which
                // moves no selection and would otherwise leave you on a row inside a collapsed
                // group.
                .onAppear {
                    archivedExpanded = Self.archivedGroupExpansion(
                        current: archivedExpanded, archived: archivedConversations,
                        previousArchivedSelection: nil, selection: state.selectedConversationId)
                }
                .onChange(of: archivedSelection) { old, _ in
                    archivedExpanded = Self.archivedGroupExpansion(
                        current: archivedExpanded, archived: archivedConversations,
                        previousArchivedSelection: old, selection: state.selectedConversationId)
                }
                .searchable(text: $sidebarQuery, placement: .sidebar, prompt: "Search conversations")
                // #465: what a profile's tools and skills lists can name, for the picker.
                .task { await state.refreshKnownCapabilities() }
                .task(id: sidebarQuery) {
                    await runSidebarSearch()
                }
                // #960: name a new team up front.
                .alert("New Team", isPresented: $showNewTeamPrompt) {
                    TextField("Team name", text: $newTeamName)
                    Button("Cancel", role: .cancel) {}
                    Button("Create") { state.createSidebarGroup(name: newTeamName) }
                }
                // #960: rename, in place.
                .alert("Rename Team", isPresented: Binding(get: { renamingTeam != nil }, set: { if !$0 { renamingTeam = nil } })) {
                    TextField("Team name", text: $renamingTeamText)
                    Button("Cancel", role: .cancel) {}
                    Button("Rename") {
                        if let team = renamingTeam { state.renameSidebarGroup(team.id, to: renamingTeamText) }
                    }
                }
                // #1829: a session's name, in the sidebar and to its peers; never its role.
                .alert("Rename Session", isPresented: Binding(get: { renamingSession != nil }, set: { if !$0 { renamingSession = nil } })) {
                    TextField("Session name", text: $renamingSessionText)
                    Button("Cancel", role: .cancel) {}
                    Button("Rename") {
                        if let session = renamingSession { state.renameSession(session.id, to: renamingSessionText) }
                    }
                } message: {
                    Text("Peers can address it by this name. Its role doesn't change.")
                }
                // #960: "delete the team" is non-destructive — it ungroups members, never deletes
                // a conversation or a session, which the confirmation says plainly.
                .confirmationDialog("Delete \"\(deletingTeam?.name ?? "")\"?",
                                    isPresented: Binding(get: { deletingTeam != nil }, set: { if !$0 { deletingTeam = nil } }),
                                    titleVisibility: .visible) {
                    Button("Delete Team", role: .destructive) {
                        if let team = deletingTeam { state.deleteSidebarGroup(team.id) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Its sessions are not deleted — they move back to the flat conversation list, and age out again normally if left idle.")
                }

                // #465: the button starts a plain conversation, as before; the menu beside it starts
                // one on an agent profile, read when it opens so a new or edited file shows at once.
                // Two controls, not one Menu with primaryAction: as a button-style menu it dropped
                // the prominent style and the full-width label, which truncated to "New C...". The
                // menu is a bare icon so the button keeps the width, and the label shortens to "New"
                // in a sidebar too narrow for the whole of it.
                HStack(spacing: 8) {
                    Button(action: { state.createNewConversation(); composerShouldFocus = true }) {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Image(systemName: "plus.message.fill")
                                Text("New Conversation")
                            }
                            HStack {
                                Image(systemName: "plus.message.fill")
                                Text("New")
                            }
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    Menu {
                        agentProfileMenu
                    } label: {
                        Image(systemName: "person.crop.square")
                            .font(.title3)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("New conversation on an agent profile")
                    .accessibilityLabel("New conversation on an agent profile")
                    // #960: a new persistent team, named up front.
                    Button(action: { newTeamName = ""; showNewTeamPrompt = true }) {
                        Image(systemName: "folder.badge.plus")
                            .font(.title3)
                    }
                    .buttonStyle(.plain)
                    .help("New team")
                    .accessibilityLabel("New team")
                }
                .padding()
            }
            .navigationTitle("Iris")
        } detail: {
            if state.inboxSelected {
                InboxView(state: state)
            } else if let activeConvIndex = state.activeConversationIndex {
                let conv = state.conversations[activeConvIndex]
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        #if DEBUG
                        let _ = Self.transcriptBuilds += 1
                        #endif
                        List(selection: $selectedMessageIDs) {
                            // Its own view, so a keystroke here doesn't re-run every row (#1472).
                            MessageRows(conversationId: conv.id, state: state, selectedMessageIDs: selectedMessageIDs)

                            if state.isThinking(in: conv.id) || DebugForceAnimation.isOn(.dots) {
                                HStack(spacing: 8) {
                                    ThinkingIndicatorLabel(note: state.thinkingNotes.note(for: conv.id), config: config)

                                    Button(action: { state.interruptActiveConversation() }) {
                                        Label("Stop", systemImage: "stop.circle.fill")
                                            .font(.callout)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.secondary)
                                    .help("Interrupt Iris (Esc)")
                                }
                                .padding(.leading, 12)
                                .padding(.top, 4)
                                .id("thinkingIndicator")
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            }
                            
                            Color.clear.frame(height: 1).id("bottomAnchor")
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }
                        .listStyle(.plain)
                        .defaultScrollAnchor(.bottom)
                        .onScrollGeometryChange(for: TranscriptFollow.Probe.self) { geo in
                            TranscriptFollow.Probe(offsetY: geo.contentOffset.y, visibleMaxY: geo.visibleRect.maxY,
                                                   contentHeight: geo.contentSize.height,
                                                   containerHeight: geo.containerSize.height)
                        } action: { old, new in
                            scrollPass.geometryChanged(old: old, new: new)
                        }
                        .overlay {
                            if conv.messages.isEmpty || DebugForceAnimation.isOn(.welcome) {
                                IrisWelcomeView()
                                    .id(conv.id)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            ThinkingBubbleOverlay(
                                note: state.thinkingNotes.note(for: conv.id),
                                config: config,
                                isThinking: state.isThinking(in: conv.id) || DebugForceAnimation.isOn(.dots),
                                draft: draft
                            )
                        }
                        // Claimed only while something is selected (#703): a handler that returns
                        // nothing still takes the command and empties the pasteboard, which wiped
                        // whatever the person had copied elsewhere.
                        .onCopyCommand(perform: selectedMessageIDs.isEmpty ? nil : {
                            let selected = MessageSelection.messages(selectedMessageIDs, in: groupedMessages(for: conv))
                            if selected.isEmpty { return [] }
                            let format: ChatMessage.ExportFormat =
                                ConfigManager.shared.copyChatsAsMarkdown ? .markdown : .plainText
                            let text = selected
                                .map { state.liveMessage($0).exportLine(format: format) }
                                .joined(separator: "\n\n") + "\n\n"
                            return [NSItemProvider(object: text as NSString)]
                        })
                        .background(Color(NSColor.textBackgroundColor))
                        // #703: a click in the transcript takes focus from the composer, so Cmd-C
                        // reaches the copy handler above instead of beeping in an empty composer.
                        // Beside a message's text only: a click on the text gives it focus, and Cmd-C
                        // then copies that text's selection, not the rows (#895).
                        .background(TranscriptFocusAnchor(enabled: !conv.messages.isEmpty))
                        // Single Escape handler: clear a message selection if there is one,
                        // otherwise fall through to interrupting the agent (a no-op when idle).
                        // This replaced the Stop button's own .cancelAction shortcut so Escape
                        // isn't double-handled.
                        .onExitCommand { handleEscape() }
                        // #703: an append keeps what's selected; clearing it here made Cmd-C beep
                        // whenever a card, an arrival or a loop tick landed after the click.
                        .onChange(of: conv.messages.count) { _, _ in
                            selectedMessageIDs = MessageSelection.apply(.messagesChanged(groupedMessages(for: conv)),
                                                                        to: selectedMessageIDs)
                            scrollAfterUpdate(proxy, scrollPass.messagesChanged())
                        }
                        .onChange(of: conv.messages.last?.content) { _, _ in
                            scrollAfterUpdate(proxy, .streamTick)
                        }
                        // A streamed reply's tokens no longer change `conversations` (#541): they
                        // arrive here, by subject, so the transcript follows without the root
                        // re-evaluating per token.
                        .onReceive(state.streamTicks) { id in
                            if id == conv.id { scrollAfterUpdate(proxy, .streamTick) }
                        }
                        .onChange(of: state.isThinking(in: conv.id)) { _, isThinking in
                            if isThinking,
                               TranscriptFollow.shouldScrollToBottom(trigger: .thinkingStarted, atBottom: scrollPass.atBottom) {
                                DispatchQueue.main.async {
                                    proxy.scrollTo("thinkingIndicator", anchor: .bottom)
                                }
                            }
                        }
                        // A sidebar search hit (#183) sets `pendingScrollTarget` in the same call
                        // that can also change `selectedConversationId`, so both this handler and
                        // the one below can fire for one reveal. Every site here funnels through
                        // `scrollAfterUpdate`, which always checks the pending target first — no
                        // site does its own unconditional "scroll to bottom", so there is no race
                        // between "which handler's DispatchQueue block runs last" to depend on.
                        // Keyed on the conversation, not its index (#703): the index also moves when
                        // an earlier conversation is deleted (a job's pruned transcript, a goal
                        // evaluation), and that cleared the selection under the person.
                        .onChange(of: state.selectedConversationId) { _, _ in
                            selectedMessageIDs = MessageSelection.apply(.conversationSwitched, to: selectedMessageIDs)
                            scrollPass.switched()
                            scrollAfterUpdate(proxy, .conversationSwitched)
                        }
                        // Covers revealing a hit that belongs to the conversation already open,
                        // where `selectedConversationId` never changes and the handler above
                        // never fires.
                        .onChange(of: state.pendingScrollTarget) { _, target in
                            guard target != nil else { return }
                            scrollAfterUpdate(proxy, .searchReveal)
                        }
                        .onAppear {
                            selectedMessageIDs.removeAll()
                            scrollAfterUpdate(proxy, .appeared)
                        }
                    }
                    
                    // #598: the popups' slide runs only inside an animation. Their models change from
                    // NSTextView's edit callbacks, where a `withAnimation` crashed the app (#757's GUI
                    // check), so it is attached here, keyed to each popup's visibility, and only on
                    // this stack: a send that clears a popup must not animate the whole column.
                    VStack(spacing: 0) {
                        if emojiModel.isShowing {
                            EmojiAutoCompleteView(model: emojiModel)
                                .transition(Motion.slide())
                        }

                        if slashModel.isShowing {
                            SlashCommandAutoCompleteView(model: slashModel)
                                .transition(Motion.slide())
                        }
                    }
                    .animation(Motion.animation(Motion.reveal), value: emojiModel.isShowing)
                    .animation(Motion.animation(Motion.reveal), value: slashModel.isShowing)

                    if conv.goalContract?.state == .draft {
                        GoalContractPanel(state: state, conversation: conv)
                            .id(conv.goalContract?.id)
                            .transition(Motion.slide())
                    }

                    if conv.goalContract?.state == .locked {
                        LockedContractChip(state: state, conversationId: conv.id)
                            .transition(Motion.slide())
                    }

                    // #813: standing-context writes held for the person's OK, shown once the turn
                    // has ended. Height-capped (Invariant 8).
                    if !state.isThinking(in: conv.id), !state.pendingContextWrites(shownIn: conv.id).isEmpty {
                        ContextHoldsChip(state: state, conversationId: conv.id)
                            .transition(Motion.slide())
                    }

                    // #190: the loop's chip. One line of controls, height-capped (Invariant 8).
                    if let loop = conv.loop {
                        LoopChip(state: state, conversationId: conv.id, loop: loop)
                            .transition(Motion.slide())
                    }

                    // #925 F3 (planner): the owner's opt-out shows where they type, not only in the sidebar. One line,
                    // height-capped (Invariant 8).
                    if conv.outsideInputOptOut {
                        Label("Vibecop approves sandbox commands here, even after outside text", systemImage: "exclamationmark.shield")
                            .font(.caption)
                            .foregroundColor(.orange)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, maxHeight: 24, alignment: .leading)
                            .padding(.horizontal)
                            .help("You turned off the ask for sandbox commands after outside text in this conversation. Right-click it in the sidebar to turn it back on.")
                            .transition(Motion.slide())
                    }

                    // Top-level pause panel (resume controls). Gated here in ChatView — the same
                    // pattern as CompletionReportChip below, which re-renders reliably on state change.
                    if conv.goalContract?.checkpointStatus == .pausedForReview {
                        CheckpointPauseChip(state: state, conversationId: conv.id)
                            .transition(Motion.slide())
                    }

                    // While paused at a checkpoint, the LockedContractChip's pause section already
                    // shows the self-report + verdict, so suppress the standalone chip to avoid a
                    // duplicate. It reappears for a terminal goal_complete (checkpointStatus != paused).
                    if (conv.lastGoalCompletionReport != nil || conv.lastGoalEvaluation != nil),
                       conv.goalContract?.checkpointStatus != .pausedForReview {
                        CompletionReportChip(state: state, conversationId: conv.id)
                            .transition(Motion.slide())
                    }

                    if !state.pendingUserItems(for: conv.id).isEmpty {
                        PendingMessagesChip(state: state, conversationId: conv.id)
                            .transition(Motion.slide())
                    }

                    SpectrumLine(active: state.isThinking(in: conv.id))

                    // #779: above the LED bar, outside its `if`, so it shows with the LEDs hidden.
                    ModelLoadStatusRow()

                    // #261: absent, not hidden — a `.hidden()` or a zero-opacity bar would keep
                    // its slot in the stack and give the space back to nothing.
                    if config.showModelLEDs {
                        ModelLEDBar(isThinking: state.isThinking(in: conv.id),
                                    openSettings: { SettingsNavigation.shared.show($0) { openSettings() } },
                                    conversationTier: state.effectiveTier(for: conv.id),
                                    conversationModel: state.profileModel(for: conv.id))
                    }

                    messageInputBar

                    ActivityStripView(state: state, isExpanded: $activityStripExpanded, idleNoteRequested: $activityStripIdleNote)
                }
                .onDrop(of: [.fileURL], isTargeted: $isDraggingOver) { providers in
                    handleDrop(providers: providers)
                }
                .overlay {
                    if isDraggingOver {
                        ZStack {
                            Color.accentColor.opacity(0.12)
                            VStack(spacing: 12) {
                                Image(systemName: "arrow.down.doc.fill")
                                    .font(.system(size: 40))
                                    .foregroundColor(.accentColor)
                                Text("Drop files to attach")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                            }
                            .padding(24)
                            .background(RoundedRectangle(cornerRadius: 16).fill(.thinMaterial))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                            )
                        }
                        .allowsHitTesting(false)
                    }
                }
                .background(Color(NSColor.textBackgroundColor))
                .navigationTitle(WindowTitle.safe(conv.title))
                .toolbar {
                    if conv.tokenUsage.totalTokenCount > 0 {
                        ToolbarItem(placement: .automatic) {
                            HStack(spacing: 12) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.circle")
                                    Text("\(conv.tokenUsage.promptTokenCount)")
                                }
                                .foregroundColor(.secondary)
                                .help("Prompt Tokens")
                                
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down.circle")
                                    Text("\(conv.tokenUsage.candidatesTokenCount)")
                                }
                                .foregroundColor(.secondary)
                                .help("Candidate Tokens")
                                
                                HStack(spacing: 4) {
                                    Image(systemName: "sum")
                                    Text("\(conv.tokenUsage.totalTokenCount)")
                                }
                                .foregroundColor(.primary)
                                .bold()
                                .help("Total Tokens Used")

                                if let cost = state.conversationCost(for: conv.id) {
                                    // A button, so the figure opens its breakdown by token type (#1011).
                                    Button { showCostBreakdown.toggle() } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "dollarsign.circle")
                                            Text(cost.label)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundColor(.secondary)
                                    .help(cost.help + " Click for the breakdown.")
                                    .accessibilityLabel("Estimated cost \(cost.label). Show the breakdown.")
                                    .popover(isPresented: $showCostBreakdown, arrowEdge: .bottom) {
                                        VStack(spacing: 0) {
                                            CostBreakdownView(breakdown: CostBreakdown.make(usage: conv.tokenUsage, cost: cost))
                                            Divider()
                                            // #1146: the same figure by turn and by model, in Diagnostics.
                                            Button("Per-turn view in Diagnostics") {
                                                state.diagnosticsConversationId = conv.id
                                                state.diagnosticsRequest += 1
                                                showCostBreakdown = false
                                                openWindow(id: "diagnostics")
                                            }
                                            .buttonStyle(.link)
                                            .padding(10)
                                        }
                                    }
                                }
                            }
                            .font(.caption)
                            // The toolbar item sits flush against the window's edge (#1004).
                            .padding(.trailing, 8)
                        }
                    }
                }
            } else {
                Text("Select or create a conversation.")
                    .foregroundColor(.secondary)
            }
        }
        .toolbar {
            // #882: read-only, on demand, and outside the composer stack (a fourth goal chip there
            // would crowd it, and an unbounded chip there has blanked the window twice, #62 and #164).
            // Shown while there is a goal or a checkpoint on record to look at.
            if let id = state.selectedConversationId,
               let conv = state.conversations.first(where: { $0.id == id }),
               GoalProgress.hasRecord(conv) {
                ToolbarItem(placement: .primaryAction) {
                    Button { showGoalProgress.toggle() } label: { Image(systemName: "target") }
                        .help("Goal progress")
                        .popover(isPresented: $showGoalProgress, arrowEdge: .bottom) {
                            GoalProgressView(state: state, conversationId: id)
                        }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: {
                    openWindow(id: "diagnostics")
                }) {
                    Image(systemName: "chart.xyaxis.line")
                }
                .help("Diagnostics")
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: {
                    Motion.withAnimation {
                        // #997 review: state.stripRuns is process-wide; a foreign-owner run (or a
                        // job) made this resolve to .collapse while the scoped strip had nothing
                        // to collapse, so the click did nothing visible and #982's idle note
                        // became unreachable. visibleRuns is what the strip itself renders from.
                        switch ActivityStripView.toggleTarget(state.visibleRuns) {
                        case .collapse: activityStripExpanded.toggle()
                        case .idleNote: activityStripIdleNote.toggle()
                        }
                    }
                }) {
                    ZStack {
                        Image(systemName: "cpu")
                        if runningSubagentCount > 0 {
                            Text("\(runningSubagentCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(3)
                                .background(Color.red)
                                .clipShape(Circle())
                                .offset(x: 8, y: -8)
                        }
                    }
                }
                .help("Toggle the activity strip")
            }
        }
        // Global approval overlay: floats over the whole window so a request from ANY conversation
        // (incl. a background subagent) is visible without switching tabs. Reads the shared queue.
        .overlay(alignment: .bottom) {
            if let request = state.pendingApprovals.first {
                ApprovalBannerView(request: request,
                                   queueDepth: state.pendingApprovals.count,
                                   onResolve: { resolution, choice in
                    Motion.withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                        state.resolveApproval(id: request.id, resolution, choice: choice)
                    }
                })
                .id(request.id)
                .padding()
                .transition(Motion.slide())
            }
        }
        .animation(Motion.appearance(.spring(response: 0.4, dampingFraction: 0.8)), value: state.pendingApprovals.count)
        .frame(minWidth: 600, idealWidth: 800, minHeight: 400, idealHeight: 600)
        .preferredColorScheme(config.appearanceTheme == "light" ? .light : (config.appearanceTheme == "dark" ? .dark : nil))
        .sheet(isPresented: $showSetupWizard) {
            SetupWizardView()
                .onDisappear {
                    if ConfigManager.shared.isConfigured {
                        state.start()
                    }
                }
        }
        .background(MainWindowTracker())
        .onAppear {
            MainWindow.adoptOpenAction(openWindow, from: .chat)
            if !AppState.isSetUp() {
                showSetupWizard = true
            } else {
                state.startOnce()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RerunSetupWizard"))) { _ in
            showSetupWizard = true
        }
        .sheet(item: $state.revealedURLTrigger) { link in
            // Every chat window binds this sheet, so closing any window that shows it ends the
            // reveal everywhere: the link is not shown again in another window or after a reopen.
            URLTriggerLinkSheet(link: link) { state.endURLTriggerReveal(link.id) }
                .onDisappear { state.endURLTriggerReveal(link.id) }
        }
    }
    
    /// The New Conversation menu's items (#465): each usable agent profile, the unusable ones
    /// disabled with why, and the folder.
    @ViewBuilder private var agentProfileMenu: some View {
        let profiles = state.agentProfiles.list()
        if profiles.isEmpty {
            Text("No agent profiles yet")
        }
        ForEach(profiles, id: \.name) { entry in
            switch entry.load {
            case .loaded(let profile):
                Button {
                    state.createNewConversation(agentProfile: profile.name); composerShouldFocus = true
                    Task { await state.refreshKnownCapabilities() }
                } label: {
                    let base = profile.role.flatMap { $0 == profile.name ? nil : "\(profile.name) (\($0))" } ?? profile.name
                    let named = state.knownCapabilities?.unknownLine(for: profile) == nil ? base : base + " (unknown names)"
                    Text(verbatim: named + config.profileModelStatus(profile).menuSuffix)
                }
                .help(state.knownCapabilities?.unknownLine(for: profile).map { $0 + "\n\n" + profile.prompt.prefix(200) }
                      ?? String(profile.prompt.prefix(200)))
            case .unreadable(let why):
                Button {} label: { Text(verbatim: "\(entry.name): \(why)") }.disabled(true)
            case .missing:
                EmptyView()
            }
        }
        Divider()
        Button("Open Agent Profiles Folder") {
            let dir = state.agentProfiles.directory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
    }

    /// The Apply Agent Profile submenu's items (#670): each profile, the current one checked, the
    /// unusable ones disabled with why.
    @ViewBuilder private func applyAgentProfileMenu(_ conv: Conversation) -> some View {
        let profiles = state.agentProfiles.list()
        if profiles.isEmpty {
            Text("No agent profiles yet")
        }
        ForEach(profiles, id: \.name) { entry in
            switch entry.load {
            case .loaded(let profile):
                Toggle(isOn: Binding(
                    get: { conv.agentProfile == profile.name },
                    set: { on in
                        guard on else { return }
                        state.applyAgentProfile(profile.name, toExisting: conv.id)
                        Task { await state.refreshKnownCapabilities() }
                    }
                )) {
                    let unknown = state.knownCapabilities?.unknownLine(for: profile)
                    Text(verbatim: (unknown == nil ? profile.name : profile.name + " (unknown names)") + config.profileModelStatus(profile).menuSuffix)
                }
                .help(state.knownCapabilities?.unknownLine(for: profile).map { $0 + "\n\n" + profile.prompt.prefix(200) }
                      ?? String(profile.prompt.prefix(200)))
            case .unreadable(let why):
                Button {} label: { Text(verbatim: "\(entry.name): \(why)") }.disabled(true)
            case .missing:
                EmptyView()
            }
        }
    }

    /// The mailbox's sidebar row (#920 Task 5), directly under the pinned Iris row. Not a
    /// `Conversation` and carries no `.tag`, so the List's `selection` binding never sees it; a tap
    /// calls `selectInbox()` directly. Highlighted by hand from `inboxSelected` since the List's
    /// own selection highlighting only applies to tagged rows.
    private var inboxRow: some View {
        HStack {
            Image(systemName: "tray.full")
                .foregroundColor(.secondary)
            Text("Inbox")
                .font(.subheadline)
            Spacer()
            if state.inboxBadgeCount > 0 {
                Text("\(state.inboxBadgeCount)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundColor(.white)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .listRowBackground(state.inboxSelected ? Color.accentColor.opacity(0.2) : Color.clear)
        .onTapGesture { state.selectInbox() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(state.inboxBadgeCount > 0 ? "Inbox, \(state.inboxBadgeCount) open" : "Inbox")
        .accessibilityAddTraits(.isButton)
    }

    /// #960: one persistent team's sidebar section. Its own `.onMove` reorders members within
    /// the team; `.dropDestination` accepts a conversation id dragged in from the ungrouped list
    /// or another team. The label carries the "+" (new session in this team) and a context menu
    /// (Rename, Delete Team) rather than overloading the label's own tap, which keeps toggling
    /// the disclosure the way "Archived"'s label always has.
    @ViewBuilder
    private func sidebarTeamSection(_ group: SidebarGroup, members: [Conversation]) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { !collapsedTeams.contains(group.id) },
            set: { expanded in
                if expanded { collapsedTeams.remove(group.id) } else { collapsedTeams.insert(group.id) }
            }
        )) {
            ForEach(members) { conv in
                conversationRow(conv)
                    .draggable(SidebarDragConversationId(id: conv.id))
            }
            .onMove { indices, destination in
                var ids = members.map(\.id)
                ids.move(fromOffsets: indices, toOffset: destination)
                state.reorderConversations(ids, within: group.id)
            }
        } label: {
            HStack {
                Text(group.name).font(.caption.weight(.bold)).foregroundColor(.secondary)
                Spacer()
                Button {
                    let newId = state.createNewConversation()
                    state.moveConversation(newId, toGroup: group.id)
                } label: {
                    Image(systemName: "plus.circle")
                }
                .buttonStyle(.plain)
                .help("New session in \(group.name)")
            }
            .contextMenu {
                Button("Rename Team…") {
                    renamingTeam = group
                    renamingTeamText = group.name
                }
                Button("Delete Team", role: .destructive) { deletingTeam = group }
            }
        }
        .dropDestination(for: SidebarDragConversationId.self) { items, _ in
            for item in items { state.moveConversation(item.id, toGroup: group.id) }
            return true
        }
    }

    /// Shared row body for both the Conversations and Archived sections, so archiving a
    /// conversation moves it between sections without changing how it renders (#182).
    @ViewBuilder
    private func conversationRow(_ conv: Conversation) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(conv.title)
                    .font(.subheadline)
                    .lineLimit(1)
                // #465: the agent profile it started on, and its role when that differs.
                if let profile = conv.agentProfile {
                    let suffix = state.agentProfileFileReads(conv.id) ? "" : " (last known)"
                    let role = conv.role.flatMap { $0 == profile ? nil : " · \($0)" } ?? ""
                    Label { Text(verbatim: profile + role + suffix) } icon: { Image(systemName: "person.crop.square") }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if let wp = conv.workspacePath {
                    Text(wp)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // #611: shown for as long as the person's opt-in covers this workspace.
                    if HomeMount.isCovered(wp, by: conv.homeWritableOptIn) {
                        Label("home writable by the sandbox", systemImage: "exclamationmark.shield")
                            .font(.caption2)
                            .foregroundColor(.orange)
                            .help("You let the sandbox write \(wp) for this conversation, so a command in it can change files your Mac runs. Right-click to stop.")
                    }
                }
                // #925 F3: shown for as long as the owner's opt-out is on.
                if conv.outsideInputOptOut {
                    Label("VM approvals after outside text", systemImage: "exclamationmark.shield")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .help("You let Vibecop approve any sandbox command in this conversation, even after it read text from outside the machine. Right-click to stop.")
                }
                // #190: a conversation that loops says so in the list.
                if let loop = conv.loop {
                    Label(loop.paused ? "loop paused" : loop.cadence, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help("This conversation runs a /loop: \(loop.prompt)")
                }
                // #231: so a conversation the person didn't archive doesn't look like it vanished.
                if conv.isArchived, let note = conv.autoArchiveNote {
                    // Short: the sidebar cut "archived automatically" to "archived…" (#771 GUI check).
                    Label("auto", systemImage: "clock.arrow.circlepath")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help(note)
                }
            }
            Spacer()
        }
        // Waiting on the person (#466), else an unread reply (#592). Both change only when that
        // state does (an approval, a goal wait, a blocked run, a turn's end), never per token.
        .conversationMark(needsHuman: state.needsHuman[conv.id], unread: state.unreadReplies.contains(conv.id))
        .padding(.vertical, 2)
        .tag(conv.id)
        .alert("Let the sandbox write this folder?", isPresented: Binding(
            get: { homeOptInTarget?.id == conv.id },
            set: { if !$0 { homeOptInTarget = nil } }
        ), presenting: homeOptInTarget) { target in
            Button("Let It Write", role: .destructive) {
                state.setHomeWritableOptIn(for: target.id, path: target.workspacePath)
                homeOptInTarget = nil
            }
            Button("Cancel", role: .cancel) { homeOptInTarget = nil }
        } message: { target in
            Text(HomeMount.optInWarning(path: target.workspacePath ?? ""))
        }
        .alert("Let Vibecop approve sandbox commands after outside text?", isPresented: Binding(
            get: { outsideOptOutTarget?.id == conv.id },
            set: { if !$0 { outsideOptOutTarget = nil } }
        ), presenting: outsideOptOutTarget) { target in
            Button("Let It Approve", role: .destructive) {
                state.setOutsideInputOptOut(for: target.id, true)
                outsideOptOutTarget = nil
            }
            Button("Cancel", role: .cancel) { outsideOptOutTarget = nil }
        } message: { _ in
            Text("Once this conversation has read text from outside the machine (the web, a pull request, a peer), a sandbox command that isn't read-only asks you, even when Vibecop approves it. Turning that off lets an injected instruction run any command in the sandbox, which can read, send or delete the workspace.")
        }
        .sheet(isPresented: Binding(
            get: { rulesReviewTarget?.id == conv.id },
            set: { if !$0 { rulesReviewTarget = nil } }
        )) {
            if let wp = rulesReviewTarget?.workspacePath {
                WorkspaceRulesReview(files: rulesReviewFiles, workspace: wp,
                                     changedWhileOpen: rulesReviewChanged,
                                     trust: { shown in
                                         if state.trustWorkspaceRules(for: wp, reviewed: shown) {
                                             rulesReviewTarget = nil
                                             rulesReviewChanged = false
                                         } else {
                                             // Changed since it was opened: show the new text and say so.
                                             rulesReviewFiles = state.untrustedWorkspaceRules(for: wp)
                                             rulesReviewChanged = true
                                         }
                                     },
                                     dismiss: { rulesReviewTarget = nil; rulesReviewChanged = false })
            }
        }
        .sheet(isPresented: Binding(
            get: { manageDirectoriesTarget?.id == conv.id },
            set: { if !$0 { manageDirectoriesTarget = nil } }
        )) {
            if let target = manageDirectoriesTarget {
                ManageDirectoriesSheet(
                    workspacePath: target.workspacePath,
                    additionalRoots: state.conversations.first { $0.id == target.id }?.additionalRoots ?? [],
                    remove: { state.removeAdditionalRoot(for: target.id, path: $0) },
                    dismiss: { manageDirectoriesTarget = nil })
            }
        }
        .contextMenu {
            Button("Link to Workspace...") {
                linkWorkspace(to: conv.id)
            }
            Button("Add Directory...") {
                addDirectory(to: conv.id)
            }
            Button("Manage Directories...") {
                manageDirectoriesTarget = conv
            }
            // #1829: never Iris, which keeps its name, nor a subagent's thread or a job run.
            if !conv.isPinned && conv.isUserFacing {
                Button("Rename Session…") {
                    renamingSession = conv
                    renamingSessionText = conv.sessionCard?.name ?? (conv.hasDefaultTitle ? "" : conv.title)
                }
            }
            // #670: the only way a profile reaches a conversation after it starts. Never Iris, a
            // subagent's thread or a job run (AppState refuses them too).
            if !conv.isPinned && conv.isUserFacing {
                Menu("Apply Agent Profile") { applyAgentProfileMenu(conv) }
            }
            // #465: the only way a profile is dropped, so a chat widens back only by this act.
            if conv.agentProfile != nil {
                Button("Clear Agent Profile") { state.clearAgentProfile(for: conv.id) }
            }
            if !conv.isSubagent {
                Toggle("Sandbox main agent", isOn: Binding(
                    get: { state.effectiveMainSandboxed(conv) },
                    set: { state.setMainAgentSandbox(for: conv.id, pref: $0 ? .sandboxed : .host) }
                ))
                .disabled(!ConfigManager.shared.enableSandboxing)
                // #611: only for a workspace the sandbox is refused without it. Set here and
                // nowhere else: no tool, system event or job can.
                if let wp = conv.workspacePath, HomeMount.reason(for: wp) != nil {
                    if HomeMount.isCovered(wp, by: conv.homeWritableOptIn) {
                        Button("Stop Letting the Sandbox Write This Folder") {
                            state.setHomeWritableOptIn(for: conv.id, path: nil)
                        }
                    } else {
                        Button("Let the Sandbox Write This Folder...") { homeOptInTarget = conv }
                    }
                }
                // #1534: the person clears a stuck fleet-judge Deny here, and nowhere else.
                if conv.fleetJudgeDenied {
                    Button("Let the Fleet Judge Decide This Loop's Calls Again") { state.clearFleetJudgeDenied(conv.id) }
                }
                // #925 F3: the owner's opt-out from the outside-input ask. Set here and nowhere else.
                if conv.outsideInputOptOut {
                    Button("Ask Again for Sandbox Commands After Outside Text") {
                        state.setOutsideInputOptOut(for: conv.id, false)
                    }
                } else {
                    Button("Let Vibecop Approve Sandbox Commands After Outside Text...") { outsideOptOutTarget = conv }
                }
            }
            // #1278: `/vibecop init` without typing it, for a conversation of the person's bound to a workspace
            // (a job run's or a subagent's would run the turn only to have its `.iris` write refused unattended).
            if conv.isUserFacing, let wp = conv.workspacePath, !wp.isEmpty {
                Button("Vibecop: Generate Rules...") { state.startVibecopInit(convId: conv.id) }
                // #1278: `/vibecop refine`, the same call.
                Button("Vibecop: Refine Rules...") { state.startVibecopRefine(convId: conv.id) }
            }
            // #625: rules Iris did not write are off until the person reads and trusts them.
            if let wp = conv.workspacePath, !state.untrustedWorkspaceRules(for: wp).isEmpty {
                Button("Review Workspace Rules...") {
                    rulesReviewFiles = state.untrustedWorkspaceRules(for: wp)
                    rulesReviewChanged = false
                    rulesReviewTarget = conv
                }
            }
            Button("Export to Markdown...") {
                exportConversation(id: conv.id)
            }
            if conv.isArchived {
                Button("Unarchive") { state.unarchiveConversation(conv.id) }
            } else {
                // The refusal lives in the disabled title (#182 §9.1). The title is computed
                // when the menu is built, though, and a turn can start between that and the
                // click, so the re-check writes the same system line `/archive` does rather
                // than dropping its result on the floor.
                let refusal = state.archiveRefusal(for: conv.id)
                // `.pinned`'s reason is already a complete sentence naming `/new` (spec §0.2), not
                // a clause for "Cannot archive: …" or a parenthetical.
                Button(refusal == nil ? "Archive" : (refusal == .pinned ? "Archive (pinned)" : "Archive (\(refusal!.reason))")) {
                    if let denied = state.archiveConversation(conv.id) {
                        let line = denied == .pinned ? denied.reason : "Cannot archive: \(denied.reason)."
                        // The row right-clicked is usually *not* the conversation on screen, so
                        // writing only into its transcript hides the refusal behind a click the
                        // user has no reason to make. It goes where they are looking, and into
                        // the refused conversation too so its own history records it.
                        state.appendMessage(role: .system, content: line, to: conv.id)
                        if let selected = state.selectedConversationId, selected != conv.id {
                            let peerLine = denied == .pinned ? denied.reason : "Cannot archive \"\(conv.title)\": \(denied.reason)."
                            state.appendMessage(role: .system, content: peerLine, to: selected)
                        }
                    }
                }
                .disabled(refusal != nil)
            }
            Divider()
            Button(role: .destructive, action: {
                state.deleteConversation(conv.id)
            }) {
                Text("Delete Conversation")
                Image(systemName: "trash")
            }
        }
    }

    private func linkWorkspace(to id: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Workspace"
        
        if panel.runModal() == .OK, let url = panel.url {
            state.setWorkspace(for: id, path: url.path)
            
            let fm = FileManager.default
            let irisDir = url.appendingPathComponent(".iris")
            let vibecopPath = irisDir.appendingPathComponent("vibecop.md").path
            
            if !fm.fileExists(atPath: vibecopPath) {
                if let contents = try? fm.contentsOfDirectory(atPath: url.path), !contents.isEmpty {
                    state.appendMessage(role: .system, content: "Workspace linked to \(url.path).\n\n💡 Hint: No Vibecop Guardian config found for this workspace. Run `/vibecop init` to generate one.", to: id)
                } else {
                    state.appendMessage(role: .system, content: "Workspace linked to \(url.path).", to: id)
                }
            } else {
                state.appendMessage(role: .system, content: "Workspace linked to \(url.path).", to: id)
            }
        }
    }

    /// #962: "Add Directory..." — appends a read-write directory to the conversation's scope,
    /// the same kind of thing `linkWorkspace` already does for the primary workspace. Worded as
    /// scope, not a grant: this does not change what's APPROVED — a sandboxed command Vibecop
    /// approves under it runs exactly as it would under the workspace, silently; only an
    /// unapproved call still asks. That stays exactly as it is today until #974 turns these roots
    /// into part of the owner profile's own FS grant. `addAdditionalRoot` refuses a path #611
    /// guards (dev-2's #1012 review) — unlike the workspace, an additional root has no opt-in.
    private func addDirectory(to id: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Directory"

        if panel.runModal() == .OK, let url = panel.url {
            if let refusal = state.addAdditionalRoot(for: id, path: url.path) {
                state.appendMessage(role: .system, content: refusal, to: id)
            } else {
                state.appendMessage(role: .system, content: "Added \(url.path) to this session's scope (AGENTS.md and, when sandboxed, its mount). Does not change what's approved: a call under it is judged exactly as one under the workspace is.", to: id)
            }
        }
    }

    private func groupedMessages(for conv: Conversation) -> [MessageItem] {
        MessageItem.group(conv.messages)
    }

    /// Single source of truth for "where does the transcript scroll after this update" (#183
    /// review finding 2, revised in fix round 2). A pending sidebar search-reveal target always
    /// wins over the default scroll-to-bottom, and is cleared once used.
    ///
    /// Revealing a hit in a different conversation changes several observed values in one SwiftUI
    /// update (`selectedConversationId`, `conv.messages.count`/`last?.content` via the new
    /// conversation's own values, `pendingScrollTarget`), so more than one `onChange` handler below
    /// can call this in the same pass. The first version of this fix still called
    /// `DispatchQueue.main.async` from every call site: the first block to run consumed and
    /// cleared `pendingScrollTarget`, so every later block queued in the *same* pass then took the
    /// `else` branch and scrolled to "bottomAnchor" — deterministically landing on the bottom
    /// scroll instead of the centred one, regardless of which handler fired first (reported as a
    /// regression against the reviewer's original ordering-luck finding).
    ///
    /// `scrollPass` fixes that by coalescing to at most one enqueued block per pass: every
    /// synchronous `onChange` handler for a given SwiftUI update runs before any `DispatchQueue`
    /// block that update enqueues, so by the time the one scheduled block actually runs,
    /// `pendingScrollTarget` already reflects the *pass's* outcome — set if any handler in the pass
    /// resulted from a reveal, nil otherwise — independent of handler firing order.
    ///
    /// The bottom scroll goes the same way (#1882): each call's trigger asks
    /// `TranscriptFollow.shouldScrollToBottom`, and the pass scrolls if any of them said yes, so a
    /// stream tick while scrolled up stays put but a send or a switch in the same pass still moves.
    private func scrollAfterUpdate(_ proxy: ScrollViewProxy, _ trigger: TranscriptFollow.Trigger) {
        guard scrollPass.request(trigger) else { return }
        DispatchQueue.main.async {
            let follows = scrollPass.drain(revealing: state.pendingScrollTarget != nil)
            if let target = state.pendingScrollTarget {
                proxy.scrollTo(target, anchor: .center)
                state.pendingScrollTarget = nil
            } else if follows {
                proxy.scrollTo("bottomAnchor", anchor: .bottom)
            }
        }
    }

    /// Debounced sidebar search (#183): `.task(id: sidebarQuery)` restarts this — and cancels
    /// whatever was in flight — on every keystroke, so the `Task.sleep` below is what keeps a fast
    /// typist from firing a store read per character. The store's read is synchronous SQLite I/O,
    /// which is fine to run inside this task once the debounce has settled it down to one call.
    private func runSidebarSearch() async {
        let trimmed = sidebarQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            sidebarSearchGroups = []
            sidebarSearchedQuery = ""
            return
        }
        do {
            try await Task.sleep(nanoseconds: 200_000_000)
        } catch {
            return   // cancelled by a newer keystroke
        }
        guard !Task.isCancelled else { return }
        let hits = (try? state.store.searchConversations(query: trimmed, limit: 50)) ?? []
        guard !Task.isCancelled else { return }
        // A job run's transcript and a subagent log are out of the sidebar everywhere else
        // (#187); the FTS index still carries them, so they must not come back in through
        // Results. A hit whose conversation is not in memory at all is left alone — `reveal`
        // already handles that miss.
        let hidden = Set(state.conversations.filter { !$0.isUserFacing }.map(\.id))
        sidebarSearchGroups = SidebarSearchResults.group(hits.filter { !hidden.contains($0.conversationId) })
        sidebarSearchedQuery = trimmed
    }
    
    private func exportConversation(id: UUID) {
        guard let conv = state.conversations.first(where: { $0.id == id }) else { return }
        
        // `exportLine` carries the `.system` LLM-error headline substitution this loop used to do
        // inline, plus the `.event` card's transcript line; see `ChatMessage.exportText`.
        var markdown = "# \(conv.title)\n\n"
        for msg in conv.messages {
            markdown += state.liveMessage(msg).exportLine(format: .markdown) + "\n\n"
        }
        
        let panel = NSSavePanel()
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        
        // Clean title for filename
        let cleanTitle = conv.title.replacingOccurrences(of: " ", with: "_").prefix(30)
        panel.nameFieldStringValue = "\(cleanTitle).md"
        panel.prompt = "Export"
        
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                print("Failed to save markdown: \(error)")
            }
        }
    }
    
    private func appendAttachments(_ incoming: [FileAttachment]) {
        for att in incoming where !draftAttachments.contains(where: { $0.fileURL == att.fileURL }) {
            draftAttachments.append(att)
        }
    }

    private func selectAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        if panel.runModal() == .OK {
            appendAttachments(panel.urls.compactMap { AttachmentProcessor.makeAttachment(for: $0) })
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url = url {
                        DispatchQueue.main.async {
                            let (category, mime) = AttachmentProcessor.categorize(url: url)
                            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                            let att = FileAttachment(filename: url.lastPathComponent, fileURL: url, mimeType: mime, fileSize: size, category: category)
                            if !draftAttachments.contains(where: { $0.fileURL == url }) {
                                draftAttachments.append(att)
                            }
                        }
                    }
                }
                handled = true
            }
        }
        return handled
    }

    private func submit(queue: Bool = false) {
        guard draft.hasText || !draftAttachments.isEmpty else { return }
        selectedMessageIDs.removeAll()
        emojiModel.clear()
        slashModel.clear()

        // #933: the ordering — what's sent, then the field clearing, then a pending stash
        // refilling it right away rather than after the send resolves — is one pure step, so it
        // can be pinned by a test instead of only read off this call site.
        let result = PromptStash.submitting(input: draft.text, stash: stashedPrompt) {
            state.sendMessage($0, attachments: draftAttachments, queue: queue)
        }
        draft.text = result.newInput
        stashedPrompt = result.newStash
        // #1808: an unknown command isn't sent; its attachments stay with its text.
        if result.sent {
            draftAttachments = []
            scrollPass.sent()
        }
    }

    /// Escape behavior shared by the message list (`.onExitCommand`) and the composer:
    /// clear a message selection, else interrupt a running turn. Wired to the composer
    /// too because the NSTextView holds focus and would otherwise swallow Escape.
    private func handleEscape() {
        if !selectedMessageIDs.isEmpty {
            selectedMessageIDs.removeAll()
        } else if state.hasInterruptibleWork(in: state.selectedConversationId) {
            state.interruptActiveConversation()
        }
    }

    /// Cmd-S (#933): stash the composer's current text and clear the input. Attachments are not
    /// stashed — the issue describes stashing "the current prompt," and an emptied text field
    /// beside an attachment still sitting in the bar would be a confusing half-stash, so Cmd-S
    /// with a non-empty attachment list and empty text is left as the existing no-op (nothing to
    /// stash) rather than silently dropping the attachment too.
    private func handleStash() {
        let result = PromptStash.stashing(input: draft.text, existingStash: stashedPrompt)
        draft.text = result.newInput
        stashedPrompt = result.newStash
    }

    /// The message input bar: a multi-line field (Enter submits, Shift+Enter newlines) + send button.
    /// The toolbar "cpu" badge's count: running subagent/evaluator sessions owned by the focused
    /// conversation only (#986 — matches `AppState.visibleRuns`'s scope), so the badge never counts
    /// a run `ActivityStripView`'s expanded view wouldn't show here. A background job (`owner` nil)
    /// never matches a real selection.
    private var runningSubagentCount: Int {
        let focusedId = state.selectedConversationId
        return state.stripRuns.filter {
            guard focusedId != nil, $0.owner == focusedId else { return false }
            if case .finished = $0.phase { return false }
            return true
        }.count
    }

    private var messageInputBar: some View {
        VStack(spacing: 8) {
            AttachmentBarView(attachments: $draftAttachments)
            HStack(alignment: .bottom, spacing: 8) {
                Button(action: selectAttachments) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 16))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Attach Files")
                .padding(.bottom, 8)

                ComposerField(draft: draft) { ComposerTextView(text: $0, onSubmit: { submit(queue: false) }, onQueueSubmit: { submit(queue: true) }, emoji: emojiModel, slash: slashModel, onEscape: handleEscape, onStash: handleStash, onHeightChange: { composerHeight = $0 }, focusTrigger: $composerShouldFocus, onPasteAttachments: appendAttachments) }
                    .frame(height: min(max(composerHeight, 24), 120))
                    .onAppear { emojiModel.defaultTone = SkinTone(rawValue: config.defaultEmojiSkinTone) ?? .none }
                    .onChange(of: config.defaultEmojiSkinTone) { _, new in
                        emojiModel.defaultTone = SkinTone(rawValue: new) ?? .none
                    }
                    .padding(6)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )

                ComposerSendButton(draft: draft, hasAttachments: !draftAttachments.isEmpty) {
                    let mods = NSApp.currentEvent?.modifierFlags.intersection([.command, .option]) ?? []
                    submit(queue: !mods.isEmpty)
                }
            }
        }
        .padding()
        .background(.regularMaterial)
    }
}

/// The composer's text view, built from a binding to the draft here rather than in `ChatView.body` (#1723): built there,
/// a keystroke still re-ran that body, since SwiftUI read the draft's text for the view that created the binding.
struct ComposerField: View {
    let draft: ComposerDraft
    let field: (Binding<String>) -> ComposerTextView

    var body: some View { field(Bindable(draft).text) }
}

/// The composer's send button. It reads the draft in its own body (#1723), so `ChatView.body` doesn't on every key.
struct ComposerSendButton: View {
    let draft: ComposerDraft
    let hasAttachments: Bool
    let action: () -> Void

    var body: some View {
        let isSendDisabled = !draft.hasText && !hasAttachments
        Button(action: action) {
            Image(systemName: "paperplane.fill")
                .foregroundColor(isSendDisabled ? .secondary : .irisIndigo)
        }
        .buttonStyle(.plain)
        .disabled(isSendDisabled)
        .help("Send (Return — steers running turn; ⌘-Return or ⌘/⌥-click queues for next turn)")
        .padding(.bottom, 8)
    }
}

struct MessageView: View {
    @Environment(\.colorScheme) private var scheme
    let message: ChatMessage
    /// Written through by the `.event` branch, to open the transcript sheet. Every call site has an
    /// `AppState` in scope; it is a stored property rather than an environment value because
    /// `AppState` is passed explicitly everywhere else in this file. The one observable read off it
    /// is an agent reply's live text (`liveContent(of:)`, #541), which subscribes this row to its
    /// own stream and to streams starting or ending, never to `conversations` — see
    /// `transcriptAvailable` for why that matters.
    var state: AppState
    /// Whether this message's event card has a transcript to open, resolved by the list that owns
    /// the message. Read from `state.conversations` in `body` instead, it would subscribe every
    /// event row to the whole conversation array and re-render them on unrelated mutations.
    var transcriptAvailable: Bool = false
    /// The conversation this message belongs to (#896 PR 2): the viewer window is keyed by
    /// (conversation id, message id), and its banner names the conversation's own #813 taint.
    /// Resolved by the list that owns the message, same reasoning as `transcriptAvailable`.
    var conversationId: UUID
    var conversationTitle: String
    var isTainted: Bool
    var isSelected: Bool = false

    var body: some View {
        HStack(alignment: .top) {
            if message.role == .user {
                Spacer()
            }
            
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
                if message.role == .system {
                    HStack {
                        Image(systemName: "gearshape.fill")
                        Text("System Event")
                    }
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                } else if message.role != .command, message.role != .event {
                    // .command output is deliberately unlabeled (not attributed to Iris), and so
                    // is an .event card — it is a one-line notification, not a turn by anyone.
                    Text(message.role == .user ? "You" : "Iris")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                }

                if message.role == .system {
                    SystemMessageContent(text: message.content, approval: message.approval)
                        .textSelection(.enabled)
                } else if message.role == .user {
                    VStack(alignment: .trailing, spacing: 6) {
                        if !message.attachments.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(message.attachments) { attachment in
                                        AttachmentChipView(attachment: attachment)
                                    }
                                }
                            }
                        }
                        if !message.content.isEmpty {
                            // A person types single newlines (Shift-Return, pasted logs); MarkdownUI's
                            // default turns them into spaces, which the old plain Text never did.
                            messageMarkdown(message.content)
                                .markdownSoftBreakMode(.lineBreak)
                                .padding(10)
                                .background(
                                    LinearGradient(
                                        gradient: Gradient(colors: [Color.irisIndigo.opacity(IrisPalette.bubbleFaintOpacity(scheme)), Color.irisIndigo]),
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .foregroundColor(textColor)
                                .cornerRadius(12)
                                .cornerRadius(0, corners: [.bottomRight])
                                .shadow(color: Color.irisIndigo.opacity(0.25), radius: 3, x: 0, y: 2)
                        }
                    }
                } else if message.role == .event {
                    if let card = EventCard.decode(message.content) {
                        EventCardView(card: card, onViewRun: viewRunAction(for: card),
                                      onApprove: approveAction(for: card),
                                      onDismiss: dismissAction(for: card),
                                      onViewWhole: viewWholeAction(for: card))
                    } else {
                        // A card written by a newer build, or a hand-edited row: show the raw
                        // content as plain text rather than running it through Markdown.
                        Text(message.content)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                } else {
                    // Agent messages render via MarkdownUI, selectable as the user's are (#895).
                    // Live: a reply still streaming reads its box (#541); only this row does.
                    messageMarkdown(state.liveContent(of: message))
                        .padding(.vertical, 4)
                }
            }
            
            if message.role != .user {
                Spacer()
            }
        }
    }
    
    /// Agent and user bubbles share this renderer, so both take drag-to-select within a paragraph
    /// (#895). `.textSelection` was off here from 0ed19c8 (#28: an AttributeGraph cycle with MarkdownUI)
    /// until Brian's 2026-12-23 check found 0 cycles with it on (unproven: no capture has yet seen a known cycle).
    /// Row selection and Cmd-C still copy whole messages, but a click on the text goes to the text: Cmd-click and
    /// Shift-click add rows only from the space beside it (Brian, #895: "modifier-clicks only on blank space"), and a
    /// Cmd-C after a click on the text copies that text's selection, possibly nothing, not the rows.
    @ViewBuilder
    private func messageMarkdown(_ content: String) -> some View {
        let linkColor = IrisPalette.chatLink(isUserBubble: message.role == .user, isSelected: isSelected, scheme)
        Markdown(content)
            // #1108: default link blue/indigo is unreadable on the purple user bubble and on a
            // blue selected transcript row; contrast both with underlined white.
            .markdownTextStyle(\.link) {
                ForegroundColor(linkColor)
                UnderlineStyle(.single)
            }
            .tint(linkColor)
            .textSelection(.enabled)
            // Render fenced code blocks WITHOUT MarkdownUI's default horizontal
            // ScrollView (Theme.basic wraps the label in ScrollView(.horizontal)).
            // That scroll view swallows trackpad scroll when hovered (#30); wrapping
            // long lines instead keeps the outer list scrollable everywhere.
            .markdownBlockStyle(\.codeBlock) { configuration in
                // A copy button for the whole block (#32): a drag selects within it too, but
                // the button takes it all in one click.
                CodeBlockView(
                    configuration: configuration,
                    // An open fence is not a document yet (#896 PR 2, spec section 2):
                    // `state.streaming.boxes` is what the agent call site's `liveContent(of:)`
                    // reads, so this is the live answer there; always nil for a user message.
                    isStreaming: state.streaming.boxes[message.id] != nil,
                    // `ViewerFeatureGate` (#904) decides whether there is a chip at all: `nil`
                    // here, not a disabled button, so a gated-off viewer shows nothing to
                    // notice. `RawHTMLSanitizer.sanitize` (#912) runs on the raw-HTML render
                    // path before any document is ever shown — this is the only production
                    // call site that turns chat content into a `ViewerDocument`.
                    onOpenViewer: ViewerFeatureGate.isEnabled ? {
                        ViewerWindowController.open(
                            document: ViewerDocument(
                                conversationId: conversationId,
                                messageId: message.id,
                                content: RawHTMLSanitizer.sanitize(configuration.content)),
                            conversationTitle: conversationTitle,
                            isTainted: isTainted)
                    } : nil
                )
                // The user bubble sets a white foreground outside this helper; the block's own
                // fill is pale in light mode, so pin its text to primary (a no-op for the agent).
                .foregroundStyle(.primary)
            }
    }

    /// The "View run" action for a card, or nil when there is no transcript to open — the run
    /// recorded none, or the conversation it recorded has since been pruned. Setting the id on
    /// `AppState` (rather than presenting a sheet from here) keeps one sheet with two openers:
    /// the activity strip owns the `.sheet`, on a view that stays mounted while it is up.
    private func viewRunAction(for card: EventCard) -> (() -> Void)? {
        guard transcriptAvailable, let convId = card.transcriptConversationId else { return nil }
        return { state.transcriptSheetConversationId = convId }
    }

    /// The "Approve and run" action, or nil when this card offers no approval — it has no blocked
    /// call, or the call is one no click can authorise (`EventCard.approvalRefusal` is what the
    /// card shows instead). The refusal is re-checked in `JobRunner.runApproved` and again in the
    /// ledger: a card is a snapshot, and this one may have been written by an older build.
    private func approveAction(for card: EventCard) -> (() -> Void)? {
        guard card.offersApproval else { return nil }
        return { state.approveBlockedCall(runId: card.runId) }
    }

    /// "View whole": the call as the ledger holds it, in a sheet. Offered only where the card's copy
    /// has a cut argument (#834).
    private func viewWholeAction(for card: EventCard) -> (() -> Void)? {
        guard card.hasCutArguments else { return nil }
        return { state.showWholeBlockedCall(runId: card.runId, jobName: card.jobName) }
    }

    /// The "Dismiss" action — acknowledging the run. Offered only where there is something to
    /// acknowledge, which is the same place the approval half of the card is drawn.
    private func dismissAction(for card: EventCard) -> (() -> Void)? {
        guard card.blockedCall != nil else { return nil }
        return { state.dismissEventCard(runId: card.runId) }
    }

    private var backgroundColor: Color {
        switch message.role {
        case .user: return Color.accentColor
        case .agent, .command: return Color(NSColor.controlBackgroundColor)
        case .system, .event: return Color(NSColor.windowBackgroundColor).opacity(0.8)
        }
    }

    private var textColor: Color {
        switch message.role {
        case .user: return .white
        case .agent, .system, .command, .event: return .primary
        }
    }

}

/// A fenced code block plus its Copy button (#32), hover-only (#894 review): at rest the button
/// is invisible and takes no hits, so it never sits over the first line's last few characters
/// when a line fills the block's width — only a deliberate hover reveals and arms it.
private struct CodeBlockView: View {
    let configuration: CodeBlockConfiguration
    let isStreaming: Bool
    let onOpenViewer: (() -> Void)?
    @State private var hovering = false

    private var offerViewerChip: Bool {
        onOpenViewer != nil && ViewerChipPolicy.shouldOffer(language: configuration.language, isStreaming: isStreaming)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            configuration.label
                .relativeLineSpacing(.em(0.15))
                .markdownTextStyle {
                    FontFamilyVariant(.monospaced)
                    FontSize(.em(0.94))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 4) {
                if offerViewerChip, let onOpenViewer {
                    ViewerChipButton(action: onOpenViewer)
                }
                CodeBlockCopyButton(text: configuration.content)
            }
            .padding(6)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
        }
        .onHover { hovering = $0 }
        .markdownMargin(top: .zero, bottom: .em(1))
    }
}

/// "Open in viewer" (#896 PR 2): hover-revealed like the copy button beside it, so it never sits
/// over the block's own text at rest.
struct ViewerChipButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Open in viewer", systemImage: "rectangle.on.rectangle")
                .font(.caption)
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(6)
        .background(Color(NSColor.textBackgroundColor).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .help("Open in viewer")
    }
}

/// The two pasteboard calls Copy makes, so a test can see them without touching the real
/// clipboard (same seam as `URLTriggerLinkSheet.LinkPasteboard`).
protocol CodeBlockPasteboard {
    func clearContents() -> Int
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
}

extension NSPasteboard: CodeBlockPasteboard {}

/// Copies a fenced code block's text to the clipboard (#32), whole, in one click: a drag selects
/// within a block too (#895), but a long block is slow to drag over.
struct CodeBlockCopyButton: View {
    let text: String
    @State private var copied = false

    static func copy(_ text: String, to pasteboard: some CodeBlockPasteboard) {
        _ = pasteboard.clearContents()
        _ = pasteboard.setString(text, forType: .string)
    }

    var body: some View {
        Button(action: {
            Self.copy(text, to: NSPasteboard.general)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        }) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(5)
                .background(Color(NSColor.textBackgroundColor).opacity(0.7))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .help(copied ? "Copied" : "Copy code")
        .accessibilityLabel(copied ? "Copied" : "Copy code")
    }
}

struct SystemGroupView: View {
    let messages: [ChatMessage]
    let appState: AppState
    @State private var isExpanded = false

    private var toolCalls: [ToolCallDisplay] {
        messages.compactMap { ToolCallParser.parse($0.content) }
    }
    private var allToolCalls: Bool { !messages.isEmpty && toolCalls.count == messages.count }

    private var headerText: String {
        if allToolCalls {
            return toolCalls.count == 1 ? "1 command" : "\(toolCalls.count) commands"
        }
        return (messages.count > 1 && isExpanded) ? "System Events (\(messages.count))" : "System Event"
    }

    /// Live "current intent": the most recent tool call's intent (or command / name).
    /// If the last message is a non-tool system line, show that line instead. (An LLM error or how
    /// an `/a2a ask` ended never reaches here: `MessageItem.group` always gives it a group of its
    /// own, and single-message groups render expanded.)
    private var collapsedStatus: String? {
        guard let last = messages.last else { return nil }
        if let call = ToolCallParser.parse(last.content) {
            return call.intent ?? call.command ?? call.name
        }
        return last.content
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if messages.count > 1 {
                        Button(action: { Motion.withAnimation { isExpanded.toggle() } }) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .foregroundColor(.secondary).frame(width: 14)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Spacer().frame(width: 14)
                    }
                    Image(systemName: "gearshape.fill")
                    Text(headerText)
                }
                .font(.callout.weight(.bold))
                .foregroundColor(.secondary)

                if isExpanded || messages.count == 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(messages) { msg in
                            SystemMessageContent(
                                text: msg.content,
                                commandStartTime: appState.commandStartTimes[msg.id],
                                commandDuration: appState.commandDurations[msg.id],
                                approval: msg.approval
                            )
                            .textSelection(.enabled)
                        }
                    }
                    .padding(.leading, 22)
                } else if let status = collapsedStatus {
                    Text(status)
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 22)
                }
            }
            Spacer()
        }
    }
}

private extension View {
    /// The pill's tooltip says what approved the call (#599), and a pill with nothing to say gets none.
    @ViewBuilder func approvalHelp(_ line: String?) -> some View {
        if let line { help(Text(verbatim: line)) } else { self }
    }
}

struct SystemMessageContent: View {
    let text: String
    var commandStartTime: Date? = nil
    var commandDuration: TimeInterval? = nil
    /// What let a tool call run, said under its pill (#599).
    var approval: ToolApproval? = nil
    @State private var isDetailExpanded = false

    var body: some View {
        if let call = ToolCallParser.parse(text) {
            toolCallRow(call, startTime: commandStartTime, duration: commandDuration)
        } else if let error = LLMErrorMessage.parse(text) {
            llmErrorRow(error)
        } else {
            fallbackView
        }
    }

    /// One-line headline; the provider's (capped) raw body is behind a chevron.
    @ViewBuilder
    private func llmErrorRow(_ error: LLMErrorDisplay) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                Text(error.headline)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if error.detail != nil {
                    Button(action: { Motion.withAnimation { isDetailExpanded.toggle() } }) {
                        Image(systemName: isDetailExpanded ? "chevron.down" : "chevron.right")
                            .foregroundColor(.secondary).frame(width: 14)
                    }
                    .buttonStyle(.plain)
                    .help(isDetailExpanded ? "Hide provider response" : "Show provider response")
                }
            }
            .font(.caption.monospaced())
            if isDetailExpanded, let detail = error.detail {
                Text(detail)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.06))
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.25), lineWidth: 1))
    }

    @ViewBuilder
    private func toolCallRow(_ call: ToolCallDisplay, startTime: Date? = nil, duration: TimeInterval? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let command = call.command {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text("$").foregroundColor(.secondary)
                        Text(command).foregroundColor(.primary)
                    }
                    Spacer()
                    timerLabel(startTime: startTime, duration: duration)
                }
                .font(.caption.monospaced())
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .foregroundColor(.blue).font(.caption2)
                    Text(call.name).font(.caption.bold()).foregroundColor(.primary)
                    // Only a call the dispatcher times (`ask_peer`'s wait, #1888); every other pill keeps its layout.
                    if startTime != nil || duration != nil {
                        Spacer()
                        timerLabel(startTime: startTime, duration: duration)
                    }
                }
            }
            if let intent = call.intent {
                Text(intent)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, call.command != nil ? 14 : 0)
            }
            if let line = approval?.line {
                // Plain text, never Markdown: a Vibecop reason is a model's words.
                Label { Text(verbatim: line) } icon: { Image(systemName: "checkmark.shield") }
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, call.command != nil ? 14 : 0)
            }
        }
        .approvalHelp(approval?.line)
        .padding(.vertical, 4)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.windowBackgroundColor).opacity(0.8))
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15), lineWidth: 1))
    }

    @ViewBuilder
    private func timerLabel(startTime: Date?, duration: TimeInterval?) -> some View {
        if let duration {
            Text(formatDuration(duration))
                .font(.caption2)
                .foregroundColor(.secondary.opacity(0.55))
        } else if let startTime {
            TimelineView(.periodic(from: startTime, by: 1)) { context in
                Text(formatDuration(context.date.timeIntervalSince(startTime)))
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.55))
            }
        }
    }
    
    private var fallbackView: some View {
        HStack(alignment: .top) {
            if text.hasPrefix("Running tool:") {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .foregroundColor(.blue)
                Text(text)
                    .foregroundColor(.blue)
            } else if text.contains("Hook blocked") || text.contains("denied permission") {
                Image(systemName: "xmark.shield.fill")
                    .foregroundColor(.red)
                Text(text)
                    .foregroundColor(.red)
            } else {
                Image(systemName: "terminal.fill")
                    .foregroundColor(.secondary)
                Text(text)
            }
        }
        .font(.caption.monospaced())
        .padding(10)
        .background(Color(NSColor.windowBackgroundColor).opacity(0.8))
        .cornerRadius(12)
        .cornerRadius(0, corners: [.bottomLeft])
    }
}

struct ApprovalBannerView: View {
    let request: ToolApprovalRequest
    let queueDepth: Int
    let onResolve: (AppState.ApprovalResolution, AppState.AlwaysAllowChoice) -> Void

    /// #1137: the person's text for each prefix rule an Always Allow would save, starting at what was
    /// proposed. Only ever narrowed: `ToolApprovalRequest.alwaysAllowRules(for:)` decides what is
    /// accepted, here to say why a typed rule is refused and again in `resolveApproval`.
    @State private var editedPrefixes: [String]
    @State private var exactOnly = false

    init(request: ToolApprovalRequest, queueDepth: Int,
         onResolve: @escaping (AppState.ApprovalResolution, AppState.AlwaysAllowChoice) -> Void) {
        self.request = request
        self.queueDepth = queueDepth
        self.onResolve = onResolve
        _editedPrefixes = State(initialValue: request.alwaysAllowRules.map(\.details))
    }

    /// Whether the dialog offers the rule editor: a command whose Always Allow saves prefix rules.
    static func offersRuleEditor(_ request: ToolApprovalRequest) -> Bool {
        request.toolName == "run_command" && request.offersAlwaysAllow
            && !request.alwaysAllowRules.isEmpty && request.alwaysAllowRules.allSatisfy(\.isPrefix)
    }

    private var alwaysAllowChoice: AppState.AlwaysAllowChoice {
        guard Self.offersRuleEditor(request) else { return .proposed }
        if exactOnly { return .exactCommand }
        return editedPrefixes == request.alwaysAllowRules.map(\.details) ? .proposed : .edited(editedPrefixes)
    }

    /// Why the current choice would save nothing, or nil when it is fine.
    private var alwaysAllowRefusal: String? {
        if case .failure(let refusal) = request.alwaysAllowRules(for: alwaysAllowChoice) { return refusal.message }
        return nil
    }

    /// What the banner says Always Allow saves (#1102): the prefixes, or that it is the exact
    /// command. nil for a non-command rule, whose text is the call shown above.
    static func alwaysAllowSummary(_ rules: [PermissionRule]) -> String? {
        guard let first = rules.first, first.toolName == "run_command" else { return nil }
        if rules.allSatisfy(\.isPrefix) {
            let list = rules.map { "`\($0.details) …`" }.joined(separator: ", ")
            return "Always Allow saves: \(list) (any arguments; attended chats only)."
        }
        return "Always Allow saves this exact command only: Iris can't make a general rule for it."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundColor(.orange)
                Text("Security Guard: Permission Required")
                    .font(.headline)
                Spacer()
                if queueDepth > 1 {
                    Text("\(queueDepth - 1) more pending")
                        .font(.caption).foregroundColor(.secondary)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: request.origin.hasPrefix("Subagent") ? "cpu" : "person.fill")
                Text(request.origin)
            }
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.irisIndigo.opacity(0.18)))
            .foregroundColor(.irisIndigo)

            Text("wants to run a potentially sensitive action:")
                .font(.subheadline)

            // #812: a send's card carries its whole body and every argument, so the text scrolls
            // inside a capped height rather than growing the overlay past the window.
            ScrollView {
                Text("\(request.toolName): \(request.details)")
                    .font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 240)
            .padding(8)
            .background(Color.black.opacity(0.1))
            .cornerRadius(4)

            if let warning = GuardedSettings.approvalWarning(for: request.details) {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // #1102: the rule Always Allow would save, before it is clicked. #1137: for a command
            // whose rule is a prefix, editable: narrower only, or the exact command.
            if Self.offersRuleEditor(request) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Always Allow saves (any arguments after it; attended chats only):")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ForEach(editedPrefixes.indices, id: \.self) { index in
                        TextField("rule", text: $editedPrefixes[index])
                            .font(.caption.monospaced())
                            .textFieldStyle(.roundedBorder)
                            // A one-word rule (a read-only whole program) is not narrowed: see `CommandPattern.validatedEdit`.
                            .disabled(exactOnly || request.alwaysAllowRules[index].details.split(separator: " ").count < 2)
                            .accessibilityLabel("Always Allow rule \(index + 1)")
                    }
                    HStack {
                        Toggle("Exact command only", isOn: $exactOnly)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                        Spacer()
                        if editedPrefixes != request.alwaysAllowRules.map(\.details) {
                            Button("Reset") { editedPrefixes = request.alwaysAllowRules.map(\.details) }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                    if let refusal = alwaysAllowRefusal {
                        Label(refusal, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if request.offersAlwaysAllow, let summary = Self.alwaysAllowSummary(request.alwaysAllowRules) {
                Text((try? AttributedString(markdown: summary)) ?? AttributedString(summary))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // #1136: the folder rule offered beside the exact one, for a read.
            if request.offersAlwaysAllow, let folder = request.directoryRule {
                Text("Or Always Allow reads under `\(folder.details)` (every file in it and below, except ones named like secrets; attended chats only).")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // #1897: which gate made this ask, when /yolo, a rule or Vibecop might have let it run. A guest's own note below
            // says it in full, so the bare guest line isn't shown twice (Iris's review); the pill keeps it.
            if let reason = request.askReason, !(reason.gate == .guestTurn && reason.yoloGap == nil && request.guestAskNote != nil) {
                Label("Why it asks: \(reason.text)", systemImage: "questionmark.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // #1140: why there is no Always Allow button this time.
            if let note = request.secretDetectedNote {
                Label(note, systemImage: "key.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // #1652: a guest-steered call says which of #1088 S4's conditions made it ask.
            if let note = request.guestAskNote {
                Label(note.text, systemImage: "person.2.badge.gearshape")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // #1428: a one-off Always Allow won't save.
            if let note = request.alwaysAllowWithheldNote {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                // No "Always Allow" where a rule would mean nothing or too much: a `humanOnly`
                // request never reads the allowlist (#187), and a gate script's rule would let its
                // text run on the host unasked (#648). See `ToolApprovalRequest.offersAlwaysAllow`.
                if request.offersAlwaysAllow {
                    Button(action: { onResolve(.alwaysAllowGlobal, alwaysAllowChoice) }) {
                        Text("Always Allow (Global)")
                    }
                    .disabled(alwaysAllowRefusal != nil)

                    if request.workspace != nil {
                        Button(action: { onResolve(.alwaysAllowProject, alwaysAllowChoice) }) {
                            Text("Always Allow (Project)")
                        }
                        .disabled(alwaysAllowRefusal != nil)
                    }
                    if request.directoryRule != nil {
                        Button(action: { onResolve(.alwaysAllowDirectory, .proposed) }) {
                            Text("Always Allow Reads in Folder")
                        }
                    }
                }
                // #812: a tainted send's card only. Per conversation and per tool; never global.
                if request.offersConversationAllow {
                    Button(action: { onResolve(.allowInConversation, .proposed) }) {
                        Text("Allow in This Conversation")
                    }
                    .help(OutboundTools.conversationAllowHelp(tool: request.toolName))
                }
                // #1397 part 2: a `local` library read no on-device canary could check. Until restart only, never saved.
                if let scope = request.guardBypass {
                    Button(action: { onResolve(.bypassGuardUntilRestart, .proposed) }) {
                        Text(scope == .allOutsideReads ? "Skip for All Reads Until Restart" : "Skip for This Library Until Restart")
                    }
                    .help("Read without the Tier 3 check, and don't ask again until Iris restarts.")
                }

                Spacer()
                
                Button(role: .cancel, action: { onResolve(.deny, .proposed) }) {
                    Text("Deny")
                }
                .keyboardShortcut(.cancelAction)
                
                // A bypass card's Read Once is never the Return key: skipping a security check takes a click (dev-2's #1413 review).
                if request.guardBypass == nil {
                    Button(action: { onResolve(.approve, .proposed) }) { Text("Approve Once") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(action: { onResolve(.approve, .proposed) }) { Text("Read Once Unchecked") }
                }
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.22), radius: 10, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .frame(maxWidth: 560)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

// Helper to round specific corners in SwiftUI
struct RoundedCorner: Shape {
    var radius: CGFloat = .infinity
    var corners: RectCorner = .allCorners

    func path(in rect: CGRect) -> Path {
        let path = NSBezierPath(roundedRect: rect, byRoundingCorners: corners, cornerRadius: radius)
        return Path(path.cgPath)
    }
}

extension View {
    func cornerRadius(_ radius: CGFloat, corners: RectCorner) -> some View {
        clipShape( RoundedCorner(radius: radius, corners: corners) )
    }
}

// macOS NSBezierPath extension for rounded corners
extension NSBezierPath {
    convenience init(roundedRect rect: CGRect, byRoundingCorners corners: RectCorner, cornerRadius: CGFloat) {
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        self.init()
        self.append(NSBezierPath(cgPath: path))
    }
    
    var cgPath: CGPath {
        let path = CGMutablePath()
        var points = [CGPoint](repeating: .zero, count: 3)
        for i in 0..<self.elementCount {
            let type = self.element(at: i, associatedPoints: &points)
            switch type {
            case .moveTo: path.move(to: points[0])
            case .lineTo: path.addLine(to: points[0])
            case .curveTo, .cubicCurveTo: path.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .quadraticCurveTo: path.addQuadCurve(to: points[1], control: points[0])
            case .closePath: path.closeSubpath()
            @unknown default: break
            }
        }
        return path
    }
}

struct RectCorner: OptionSet {
    let rawValue: Int
    static let topLeft = RectCorner(rawValue: 1 << 0)
    static let topRight = RectCorner(rawValue: 1 << 1)
    static let bottomLeft = RectCorner(rawValue: 1 << 2)
    static let bottomRight = RectCorner(rawValue: 1 << 3)
    static let allCorners: RectCorner = [.topLeft, .topRight, .bottomLeft, .bottomRight]
}

/// The dots beside "Iris is thinking...", animated by Core Animation (#540).
struct TypingIndicator: View {
    var body: some View {
        TypingDotsView().frame(width: TypingDotsView.width, height: TypingDotsView.dotSize)
    }
}

struct SlashCommandAutoCompleteView: View {
    var model: SlashCommandModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "terminal.fill")
                    .foregroundColor(.irisIndigo)
                    .font(.caption)
                Text("SLASH COMMANDS")
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { idx, item in
                    Button(action: { model.selectedIndex = idx; model.commitSelected() }) {
                        HStack {
                            Text(item.usage)
                                .font(.system(.body, design: .monospaced))
                                .fontWeight(.semibold)
                                .foregroundColor(.irisIndigo)

                            Spacer()

                            Text(item.description)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(idx == model.selectedIndex
                                ? Color.irisIndigo.opacity(0.18)
                                : Color.primary.opacity(0.04))
                    .cornerRadius(6)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .background(.thinMaterial)
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .padding(.horizontal)
        .padding(.bottom, 4)
    }
}

func formatDuration(_ t: TimeInterval) -> String {
    let s = Int(t)
    if s < 60   { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \(s % 3600 / 60)m"
}

/// #625: the person's look at a workspace's `.iris/` rules that Iris did not write, before any of
/// them takes effect. Shows each file whole; "Trust These Rules" is the only way they turn on.
struct WorkspaceRulesReview: View {
    let files: [(file: String, data: Data)]
    let workspace: String
    /// A trust was refused because a file changed after it was shown; this is the new text.
    var changedWhileOpen = false
    /// Called with exactly the files and content shown.
    let trust: ([(file: String, data: Data)]) -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // One scroll for the text and the files, the buttons pinned below it (#631): at the
            // window's 400 pt minimum the sheet has about 310 pt, less than the text and a list
            // floor together, and the old layout pushed the heading and the buttons out of view.
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Review Workspace Rules").font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("These files in \(workspace)/.iris came with the folder or changed outside Iris. They decide what Iris runs without asking you (the project allowlist), whether this workspace's commands are sandboxed, and what Vibecop treats as routine. None of them is in effect until you trust it.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if changedWhileOpen {
                        Text("These files changed since you opened this, so nothing was trusted. This is their text now.")
                            .font(.callout.bold()).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(files, id: \.file) { entry in
                        Text(".iris/\(entry.file)").font(.subheadline.bold())
                        Text(String(data: entry.data, encoding: .utf8) ?? "(not text)")
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.secondary.opacity(0.1))
                    }
                }
            }
            .frame(minHeight: 120, maxHeight: 520)
            HStack {
                Spacer()
                Button("Not Now", role: .cancel, action: dismiss)
                Button("Trust These Rules") { trust(files) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// #1673: text only the owner's approval card shows, such as a guest ask's cause and where to change it. Its words are
/// `fileprivate` to this file, so the compiler refuses any other reader: no engine path, tool result or log can put the
/// card's text in front of the model. A test pins the access level, so widening it fails.
struct OwnerCardText: Equatable, Sendable {
    fileprivate let text: String
    init(_ text: String) { self.text = text }
}

/// #962: lists the primary workspace (fixed — no remove today, same as "Link to Workspace..."
/// itself has none) plus every additional root, each removable. Worded as scope throughout, never
/// "access" or "allow": removing one here only narrows what AGENTS.md/the sandbox mount see next
/// time, same as today's approval dialog either way.
struct ManageDirectoriesSheet: View {
    let workspacePath: String?
    let additionalRoots: [String]
    let remove: (String) -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Directories").font(.headline)
            Text("Scoped to this session: AGENTS.md from each, and the sandbox mount when it's sandboxed. Does not change what's approved: a call under one is judged exactly as one under the workspace is.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                if let workspacePath {
                    Text(workspacePath).font(.system(.body, design: .monospaced))
                }
                ForEach(additionalRoots, id: \.self) { root in
                    Text(root).font(.system(.body, design: .monospaced))
                }
                .onDelete { offsets in
                    for i in offsets { remove(additionalRoots[i]) }
                }
            }
            .frame(minHeight: 80, maxHeight: 300)
            HStack {
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// The composer's chip for a conversation's `/loop` (#190): its cadence, ticks left, when the
/// next is due, and Pause/Resume and Stop. Height-capped, like the goal chips (Invariant 8).
struct LoopChip: View {
    let state: AppState
    let conversationId: UUID
    let loop: ConversationLoop
    /// #1934: read in `body`, so the spend's "today" turns over at midnight, not at the next tick.
    var day: LocalDay = .shared

    private var thinking: Bool { state.isThinking(in: conversationId) }

    var body: some View {
        // Its own height up to the cap, scrolling past it (Invariant 8). Without `fixedSize` the
        // ScrollView takes the whole cap, a band of empty chip (#676 GUI check); ViewThatFits
        // did the same.
        ScrollView { content }
            .frame(maxHeight: 120)
            .fixedSize(horizontal: false, vertical: true)
        .background(Color.accentColor.opacity(0.06))
        .cornerRadius(8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(loop.isAlarm ? "Alarm, \(loop.cadence)\(loop.paused ? ", paused" : "")"
                            : "Loop, \(loop.cadence), \(loop.ticksLeft) ticks left\(loop.paused ? ", paused" : "")")
    }

    private var content: some View {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: loop.isAlarm ? "Alarm set: \(loop.cadence)" : "Looping \(loop.cadence) · \(loop.ticksLeft) of \(loop.cap) ticks left · \(loop.spendLine(on: day.start))\(loop.resumeOnLaunch ? " · resumes on launch" : "")")
                        .font(.caption.bold())
                    Text(verbatim: loop.prompt)
                        .font(.caption2).foregroundColor(.secondary).lineLimit(2)
                    if loop.paused {
                        Text("Paused").font(.caption2).foregroundColor(.orange)
                    } else if let next = state.loopNextTick[conversationId] {
                        // The tick waits on uptime and this is wall time, so after a sleep it is
                        // past while the tick is still to come.
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            if next > context.date {
                                Text("\(loop.isAlarm ? "Rings" : "Next tick") \(next, style: .relative)")
                            } else {
                                Text(loop.isAlarm ? "Due shortly" : "Next tick due shortly")
                            }
                        }
                        .font(.caption2).foregroundColor(.secondary)
                    } else if thinking {
                        Text(loop.isAlarm ? "Starts counting when this turn ends" : "Next tick after this turn").font(.caption2).foregroundColor(.secondary)
                    } else {
                        Text("Stopped: Resume, or send a message, to start it again").font(.caption2).foregroundColor(.orange)
                    }
                }
                Spacer(minLength: 4)
                if loop.paused || (!thinking && state.loopNextTick[conversationId] == nil) {
                    Button("Resume") { state.resumeLoop(for: conversationId) }
                } else {
                    Button("Pause") { state.pauseLoop(for: conversationId) }
                }
                // "End loop", not "Stop": the composer's Stop keeps the loop.
                Button(loop.isAlarm ? "Cancel alarm" : "End loop") {
                    if state.clearLoop(for: conversationId) {
                        state.appendMessage(role: .system, content: loop.isAlarm ? "Alarm cancelled." : "Loop stopped.", to: conversationId)
                    }
                }
            }
            .padding(8)
    }
}

/// Strip above the composer showing unconsumed mid-turn user messages (#1064), each marked
/// `"Steer"` (delivered at the next model round) or `"Queued"` (held until the running turn ends)
/// with a cancel button that removes both the pending entry and its user bubble. Height-capped
/// with `ScrollView` + `.frame(maxHeight: 120)` + `.fixedSize(horizontal: false, vertical: true)`
/// (Invariant 8).
struct PendingMessagesChip: View {
    let state: AppState
    let conversationId: UUID

    private var items: [AppState.PendingUserItem] {
        state.pendingUserItems(for: conversationId)
    }

    var body: some View {
        ScrollView { content }
            .frame(maxHeight: 120)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.accentColor.opacity(0.06))
            .cornerRadius(8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Pending messages, \(items.count)")
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Text(item.isQueued ? "Queued" : "Steer")
                        .font(.caption2.bold())
                        .foregroundColor(item.isQueued ? .orange : .irisIndigo)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((item.isQueued ? Color.orange : Color.irisIndigo).opacity(0.14))
                        .cornerRadius(4)
                    Text(verbatim: item.summary)
                        .font(.caption)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button {
                        state.cancelPendingUserMessage(id: item.id, in: conversationId)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel pending message")
                    .accessibilityLabel("Cancel \(item.isQueued ? "queued" : "steer") message")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}


/// The "Iris is thinking..." label + stabilized one-line preview (#314 PR 7, #1100). Hovering
/// reveals `ThinkingBubbleOverlay`; clicking toggles `config.autoShowThinkingBubble` so the user
/// can pin the thought bubble open across turns. Isolated in its own view so `ThinkingNotes.Note`
/// updates never re-render the parent `List`.
private struct ThinkingIndicatorLabel: View {
    let note: ThinkingNotes.Note
    @Bindable var config: ConfigManager
    @State private var hoverClearTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            TypingIndicator()
            Text("Iris is thinking...")
                .font(.callout)
                .foregroundColor(.secondary)
            ThinkingNoteLine(note: note, autoShow: config.autoShowThinkingBubble)
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            hoverClearTask?.cancel()
            if hovering {
                note.isHoveringLine = true
            } else {
                hoverClearTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled else { return }
                    note.isHoveringLine = false
                }
            }
        }
        .onTapGesture {
            guard !note.headline.isEmpty else { return }
            config.autoShowThinkingBubble.toggle()
            if config.autoShowThinkingBubble {
                note.isDismissedForRound = false
            }
        }
        .help(note.headline.isEmpty ? "" : (config.autoShowThinkingBubble
            ? "Hover to peek thoughts · Click to stop auto-showing thought bubble"
            : "Hover to peek thoughts · Click to auto-show thought bubble while thinking"))
    }
}

/// The stabilized single-line thinking preview on the "Iris is thinking..." row (#314 PR 7, #1100).
/// Left-anchored (`.truncationMode(.tail)`) on `note.headline` so the line grows left-to-right per
/// sentence instead of sliding horizontally on every token.
private struct ThinkingNoteLine: View {
    let note: ThinkingNotes.Note
    var autoShow: Bool = false

    var body: some View {
        let headline = note.headline
        if !headline.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: autoShow ? "pin.fill" : "ellipsis.bubble")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(verbatim: headline)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

/// Floating thought-bubble overlay rendered above the "Iris is thinking..." row (#1100). Lives in
/// `.overlay(alignment: .bottomLeading)` on the transcript `List` so showing, growing, or hiding
/// it never shifts a single row in the chat transcript.
struct ThinkingBubbleOverlay: View {
    let note: ThinkingNotes.Note
    @Bindable var config: ConfigManager
    let isThinking: Bool
    /// Read here, not by `ChatView`, so a keystroke re-runs only this overlay (#1723).
    let draft: ComposerDraft
    @State private var hoverClearTask: Task<Void, Never>?

    private var visible: Bool {
        note.shouldShowBubble(
            isThinking: isThinking,
            autoShow: config.autoShowThinkingBubble,
            composerHasText: draft.hasText
        )
    }

    private var displayText: String {
        note.bubbleText.isEmpty ? note.text : note.bubbleText
    }

    var body: some View {
        if visible {
            VStack(alignment: .leading, spacing: 3) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "ellipsis.bubble.fill")
                            .font(.caption)
                            .foregroundColor(.irisIndigo)
                        Text("Thinking")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button {
                            config.autoShowThinkingBubble.toggle()
                            if config.autoShowThinkingBubble {
                                note.isDismissedForRound = false
                            }
                        } label: {
                            Image(systemName: config.autoShowThinkingBubble ? "pin.fill" : "pin")
                                .font(.caption)
                                .foregroundColor(config.autoShowThinkingBubble ? .irisIndigo : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(config.autoShowThinkingBubble
                              ? "Auto-show while thinking is on (click to show only on hover)"
                              : "Pin to auto-show whenever Iris is thinking")
                        .accessibilityLabel(config.autoShowThinkingBubble
                                            ? "Unpin thought bubble"
                                            : "Pin thought bubble to auto-show")

                        if config.autoShowThinkingBubble {
                            Button {
                                note.isDismissedForRound = true
                                note.isHoveringLine = false
                                note.isScrolledBack = false
                                note.pointerLeftBubble()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Hide for this turn")
                            .accessibilityLabel("Dismiss thought bubble for this turn")
                        }
                    }

                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                // #1935: the bubble's simple Markdown, parsed once per text change.
                                Text(note.renderedBubble(displayText))
                                    .font(.callout)
                                    .foregroundStyle(.primary.opacity(0.88))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Color.clear
                                    .frame(height: 1)
                                    .id("thinkingBubbleBottom")
                            }
                        }
                        // Opens at the bottom; growing text doesn't move a view scrolled up to read (#1935).
                        .defaultScrollAnchor(.bottom, for: .initialOffset)
                        .frame(maxHeight: 240)
                        .fixedSize(horizontal: false, vertical: true)
                        .onScrollGeometryChange(for: TranscriptFollow.Probe.self) { geo in
                            TranscriptFollow.Probe(offsetY: geo.contentOffset.y, visibleMaxY: geo.visibleRect.maxY,
                                                   contentHeight: geo.contentSize.height,
                                                   containerHeight: geo.containerSize.height)
                        } action: { old, new in
                            // #1935: read as the transcript reads it (`TranscriptFollow`), and kept on the note, so it ends
                            // with the round and each conversation has its own (the minder's review).
                            let atBottom = TranscriptFollow.atBottom(previous: !note.isScrolledBack, old: old, new: new)
                            if note.isScrolledBack == atBottom { note.isScrolledBack = !atBottom }
                        }
                        .onChange(of: displayText) { _, _ in
                            if !note.isScrolledBack { proxy.scrollTo("thinkingBubbleBottom", anchor: .bottom) }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minWidth: 260, maxWidth: 540, alignment: .leading)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.irisIndigo.opacity(0.28), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 10, x: 0, y: 4)

                // Classic comic thought-bubble tail dots leading down to "Iris is thinking...".
                VStack(alignment: .leading, spacing: 3) {
                    thoughtDot(size: 10)
                        .padding(.leading, 26)
                    thoughtDot(size: 7)
                        .padding(.leading, 21)
                    thoughtDot(size: 4.5)
                        .padding(.leading, 17)
                }
            }
            .padding(.leading, 16)
            .padding(.bottom, 30)
            .contentShape(Rectangle())
            .onHover { hovering in
                hoverClearTask?.cancel()
                if hovering {
                    note.isHoveringBubble = true
                } else {
                    hoverClearTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 180_000_000)
                        guard !Task.isCancelled else { return }
                        note.pointerLeftBubble()
                    }
                }
            }
            .transition(Motion.scaleFadeIn())
            .animation(Motion.animation(Motion.reveal), value: visible)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Iris thought bubble")
        }
    }

    private func thoughtDot(size: CGFloat) -> some View {
        Circle()
            .fill(.regularMaterial)
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .stroke(Color.irisIndigo.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    }
}
