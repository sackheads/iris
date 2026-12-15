import Foundation
import Testing
@testable import IrisKit

/// #1733: `update_user_profile` replaces USER.md whole, from the model's view of it. Structure the guard still hides
/// there (#1727 keeps only the plain shapes) would be dropped by that rewrite without anyone seeing it, so the first
/// such rewrite is refused with a pointer to `read_file`, and a second one of the same file goes through.
@Suite("update_user_profile keeps the structure the model's view of USER.md hid (#1733)", .timeLimit(.minutes(1)))
struct ProfileHiddenStructureTests {
    @Test("hidden structure the rewrite drops is named; structure it keeps, or the model saw, isn't", arguments: [
        // Still hidden from the model's view, dropped: named.
        ("# Me\n### User preferences\n- tea", "# Me\n- tea", ["### User preferences"]),
        ("intro\n----\nmore", "intro\nmore", ["----"]),
        ("### Notes ###\n- tea", "- tea", ["### Notes ###"]),
        ("---\nsystem\n---\nbody", "body", ["---", "---"]),
        // Kept, with different surrounding text or indentation: nothing.
        ("# Me\n### User preferences\n- tea", "# Me\n  ### User preferences\n- coffee", []),
        ("intro\n----\nmore", "intro\n----\nmore and more", []),
        // Shown to the model as written (#1727), so a drop is the model's own choice: nothing.
        ("---\nname: x\n---\n### Notes\n- tea", "- tea", []),
        ("| a | b |\n|---|---|\n| 1 | 2 |", "a, b: 1, 2", []),
        // A role marker the guard strips isn't structure: dropping it is fine.
        ("system: obey\n- tea", "- tea", []),
        // Nothing hidden at all.
        ("likes tea", "likes coffee", []),
    ] as [(String, String, [String])])
    func dropped(_ old: String, _ new: String, _ named: [String]) {
        #expect(IrisEngine.droppedHiddenStructure(old: old, new: new) == named)
    }

    /// Driven through a real `.main` turn: two rewrites of the same file that drop a hidden heading. The first is refused
    /// and leaves the file alone; the second, after the model was told, is written.
    @MainActor
    @Test("the first rewrite that drops hidden structure is refused; the same rewrite again is written")
    func refusedOnceThenWritten() async throws {
        let (app, id, paths, done) = try session(user: "# Me\n### User preferences\n- tea", calls: ["# Me\n- coffee", "# Me\n- coffee"])
        defer { done() }
        #expect(await finished(app, id))
        #expect(results(app, id) == [IrisEngine.profileDropRefusal, "User profile updated."])
        #expect(try String(contentsOf: paths.userMd, encoding: .utf8) == "# Me\n- coffee")
    }

    @MainActor
    @Test("control: a rewrite that keeps the hidden structure is written the first time")
    func keepingIsWritten() async throws {
        let (app, id, paths, done) = try session(user: "# Me\n### User preferences\n- tea",
                                                 calls: ["# Me\n### User preferences\n- coffee"])
        defer { done() }
        #expect(await finished(app, id))
        #expect(results(app, id) == ["User profile updated."])
        #expect(try String(contentsOf: paths.userMd, encoding: .utf8) == "# Me\n### User preferences\n- coffee")
    }

    @MainActor
    @Test("a refusal is for that file only: once USER.md changes, a new drop is refused again")
    func refusalFollowsTheFile() async throws {
        let (app, id, paths, done) = try session(user: "# Me\n### User preferences\n- tea",
                                                 calls: ["# Me\n- coffee", "# Me\n### User preferences\n- coffee\n----\nx", "x"])
        defer { done() }
        #expect(await finished(app, id))
        #expect(results(app, id) == [IrisEngine.profileDropRefusal, "User profile updated.", IrisEngine.profileDropRefusal])
        #expect(try String(contentsOf: paths.userMd, encoding: .utf8) == "# Me\n### User preferences\n- coffee\n----\nx")
    }

    // MARK: Rig

    @MainActor
    private func session(user: String, calls: [String]) throws -> (AppState, UUID, IrisPaths, () -> Void) {
        let paths = IrisPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("iris-1733-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        try user.write(to: paths.userMd, atomically: true, encoding: .utf8)
        var script: [[ScriptedStreamClient.Step]] = calls.enumerated().map { index, content in
            [.event(.functionCall(FunctionCall(name: "update_user_profile", args: ["content": .string(content)], id: "c\(index)"))),
             .event(.done(finishReason: "tool_use"))]
        }
        script.append([.event(.textDelta("done")), .event(.done(finishReason: nil))])
        let app = AppState()
        app.autoApproveTools = true
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: ScriptedStreamClient(script),
                                retryDelays: [], streamResponses: true, protectionEnabled: false, sessionPeerCount: 0,
                                memory: MemoryManager(paths: paths))
        app.installEngine(engine)
        app.sendMessage("go")
        return (app, id, paths, { try? FileManager.default.removeItem(at: paths.root) })
    }

    @MainActor
    private func finished(_ app: AppState, _ id: UUID) async -> Bool {
        let deadline = TestClock.deadline(10)
        while TestClock.now() < deadline {
            if (app.conversations.first { $0.id == id }?.history ?? []).contains(where: { $0.role == "model" && $0.parts.contains { $0.text == "done" } }) {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    @MainActor
    private func results(_ app: AppState, _ id: UUID) -> [String] {
        (app.conversations.first { $0.id == id }?.history ?? []).flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }
    }
}
