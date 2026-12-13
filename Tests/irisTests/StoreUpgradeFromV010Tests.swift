import Foundation
import GRDB
import Testing
@testable import IrisKit

/// #1730: a store v0.1.0 wrote, opened with this build's code. People updating through Sparkle carry one (schema v18),
/// so every migration since is checked here against a real v18 store, not a hand-built one.
///
/// The fixture (`Fixtures/store-v0.1.0/`) was written by v0.1.0's own code, through `StoreFixtureV010Generator`. It fills
/// every JSON column v18 has. Its source is `Fixtures/store-v0.1.0/generator.swift.txt`, and its README says how to
/// regenerate it from tag `v0.1.0`. A field this test reads that the generator never wrote can't catch anything, so a
/// new persisted field belongs in both.
@MainActor
@Suite("A v0.1.0 store opens with this build, nothing dropped (#1730)", .serialized)
struct StoreUpgradeFromV010Tests {
    private static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/store-v0.1.0")

    /// A copy of the fixture as a home: the open migrates it in place, and the committed files stay at v18.
    private func home() throws -> (IrisPaths, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-v010-\(UUID().uuidString)")
        let paths = IrisPaths(root: root)
        try FileManager.default.createDirectory(at: paths.memoryDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixture.appendingPathComponent("conversations.sqlite"), to: paths.conversationsDB)
        try FileManager.default.copyItem(at: Self.fixture.appendingPathComponent("fact_store.sqlite"), to: paths.factStoreDB)
        return (paths, { try? FileManager.default.removeItem(at: root) })
    }

    private static func strings(_ db: URL, _ sql: String) throws -> [String] {
        try DatabaseQueue(path: db.path).read { try String.fetchAll($0, sql: sql) }
    }
    private static func count(_ db: URL, _ sql: String) throws -> Int {
        try DatabaseQueue(path: db.path).read { try Int.fetchOne($0, sql: sql) ?? -1 }
    }

    @Test("the fixture is v0.1.0's: schema v18, untouched by this build")
    func fixtureIsV18() throws {
        // Read from a copy too: nothing here opens the committed files.
        let (paths, cleanup) = try home(); defer { cleanup() }
        let ids = try Self.strings(paths.conversationsDB, "SELECT identifier FROM grdb_migrations")
        #expect(ids.count == 18 && ids.contains("v18_prefix_mismatch_behavior"))
    }

