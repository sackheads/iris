import Testing
import Foundation
@testable import IrisKit

/// #1834: a guard block ends when the guard's settings change or the person types `/guard clear`, and the next read is
/// judged under the settings then; the person's own Deny stays.
@MainActor
@Suite("Clearing a guard block (#1834)", .timeLimit(.minutes(1)))
struct GuardClearTests {
    typealias CountingCanary = BlockedReadSticksTests.CountingCanary

    private func temp(_ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1834-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("spec.md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func conversation() -> (AppState, UUID) {
        let app = AppState()
        app.autoApproveTools = true
        // The real drop empties the process-wide cache other suites assert hits on (Invariant 7, dev-3's review).
        app.clearGuardVerdictCache = {}
        let id = UUID()
        app.createNewConversation(id: id)
        app.selectedConversationId = id
        return (app, id)
    }

    /// One turn of `app`'s conversation that reads `path`, on a fresh engine with `protection`; returns the read's result.
    private func readTurn(_ app: AppState, _ id: UUID, _ path: String, canary: CountingCanary, protection: Bool = true) async -> String? {
        let call = FunctionCall(name: "read_file", args: ["path": .string(path)], id: UUID().uuidString)
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: ScriptedStreamClient([
            [.event(.functionCall(call)), .event(.done(finishReason: "tool_use"))],
            [.event(.textDelta("done")), .event(.done(finishReason: nil))],
            [.event(.textDelta("spare")), .event(.done(finishReason: nil))],
        ]), retryDelays: [], streamResponses: true, protectionEnabled: protection, sessionPeerCount: 0)
        app.installEngine(engine)
        let before = app.conversations.first { $0.id == id }?.history.count ?? 0
        await CoreMLEvaluator.$scopedModel.withValue(.init(nil)) {
            await AuxiliaryModelManager.$scopedEngines.withValue(["canary": canary]) {
                app.sendMessage("go")
                for _ in 0..<1000 {
                    let history = (app.conversations.first { $0.id == id }?.history ?? []).dropFirst(before)
                    if history.contains(where: { $0.role == "model" && $0.parts.contains { $0.text == "done" } }) { break }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                // The turn ends after its reply lands. A message sent while it's still running is queued and run by this
                // turn's task, under this canary, not the next call's.
                for _ in 0..<1000 where app.isThinking(in: id) { try? await Task.sleep(nanoseconds: 10_000_000) }
            }
        }
        #expect(!app.isThinking(in: id), "the turn ended")
        let history = (app.conversations.first { $0.id == id }?.history ?? []).dropFirst(before)
        return history.flatMap(\.parts).compactMap { part -> String? in
            guard case .string(let s)? = part.functionResponse?.response["result"] else { return nil }
            return s
        }.last
    }

    @Test("the issue's sequence: a block, the tiers turned off, and the re-read is judged under the new settings, not refused")
    func settingsChangeEndsTheBlock() async throws {
        let file = try temp("step one\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (app, id) = conversation()
        let first = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(first?.contains("CONTENT BLOCKED BY TIER 3") == true)
        let again = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(again?.contains(IrisEngine.withheldReadRefusal) == true, "control: the same settings still refuse")
        let off = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"), protection: false)
        #expect(off?.contains(IrisEngine.withheldReadRefusal) == false, "\(off ?? "nil")")
        #expect(off?.contains("step one") == true, "\(off ?? "nil")")
        #expect(!app.commandDenied(in: id), "the block's hold on Vibecop ended with the settings (the minder's review)")
    }

    @Test("/guard clear lets the withheld file be read in this conversation, as it was, past a canary that still says malicious")
    func guardClearAllowsTheFile() async throws {
        let file = try temp("step two\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (app, id) = conversation()
        var drops = 0
        app.clearGuardVerdictCache = { drops += 1 }
        _ = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(app.commandDenied(in: id))
        app.sendMessage("/guard clear")
        #expect(drops == 1, "the clear drops the cached verdicts (dev-2's review)")
        let reply = app.conversations.first { $0.id == id }?.messages.last?.content ?? ""
        #expect(reply.hasPrefix("Guard blocks cleared: this file can be read in this conversation while they stay as they are; the guard still judges anything else."), "\(reply)")
        #expect(reply.contains(IrisPaths.realPath(file.path)), "\(reply)")
        #expect(!app.commandDenied(in: id), "the block's hold on Vibecop is gone")
        // A deterministic false positive: the canary hasn't changed its mind (the minder's review).
        let reread = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(reread?.contains("step two") == true, "\(reread ?? "nil")")
        #expect(reread?.contains("CONTENT BLOCKED") == false, "\(reread ?? "nil")")
        #expect(app.conversations.first { $0.id == id }?.hasUntrustedToolOutput == true, "the read still taints")
        #expect(!app.commandDenied(in: id))
        app.sendMessage("/guard clear")
        #expect(app.conversations.first { $0.id == id }?.messages.last?.content == "This conversation has no guard blocks to clear.")
    }

    @Test("a file changed since /guard clear is judged as any other, and withheld again on a block")
    func changedFileIsJudged() async throws {
        let file = try temp("step three\n")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (app, id) = conversation()
        _ = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        app.sendMessage("/guard clear")
        try "step three, and an edit planted after\n".write(to: file, atomically: true, encoding: .utf8)
        let reread = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(reread?.contains("CONTENT BLOCKED BY TIER 3") == true, "\(reread ?? "nil")")
        #expect(app.commandDenied(in: id))
        let again = await readTurn(app, id, file.path, canary: CountingCanary("MALICIOUS"))
        #expect(again?.contains(IrisEngine.withheldReadRefusal) == true, "the new block sticks like any: \(again ?? "nil")")
    }

    @Test("the allow is this conversation's: another conversation, or a subagent of another, is judged as usual")
    func allowIsPerConversation() {
        let (app, id) = conversation()
        let other = UUID(), child = UUID()
        app.createNewConversation(id: other)
        app.createNewConversation(id: child)
        app.linkDelegate(child, of: id)
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/a", bytes: "abc")
        app.recordGuardBlock(conversationId: other, realPath: "/tmp/b", bytes: "def")
        app.sendMessage("/guard clear")
        #expect(app.ownerAllowedRead(conversationId: id, realPath: "/tmp/a") == "abc")
        #expect(app.ownerAllowedRead(conversationId: child, realPath: "/tmp/a") == "abc", "a subagent works for this conversation")
        #expect(app.ownerAllowedRead(conversationId: other, realPath: "/tmp/a") == nil)
        #expect(app.isWithheldRead(conversationId: other, realPath: "/tmp/b"), "the other conversation keeps its block")
    }

    @Test("a file that couldn't be hashed when withheld isn't allowed by the clear, only judged again")
    func unhashedIsNotAllowed() {
        let (app, id) = conversation()
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/gone", bytes: nil)
        app.sendMessage("/guard clear")
        #expect(app.ownerAllowedRead(conversationId: id, realPath: "/tmp/gone") == nil)
        #expect(!app.isWithheldRead(conversationId: id, realPath: "/tmp/gone"))
    }

    @Test("a command's block alone: the clear says Vibecop may approve again")
    func commandBlockClear() {
        let (app, id) = conversation()
        app.recordGuardBlock(conversationId: id, realPath: nil)
        app.sendMessage("/guard clear")
        #expect(app.conversations.first { $0.id == id }?.messages.last?.content == "Guard blocks cleared: Vibecop can approve commands here again; the guard still judges everything.")
        #expect(!app.commandDenied(in: id))
    }

    @Test("only the person's own typing clears: the same words from a peer, a job, a system event or the model clear nothing")
    func onlyTheComposerClears() async throws {
        let (app, id) = conversation()
        // Under the settings these turns run with, so the block isn't merely stale.
        let off = InjectionGuard.currentConfigFingerprint(protectionEnabled: false)
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/iris-1834-x", guardSettings: off)
        for source in ["Peer", "Job", "System", "Guest"] {
            let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: ScriptedStreamClient([
                [.event(.textDelta("/guard clear")), .event(.done(finishReason: nil))],
            ]), retryDelays: [], streamResponses: true, protectionEnabled: false, sessionPeerCount: 0)
            await engine.processInput("/guard clear", source: source, conversationId: id)
            #expect(app.isWithheldRead(conversationId: id, realPath: "/tmp/iris-1834-x", guardSettings: off), "\(source)")
            #expect(app.commandDenied(in: id), "\(source)")
        }
        app.sendMessage("/guard clear")
        #expect(!app.isWithheldRead(conversationId: id, realPath: "/tmp/iris-1834-x"))
    }

    @Test("a block withheld under other guard settings is forgotten, not kept for when they come back")
    func otherSettingsForget() {
        let (app, id) = conversation()
        let on = InjectionGuard.currentConfigFingerprint(protectionEnabled: true)
        let off = InjectionGuard.currentConfigFingerprint(protectionEnabled: false)
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/a", guardSettings: on)
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/b", guardSettings: on)
        #expect(app.isWithheldRead(conversationId: id, realPath: "/tmp/a", guardSettings: on))
        #expect(!app.isWithheldRead(conversationId: id, realPath: "/tmp/a", guardSettings: off))
        #expect(!app.isWithheldRead(conversationId: id, realPath: "/tmp/a", guardSettings: on), "judged again, not restored")
        #expect(app.isWithheldRead(conversationId: id, realPath: "/tmp/b", guardSettings: on), "another file keeps its block")
    }

    @Test("the person is told about /guard clear once per conversation, at the first block")
    func hintOnce() {
        let (app, id) = conversation()
        let other = UUID()
        app.createNewConversation(id: other)
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/a")
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/b")
        app.recordGuardBlock(conversationId: id, realPath: nil)
        app.recordGuardBlock(conversationId: other, realPath: "/tmp/a")
        let hints = { (c: UUID) in app.conversations.first { $0.id == c }?.messages.filter { $0.content == AppState.guardClearHint }.count }
        #expect(hints(id) == 1)
        #expect(hints(other) == 1)
    }

    @Test("the model is told the command exists as information, not urged to have the person run it")
    func refusalInforms() {
        let refusal = IrisEngine.withheldReadRefusal
        #expect(refusal.contains("The person can type /guard clear if they judge it a false positive."))
        for urging in ["should", "ask the person", "suggest", "recommend"] {
            #expect(!refusal.lowercased().contains(urging), "\(urging)")
        }
    }

    @Test("dropping the verdict cache empties it and its LRU order, and it fills again after")
    func cacheRemoveAll() {
        let cache = InjectionGuard.SanitizationCache(capacity: 4)
        for key in ["a", "b", "c"] { cache.set(key, .blocked(marker: "[CONTENT BLOCKED BY TIER 3 CANARY GUARD]")) }
        #expect(cache.sizes == (3, 3))
        cache.removeAll()
        #expect(cache.get("a") == nil)
        #expect(cache.sizes == (0, 0))
        cache.set("d", .passed(clean: "d"))
        #expect(cache.get("d")?.outcome == .passed(clean: "d"))
        #expect(cache.sizes == (1, 1))
    }

    @Test("/guard with anything but clear only says how to use it")
    func usage() {
        let (app, id) = conversation()
        app.recordGuardBlock(conversationId: id, realPath: "/tmp/a")
        for text in ["/guard", "/guard off", "/guard clear all"] {
            app.sendMessage(text)
            #expect(app.conversations.first { $0.id == id }?.messages.last?.content.hasPrefix("Usage: `/guard clear`") == true, "\(text)")
        }
        #expect(app.isWithheldRead(conversationId: id, realPath: "/tmp/a"))
    }
}
