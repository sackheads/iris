import Testing
import Foundation
@testable import IrisKit

/// #1424: a loop the person marks `--resume` resumes by itself after a relaunch instead of coming back paused (#190),
/// its first tick staggered; one whose last turn never ended (Iris quit uncleanly mid-turn) stays paused (the planner's
/// crash-loop guard).
@MainActor
@Suite("Loops can resume by themselves after a relaunch (#1424)", .serialized, .timeLimit(.minutes(1)))
struct LoopResumeOnLaunchTests {
    private func setUp() throws -> (AppState, URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1424-\(UUID().uuidString)")
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.loopLaunchGuard = LoopLaunchGuard(paths: IrisPaths(root: root))
        return (state, root)
    }

    /// A loop as a relaunch leaves it: paused (`sanitizeLoaded`).
    private func loaded(_ state: AppState, interval: Double = 600, resume: Bool) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].loop = ConversationLoop(prompt: "check the board", intervalSeconds: interval, cap: 50, paused: true,
                                                         resumeOnLaunch: resume)
        return id
    }

    private func loop(_ state: AppState, _ id: UUID) -> ConversationLoop? { state.conversations.first { $0.id == id }?.loop }
    private func transcript(_ state: AppState, _ id: UUID) -> String {
        state.conversations.first { $0.id == id }?.messages.map(\.content).joined(separator: "\n") ?? ""
    }

    @Test("--resume and resume-on-launch parse, in either flag order, and /loop resume is still the command")
    func parses() throws {
        #expect(ConversationLoop.parse("--resume 10m check") == .start(intervalSeconds: 600, prompt: "check", resumeOnLaunch: true))
        #expect(ConversationLoop.parse("--unattended --resume 10m check")
                == .start(intervalSeconds: 600, prompt: "check", unattended: true, resumeOnLaunch: true))
        #expect(ConversationLoop.parse("--resume --unattended check the board")
                == .startSelfPaced(prompt: "check the board", unattended: true, resumeOnLaunch: true))
        #expect(ConversationLoop.parse("resume-on-launch on") == .setResumeOnLaunch(true))
        #expect(ConversationLoop.parse("Resume-on-launch OFF") == .setResumeOnLaunch(false))
        #expect(ConversationLoop.parse("resume") == .resume)
        guard case .invalid = ConversationLoop.parse("--resume") else { Issue.record("a bare flag starts nothing"); return }
        let old = #"{"id":"\#(UUID().uuidString)","prompt":"p","intervalSeconds":600,"cap":50,"ticksLeft":50,"paused":false}"#
        #expect(try JSONDecoder().decode(ConversationLoop.self, from: Data(old.utf8)).resumeOnLaunch == false)
    }

    @Test("only marked loops resume, each first tick staggered and never later than its interval")
    func resumesMarkedStaggered() throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let a = loaded(state, resume: true), b = loaded(state, resume: true), c = loaded(state, interval: 60, resume: true)
        let plain = loaded(state, resume: false)
        let before = SuspendingClock().now
        #expect(state.resumeLoopsAfterLaunch(unfinished: []) == 3)
        #expect(loop(state, plain)?.paused == true, "#190's default stands for an unmarked loop")
        for id in [a, b, c] { #expect(loop(state, id)?.paused == false) }
        func due(_ id: UUID) throws -> Double {
            let at = try #require(state.loopDue[id]?.at)
            let d = before.duration(to: at)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }
        let (dueA, dueB, dueC) = (try due(a), try due(b), try due(c))
        #expect(abs(dueA - 60) < 2 && abs(dueB - 90) < 2, "1 min, then 30 s later")
        #expect(abs(dueC - 60) < 2, "a 1m loop's third slot (2 min) is capped at its own interval")
        #expect(transcript(state, a).contains("Resumed after relaunch"))
        #expect(!state.launchResumesLoops, "a launch that announces nothing (`--run-job`) never resumes a loop from `start`")
    }

    /// The planner's crash-loop row: a loop whose turn was running when Iris died stays paused and says why.
    @Test("a loop whose last turn never ended stays paused; an idle one resumes")
    func crashLoopGuard() throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let crashed = loaded(state, resume: true), idle = loaded(state, resume: true)
        let crashedLoop = try #require(loop(state, crashed))
        // The previous launch: a turn in `crashed`'s conversation started and never ended.
        state.loopLaunchGuard.turnStarted(crashed)
        let next = LoopLaunchGuard(paths: IrisPaths(root: root))
        state.loopLaunchGuard = next
        #expect(state.resumeLoopsAfterLaunch() == 1)
        #expect(loop(state, crashed)?.paused == true && loop(state, crashed)?.id == crashedLoop.id)
        #expect(transcript(state, crashed).contains(LoopResume.notResumedNotice))
        #expect(loop(state, idle)?.paused == false)
        #expect(!FileManager.default.fileExists(atPath: next.url.path), "read once: the next launch starts clean")
    }

    @Test("the guard marks a resume-on-launch loop's turn while it runs, and a clean quit clears it")
    func guardFollowsTurns() throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let marked = loaded(state, resume: true), plain = loaded(state, resume: false)
        let url = state.loopLaunchGuard.url
        state.beginEngineTurn(for: plain)
        #expect(!FileManager.default.fileExists(atPath: url.path), "a loop that doesn't resume needs no guard")
        state.beginEngineTurn(for: marked)
        let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: url))
        #expect(ids == [marked], "written as the turn starts, not on the debounced save")
        state.endEngineTurn(for: marked)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        state.beginEngineTurn(for: marked)
        state.loopLaunchGuard.cleanQuit()
        #expect(!FileManager.default.fileExists(atPath: url.path), "a clean quit mid-turn resumes as usual")
        state.endEngineTurn(for: plain)
        state.endEngineTurn(for: marked)
    }

    @Test("a typed /loop resume-on-launch sets the flag; status names it")
    func typedSwitch() throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        let id = loaded(state, resume: false)
        state.selectedConversationId = id
        state.sendMessage("/loop resume-on-launch on")
        #expect(loop(state, id)?.resumeOnLaunch == true)
        state.sendMessage("/loop")
        #expect(transcript(state, id).contains("resumes on launch"))
    }

    /// The planner's row: #1474's `--ticks` and this `--resume` share one once-each flag loop, so the kit's own line parses
    /// whole in any flag order, and a flag given twice or one `/loop` doesn't know is refused, not read as a prompt.
    @Test("the kit's /loop line parses with all three flags in any order")
    func combinedFlags() {
        let want = ConversationLoop.Parsed.start(intervalSeconds: 1200, prompt: "check the board", unattended: true, ticks: 2000,
                                                 resumeOnLaunch: true)
        for flags in ["--unattended --resume --ticks 2000", "--resume --ticks 2000 --unattended", "--ticks 2000 --unattended --resume",
                      "--RESUME --Unattended --ticks 2000"] {
            #expect(ConversationLoop.parse("\(flags) 20m check the board") == want, "\(flags)")
        }
        #expect(ConversationLoop.parse("--resume --ticks 50 check the board")
                == .startSelfPaced(prompt: "check the board", ticks: 50, resumeOnLaunch: true))
        for bad in ["--resume --resume 20m check", "--resume --bogus 20m check", "--unattended --resume --unattended check"] {
            guard case .invalid(let why) = ConversationLoop.parse(bad) else { Issue.record("\(bad) should be refused"); continue }
            #expect(why.contains("--resume") || why.contains("Say what"), "\(bad): \(why)")
        }
    }
}
