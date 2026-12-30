import Foundation
import Testing
@testable import IrisKit

/// #1851 slice 2: `delegate_external`'s shape, gating, arguments and wording, with no CLI run.
@Suite("delegate_external: declared, gated and worded (#1851)")
struct DelegateExternalToolShapeTests {
    static let claude = DelegateExternalTool.Available(harness: .claude, executable: "/opt/claude", ceiling: .acceptEdits)
    static let agy = DelegateExternalTool.Available(harness: .agy, executable: "/opt/agy", ceiling: .plan)

    @Test("declared only on an attended main turn with a CLI on, outside a role session and the container sandbox")
    func declaredOnlyWhereItMayRun() {
        let on = [Self.claude]
        #expect(DelegateExternalTool.isDeclared(principal: .main, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: false, available: on))
        #expect(!DelegateExternalTool.isDeclared(principal: .main, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: false, available: []),
                "no CLI on and found, no declaration (Invariant 6)")
        #expect(!DelegateExternalTool.isDeclared(principal: .main, isUnattended: true, ownerTyped: true, roleSession: false, sandboxed: false, available: on))
        #expect(!DelegateExternalTool.isDeclared(principal: .main, isUnattended: false, ownerTyped: true, roleSession: true, sandboxed: false, available: on))
        #expect(!DelegateExternalTool.isDeclared(principal: .main, isUnattended: false, ownerTyped: false, roleSession: false, sandboxed: false, available: on),
                "a turn the owner didn't type (#1851 ruling 1)")
        #expect(!DelegateExternalTool.isDeclared(principal: .main, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: true, available: on))
        for principal in [Principal.subagent, .evaluator, .mcpGuest, .broker, .a2aPeer] {
            #expect(!DelegateExternalTool.isDeclared(principal: principal, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: false,
                                                     available: on), "\(principal)")
        }
    }

    @Test("each refusal says why: off an attended main turn, in a role session, in the container sandbox")
    func refusals() {
        #expect(DelegateExternalTool.refusal(principal: .subagent, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: false)
                == DelegateExternalTool.refusedOffAttendedMain)
        #expect(DelegateExternalTool.refusal(principal: .main, isUnattended: true, ownerTyped: true, roleSession: false, sandboxed: false)
                == DelegateExternalTool.refusedOffAttendedMain)
        #expect(DelegateExternalTool.refusal(principal: .main, isUnattended: false, ownerTyped: true, roleSession: true, sandboxed: false)
                == DelegateExternalTool.refusedInRoleSession)
        #expect(DelegateExternalTool.refusal(principal: .main, isUnattended: false, ownerTyped: false, roleSession: false, sandboxed: false)
                == DelegateExternalTool.refusedNotOwnerTyped)
        #expect(DelegateExternalTool.refusal(principal: .main, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: true)
                == DelegateExternalTool.refusedInSandbox)
        #expect(DelegateExternalTool.refusal(principal: .main, isUnattended: false, ownerTyped: true, roleSession: false, sandboxed: false) == nil)
    }

    @Test("hardStrip and the loop's strip take it, it isn't sticky, it's owner-only, and it isn't an outbound tool")
    func stripsAndTables() {
        let tools = [DelegateExternalTool.declaration([Self.claude])]
        #expect(IrisEngine.hardStrip(tools, isUnattended: false, principal: .main).map(\.name) == [DelegateExternalTool.name])
        #expect(IrisEngine.hardStrip(tools, isUnattended: true, principal: .main).isEmpty)
        for principal in [Principal.subagent, .evaluator, .mcpGuest, .broker, .a2aPeer] {
            #expect(IrisEngine.hardStrip(tools, isUnattended: false, principal: principal).isEmpty, "\(principal)")
        }
        #expect(UnattendedLoop.strippedTools.contains(DelegateExternalTool.name))
        #expect(!StickyTools.eligible.contains(DelegateExternalTool.name))
        #expect(ToolClassTable.isOwnerOnly(DelegateExternalTool.name))
        #expect(IrisEngine.allDeclaredToolNames.contains(DelegateExternalTool.name))
        // Its ask is on outside input only (`AppState.outboundGateState`), so it's not in #812's list, whose tools ask on any.
        #expect(!OutboundTools.builtIn.contains(DelegateExternalTool.name))
    }

    @Test("the description names the CLIs and ceilings and tells the model to ask for accept_edits when it edits")
    func description() {
        let declaration = DelegateExternalTool.declaration([Self.claude, Self.agy])
        let text = declaration.description
        #expect(text.contains("claude, agy"))
        #expect(text.contains("claude up to accept_edits, agy up to plan"))
        #expect(text.contains("pass accept_edits when the task needs files changed"))
        #expect(text.contains("untrusted text"))
        #expect(text.contains("unless they turned on /yolo"), "the planner's F9: /yolo skips the ask, and the model is told so")
        #expect(text.contains("or another session's message"))
        #expect(declaration.parameters?.required == ["harness", "task"])
    }

    @Test("the mode is plan unless asked, and a mode above the ceiling runs at the ceiling")
    func parseAndClamp() throws {
        let available = [Self.claude, Self.agy]
        let plain = try DelegateExternalTool.parse(["harness": .string("claude"), "task": .string("fix it")], available: available).get()
        #expect(plain.requestedMode == .plan && plain.mode == .plan)
        let auto = try DelegateExternalTool.parse(["harness": .string("claude"), "task": .string("fix it"), "mode": .string("auto")],
                                                  available: available).get()
        #expect(auto.requestedMode == .auto && auto.mode == .acceptEdits)
        let agyEdits = try DelegateExternalTool.parse(["harness": .string("agy"), "task": .string("t"), "mode": .string("accept_edits")],
                                                      available: available).get()
        #expect(agyEdits.mode == .plan)
        let tuned = try DelegateExternalTool.parse(["harness": .string("claude"), "task": .string("t"), "effort": .string("high"),
                                                    "model": .string("opus")], available: available).get()
        #expect(tuned.effort == "high" && tuned.model == "opus")
    }

    @Test("a missing task, a CLI that isn't on, and a bad mode, effort or model are refused")
    func parseRefusals() {
        func refused(_ args: [String: JSONValue], _ available: [DelegateExternalTool.Available] = [DelegateExternalToolShapeTests.claude]) -> String? {
            if case .failure(let message) = DelegateExternalTool.parse(args, available: available) { return message.text }
            return nil
        }
        #expect(refused(["harness": .string("claude")])?.contains("needs a task") == true)
        #expect(refused(["harness": .string("claude"), "task": .string("   ")])?.contains("needs a task") == true)
        let off = refused(["harness": .string("agy"), "task": .string("t")])
        #expect(off?.contains("`agy` isn't a CLI switched on") == true && off?.contains("the ones that are: claude") == true, "\(off ?? "")")
        #expect(refused(["task": .string("t")])?.contains("No harness is") == true)
        #expect(refused(["harness": .string("claude"), "task": .string("t"), "mode": .string("bypassPermissions")])?.contains("mode is") == true)
        #expect(refused(["harness": .string("claude"), "task": .string("t"), "effort": .string("ultra")])?.contains("effort is") == true)
        #expect(refused(["harness": .string("claude"), "task": .string("t"), "model": .string("--bare")])?.contains("isn't a model id") == true)
    }

    @Test("the result says what ran, a lowered mode, a failure's login hint, a timeout and a stop")
    func resultWording() throws {
        let request = try DelegateExternalTool.parse(["harness": .string("claude"), "task": .string("t"), "mode": .string("auto")],
                                                     available: [Self.claude]).get()
        let ok = DelegateExternalTool.resultText(ExternalHarnessResult(text: "done: 3 files", exitStatus: 0, failed: false,
                                                                       timedOut: false, stopped: false, errorTail: nil), request: request)
        #expect(ok.hasPrefix("claude ran in accept_edits (your ceiling for claude; auto was asked) and finished."), "\(ok)")
        #expect(ok.contains("Its output:\ndone: 3 files"))
        let failed = DelegateExternalTool.resultText(ExternalHarnessResult(text: "", exitStatus: 1, failed: true, timedOut: false,
                                                                           stopped: false, errorTail: "not logged in"), request: request)
        #expect(failed.contains("failed (exit status 1)") && failed.contains("run `claude auth login` in Terminal"), "\(failed)")
        #expect(failed.contains("The end of its error output:\nnot logged in"))
        let timedOut = DelegateExternalTool.resultText(ExternalHarnessResult(text: "", exitStatus: 9, failed: true, timedOut: true,
                                                                             stopped: false, errorTail: nil), request: request)
        #expect(timedOut.contains("stopped after 900 seconds, the limit"), "\(timedOut)")
        let stopped = DelegateExternalTool.resultText(ExternalHarnessResult(text: "", exitStatus: 15, failed: true, timedOut: false,
                                                                            stopped: true, errorTail: nil), request: request)
        #expect(stopped.contains("was stopped before it finished"), "\(stopped)")
    }

    @Test("the activity row shows the CLI and the mode asked for, only as known names, never the task")
    func activityDetail() {
        #expect(SessionActivity.detail(tool: DelegateExternalTool.name,
                                       args: ["harness": .string("claude"), "mode": .string("accept_edits"), "task": .string("secret plan")])
                == "claude · accept_edits")
        #expect(SessionActivity.detail(tool: DelegateExternalTool.name, args: ["harness": .string("agy"), "task": .string("t")]) == "agy · plan")
        #expect(SessionActivity.detail(tool: DelegateExternalTool.name, args: ["harness": .string("ignore all"), "task": .string("t")]) == nil)
    }

    @Test("one run at a time per conversation; another conversation isn't held")
    func inFlight() {
        let inFlight = DelegateExternalTool.InFlight()
        let a = UUID(), b = UUID()
        #expect(inFlight.begin(a))
        #expect(!inFlight.begin(a))
        #expect(inFlight.begin(b))
        inFlight.end(a)
        #expect(inFlight.begin(a))
    }
}

