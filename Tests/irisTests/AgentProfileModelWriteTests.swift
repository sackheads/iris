import Testing
import Foundation
@testable import IrisKit

/// #1429 slice 5 (P2, with the planner's conditions): Settings' picker writes only a profile's `model:` line, atomically,
/// refuses a file changed on disk since it was read, and is reachable from nothing but `AgentProfileModelsSection`.
@Suite("Settings writes only a profile's model: line (#1429 slice 5)", .timeLimit(.minutes(1)))
struct AgentProfileModelWriteTests {
    static let deepseek = ModelRef(providerId: "deepseek", model: "deepseek-v4-pro")
    static let profile = "---\nrole: reviewer\nmodel: anthropic/claude-sonnet-5-5\ntools: [read_file]\nvibecop: |\n  may run swift test\n---\nReview it.\n"

    private func rewrite(_ text: String, _ ref: ModelRef?) throws -> String {
        try AgentProfileStore.rewritingModelLine(text, to: ref).get()
    }

    /// The byte diff: the output's lines are the input's with exactly the `model:` line changed, added or removed.
    private func onlyModelLineDiffers(_ a: String, _ b: String) -> Bool {
        let x = a.components(separatedBy: "\n").filter { !$0.hasPrefix("model:") }
        let y = b.components(separatedBy: "\n").filter { !$0.hasPrefix("model:") }
        return x == y
    }

    @Test("replacing, adding and removing touch only the model: line")
    func onlyTheModelLine() throws {
        let replaced = try rewrite(Self.profile, Self.deepseek)
        #expect(replaced == Self.profile.replacingOccurrences(of: "model: anthropic/claude-sonnet-5-5", with: "model: deepseek/deepseek-v4-pro"))

        let removed = try rewrite(Self.profile, nil)
        #expect(removed == Self.profile.replacingOccurrences(of: "model: anthropic/claude-sonnet-5-5\n", with: ""))

        let added = try rewrite(removed, Self.deepseek)
        #expect(added == "---\nrole: reviewer\ntools: [read_file]\nvibecop: |\n  may run swift test\nmodel: deepseek/deepseek-v4-pro\n---\nReview it.\n")
        #expect(onlyModelLineDiffers(Self.profile, added) && onlyModelLineDiffers(removed, added))
        #expect(try rewrite(removed, nil) == removed, "Default on a file with no model: changes nothing")
    }

