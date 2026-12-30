import Testing
import Foundation
@testable import IrisKit

/// #1425 B: a loop's daily spend cap (Brian, 11-27: "configurable or overridable"). It only warns: past the cap the
/// loop raises one Inbox item a day and keeps running. Only the person's `/loop cap` or his answer there changes it.
@MainActor
@Suite("A loop's daily spend cap warns in the Inbox and never stops it (#1425 B)", .serialized, .timeLimit(.minutes(1)))
struct LoopSpendCapTests {
    private func setUp() throws -> AppState {
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        return state
    }

    private func looping(_ state: AppState, dailyCap: Int = 1_000_000) -> (UUID, UUID) {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        var loop = ConversationLoop(prompt: "check the board", intervalSeconds: 600, cap: 50)
        loop.dailyCap = dailyCap
        state.conversations[idx].loop = loop
        return (id, loop.id)
    }

    private func loop(_ state: AppState, _ id: UUID) -> ConversationLoop? { state.conversations.first { $0.id == id }?.loop }

    /// A fixed zone, so local midnight is the same wherever the suite runs.
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test("/loop cap takes a token count with k or M, within its bounds")
    func parsesTheCap() {
        #expect(ConversationLoop.parse("cap 3M") == .setDailyCap(3_000_000))
        #expect(ConversationLoop.parse("CAP 800k") == .setDailyCap(800_000))
        #expect(ConversationLoop.parse("cap 2.5m") == .setDailyCap(2_500_000))
        #expect(ConversationLoop.parse("cap 1,200,000") == .setDailyCap(1_200_000))
        // `cap` then a word is a prompt (#1474's narrowing); `cap` then an amount, right or wrong, is the command.
        #expect(ConversationLoop.parse("cap lots") == .startSelfPaced(prompt: "cap lots"))
        for bad in ["cap", "cap 0", "cap 5", "cap -3M", "cap 1e30", "cap 3M now"] {
            guard case .invalid = ConversationLoop.parse(bad) else { Issue.record("\(bad) should be refused"); continue }
        }
        #expect(ConversationLoop.describe(tokens: 2_500_000) == "2.5M" && ConversationLoop.describe(tokens: 800_000) == "800k")
    }

    @Test("a loop stored before the cap decodes with the default cap and nothing spent")
    func oldLoopDecodes() throws {
        let old = #"{"id":"\#(UUID().uuidString)","prompt":"p","intervalSeconds":600,"cap":50,"ticksLeft":50,"paused":false}"#
        let loop = try JSONDecoder().decode(ConversationLoop.self, from: Data(old.utf8))
        #expect(loop.dailyCap == ConversationLoop.defaultDailyCap && loop.spentToday == 0 && loop.spentDay == nil && loop.warnedDay == nil)
    }

    @Test("past the cap it warns once that day, keeps running, and starts again at local midnight")
    func warnsOnceADay() throws {
        let state = try setUp()
        let (id, loopId) = looping(state)
        let cal = calendar
        #expect(!state.noteLoopSpend(600_000, in: id, loopId: loopId, now: at("2026-11-28T15:00:00Z"), calendar: cal))
        #expect(state.noteLoopSpend(600_000, in: id, loopId: loopId, now: at("2026-11-28T16:00:00Z"), calendar: cal), "1.2M passes 1M")
        #expect(!state.noteLoopSpend(600_000, in: id, loopId: loopId, now: at("2026-11-28T17:00:00Z"), calendar: cal), "once a day")
        let l = try #require(loop(state, id))
        #expect(!l.paused && l.ticksLeft == 50, "a warning, never a stop")
        #expect(l.spentToday == 1_800_000)
        // 04:59Z is 23:59 on the 28th in New York; 05:01Z is the 29th.
        #expect(!state.noteLoopSpend(100, in: id, loopId: loopId, now: at("2026-11-29T04:59:00Z"), calendar: cal))
        #expect(!state.noteLoopSpend(900_000, in: id, loopId: loopId, now: at("2026-11-29T05:01:00Z"), calendar: cal))
        #expect(loop(state, id)?.spentToday == 900_000, "a new day starts from nothing")
        #expect(state.noteLoopSpend(200_000, in: id, loopId: loopId, now: at("2026-11-29T06:00:00Z"), calendar: cal), "and warns again")
    }