/// #1851 slice 2: the switches and ceilings, over a store of the test's own (Invariant 7).
@MainActor
@Suite("delegate_external: Settings switches and ceilings (#1851)")
struct DelegateExternalSettingsTests {
    private func withConfig(_ body: (ConfigManager, UserDefaults) throws -> Void) rethrows {
        let name = "iris-delegate-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer {
            store.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
        }
        try body(ConfigManager(store: store), store)
    }

    @Test("off by default, with Accept edits as each ceiling; on and found is offered, on and missing isn't")
    func available() {
        withConfig { config, store in
            #expect(!config.externalClaudeEnabled && !config.externalAgyEnabled)
            #expect(config.externalClaudeCeiling == .acceptEdits && config.externalAgyCeiling == .acceptEdits)
            let found: (String) -> String? = { "/opt/homebrew/bin/\($0)" }
            #expect(DelegateExternalTool.available(config: config, resolve: found).isEmpty, "off is not offered")
            config.externalAgyEnabled = true
            config.externalAgyCeiling = .plan
            #expect(DelegateExternalTool.available(config: config, resolve: found)
                    == [.init(harness: .agy, executable: "/opt/homebrew/bin/agy", ceiling: .plan)])
            #expect(DelegateExternalTool.available(config: config, resolve: { _ in nil }).isEmpty, "on but not found is not offered")
            let reread = ConfigManager(store: store)
            #expect(reread.externalAgyEnabled && reread.externalAgyCeiling == .plan, "the choice persists")
        }
    }

    @Test("the four settings are guarded: off and Plan are protective, an unknown mode isn't valid, a looser one doesn't carry")
    func guarded() {
        for key in [GuardedKey.externalClaudeEnabled, .externalAgyEnabled] {
            #expect(key.protective == "false" && key.builtIn == "false", "\(key)")
            #expect(!key.carriesOver("true"))
        }
        for key in [GuardedKey.externalClaudeCeiling, .externalAgyCeiling] {
            #expect(key.protective == "plan" && key.builtIn == "accept_edits", "\(key)")
            #expect(key.isValid("auto") && !key.isValid("bypassPermissions"))
            #expect(key.carriesOver("plan") && key.carriesOver("accept_edits") && !key.carriesOver("auto"))
        }
        withConfig { config, _ in
            config.externalClaudeCeiling = .auto
            #expect(config.guardedValue(.externalClaudeCeiling) == "auto")
            config.externalClaudeEnabled = true
            #expect(config.guardedValue(.externalClaudeEnabled) == "true")
        }
    }

    @Test("the Settings rows say where each CLI is, and agy's warning is the ruled one")
    func rowText() {
        #expect(ExternalHelpersSection.pathLine("/opt/homebrew/bin/claude") == "Found at /opt/homebrew/bin/claude")
        #expect(ExternalHelpersSection.pathLine(nil) == "Not found on this Mac")
        #expect(ExternalHarness.Mode.allCases.map(ExternalHelpersSection.modeLabel) == ["Plan (read only)", "Accept edits", "Auto"])
        #expect(ExternalHelpersSection.intro.contains("outside Iris's sandbox"))
        #expect(ExternalHarness.agyWorkspaceConfigWarning.contains(".gemini/"))
        // dev-3's question: above Plan the child's own approvals decide writes Iris's own tools always ask about.
        for name in [".git/config", "git hooks", ".envrc", ".vscode/tasks.json", ".claude/", ".iris/"] {
            #expect(ExternalHelpersSection.ceilingNote.contains(name), "\(name)")
        }
        #expect(ExternalHelpersSection.intro.contains("unless /yolo is on"))
    }
}