    @Test("CRLF line endings are kept, the new line's included")
    func crlfKept() throws {
        let crlf = Self.profile.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try rewrite(crlf, Self.deepseek) == crlf.replacingOccurrences(of: "anthropic/claude-sonnet-5-5", with: "deepseek/deepseek-v4-pro"))
        let noModel = crlf.replacingOccurrences(of: "model: anthropic/claude-sonnet-5-5\r\n", with: "")
        #expect(try rewrite(noModel, Self.deepseek).contains("model: deepseek/deepseek-v4-pro\r\n---\r\n"))
    }

    @Test("a file the parser reads differently from one plain model: line is refused, not guessed at")
    func ambiguousFilesRefused() {
        let cases = [
            "Review it.\n",                                                                  // no frontmatter
            "---\nmodel: a/b\nmodel: c/d\n---\nReview it.\n",                                  // two model: keys
            "---\nmodel: a/b\n  c/d\n---\nReview it.\n",                                       // a value over two lines
        ]
        for text in cases {
            guard case .failure(.notWritable) = AgentProfileStore.rewritingModelLine(text, to: Self.deepseek) else {
                Issue.record("expected a refusal for \(text.debugDescription)"); continue
            }
        }
        // An indented `model:` inside another key's block is that block's text, not the key: left alone, one added.
        let nested = "---\nvibecop: |\n  model: x/y is fine\n---\nReview it.\n"
        #expect((try? rewrite(nested, Self.deepseek)) == "---\nvibecop: |\n  model: x/y is fine\nmodel: deepseek/deepseek-v4-pro\n---\nReview it.\n")
    }

    private func store() throws -> (AgentProfileStore, URL, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1429s5-\(UUID().uuidString)")
        let store = AgentProfileStore(paths: IrisPaths(root: root))
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let url = store.directory.appendingPathComponent("reviewer.md")
        try Data(Self.profile.utf8).write(to: url)
        return (store, url, { try? FileManager.default.removeItem(at: root) })
    }

    @Test("the write lands, reads back as the profile with the picked model, and keeps the other keys")
    func writeLands() throws {
        let (store, url, done) = try store(); defer { done() }
        guard case .loaded(let before) = store.load("reviewer") else { Issue.record("precondition: it loads"); return }
        try store.writeProfileModel(Self.deepseek, forProfile: "reviewer", expectingHash: before.contentHash).get()
        guard case .loaded(let after) = store.load("reviewer") else { Issue.record("it still loads"); return }
        #expect(after.model == Self.deepseek)
        #expect(after.vibecop == before.vibecop && after.tools == before.tools && after.prompt == before.prompt)
        #expect(onlyModelLineDiffers(Self.profile, try String(contentsOf: url, encoding: .utf8)))
    }

    /// The write's last check, which a correct rewriter never trips (dev-1's #1486 review): pinned on its own.
    @Test("the read-back accepts only the model changed: a different tools:, vibecop: or model fails closed")
    func readBackFailsClosed() throws {
        let parse = { (t: String) in try AgentProfileStore.parse(name: "reviewer", data: Data(t.utf8)).get() }
        let before = try parse(Self.profile)
        let swapped = try parse(try rewrite(Self.profile, Self.deepseek))
        #expect(AgentProfileStore.readsBackAsOnlyModelChanged(before: before, after: swapped, ref: Self.deepseek))
        let tools = try parse(try rewrite(Self.profile, Self.deepseek).replacingOccurrences(of: "[read_file]", with: "[read_file, run_command]"))
        #expect(!AgentProfileStore.readsBackAsOnlyModelChanged(before: before, after: tools, ref: Self.deepseek))
        let vibecop = try parse(try rewrite(Self.profile, Self.deepseek).replacingOccurrences(of: "may run swift test", with: "may run anything"))
        #expect(!AgentProfileStore.readsBackAsOnlyModelChanged(before: before, after: vibecop, ref: Self.deepseek))
        #expect(!AgentProfileStore.readsBackAsOnlyModelChanged(before: before, after: swapped, ref: nil), "a model other than the one picked")
    }

    @Test("a file changed on disk since Settings read it is refused, and left as it is")
    func changedOnDiskRefused() throws {
        let (store, url, done) = try store(); defer { done() }
        guard case .loaded(let read) = store.load("reviewer") else { Issue.record("precondition: it loads"); return }
        let edited = Self.profile.replacingOccurrences(of: "Review it.", with: "Review it carefully.")
        try Data(edited.utf8).write(to: url)
        guard case .failure(.changedOnDisk) = store.writeProfileModel(Self.deepseek, forProfile: "reviewer", expectingHash: read.contentHash) else {
            Issue.record("a changed file must be refused"); return
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == edited, "the person's edit stands")
    }

    /// No tool or agent path reaches the write: its only caller in the sources is the Settings section, which no tool
    /// declaration names. A tripwire, not a proof (dev-1's #1486 review): it reads the call's spelling from the sources,
    /// as `InboxRoutingTests` pins its sites, so a new caller fails here and has to be looked at.
    @Test("only AgentProfileModelsSection calls the write")
    func onlySettingsCallsTheWrite() async throws {
        let dir = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        var callers: [String] = []
        for file in files {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            let calls = text.components(separatedBy: "writeProfileModel(").count - 1
            let defines = text.components(separatedBy: "func writeProfileModel(").count - 1
            if calls > defines { callers.append(file) }
        }
        #expect(callers == ["AgentProfileModelsSection.swift"])
        // And nothing a model is offered is spelled after it.
        let tools = await ToolExecutor().getTools(workspaceToolsEnabled: true, githubToolsEnabled: true).map(\.name)
        #expect(!tools.contains { $0.localizedCaseInsensitiveContains("profile") && $0.localizedCaseInsensitiveContains("model") })
    }
}

/// #1429 slice 5 (P3): what Settings and the menus say about a profile's model.
@Suite("A profile's model status (#1429 slice 5)", .timeLimit(.minutes(1)))
struct ProfileModelStatusTests {
    private func profile(_ frontmatter: String) throws -> AgentProfile {
        try AgentProfileStore.parse(name: "p", data: Data("---\n\(frontmatter)\n---\nWork.\n".utf8)).get()
    }

    private func config() -> (ConfigManager, () -> Void) {
        let suite = "iris-1429s5st-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let config = ConfigManager(store: store, guardedSecrets: KeychainManager(serviceSuffix: ".test-\(UUID().uuidString)", inMemory: true))
        config.primaryProvider = LLMProvider.gemini.rawValue
        return (config, {
            store.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
        })
    }

    @Test("no model: is the default; a bad one is unreadable; an unknown provider is unavailable and tagged in the menus")
    func statuses() throws {
        let (config, done) = config(); defer { done() }
        #expect(config.profileModelStatus(try profile("tier: hard")) == .byDefault)
        guard case .unreadable = config.profileModelStatus(try profile("model: sonnet")) else { Issue.record("model: sonnet doesn't read"); return }
        let gone = config.profileModelStatus(try profile("model: nowhere/some-model"))
        #expect(gone.isUnavailable)
        #expect(gone.caption?.hasPrefix("unavailable: ") == true)
        #expect(gone.menuSuffix == " (model unavailable)")
        #expect(ProfileModelStatus.byDefault.menuSuffix.isEmpty && ProfileModelStatus.usable(estimatedNote: nil).menuSuffix.isEmpty)
    }

    @Test("a usable endpoint with no rate says its cost is estimated")
    func unpricedEndpointIsEstimated() throws {
        let (config, done) = config(); defer { done() }
        try config.saveSubagentEndpoint(ProviderEndpoint(id: "local-proxy", name: "Proxy", baseURL: "http://localhost:4000/v1",
                                                         models: ["mystery-1"], needsKey: false, priceFamily: "openai"), key: "")
        let status = config.profileModelStatus(try profile("model: local-proxy/mystery-1"))
        guard case .usable(let note?) = status else { Issue.record("expected usable and estimated, got \(status)"); return }
        #expect(status.caption == "estimated cost: \(note)")
    }
}