    @Test("every row loads: no conversation dropped, nothing quarantined, and a second open migrates nothing")
    func everyRowLoads() throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let db = paths.conversationsDB
        for pass in 1...2 {
            let store = try ConversationStore.onDisk(at: db)
            #expect(try Self.count(db, "SELECT COUNT(*) FROM grdb_migrations") == ConversationStore.migrator.migrations.count, "pass \(pass)")
            let loaded = try store.loadAll()
            let inTable = Set(try Self.strings(db, "SELECT id FROM conversations"))
            #expect(inTable.count == 4)
            #expect(Set(loaded.conversations.map(\.id.uuidString)) == inTable, "a conversation in the table didn't load")
            #expect(loaded.skipped.isEmpty, "\(loaded.skipped)")
            #expect(loaded.repairFailed.isEmpty)
            #expect(try Self.count(db, "SELECT COUNT(*) FROM quarantine") == 0)
            #expect(loaded.conversations.map(\.messages.count).reduce(0, +) == 49)
            let jobs = try store.ledger.jobs()
            #expect(jobs.count == 3)
            #expect(try jobs.flatMap { try store.ledger.runs(jobId: $0.id, limit: 10) }.count == 3)
        }
        let app = AppState(store: try ConversationStore.onDisk(at: db), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned)
        #expect(Set(app.conversations.map(\.title)) == ["Plain chat", "Goal run", "Subagent", "Job transcript"])
        let facts = try FactStoreManager(paths: paths).listFacts(includeInactive: true, limit: 10)
        #expect(Set(facts.map(\.content)) == ["The person prefers short status reports", "The project is an example repository"])
    }

    @Test("every v18 JSON column reads back field by field")
    func everyFieldReadsBack() throws {
        let (paths, cleanup) = try home(); defer { cleanup() }
        let store = try ConversationStore.onDisk(at: paths.conversationsDB)
        let byTitle = Dictionary(uniqueKeysWithValues: try store.loadAll().conversations.map { ($0.title, $0) })

        let plain = try #require(byTitle["Plain chat"])
        #expect(plain.messages.count == 5)
        #expect(plain.messages[0].attachments.map(\.filename) == ["attach.txt"])
        #expect(plain.messages[1].content.hasPrefix(ToolCallParser.prefix))
        #expect(plain.history.count == 4)
        #expect(plain.history.flatMap(\.parts).compactMap(\.functionCall).map(\.name) == ["read_file"])
        #expect(plain.history.flatMap(\.parts).compactMap(\.functionResponse).count == 1)
        #expect(plain.workspacePath == "/Users/fixture/workspaces/plain")
        #expect(plain.isPinned && plain.mainAgentSandbox == .sandboxed)
        #expect(plain.sessionCard?.name == "reader")
        #expect(plain.prefixMismatchBehavior == .dropBlock)

        let goal = try #require(byTitle["Goal run"])
        let contract = try #require(goal.goalContract)
        #expect(contract.state == .locked && contract.criteria.count == 3)
        #expect(Set(contract.criteria.map(\.kind)) == [.executable, .humanJudged, .qualitative])
        #expect(contract.milestones.count == 2 && contract.currentMilestone == 1 && contract.checkpointStatus == .pausedForReview)
        #expect(contract.waivers.count == 1 && contract.judgements.count == 1 && contract.changeLog.count == 1)
        #expect(contract.outOfScope == ["no network"] && contract.stopBefore == ["pushing"] && contract.assumptions == ["swift 6"])
        #expect(contract.gateAttempts == 2 && contract.awaitingHumanJudgement && contract.pendingCompletionSummary == "all done")
        #expect(contract.approvedChecks == ["swift test"] && contract.workspace == "/Users/fixture/workspaces/goal")
        #expect(goal.lastGoalEvaluation?.criteria.count == 1)
        #expect(goal.checkpointHistory.count == 1 && goal.lastGoalCompletionReport != nil)
        #expect(goal.activeGoal == "make the tests pass" && goal.goalIterationCount == 3 && goal.messageCountSinceReflection == 7)
        #expect(goal.hasUnattendedInput)

        let sub = try #require(byTitle["Subagent"])
        #expect(sub.isArchived)
        #expect(!sub.isSubagent, "v18 has no column for it: subagent conversations aren't persisted, so it reads back false")
        let result = try #require(sub.subagentResult)
        #expect(result.role == "engineer" && result.filesWritten == ["a.swift"] && result.unitContract != nil && result.verdict != nil)

        let transcript = try #require(byTitle["Job transcript"])
        #expect(transcript.isBackground && transcript.jobProfile == .mutating)
        #expect(transcript.sandboxGrant?.mounts.count == 2 && transcript.sandboxGrant?.network == true)

        let jobs = Dictionary(uniqueKeysWithValues: try store.ledger.jobs().map { ($0.name, $0) })
        let nightly = try #require(jobs["nightly sweep"])
        #expect(nightly.trigger == .schedule(.interval(seconds: 3600)) && nightly.destinationConversationId == plain.id)
        let poll = try #require(jobs["poll repo"])
        guard case .poll(let spec) = poll.trigger, case .script(let command, let mounts, let timeout, _) = spec.gate else {
            Issue.record("poll repo's trigger: \(poll.trigger)"); return
        }
        #expect(command == "git status --porcelain" && mounts == ["/work"] && timeout == 30)
        #expect(poll.profile == .mutating && poll.action == .builtin("digest"))
        #expect(poll.policy.overlap == .queue && poll.policy.catchUp == .replay(cap: 3) && poll.policy.runTimeoutSeconds == 900)
        #expect(poll.policy.perRunTokenBudget == 50_000 && poll.policy.dailyTokenBudget == 500_000 && poll.policy.maxRunsPerHour == 4)
        #expect(!poll.policy.retry && poll.policy.grants?.mounts.count == 2)
        let watch = try #require(jobs["watch notes"])
        guard case .fsEvent(let fs) = watch.trigger else { Issue.record("watch notes' trigger: \(watch.trigger)"); return }
        #expect(fs.path == "/Users/fixture/notes" && fs.ignore == ["*.tmp"])

        let runs = Dictionary(uniqueKeysWithValues: try jobs.values.flatMap { try store.ledger.runs(jobId: $0.id, limit: 10) }.map { ($0.jobName, $0) })
        #expect(runs["nightly sweep"]?.status == .completed && runs["nightly sweep"]?.transcriptConversationId == transcript.id)
        #expect(runs["poll repo"]?.status == .blockedOnApproval && runs["poll repo"]?.blockedCall?.toolName == "run_command")
        #expect(runs["poll repo"]?.parentRunId == runs["nightly sweep"]?.id)
        #expect(runs["watch notes"]?.status == .failed && runs["watch notes"]?.watchSummary?.delivered == 3)
        #expect(try Self.strings(paths.conversationsDB, "SELECT gateSignal FROM job_runs WHERE gateSignal IS NOT NULL") == ["etag:abc"])
    }
}