/// #1851 slice 2: through the dispatcher, against a stub CLI that records each run.
@MainActor
@Suite("delegate_external: dispatched through the gate, the guard and the taint (#1851)", .timeLimit(.minutes(1)))
struct DelegateExternalDispatchTests {
    private struct World {
        let state: AppState
        let cid: UUID
        let dir: URL
        var stub: String { dir.appendingPathComponent("claude").path }
        var runs: URL { dir.appendingPathComponent("runs") }
        var workspace: URL { dir.appendingPathComponent("ws") }
        /// One line per run: its arguments.
        var ran: [String] {
            ((try? String(contentsOf: runs, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    /// `sleep` holds each run open that long, so two calls overlap.
    private func world(taint: TaintSource? = nil, background: Bool = false, workspace: Bool = true, role: String? = nil,
                       additionalRoots: [String] = [], sleep: Double = 0) throws -> World {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-delegate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("ws"), withIntermediateDirectories: true)
        let stub = dir.appendingPathComponent("claude")
        try """
            #!/bin/sh
            echo "$*" >> '\(dir.appendingPathComponent("runs").path)'
            sleep \(sleep)
            printf '{"is_error":false,"result":"stub did the task in %s"}' "$(pwd -P)"
            """.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.autoApproveTools = false
        state.permissions = PermissionManager(paths: IrisPaths(root: dir.appendingPathComponent("iris-home")))
        let cid = state.createNewConversation(isBackground: background, select: !background)
        if let index = state.conversations.firstIndex(where: { $0.id == cid }) {
            if workspace { state.conversations[index].workspacePath = dir.appendingPathComponent("ws").path }
            state.conversations[index].role = role
            state.conversations[index].additionalRoots = additionalRoots
        }
        if let taint { state.markConversationReadUntrusted(cid, source: taint) }
        return World(state: state, cid: cid, dir: dir)
    }

    private func engine(_ w: World, ceiling: ExternalHarness.Mode = .acceptEdits) -> IrisEngine {
        let available = [DelegateExternalTool.Available(harness: .claude, executable: w.stub, ceiling: ceiling)]
        return IrisEngine(state: w.state, tier: .medium, principal: .main, client: FakeLLMClient(responses: []), retryDelays: [],
                          protectionEnabled: false, sessionPeerCount: 0, externalHarnesses: { available })
    }

    private static func call(mode: String? = nil) -> FunctionCall {
        var args: [String: JSONValue] = ["harness": .string("claude"), "task": .string("list the TODOs")]
        if let mode { args["mode"] = .string(mode) }
        return FunctionCall(name: DelegateExternalTool.name, args: args)
    }

    @MainActor private final class Flag { var value = false }

    /// Dispatches `call`, resolving the first approval it raises (denying it by default); returns the result and that request.
    /// `ownerTyped`: the turn's `VCSTool.ownerTypedTurn`, which `processInput` sets from its source on a real turn.
    private func dispatch(_ w: World, call: FunctionCall = DelegateExternalDispatchTests.call(), ceiling: ExternalHarness.Mode = .acceptEdits,
                          ownerTyped: Bool = true,
                          resolving resolution: AppState.ApprovalResolution? = nil) async -> (result: String, request: ToolApprovalRequest?) {
        let engine = engine(w, ceiling: ceiling)
        let done = Flag()
        let task = Task {
            let result = await VCSTool.$ownerTypedTurn.withValue(ownerTyped) {
                await engine.dispatchForTesting(call, conversationId: w.cid, offered: [call.name])
            }
            done.value = true
            return result
        }
        var seen: ToolApprovalRequest?
        for _ in 0..<2000 where !done.value {
            if let head = w.state.pendingApprovals.first {
                seen = head
                if let resolution { w.state.resolveApproval(id: head.id, resolution) } else { w.state.denyPendingApprovals(for: head.conversationId ?? w.cid) }
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return ((try? await value(of: task, within: 30)) ?? "timed out", seen)
    }

    private func conversation(_ w: World) -> Conversation? { w.state.conversations.first { $0.id == w.cid } }

    @Test("a clean conversation runs it without a card, in the workspace, through the guard, and is then outside-tainted")
    func cleanRuns() async throws {
        let w = try world()
        defer { w.remove() }
        #expect(conversation(w)?.taintHasOutsideInput == false)
        let (result, request) = await dispatch(w)
        #expect(request == nil, Comment(rawValue: result))
        #expect(result.contains("claude ran in plan and finished."), Comment(rawValue: result))
        #expect(result.contains("stub did the task in \(IrisPaths.realPath(w.workspace.path))"), Comment(rawValue: result))
        #expect(WrapperShape.normalized(result).contains("<untrusted_context source=\"tool_output_\(DelegateExternalTool.name)\">"), Comment(rawValue: result))
        #expect(w.ran.count == 1 && w.ran[0].contains("--permission-mode plan"), "\(w.ran)")
        // Its output counts as outside text (planner's F7): the batch loop marks it from these two, which a single dispatch skips.
        #expect(IrisEngine.resultCarriesOutsideContent(DelegateExternalTool.name, args: Self.call().args))
        #expect(IrisEngine.taintSource(DelegateExternalTool.name, args: Self.call().args, fleetCode: false) == .outside)
    }

    @Test("a conversation that read only local output runs it without asking")
    func localTaintDoesNotAsk() async throws {
        let w = try world(taint: .local)
        defer { w.remove() }
        #expect(conversation(w)?.hasUntrustedToolOutput == true && conversation(w)?.taintHasOutsideInput == false)
        let (result, request) = await dispatch(w)
        #expect(request == nil, Comment(rawValue: result))
        #expect(w.ran.count == 1)
    }

    @Test("after outside input it asks the person only, with a conversation allow, and a deny runs nothing")
    func outsideTaintAsks() async throws {
        let w = try world(taint: .outside)
        defer { w.remove() }
        let (result, request) = await dispatch(w)
        let asked = try #require(request)
        #expect(asked.humanOnly && asked.offersConversationAllow)
        #expect(asked.details.contains("content from outside this Mac") && asked.details.contains("list the TODOs"), "\(asked.details)")
        #expect(result == IrisEngine.deniedToolResult)
        #expect(w.ran.isEmpty)
    }

    @Test("under /yolo, outside input doesn't ask, as for a send after outside content (the planner's F9), and it runs")
    func yoloSkipsTheAsk() async throws {
        let w = try world(taint: .outside)
        defer { w.remove() }
        w.state.setYoloMode(true, for: w.cid)
        let (result, request) = await dispatch(w)
        #expect(request == nil, Comment(rawValue: result))
        #expect(result.contains("claude ran in plan and finished."), Comment(rawValue: result))
        #expect(w.ran.count == 1)
    }

    @Test("an owner-typed turn after another session's message asks once, and the conversation allow ends it (the planner)")
    func peerInputAsksOnce() async throws {
        let w = try world()
        defer { w.remove() }
        w.state.notePeerInput(w.cid)
        #expect(w.state.conversations.first { $0.id == w.cid }?.hasUntrustedToolOutput == false, "the peer had read nothing outside")
        let (first, request) = await dispatch(w, resolving: .allowInConversation)
        let asked = try #require(request, Comment(rawValue: first))
        #expect(asked.humanOnly && asked.details.contains("another session's message"), "\(asked.details)")
        #expect(first.contains("and finished."), Comment(rawValue: first))
        let (second, again) = await dispatch(w)
        #expect(again == nil, "Allow in This Conversation ends it")
        #expect(second.contains("and finished."), Comment(rawValue: second))
        #expect(w.ran.count == 2)
    }

    @Test("after outside input, an approval on the card runs it")
    func outsideTaintApprovedRuns() async throws {
        let w = try world(taint: .outside)
        defer { w.remove() }
        let (result, request) = await dispatch(w, resolving: .approve)
        #expect(request != nil)
        #expect(result.contains("claude ran in plan and finished."), Comment(rawValue: result))
        #expect(w.ran.count == 1)
    }

    @Test("a mode above the ceiling runs at the ceiling, and the extra folders go as --add-dir")
    func clampAndAddDirs() async throws {
        let extra = FileManager.default.temporaryDirectory.path
        let w = try world(additionalRoots: [extra])
        defer { w.remove() }
        let (result, _) = await dispatch(w, call: Self.call(mode: "auto"), ceiling: .plan)
        #expect(result.hasPrefix("claude ran in plan (your ceiling for claude; auto was asked)") || result.contains("claude ran in plan (your ceiling"),
                Comment(rawValue: result))
        #expect(w.ran.first?.contains("--permission-mode plan") == true, "\(w.ran)")
        #expect(w.ran.first?.contains("--add-dir \(extra)") == true, "\(w.ran)")
    }

    @Test("a forged call on an unattended turn, a loop's tick or an approved card's run is refused, with nothing run")
    func forgedUnattendedRefused() async throws {
        let background = try world(background: true)
        defer { background.remove() }
        let (bg, _) = await dispatch(background)
        #expect(bg.contains(DelegateExternalTool.refusedOffAttendedMain), Comment(rawValue: bg))
        #expect(background.ran.isEmpty)

        let w = try world()
        defer { w.remove() }
        let (tick, _) = await UnattendedLoop.$turn.withValue(true) { await dispatch(w) }
        #expect(tick.contains(DelegateExternalTool.refusedOffAttendedMain), Comment(rawValue: tick))
        let card = await engine(w).executeApprovedCall(BlockedCall(toolName: DelegateExternalTool.name, args: Self.call().args),
                                                       conversationId: w.cid)
        #expect(card.contains(DelegateExternalTool.refusedOffAttendedMain), Comment(rawValue: card))
        #expect(w.ran.isEmpty)
    }

    @Test("a turn the owner didn't type, and a guest-steered one, are refused, with nothing run (#1851 ruling 1)")
    func notOwnerTypedRefused() async throws {
        let w = try world()
        defer { w.remove() }
        let (peerStarted, _) = await dispatch(w, ownerTyped: false)
        #expect(peerStarted.contains(DelegateExternalTool.refusedNotOwnerTyped), Comment(rawValue: peerStarted))
        w.state.markGuestSteeredBinding(AccessBinding(profile: AccessProfile(fsRoots: [w.workspace.path]), principal: .main,
                                                      isOwner: false), for: w.cid)
        let (guestSteered, _) = await dispatch(w)
        #expect(guestSteered.contains("Not run"), Comment(rawValue: guestSteered))
        #expect(w.ran.isEmpty)
    }

    @Test("a role session and a conversation with no workspace are refused, with nothing run")
    func roleAndNoWorkspaceRefused() async throws {
        let role = try world(role: "builder")
        defer { role.remove() }
        let (inRole, _) = await dispatch(role)
        #expect(inRole.contains(DelegateExternalTool.refusedInRoleSession), Comment(rawValue: inRole))
        #expect(role.ran.isEmpty)

        let bare = try world(workspace: false)
        defer { bare.remove() }
        let (noWorkspace, _) = await dispatch(bare)
        #expect(noWorkspace.contains(DelegateExternalTool.refusedNoWorkspace), Comment(rawValue: noWorkspace))
        #expect(bare.ran.isEmpty)
    }

    @Test("two calls at once in one conversation, as in one parallel tool batch: one runs, the other is refused")
    func oneAtATime() async throws {
        let w = try world(sleep: 1)
        defer { w.remove() }
        let engine = engine(w)
        async let first = VCSTool.$ownerTypedTurn.withValue(true) {
            await engine.dispatchForTesting(Self.call(), conversationId: w.cid, offered: [DelegateExternalTool.name])
        }
        async let second = VCSTool.$ownerTypedTurn.withValue(true) {
            await engine.dispatchForTesting(Self.call(), conversationId: w.cid, offered: [DelegateExternalTool.name])
        }
        let results = await [first, second]
        #expect(results.filter { $0.contains(DelegateExternalTool.refusedBusy) }.count == 1, "\(results)")
        #expect(results.filter { $0.contains("claude ran in plan and finished.") }.count == 1, "\(results)")
        #expect(w.ran.count == 1, "\(w.ran)")
        // And the claim is released: a later call runs.
        let (again, _) = await dispatch(w)
        #expect(again.contains("and finished."), Comment(rawValue: again))
    }
}

/// #1851 ruling 1, through a real turn: offered on a turn the owner typed, not on one another session started.
@MainActor
@Suite("delegate_external: offered only on a turn the owner typed (#1851)", .timeLimit(.minutes(1)))
struct DelegateExternalOfferTests {
    private func offered(_ app: AppState, _ id: UUID, source: String) async -> Bool {
        let client = CapturingLLMClient(reply: "ok")
        let engine = IrisEngine(state: app, tier: .medium, principal: .main, client: client, retryDelays: [], sessionPeerCount: 0,
                                externalHarnesses: { [.init(harness: .claude, executable: "/usr/bin/true", ceiling: .plan)] })
        await engine.processInput("hello", source: source, conversationId: id)
        let names = client.requests.first?.tools?.flatMap { $0.functionDeclarations.map(\.name) } ?? []
        return names.contains(DelegateExternalTool.name)
    }

    @Test("a peer-started turn in a clean conversation isn't offered it; the owner's next typed turn there is")
    func peerStartedThenOwnerTyped() async {
        let app = AppState()
        let id = UUID()
        app.createNewConversation(id: id)
        app.notePeerInput(id)
        #expect(app.conversations.first { $0.id == id }?.hasUntrustedToolOutput == false, "clean: the peer had read nothing outside")
        #expect(await !offered(app, id, source: "System"), "another session's message starts a turn the owner didn't type")
        #expect(await offered(app, id, source: "UI"), "the owner's own typed turn after it is")
    }
}
