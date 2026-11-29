import Testing
import Foundation
@testable import IrisKit

/// #961 S1: Settings' agent profile editor writes only the keys it changed and the body, keeps every other byte, refuses a
/// file changed on disk or any result that wouldn't read back as exactly the edit, and is reachable from nothing but
/// `AgentProfileEditorSheet`.
@Suite("Settings edits an agent profile's keys and prompt, and nothing else (#961)", .timeLimit(.minutes(1)))
struct AgentProfileWriteTests {
    static let profile = """
        ---
        # a comment the editor must keep
        role: reviewer
        model: anthropic/claude-sonnet-5-5
        tools: [read_file]
        custom-key: kept as it is
        vibecop: |
          may run swift test
          and swift build
        ---
        Review it.

        """

    private func rewrite(_ text: String, _ edit: ProfileEdit) throws -> String {
        try AgentProfileStore.rewriting(text, with: edit).get()
    }

    private func parse(_ text: String) throws -> AgentProfile {
        try AgentProfileStore.parse(name: "reviewer", data: Data(text.utf8)).get()
    }

    @Test("each key is set, changed and removed by its own line, and every other line is kept")
    func eachKey() throws {
        var e = ProfileEdit(); e.role = .some("critic")
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "role: reviewer", with: "role: critic"))
        e = ProfileEdit(); e.role = .some(nil)
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "role: reviewer\n", with: ""))
        e = ProfileEdit(); e.tier = .some(.hard)
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "---\nReview", with: "tier: hard\n---\nReview"))
        e = ProfileEdit(); e.tools = .some(["read_file", "mcp:github"])
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "[read_file]", with: "[read_file, mcp:github]"))
        e = ProfileEdit(); e.tools = .some(nil)
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "tools: [read_file]\n", with: ""))
        e = ProfileEdit(); e.skills = .some([])
        let skills = try rewrite(Self.profile, e)
        #expect(skills == Self.profile.replacingOccurrences(of: "---\nReview", with: "skills: []\n---\nReview"))
        #expect(try parse(skills).skills == [], "an empty list narrows to none, not to the usual skills")
        e = ProfileEdit(); e.prompt = "Review it closely.\nThen say so."
        #expect(try rewrite(Self.profile, e) == Self.profile.replacingOccurrences(of: "Review it.\n", with: "Review it closely.\nThen say so.\n"))
    }

    @Test("a vibecop | block round-trips byte-stable, and an edit of it reads back as the text")
    func vibecopBlock() throws {
        let before = try parse(Self.profile)
        var e = ProfileEdit(); e.vibecop = .some(before.vibecop)
        #expect(try rewrite(Self.profile, e) == Self.profile, "rewriting the same guidance changes no byte")
        e.vibecop = .some("may run swift test\n\n  indented on purpose")
        let out = try rewrite(Self.profile, e)
        #expect(try parse(out).vibecop == "may run swift test\n\n  indented on purpose")
        e.vibecop = .some(nil)
        #expect(try parse(try rewrite(Self.profile, e)).vibecop == nil)
        #expect(!(try rewrite(Self.profile, e)).contains("swift build"), "the old block's lines go with it")
    }

    @Test("CRLF line endings are kept, the new lines' included")
    func crlfKept() throws {
        let crlf = Self.profile.replacingOccurrences(of: "\n", with: "\r\n")
        var e = ProfileEdit(); e.role = .some("critic"); e.tier = .some(.easy); e.prompt = "New text."
        let out = try rewrite(crlf, e)
        #expect(!out.replacingOccurrences(of: "\r\n", with: "").contains("\n"), "every line ends in CRLF")
        #expect(out.contains("role: critic\r\n") && out.contains("tier: easy\r\n") && out.contains("New text.\r\n"))
        #expect(out.contains("custom-key: kept as it is\r\n") && out.contains("# a comment the editor must keep\r\n"))
    }

    @Test("a key the parser reads differently from what's replaced is refused, not guessed at")
    func refusesWhatItCantReplace() {
        var e = ProfileEdit(); e.role = .some("critic")
        let twice = Self.profile.replacingOccurrences(of: "role: reviewer\n", with: "role: reviewer\nrole: other\n")
        #expect(throws: AgentProfileStore.WriteError.self) { try rewrite(twice, e) }
        let continued = Self.profile.replacingOccurrences(of: "role: reviewer\n", with: "role: reviewer\n  more\n")
        #expect(throws: AgentProfileStore.WriteError.self) { try rewrite(continued, e) }
        #expect(throws: AgentProfileStore.WriteError.self) { try rewrite("No frontmatter here.\n", e) }
    }

    @Test("an edit that can't be saved is refused before anything is read: role, names, a --- line, an empty prompt")
    func validation() {
        var e = ProfileEdit(); e.role = .some("Has Spaces")
        #expect(AgentProfileStore.validate(e) != nil)
        e = ProfileEdit(); e.tools = .some(["read_file", "two words"])
        #expect(AgentProfileStore.validate(e) != nil)
        e = ProfileEdit(); e.vibecop = .some("fine\n---\ninjected: yes")
        #expect(AgentProfileStore.validate(e) != nil)
        e = ProfileEdit(); e.prompt = "  \n"
        #expect(AgentProfileStore.validate(e) != nil)
        e = ProfileEdit(); e.tools = .some(["mcp:github", "github__create_issue", "run_command"]); e.role = .some("dev-a")
        #expect(AgentProfileStore.validate(e) == nil)
    }

    private func store() throws -> (AgentProfileStore, URL, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-961-\(UUID().uuidString)")
        let store = AgentProfileStore(paths: IrisPaths(root: root))
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let url = store.directory.appendingPathComponent("reviewer.md")
        try Data(Self.profile.utf8).write(to: url)
        return (store, url, { try? FileManager.default.removeItem(at: root) })
    }

    @Test("the write lands and reads back as exactly the edit, model and unknown keys untouched")
    func writeLands() throws {
        let (store, url, done) = try store(); defer { done() }
        guard case .loaded(let before) = store.load("reviewer") else { Issue.record("precondition: it loads"); return }
        var e = ProfileEdit(); e.tools = .some(["read_file", "run_command"]); e.vibecop = .some("may run make"); e.prompt = "Review."
        try store.writeProfile(e, forProfile: "reviewer", expectingHash: before.contentHash).get()
        guard case .loaded(let after) = store.load("reviewer") else { Issue.record("it still loads"); return }
        #expect(after.tools == ["read_file", "run_command"] && after.vibecop == "may run make" && after.prompt == "Review.")
        #expect(after.model == before.model && after.role == before.role)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("custom-key: kept as it is"))
    }

    @Test("a file changed on disk since Settings read it is refused, and left as it is")
    func changedOnDiskRefused() throws {
        let (store, url, done) = try store(); defer { done() }
        guard case .loaded(let read) = store.load("reviewer") else { Issue.record("precondition: it loads"); return }
        let edited = Self.profile.replacingOccurrences(of: "Review it.", with: "Review it carefully.")
        try Data(edited.utf8).write(to: url)
        var e = ProfileEdit(); e.role = .some("critic")
        guard case .failure(.changedOnDisk) = store.writeProfile(e, forProfile: "reviewer", expectingHash: read.contentHash) else {
            Issue.record("a changed file must be refused"); return
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == edited, "the person's edit stands")
    }

    /// dev-3's #1505 case: a block-list value, indented or at column 0, is replaced whole by the edit.
    @Test("a block-list tools: or skills:, indented or at column 0, is replaced whole")
    func blockListReplaced() throws {
        for block in ["tools:\n  - read_file\n  - run_command\n", "tools:\n- read_file\n- run_command\n"] {
            let file = Self.profile.replacingOccurrences(of: "tools: [read_file]\n", with: block)
            #expect(try parse(file).tools == ["read_file", "run_command"], "precondition")
            var e = ProfileEdit(); e.tools = .some(["read_file"])
            let out = try rewrite(file, e)
            #expect(out == Self.profile, "the block went, the inline list took its place")
        }
    }

    /// dev-1's #1505 case: a column-0 `- mcp:github` under a block `tools:` reads, to the parser, as a key of its own
    /// ("- mcp"), not a list item. The edit replaces the list the parser read and leaves that line where it was.
    @Test("a column-0 list item with a colon, which the parser reads as its own key, is kept as it is")
    func colonItemKept() throws {
        let file = Self.profile.replacingOccurrences(of: "tools: [read_file]\n", with: "tools:\n- read_file\n- mcp:github\n")
        #expect(try parse(file).tools == ["read_file"], "precondition: the parser stops the list at the colon item")
        var e = ProfileEdit(); e.tools = .some(["read_file", "run_command"])
        let out = try rewrite(file, e)
        #expect(out.contains("tools: [read_file, run_command]\n- mcp:github\n"))
        #expect(AgentProfileStore.readsBackAsExactly(before: try parse(file), edit: e, after: try parse(out)))
    }

    /// A hand-written file the line rewrite can't keep meaning the same: a column-0 comment right under a `|` block is
    /// read as part of the block. The new block would swallow it, so the read-back differs and nothing is written.
    @Test("a result that reads back differently is refused, and the file is left as it is")
    func readBackDifferenceWritesNothing() throws {
        let (store, url, done) = try store(); defer { done() }
        let tricky = Self.profile.replacingOccurrences(of: "  and swift build\n", with: "  and swift build\n# under the block\n")
        try Data(tricky.utf8).write(to: url)
        guard case .loaded(let read) = store.load("reviewer") else { Issue.record("precondition: it loads"); return }
        var e = ProfileEdit(); e.vibecop = .some("may run make")
        guard case .failure(.notWritable) = store.writeProfile(e, forProfile: "reviewer", expectingHash: read.contentHash) else {
            Issue.record("a result that reads back differently must be refused"); return
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == tricky, "nothing was written")
    }

    /// The write's last check, which a correct rewriter never trips: pinned on its own, so a rewriter that moves a
    /// neighbouring key is refused, and nothing is written.
    @Test("the read-back accepts exactly the edit: any other field moved fails closed")
    func readBackFailsClosed() throws {
        let before = try parse(Self.profile)
        var e = ProfileEdit(); e.role = .some("critic")
        let good = try parse(try rewrite(Self.profile, e))
        #expect(AgentProfileStore.readsBackAsExactly(before: before, edit: e, after: good))
        let toolsMoved = try parse(try rewrite(Self.profile, e).replacingOccurrences(of: "[read_file]", with: "[read_file, run_command]"))
        #expect(!AgentProfileStore.readsBackAsExactly(before: before, edit: e, after: toolsMoved))
        let vibecopMoved = try parse(try rewrite(Self.profile, e).replacingOccurrences(of: "may run swift test", with: "may run anything"))
        #expect(!AgentProfileStore.readsBackAsExactly(before: before, edit: e, after: vibecopMoved))
        let modelMoved = try parse(try rewrite(Self.profile, e).replacingOccurrences(of: "claude-sonnet-5-5", with: "claude-opus-5-5"))
        #expect(!AgentProfileStore.readsBackAsExactly(before: before, edit: e, after: modelMoved))
    }

    @Test("what's open on a profile is counted for the note: loops apart from conversations, archived and paused aside")
    func usageCount() {
        func conv(_ profile: String?, loop: Bool = false, paused: Bool = false, archived: Bool = false) -> Conversation {
            var c = Conversation(title: "c")
            c.agentProfile = profile
            c.isArchived = archived
            if loop { c.loop = ConversationLoop(prompt: "tick", intervalSeconds: 600, cap: 10, paused: paused) }
            return c
        }
        let all = [conv("reviewer"), conv("reviewer", loop: true), conv("reviewer", loop: true), conv("reviewer", loop: true, paused: true),
                   conv("reviewer", archived: true), conv("other"), conv(nil)]
        let usage = ProfileUsage.of("reviewer", in: all)
        #expect(usage == ProfileUsage(conversations: 2, loops: 2))
        #expect(usage.note == "Used by 2 running loops and 2 open conversations: a saved change applies on their next turn or tick.")
        #expect(ProfileUsage.of("nobody", in: all).note == nil)
    }

    /// No tool or agent path reaches the editor's write: it writes guard config (`vibecop:`), so its only caller in the
    /// sources is the Settings sheet, which no tool declaration names. A tripwire, not a proof, as #1486's is.
    @Test("only AgentProfileEditorSheet calls writeProfile")
    func onlyTheSheetCallsTheWrite() async throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        var callers: [String] = []
        for file in files {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            let calls = text.components(separatedBy: "writeProfile(").count - 1
            let defines = text.components(separatedBy: "func writeProfile(").count - 1
            if calls > defines { callers.append(file) }
        }
        #expect(callers == ["AgentProfileEditorSheet.swift"])
        let tools = await ToolExecutor().getTools(workspaceToolsEnabled: true, githubToolsEnabled: true).map(\.name)
        #expect(!tools.contains { $0.localizedCaseInsensitiveContains("profile") && !$0.hasPrefix("apply") && $0.localizedCaseInsensitiveContains("edit") })
    }
}