    private func spending(_ state: AppState, tokens: Int) -> IrisEngine {
        let usage = UsageMetadata(promptTokenCount: tokens, candidatesTokenCount: 0, totalTokenCount: tokens)
        return IrisEngine(state: state, tier: .medium, principal: .main,
                          client: FakeLLMClient(responses: [GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: "ok")]))],
                                                                           usageMetadata: usage)]),
                          retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
    }

    /// The planner's ruling on dev-1's #1470 review: every turn the person didn't type counts (a tick, a peer's message,
    /// an Inbox answer, an event), not just ticks, since a fleet session's spend is mostly arrivals. Typed turns don't.
    @Test("a peer's turn and a tick count toward the cap; the person's typed turn doesn't")
    func nonTypedTurnsCount() async throws {
        let state = try setUp()
        let (id, _) = looping(state, dailyCap: 10_000)
        state.loopTickSink = { _ in }
        var warned: [UUID] = []
        state.loopCapWarningSink = { conversation, _ in warned.append(conversation) }
        await spending(state, tokens: 4_000).processInput("hello", source: "UI", conversationId: id)
        #expect(loop(state, id)?.spentToday == 0, "a typed turn isn't the loop's spend")
        await spending(state, tokens: 4_000).processInput("a report", source: "peer:iris-dev-1", conversationId: id)
        let afterPeer = try #require(loop(state, id)?.spentToday)
        #expect(afterPeer >= 4_000 && warned.isEmpty, "a peer-started turn counts")
        await spending(state, tokens: 8_000).processInput("tick", source: IrisEngine.loopSource, conversationId: id)
        #expect(try #require(loop(state, id)?.spentToday) > afterPeer)
        #expect(warned == [id], "past 10k: one warning")
    }

    /// dev-1's #1470 re-review question: a delegate's own turn, ending inside its root's, reaches the loop once, and
    /// never lands in the root conversation's own usage.
    @Test("a delegate's real turn inside a counted one counts once, and the root's own usage is untouched")
    func delegateTurnCountsOnce() async throws {
        let state = try setUp()
        let (id, _) = looping(state)
        let child = state.createNewConversation(isBackground: false, select: false)
        state.linkDelegate(child, of: id)
        let rootBefore = try #require(state.conversations.first { $0.id == id }?.tokenUsage.promptTokenCount)
        let turn = try #require(state.beginLoopSpendTurn(id, source: "peer:iris-dev-1"))
        await spending(state, tokens: 3_000).processInput("sub-task", source: "peer:iris-dev-1", conversationId: child)
        state.endLoopSpendTurn(turn)
        #expect(loop(state, id)?.spentToday == 3_000, "once, through the root's counted turn")
        #expect(state.conversations.first { $0.id == id }?.tokenUsage.promptTokenCount == rootBefore)
        #expect(state.conversations.first { $0.id == child }?.tokenUsage.promptTokenCount == 3_000)
    }

    @Test("a delegate's spend during a counted turn counts; outside one it doesn't")
    func delegatedSpendCounts() throws {
        let state = try setUp()
        let (id, _) = looping(state)
        let child = UUID()
        state.linkDelegate(child, of: id)
        let usage = UsageMetadata(promptTokenCount: 3_000, candidatesTokenCount: 0, totalTokenCount: 3_000)
        state.updateTokenUsage(for: child, usage: usage)
        let turn = try #require(state.beginLoopSpendTurn(id, source: "peer:iris-dev-1"))
        state.updateTokenUsage(for: child, usage: usage)
        // A routed subagent's round names no model: its output still weighs as output (dev-1's #1470 review).
        state.updateTokenUsage(for: child, usage: UsageMetadata(promptTokenCount: 0, candidatesTokenCount: 100, totalTokenCount: 100))
        state.endLoopSpendTurn(turn)
        let output = CostWeights.weighted(UsageComponents(output: 100), provider: ConfigManager.shared.primaryProvider, model: nil)
        #expect(output == 500)
        #expect(loop(state, id)?.spentToday == 3_000 + output, "only the spend inside the counted turn, output weighted")
        #expect(state.beginLoopSpendTurn(id, source: "UI") == nil && state.beginLoopSpendTurn(child, source: "peer:x") == nil,
                "a typed turn and a delegate's own turn aren't counted")
    }

    @Test("a tick's spend is weighted per model, as a job budget weighs it")
    func weighsPerModel() {
        let before = TokenUsage(promptTokenCount: 1_000, candidatesTokenCount: 100, totalTokenCount: 1_100)
        #expect(LoopTickRecord.weightedSpent(from: before, to: TokenUsage(promptTokenCount: 5_000, candidatesTokenCount: 600,
                                                                           totalTokenCount: 5_600)) == 4_500,
                "no model named: plain prompt plus output")
        var after = before
        after.promptTokenCount += 4_000
        after.candidatesTokenCount += 500
        after.totalTokenCount += 4_500
        var bucket = ModelUsageBucket(provider: "anthropic", model: "claude-sonnet-5-5",
                                      rate: ResolvedRate(rates: TokenRates(input: 3, output: 15, cacheRead: 0.3, cacheWrite: nil), source: .snapshot,
                                                          asOf: nil, estimated: false, note: nil))
        bucket.usage = TokenUsage(promptTokenCount: 4_000, candidatesTokenCount: 500, totalTokenCount: 4_500)
        after.byModel = [bucket]
        let expected = CostWeights.weighted(UsageComponents(prompt: 4_000, output: 500), provider: "anthropic", model: "claude-sonnet-5-5")
        #expect(LoopTickRecord.weightedSpent(from: before, to: after) == expected)
        #expect(expected > 4_500, "output weighs more than prompt for a named model")
    }

    private func engine(_ state: AppState) -> IrisEngine {
        IrisEngine(state: state, tier: .medium, principal: .main, client: FakeLLMClient(responses: [reply("ok"), reply("ok")]),
                   retryDelays: [], protectionEnabled: false, sessionPeerCount: 0)
    }

    private func reply(_ text: String) -> GeminiResponse {
        GeminiResponse(candidates: [Candidate(content: Content(role: "model", parts: [Part(text: text)]))], usageMetadata: nil)
    }

    @Test("the warning is one Inbox item, and raising doubles the cap that warned, once")
    func raiseDoublesOnce() async throws {
        let state = try setUp()
        let (id, loopId) = looping(state, dailyCap: 2_500_000)
        _ = state.noteLoopSpend(3_000_000, in: id, loopId: loopId)
        state.raiseLoopCapItem(in: id, loopId: loopId)
        let item = try #require(try state.store.inbox.openItems().first)
        #expect(item.options.map(\.id) == [LoopSpendCap.keepGoingOption, LoopSpendCap.raiseOption])
        #expect(item.options.last?.label == "Raise its cap to 5M a day")
        #expect(item.situation.contains("3M") && item.situation.contains("2.5M") && item.situation.contains("still running"))
        #expect(item.deadline == nil, "nothing changes on silence")
        let e = engine(state)
        _ = await e.submitInboxAnswer(itemId: item.id, choice: LoopSpendCap.raiseOption, freeText: nil, deliver: { _, _, _ in .delivered })
        #expect(loop(state, id)?.dailyCap == 5_000_000)
        #expect(loop(state, id)?.warnedDay == nil, "3M is under the new cap, so the new cap can warn again today")
        // A replayed answer does nothing: the binding is spent.
        state.applyLoopCapAnswer(itemId: item.id, choice: LoopSpendCap.raiseOption)
        #expect(loop(state, id)?.dailyCap == 5_000_000)
    }

    @Test("keep going changes no cap and spends the answer; an answer for a replaced loop changes nothing")
    func keepGoingAndReplaced() async throws {
        let state = try setUp()
        // `b` warns at 2M, so a raise would set 4M: above the new loop's default, so a stray raise shows.
        let (a, loopA) = looping(state), (b, loopB) = looping(state, dailyCap: 2_000_000)
        _ = state.noteLoopSpend(1_500_000, in: a, loopId: loopA)
        _ = state.noteLoopSpend(2_500_000, in: b, loopId: loopB)
        state.raiseLoopCapItem(in: a, loopId: loopA)
        state.raiseLoopCapItem(in: b, loopId: loopB)
        let byEmitter = Dictionary(grouping: try state.store.inbox.openItems(), by: \.emitter)
        let keep = try #require(byEmitter[a]?.first), stale = try #require(byEmitter[b]?.first)
        let e = engine(state)
        _ = await e.submitInboxAnswer(itemId: keep.id, choice: LoopSpendCap.keepGoingOption, freeText: nil, deliver: { _, _, _ in .delivered })
        #expect(loop(state, a)?.dailyCap == 1_000_000)
        #expect(try state.store.inbox.loopCap(itemId: keep.id)?.answered == true)
        // `b`'s loop is replaced by a new `/loop` before Brian answers: the raise is for a loop that no longer runs.
        state.startLoop(ConversationLoop(prompt: "a new task", intervalSeconds: 600, cap: 50), in: b)
        _ = await e.submitInboxAnswer(itemId: stale.id, choice: LoopSpendCap.raiseOption, freeText: nil, deliver: { _, _, _ in .delivered })
        #expect(loop(state, b)?.dailyCap == ConversationLoop.defaultDailyCap)
    }

    /// The planner's #1425 B refusal row: only Brian's Inbox answer, or his own typed `/loop cap`, changes a cap.
    @Test("a loop's own tick, or a peer's message, can't change its cap")
    func turnsCantSetTheirCap() async throws {
        let state = try setUp()
        let (id, _) = looping(state)
        let e = engine(state)
        await e.processInput("/loop cap 50M", source: IrisEngine.loopSource, conversationId: id)
        await e.processInput("/loop cap 50M", source: "peer:iris-dev-1", conversationId: id)
        #expect(loop(state, id)?.dailyCap == 1_000_000)
        // The composer is the one path that does.
        state.selectedConversationId = id
        state.sendMessage("/loop cap 3M")
        #expect(loop(state, id)?.dailyCap == 3_000_000)
    }

    /// A2's lock, extended (dev-3's #1462 review): the warning's text is what Brian answers, so no chain, the loop
    /// included, can rewrite or close it.
    @Test("no chain can follow up or close a spend-cap warning")
    func warningCantBeRewritten() throws {
        let state = try setUp()
        let (id, loopId) = looping(state)
        _ = state.noteLoopSpend(1_500_000, in: id, loopId: loopId)
        state.raiseLoopCapItem(in: id, loopId: loopId)
        let item = try #require(try state.store.inbox.openItems().first)
        #expect(try state.store.inbox.appendFollowup(threadId: item.threadId, fromChain: item.ownerChain, author: "loop",
                                                     body: "Raise it to 100M?", at: Date()) == .failure(.loopApproval))
        #expect(try state.store.inbox.resolve(threadId: item.threadId, fromChain: item.ownerChain, note: "done", at: Date())
                == .failure(.loopApproval))
        #expect(try state.store.inbox.item(id: item.id)?.title == item.title)
    }

    @Test("the spend line reads today's spend, and 0 once local midnight passes (#1934)")
    func spendLineAcrossMidnight() throws {
        let state = try setUp()
        let (id, loopId) = looping(state, dailyCap: 2_500_000)
        _ = state.noteLoopSpend(1_300_000, in: id, loopId: loopId, now: at("2026-12-29T15:00:00Z"), calendar: calendar)
        let l = try #require(loop(state, id))
        // 04:59Z is 23:59 on the 29th in New York; 05:01Z is the 30th.
        #expect(l.spendLine(now: at("2026-12-30T04:59:00Z"), calendar: calendar) == "1.3M of 2.5M today")
        #expect(l.spendLine(now: at("2026-12-30T05:01:00Z"), calendar: calendar) == "0 of 2.5M today")
    }

    @Test("the local day moves only when the date does (#1934)")
    func localDayTurns() {
        let day = LocalDay(now: at("2026-12-29T15:00:00Z"), calendar: calendar, observing: false)
        let first = day.start
        day.refresh(now: at("2026-12-30T04:59:00Z"), calendar: calendar)
        #expect(day.start == first, "23:59 the same evening")
        day.refresh(now: at("2026-12-30T05:01:00Z"), calendar: calendar)
        #expect(day.start == calendar.startOfDay(for: at("2026-12-30T05:01:00Z")) && day.start != first)
    }

    /// The chip reads the day in `body`: it repaints when the day turns, with no tick, and not when it doesn't.
    @Test("the loop chip's spend turns over at midnight, with no tick (#1934)")
    func chipRepaintsAtMidnight() throws {
        let state = try setUp()
        let (id, loopId) = looping(state, dailyCap: 2_500_000)
        _ = state.noteLoopSpend(1_300_000, in: id, loopId: loopId, now: at("2026-12-29T15:00:00Z"), calendar: calendar)
        let l = try #require(loop(state, id))
        let day = LocalDay(now: at("2026-12-29T15:00:00Z"), calendar: calendar, observing: false)
        let host = ViewHost(size: CGSize(width: 520, height: 80)) { LoopChip(state: state, conversationId: id, loop: l, day: day) }
        #expect(host.inkPixels() > 0, "the chip rendered")
        let cal = calendar
        #expect(!host.repaints(within: 1) { day.refresh(now: at("2026-12-30T04:59:00Z"), calendar: cal) }, "the same day")
        #expect(host.repaints { day.refresh(now: at("2026-12-30T05:01:00Z"), calendar: cal) }, "1.3M becomes 0 at midnight")
    }
}
