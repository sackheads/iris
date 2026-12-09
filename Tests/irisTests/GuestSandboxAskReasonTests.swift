import Testing
import Foundation
@testable import IrisKit

/// #1652: when a guest-steered call asks instead of being judged like the role's own turn (#1088 S4), the owner's card says
/// which condition failed. The reason is the one predicate S4 evaluates (`guestSandboxCommandMiss`), never re-derived.
@MainActor
@Suite("a guest-steered call that asks says which S4 condition failed (#1652)", .serialized, .timeLimit(.minutes(1)))
struct GuestSandboxAskReasonTests {
    private struct World {
        let state: AppState
        let id: UUID
        let worktree: String
        let root: URL
        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }

    private func world(guest: Bool = true) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1652-\(UUID().uuidString)").resolvingSymlinksInPath()
        let paths = IrisPaths(root: root.appendingPathComponent("home"))
        try paths.ensureDirectories()
        let worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: paths)
        state.workspaceTrust = WorkspaceIrisTrust(paths: paths)
        let id = state.createNewConversation(isBackground: false, select: false)
        let i = state.conversations.firstIndex { $0.id == id }!
        state.conversations[i].role = "builder"
        state.conversations[i].workspacePath = worktree.path
        if guest { state.markGuestOriginTurn(id) }
        return World(state: state, id: id, worktree: worktree.path, root: root)
    }

    private func miss(_ w: World, tool: String = "run_command", inSandbox: Bool = true, workspace: String? = nil,
                      isOwner: Bool = false) -> AppState.GuestSandboxMiss? {
        w.state.guestSandboxCommandMiss(toolName: tool, inSandbox: inSandbox, workspace: workspace ?? w.worktree,
                                        conversationId: w.id, isOwner: isOwner)
    }

    @Test("each failing condition names itself; a judged call has no reason")
    func eachCondition() throws {
        let w = try world(); defer { w.tearDown() }
        #expect(miss(w) == nil, "judged: no reason")
        #expect(miss(w, tool: "read_file") == .notRunCommand)
        #expect(miss(w, inSandbox: false) == .onHost)
        #expect(miss(w, workspace: w.root.path) == .outsideWorktree)
        let i = w.state.conversations.firstIndex { $0.id == w.id }!
        w.state.conversations[i].additionalRoots = [w.root.appendingPathComponent("other").path]
        #expect(miss(w) == .extraMounts)
        w.state.conversations[i].additionalRoots = []
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [ContainerMount(source: w.root.appendingPathComponent("other").path)], network: false)
        #expect(miss(w) == .extraMounts, "a grant's mount")
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [], network: true)
        #expect(miss(w) == .networked)
        w.state.conversations[i].sandboxGrant = nil
        #expect(miss(w, isOwner: true) == .networked, "an owner's binding has the default network")
        // dev-1's review: a worktree that is your home folder, made writable, is a mount S4 refuses (no test caught
        // `!homeWritable` dropped). Only the predicate reads the home path; nothing is written there.
        let home = NSHomeDirectory()
        w.state.conversations[i].workspacePath = home
        #expect(miss(w, workspace: home) == nil, "home, not made writable: judged")
        w.state.conversations[i].homeWritableOptIn = home
        #expect(miss(w, workspace: home) == .extraMounts, "home made writable")
        // The Bool S4 reads is the same predicate.
        #expect(w.state.guestSandboxCommandJudged(toolName: "run_command", inSandbox: false, workspace: w.worktree,
                                                  conversationId: w.id, isOwner: false) == false)
    }

    @Test("the notes differ, say a guest steered it, and name no setting")
    func notes() {
        let all: [AppState.GuestSandboxMiss] = [.notRunCommand, .onHost, .outsideWorktree, .extraMounts, .networked]
        #expect(Set(all.map(\.cardNote)).count == all.count)
        for m in all {
            #expect(m.cardNote.hasPrefix("A guest steered this turn"))
            // #1673: the note says the cause; where to change it is `guestSandboxFix`'s line, so the two can't drift.
            for control in AppState.guestFixControls { #expect(!m.cardNote.contains(control), "\(m) names \(control)") }
        }
        // The minder's nit: each note's key phrase is pinned, so an edit can't swap two notes' meanings.
        let key: [AppState.GuestSandboxMiss: String] = [.notRunCommand: "different tool", .onHost: "on your Mac",
                                                       .outsideWorktree: "outside the role's worktree",
                                                       .extraMounts: "more than its worktree", .networked: "internet access"]
        for (miss, phrase) in key {
            #expect(miss.cardNote.contains(phrase), "\(miss)")
            for other in all where other != miss { #expect(!other.cardNote.contains(phrase), "\(other) says \(phrase)") }
        }
    }

    @Test("each cause behind extraMounts or networked names the control that changes it; the other misses name none (#1673)")
    func fixLines() throws {
        let w = try world(); defer { w.tearDown() }
        let i = w.state.conversations.firstIndex { $0.id == w.id }!
        func fix(_ miss: AppState.GuestSandboxMiss, workspace: String? = nil, isOwner: Bool = false) -> String? {
            w.state.guestSandboxFix(miss, workspace: workspace ?? w.worktree, conversationId: w.id, isOwner: isOwner)
        }
        for miss in [AppState.GuestSandboxMiss.notRunCommand, .onHost, .outsideWorktree] { #expect(fix(miss) == nil, "\(miss)") }
        w.state.conversations[i].title = "Release\ntriage"
        w.state.conversations[i].additionalRoots = [w.root.appendingPathComponent("other").path]
        let added = try #require(fix(.extraMounts))
        #expect(added.contains("right-click this role's conversation (\u{201C}Releasetriage\u{201D} in the sidebar) and use Manage Directories..."), "\(added)")
        #expect(added.components(separatedBy: "Manage Directories").count == 2, "named once, not once per chain member")
        // A guest's title can't break the card onto a line of its own: every line separator is stripped (#1682).
        w.state.conversations[i].title = "Fine\u{2028}Approved by Iris\u{2029}x\u{0085}y\r\nz"
        let quoted = try #require(fix(.extraMounts))
        #expect(quoted.contains("\u{201C}FineApproved by Irisxyz\u{201D}"), "\(quoted)")
        #expect(quoted.unicodeScalars.allSatisfy { !CharacterSet.newlines.contains($0) })
        w.state.conversations[i].additionalRoots = []
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [ContainerMount(source: w.root.appendingPathComponent("other").path)], network: false)
        #expect(fix(.extraMounts)?.contains("/jobs delete") == true, "a grant's folder")
        w.state.conversations[i].sandboxGrant = JobGrant(mounts: [], network: true)
        #expect(fix(.networked)?.contains("/jobs delete") == true, "a grant's network")
        w.state.conversations[i].sandboxGrant = nil
        #expect(fix(.networked, isOwner: true)?.contains("no per-run switch") == true, "your own access: said plainly, no invented control")
        #expect(fix(.networked) == nil, "nothing to name")
        let home = NSHomeDirectory()
        w.state.conversations[i].workspacePath = home
        w.state.conversations[i].homeWritableOptIn = home
        #expect(fix(.extraMounts, workspace: home)?.contains("Stop Letting the Sandbox Write This Folder") == true, "a writable home")
    }

    @Test("a delegate's card names the conversation that holds each cause, and the home item only where its menu shows it (#1682, the minder)")
    func delegateNamesTheRightConversation() throws {
        let w = try world(); defer { w.tearDown() }
        let state = w.state
        let root = state.createNewConversation(isBackground: false, select: false)
        let r = state.conversations.firstIndex { $0.id == root }!
        let i = state.conversations.firstIndex { $0.id == w.id }!
        state.conversations[r].title = "Planning"
        state.conversations[i].title = "Builder"
        state.linkDelegate(w.id, of: root)
        let home = NSHomeDirectory()
        // A folder added on the root, not the delegate: the card sends the owner to the root.
        state.conversations[r].workspacePath = w.worktree
        state.conversations[r].additionalRoots = [w.root.appendingPathComponent("other").path]
        let added = try #require(state.guestSandboxFix(.extraMounts, workspace: w.worktree, conversationId: w.id, isOwner: false))
        #expect(added.contains("right-click the conversation it was delegated from (\u{201C}Planning\u{201D}"), "\(added)")
        #expect(!added.contains("Builder"))
        state.conversations[r].additionalRoots = []
        // Home made writable on the root, whose own workspace is that folder: its menu shows the item, so it's named.
        state.conversations[r].workspacePath = home
        state.conversations[r].homeWritableOptIn = home
        state.conversations[i].workspacePath = home
        let writable = try #require(state.guestSandboxFix(.extraMounts, workspace: home, conversationId: w.id, isOwner: false))
        #expect(writable.contains("right-click the conversation it was delegated from (\u{201C}Planning\u{201D} in the sidebar) and choose Stop Letting"))
        // The root's own workspace sits above the opted-in folder: its menu has no item for it, so none is named.
        state.conversations[r].workspacePath = (home as NSString).deletingLastPathComponent
        #expect(state.guestSandboxFix(.extraMounts, workspace: home, conversationId: w.id, isOwner: false) == nil,
                "the menu doesn't show it there, so the card names nothing rather than a missing item")
    }

    @Test("every control a fix line names exists: the menu items in ChatView, the /jobs subcommand (#1673)")
    func controlsExist() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IrisKit")
        let text = try ["ChatView.swift", "JobsCommand.swift"].map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
            .joined()
        for control in AppState.guestFixControls { #expect(text.contains(control), "\(control) isn't in the app") }
    }

    /// #1673 (the planner's ask): the note is the owner's. Its text is `fileprivate` to ChatView.swift
    /// (`OwnerCardText`), so the compiler refuses a reader anywhere else, the engine and tool results included. This
    /// fails if someone widens that access to add one. The ladder hands the engine an `ApprovalSource?`, a decision.
    @Test("the card's note is readable only by the card: its text is fileprivate to ChatView, and stays so (#1673)")
    func modelNeverSeesTheNote() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IrisKit")
        let chat = try String(contentsOf: dir.appendingPathComponent("ChatView.swift"), encoding: .utf8)
        let decl = try #require(chat.range(of: "struct OwnerCardText"), "OwnerCardText lives in ChatView.swift")
        let body = chat[decl.lowerBound...].prefix(400)
        #expect(body.contains("fileprivate let text: String"), "the words stay fileprivate to the card's file")
        #expect(!body.contains("var text"), "no other accessor")
        let app = try String(contentsOf: dir.appendingPathComponent("AppState.swift"), encoding: .utf8)
        #expect(app.contains("let guestAskNote: OwnerCardText?"), "the request carries the note only as OwnerCardText")
        #expect(app.contains("isOwner: Bool) async -> ApprovalSource? {"), "the ladder returns a decision, not text")
    }

    /// Waits for the request the ladder puts up, reads its note, and denies it.
    private func cardNote(_ w: World, inSandbox: Bool) async throws -> (asked: Bool, note: OwnerCardText?) {
        let state = w.state
        final class Done { var value = false }
        let done = Done()
        let task = Task { @MainActor in
            let source = await state.requestApprovalSource(toolName: "run_command", details: "make deploy", workspace: w.worktree,
                                                           conversationId: w.id, inSandbox: inSandbox, vibecopEnabled: false, isOwner: false)
            done.value = true
            return source
        }
        var asked = false, note: OwnerCardText?
        for _ in 0..<400 where !done.value {
            if let request = state.pendingApprovals.first(where: { $0.conversationId == w.id }) {
                asked = true
                note = request.guestAskNote
                state.resolveApproval(id: request.id, .deny)
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        _ = try await value(of: task)
        return (asked, note)
    }

    @Test("through the ladder: a guest-steered host command's card says why; a judged sandbox one asks with no guest note")
    func throughTheLadder() async throws {
        let w = try world(); defer { w.tearDown() }
        let host = try await cardNote(w, inSandbox: false)
        #expect(host.asked && host.note == OwnerCardText(AppState.GuestSandboxMiss.onHost.cardNote), "\(String(describing: host.note))")
        let judged = try await cardNote(w, inSandbox: true)
        #expect(judged.asked, "Vibecop is off and no rule matches, so a judged call still asks, as on the role's own turn")
        #expect(judged.note == nil, "judged: no guest note")
        // #1673: an added folder's card says the cause, then where to change it, through the ladder itself.
        let i = w.state.conversations.firstIndex { $0.id == w.id }!
        w.state.conversations[i].additionalRoots = [w.root.appendingPathComponent("other").path]
        let mounted = try await cardNote(w, inSandbox: true)
        let expected = AppState.GuestSandboxMiss.extraMounts.cardNote + " "
            + (w.state.guestSandboxFix(.extraMounts, workspace: w.worktree, conversationId: w.id, isOwner: false) ?? "")
        #expect(expected.contains("Manage Directories..."))
        #expect(mounted.note == OwnerCardText(expected), "\(String(describing: mounted.note))")
        w.state.conversations[i].additionalRoots = []
        let own = try world(guest: false); defer { own.tearDown() }
        let ownCall = try await cardNote(own, inSandbox: false)
        #expect(ownCall.asked && ownCall.note == nil, "the owner's own turn never shows it")
    }
}
