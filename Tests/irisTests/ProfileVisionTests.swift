import Testing
import Foundation
@testable import IrisKit

/// #1429 slice 4 (d), the planner's Fork D: whether a turn's images are sent raw is judged at the model the turn runs on,
/// its profile's when one decides. An id `VisionRouter` doesn't recognise counts as text-only, so its images get
/// `VisionRouter`'s description, never sent to a model that can't read them. No new refusal.
@MainActor
@Suite("Images are judged at the model a turn runs on (#1429 slice 4)", .timeLimit(.minutes(1)))
struct ProfileVisionTests {
    private func app(profileModel: String?) throws -> (AppState, UUID, ConfigManager, () -> Void) {
        let suite = "iris-1429s4v-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let config = ConfigManager(store: store)
        config.primaryProvider = LLMProvider.gemini.rawValue
        config.geminiModelMedium = "gemini-4-hydrogen"   // a vision-capable tier model
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1429s4v-\(UUID().uuidString)")
        let profiles = AgentProfileStore(paths: IrisPaths(root: root))
        try FileManager.default.createDirectory(at: profiles.directory, withIntermediateDirectories: true)
        let frontmatter = profileModel.map { "model: \($0)\n" } ?? "tier: medium\n"
        try Data("---\n\(frontmatter)---\nWork.\n".utf8).write(to: profiles.directory.appendingPathComponent("p.md"))
        let app = AppState(store: try ConversationStore.inMemory(), createIfEmpty: false, emitLaunchNotices: false)
        app.agentProfiles = profiles
        let id = app.createNewConversation(isBackground: false, select: true)
        app.applyAgentProfile("p", toExisting: id)
        return (app, id, config, {
            store.removePersistentDomain(forName: suite)
            IrisDefaults.removeSuiteFile(named: suite, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: root)
        })
    }

    @Test("a DeepSeek route under a vision-capable tier model is text-only: its image is described, not sent raw")
    func deepSeekRouteIsTextOnly() throws {
        let (app, id, config, done) = try app(profileModel: "deepseek/deepseek-v4-pro"); defer { done() }
        #expect(VisionRouter.isVisionCapable(modelName: config.getModel(for: .medium)), "precondition: the tier model reads images")
        #expect(!app.runModelSupportsVision(for: id, config: config), "the turn runs on DeepSeek, which doesn't")
    }

    @Test("a vision-capable route sends images; an unknown endpoint model is text-only")
    func capableAndUnknownRoutes() throws {
        let (capable, capableId, capableConfig, doneA) = try app(profileModel: "anthropic/claude-sonnet-5-5"); defer { doneA() }
        #expect(capable.runModelSupportsVision(for: capableId, config: capableConfig))
        let (unknown, unknownId, unknownConfig, doneB) = try app(profileModel: "local-ollama/mystery-1"); defer { doneB() }
        #expect(!unknown.runModelSupportsVision(for: unknownId, config: unknownConfig), "unknown is the safe side: described")
    }

    @Test("without a profile model, the conversation's own tier decides: a /model easy chat by its easy model, not medium's")
    func tierDecidesWithoutAProfileModel() throws {
        let (app, id, config, done) = try app(profileModel: nil); defer { done() }
        #expect(app.runModelSupportsVision(for: id, config: config) == VisionRouter.isVisionCapable(modelName: config.getModel(for: .medium)))
        // dev-1's #1481 note: main judged every conversation by the medium model; a text-only easy model now counts.
        config.geminiModelEasy = "text-only-easy-1"
        let idx = try #require(app.conversations.firstIndex { $0.id == id })
        app.conversations[idx].modelTier = .easy
        #expect(VisionRouter.isVisionCapable(modelName: config.getModel(for: .medium)), "precondition: medium reads images")
        #expect(!app.runModelSupportsVision(for: id, config: config), "the chat runs on its text-only easy model")
    }

    /// `sendMessage` can't be driven to its image branch without a real attachment pipeline, so its one read is pinned by
    /// its text, as `InboxRoutingTests` pins its sites.
    @Test("sendMessage judges images by the run model, not the tier's medium model")
    func sendMessageUsesTheRunModel() throws {
        let url = PerfPaths.repoRoot().appendingPathComponent("Sources/IrisKit/AppState.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("let primarySupportsVision = runModelSupportsVision(for: convId)"))
        #expect(!source.contains("VisionRouter.isVisionCapable(modelName: primaryModel)"))
    }
}
