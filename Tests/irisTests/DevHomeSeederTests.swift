import Foundation
import GRDB
import Testing
@testable import IrisKit

@Suite("Dev home seeding", .timeLimit(.minutes(1)))
struct DevHomeSeederTests {
    private func tempHomes() throws -> (IrisPaths, IrisPaths, () -> Void) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)")
        let src = IrisPaths(root: base.appendingPathComponent("release"))
        let dst = IrisPaths(root: base.appendingPathComponent("dev"))
        try src.ensureDirectories()
        try "I live at ~/.iris/memory".write(to: src.userMd, atomically: true, encoding: .utf8)
        _ = try ConversationStore.onDisk(at: src.conversationsDB)   // a real, migrated store
        try FileManager.default.createDirectory(at: src.modelsDir, withIntermediateDirectories: true)
        return (src, dst, { try? FileManager.default.removeItem(at: base) })
    }

    @Test("copies files, symlinks models, rewrites memory text, copies secrets")
    func seeds() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let srcKC = KeychainManager(serviceSuffix: "")
        let dstKC = KeychainManager(serviceSuffix: ".dev")
        srcKC.replaceSecrets(["ANTHROPIC_API_KEY": "sk"], service: KeychainManager.legacyService)
        srcKC.replaceSecrets(["t": "1"], service: KeychainManager.pluginService("p"))

        let report = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev, sourceKeychain: srcKC, destKeychain: dstKC)

        #expect(FileManager.default.fileExists(atPath: dst.conversationsDB.path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dst.modelsDir.path) == src.modelsDir.path)
        #expect(try String(contentsOf: dst.userMd, encoding: .utf8) == "I live at \(dst.displayRoot)/memory")
        #expect(dstKC.loadSecrets() == ["ANTHROPIC_API_KEY": "sk"])
        #expect(dstKC.secrets(service: KeychainManager.pluginService("p")) == ["t": "1"])
        #expect(report.keychainServicesCopied == 2)
        // Each copied item is its own prompt in Iris Dev.app, so the line names every one (#578).
        #expect(report.keychainServices == [dstKC.resolvedService(KeychainManager.legacyService),
                                            dstKC.resolvedService(KeychainManager.pluginService("p"))])
        #expect(DevHomeSeeder.successLine(report, displayRoot: dst.displayRoot)
            .contains(dstKC.resolvedService(KeychainManager.pluginService("p"))))
    }

    @Test("copies the iris.github service, so a dev build inherits the GitHub token (#966 Task 1)")
    func seedsGithubToken() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let srcKC = KeychainManager(serviceSuffix: "")
        let dstKC = KeychainManager(serviceSuffix: ".dev")
        srcKC.replaceSecrets(["token": "ghp_realtoken"], service: KeychainManager.githubService)

        let report = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev, sourceKeychain: srcKC, destKeychain: dstKC)

        #expect(dstKC.secrets(service: KeychainManager.githubService) == ["token": "ghp_realtoken"])
        #expect(report.keychainServices.contains(dstKC.resolvedService(KeychainManager.githubService)))
    }

    @Test("refuses under the release identity")
    func refusesRelease() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        #expect(throws: DevHomeSeeder.Failure.releaseBuild) {
            try DevHomeSeeder.seed(from: src, to: dst, identity: .release,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
        #expect(!FileManager.default.fileExists(atPath: dst.root.path))
    }

    @Test("refuses a non-empty destination; accepts an empty one")
    func destination() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        try FileManager.default.createDirectory(at: dst.root, withIntermediateDirectories: true)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        #expect(throws: DevHomeSeeder.Failure.destinationNotEmpty(dst.root.path)) {
            try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
    }

    @Test("refuses while another process holds the source store, naming it")
    func refusesWhileHeld() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let stub = try LockStub.start(holding: src.storeLockFile, payload: #"{"kind":"app","pid":%PID%}"# + "\n")
        defer { stub.kill() }
        #expect(throws: DevHomeSeeder.Failure.sourceInUse(pid: stub.pid)) {
            try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
        #expect(!FileManager.default.fileExists(atPath: dst.root.path))
    }

    @Test("refuses a pre-#463 holder (a bare live pid)")
    func refusesLegacyHolder() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let parent = getppid()   // alive, this user's, not us, started before the file was written
        try Data("\(parent)\n".utf8).write(to: src.storeLockFile)
        let failure = DevHomeSeeder.Failure.sourceHeldByOlderBuild(pid: parent, lockPath: src.storeLockFile.path)
        #expect(throws: failure) {
            try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
        #expect(failure.description.contains(
            "If pid \(parent) is not Iris, the pid was reused: delete \(src.storeLockFile.path) and try again."))
        #expect(!DevHomeSeeder.Failure.sourceInUse(pid: 7).description.contains("delete"),
                "only a bare pid gets deletion advice")
    }

    // P6: `seed` leaves the payload in place; IrisMain's seed branch vacates just before exit, so
    // an app launched between the copy and the exit still reads seed-dev-home and waits.
    @Test("holds the source lock as seed-dev-home while it copies, and keeps it until the process vacates")
    func holdsTheSourceWhileSeeding() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let during = LockedCell<StoreLock.Holder?>(nil)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"),
                                   whileHeld: { during.value = StoreLock.readHolder(at: src.storeLockFile) })
        let me = StoreLock.Holder(pid: ProcessInfo.processInfo.processIdentifier, kind: .seedDevHome, job: nil)
        #expect(during.value == me, "an app launched mid-seed reads seed-dev-home, and waits")
        #expect(StoreLock.holds(src.storeLockFile))
        #expect(StoreLock.readHolder(at: src.storeLockFile) == me, "seed itself does not vacate (P6)")
        StoreLock.vacate(at: src.storeLockFile)
        #expect(try Data(contentsOf: src.storeLockFile).isEmpty)
    }

    @Test("a dead-pid lock file is not copied into the new home")
    func lockFileNotCopied() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        // A pid far past any real process: a dead bare pid, which the claim takes over.
        try Data("999999\n".utf8).write(to: src.storeLockFile)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        #expect(!FileManager.default.fileExists(atPath: dst.storeLockFile.path))
    }

    @Test("rewrites ~/.iris references inside rules/ too, not just memory/")
    func rewritesRules() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let ruleFile = src.rulesDir.appendingPathComponent("notes.md")
        try "see ~/.iris/rules for more".write(to: ruleFile, atomically: true, encoding: .utf8)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        let rewritten = try String(contentsOf: dst.rulesDir.appendingPathComponent("notes.md"), encoding: .utf8)
        #expect(rewritten == "see \(dst.displayRoot)/rules for more")
    }

    @Test("rewrites ~/.iris references inside config/*.json")
    func rewritesConfigJSON() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        try "{\"allow\": \"~/.iris/workspaces/x\"}".write(to: src.permissionsJSON, atomically: true, encoding: .utf8)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        let rewritten = try String(contentsOf: dst.permissionsJSON, encoding: .utf8)
        #expect(rewritten == "{\"allow\": \"\(dst.displayRoot)/workspaces/x\"}")
    }

    @Test("a symlink pointing inside the source tree is re-pointed at the new home")
    func repointsInTreeSymlink() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let link = src.rulesDir.appendingPathComponent("link-to-memory")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: src.memoryDir)
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        let destLink = dst.rulesDir.appendingPathComponent("link-to-memory")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destLink.path) == dst.memoryDir.path)
    }

    @Test("sourceMissing when the release home does not exist; maps to exit code 3")
    func sourceMissing() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let src = IrisPaths(root: base.appendingPathComponent("no-release-here"))
        let dst = IrisPaths(root: base.appendingPathComponent("dev"))
        #expect(throws: DevHomeSeeder.Failure.sourceMissing(src.root.path)) {
            try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
        #expect(DevHomeSeeder.exitCode(for: .failure(DevHomeSeeder.Failure.sourceMissing(src.root.path))) == 3)
    }

    @Test("exitCode maps success to 0 and every other failure to 1")
    func exitCodeMapping() {
        #expect(DevHomeSeeder.exitCode(for: .success(.init())) == 0)
        #expect(DevHomeSeeder.exitCode(for: .failure(DevHomeSeeder.Failure.releaseBuild)) == 1)
        #expect(DevHomeSeeder.exitCode(for: .failure(DevHomeSeeder.Failure.destinationNotEmpty("/x"))) == 1)
        #expect(DevHomeSeeder.exitCode(for: .failure(DevHomeSeeder.Failure.sourceInUse(pid: 1))) == 1)
    }

    @Test("a failure partway through leaves dest.root absent and no staging directory behind")
    func atomicFailureCleansUp() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        // Owner read permission denied: `copyItem` fails partway through the tree copy, after
        // the staging directory has already been created and partly populated.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: src.conversationsDB.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.conversationsDB.path) }

        #expect(throws: (any Error).self) {
            _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                       sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
        }
        #expect(!FileManager.default.fileExists(atPath: dst.root.path))
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: dst.root.deletingLastPathComponent().path)) ?? []
        #expect(!siblings.contains { $0.hasPrefix(dst.root.lastPathComponent) })
    }

    private func seedDefault(_ src: IrisPaths, _ dst: IrisPaths) throws {
        _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                   sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
    }

    @Test("workspace paths under the release home are re-pointed at the dev home; others are not")
    func rewritesWorkspacePaths() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let inside = UUID(), root = UUID(), outside = UUID(), sibling = UUID()
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            _ = try store.importLegacy([
                Conversation(id: inside, title: "a", workspacePath: src.workspacesDir.path + "/ship"),
                Conversation(id: root, title: "b", workspacePath: src.root.path),
                Conversation(id: outside, title: "c", workspacePath: "/tmp/elsewhere"),
                Conversation(id: sibling, title: "d", workspacePath: src.root.path + "-other/x"),
            ])
        }
        // JSONEncoder escapes `/`, so a path inside a JSON column is spelled `\/Users\/...`.
        let escaped = src.root.path.replacingOccurrences(of: "/", with: "\\/")
        let contract = "{\"workspace\":\"\(escaped)\\/workspaces\\/ship\",\"other\":\"\(escaped)-other\"}"
        do {
            let queue = try DatabaseQueue(path: src.conversationsDB.path)
            try queue.write { db in
                try db.execute(sql: "UPDATE conversations SET goalContract = ? WHERE id = ?",
                               arguments: [contract, inside.uuidString])
            }
        }

        try seedDefault(src, dst)

        let queue = try DatabaseQueue(path: dst.conversationsDB.path)
        func workspace(_ id: UUID) throws -> String? {
            try queue.read { try String.fetchOne($0, sql: "SELECT workspacePath FROM conversations WHERE id = ?",
                                                arguments: [id.uuidString]) }
        }
        #expect(try workspace(inside) == dst.workspacesDir.path + "/ship")
        #expect(try workspace(root) == dst.root.path)
        #expect(try workspace(outside) == "/tmp/elsewhere")
        #expect(try workspace(sibling) == src.root.path + "-other/x")
        let destEscaped = dst.root.path.replacingOccurrences(of: "/", with: "\\/")
        let rewritten = try queue.read { try String.fetchOne($0, sql: "SELECT goalContract FROM conversations WHERE id = ?",
                                                             arguments: [inside.uuidString]) }
        #expect(rewritten == "{\"workspace\":\"\(destEscaped)\\/workspaces\\/ship\",\"other\":\"\(escaped)-other\"}")
    }

    @Test("a copied conversation does not inherit the release app's opt-in to a writable home (#611)")
    func clearsHomeWritableOptIn() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let id = UUID()
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            var conv = Conversation(id: id, title: "home", workspacePath: "/Users/me")
            conv.homeWritableOptIn = "/Users/me"
            _ = try store.importLegacy([conv])
        }
        try seedDefault(src, dst)
        let copied = try ConversationStore.onDisk(at: dst.conversationsDB).loadAll().conversations.first { $0.id == id }
        #expect(copied?.workspacePath == "/Users/me")
        #expect(copied?.homeWritableOptIn == nil)
        let original = try ConversationStore.onDisk(at: src.conversationsDB).loadAll().conversations.first { $0.id == id }
        #expect(original?.homeWritableOptIn == "/Users/me", "the release store keeps its own")
    }

    @Test("a copied conversation does not inherit the release app's outside-input opt-out (#925 F3)")
    func clearsOutsideInputOptOut() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let id = UUID()
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            var conv = Conversation(id: id, title: "web")
            conv.outsideInputOptOut = true
            _ = try store.importLegacy([conv])
        }
        try seedDefault(src, dst)
        #expect(try ConversationStore.onDisk(at: dst.conversationsDB).loadAll().conversations.first { $0.id == id }?.outsideInputOptOut == false)
        #expect(try ConversationStore.onDisk(at: src.conversationsDB).loadAll().conversations.first { $0.id == id }?.outsideInputOptOut == true,
                "the release store keeps its own")
    }

    @Test("every copied job is paused in the dev home, so it never fires in both apps")
    func pausesCopiedJobs() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let running = Job(name: "nightly", prompt: "p", trigger: .schedule(.interval(seconds: 60)), nextFireAt: Date())
        var paused = Job(name: "old", prompt: "p", trigger: .schedule(.interval(seconds: 60)), nextFireAt: nil)
        paused.pausedReason = "failed 3 times"
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            try store.ledger.upsert(running)
            try store.ledger.upsert(paused)
        }

        try seedDefault(src, dst)

        let copied = try ConversationStore.onDisk(at: dst.conversationsDB).ledger.jobs()
        #expect(copied.count == 2)
        #expect(copied.allSatisfy { $0.pausedReason == DevHomeSeeder.copiedJobPausedReason })
        #expect(DevHomeSeeder.copiedJobPausedReason == "copied into the dev home; unpause to run it here")
        // The release store keeps firing them.
        let original = try ConversationStore.onDisk(at: src.conversationsDB).ledger.jobs()
        #expect(original.first { $0.name == "nightly" }?.pausedReason == nil)
    }

    @Test("a copied URL-enabled job is off in the dev home, with no digest, so the release link cannot find it")
    func clearsCopiedURLTrigger() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let job = Job(name: "pr-sweep", prompt: "p", trigger: .schedule(.interval(seconds: 60)))
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            try store.ledger.upsert(job)
            try store.ledger.setURLTrigger(jobId: job.id, tokenHash: "release-digest")
        }

        try seedDefault(src, dst)

        let devLedger = try ConversationStore.onDisk(at: dst.conversationsDB).ledger
        #expect(try devLedger.job(id: job.id)?.urlTrigger == false)
        #expect(try devLedger.job(urlTokenHash: "release-digest") == nil)
        let digest = try DatabaseQueue(path: dst.conversationsDB.path).read { db in
            try String.fetchOne(db, sql: "SELECT urlTokenHash FROM jobs WHERE id = ?", arguments: [job.id.uuidString])
        }
        #expect(digest == nil, "the digest is deleted, not only switched off")
        // The release store keeps its opt-in.
        let original = try ConversationStore.onDisk(at: src.conversationsDB).ledger
        #expect(try original.job(urlTokenHash: "release-digest")?.id == job.id)
    }

    @Test("a copied pending approval is pre-expired, so a stale \"Approve and run\" click cannot fire it in the dev copy")
    func expiresCopiedPendingApprovals() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        let job = Job(name: "watcher", prompt: "p", trigger: .schedule(.interval(seconds: 60)), nextFireAt: Date())
        let pendingId = UUID(), alreadyApprovedId = UUID()
        do {
            let store = try ConversationStore.onDisk(at: src.conversationsDB)
            try store.ledger.upsert(job)
            let pending = JobRun(id: pendingId, jobId: job.id, jobName: job.name, triggerKind: "schedule",
                                 startedAt: Date(), status: .blockedOnApproval)
            try store.ledger.begin(run: pending)
            try store.ledger.setBlockedCall(runId: pendingId,
                BlockedCall(toolName: "run_command", args: ["command": .string("echo hi")]))
            // A run already approved and dispatched before the copy — its approvedAt must survive
            // unchanged, not be bumped to the seed time.
            let approved = JobRun(id: alreadyApprovedId, jobId: job.id, jobName: job.name, triggerKind: "schedule",
                                  startedAt: Date(), status: .completed)
            try store.ledger.begin(run: approved)
            try store.ledger.setBlockedCall(runId: alreadyApprovedId,
                BlockedCall(toolName: "run_command", args: ["command": .string("echo done")]))
            _ = try store.ledger.markApproved(runId: alreadyApprovedId, at: Date(timeIntervalSince1970: 1_000))
        }

        try seedDefault(src, dst)

        let destLedger = try ConversationStore.onDisk(at: dst.conversationsDB).ledger
        let copiedPending = try #require(try destLedger.run(id: pendingId))
        #expect(copiedPending.blockedCall != nil, "the call's details stay on the row for the card to show")
        #expect(copiedPending.approvedAt != nil, "but it is pre-expired so a stale click cannot re-dispatch it")
        #expect(try destLedger.markApproved(runId: pendingId, at: Date()) == false,
                "the one-shot claim must already read as spent")

        let copiedApproved = try #require(try destLedger.run(id: alreadyApprovedId))
        #expect(copiedApproved.approvedAt == Date(timeIntervalSince1970: 1_000),
                "a run approved before the copy keeps its real approval time")

        // The release store's own row is untouched.
        let srcRun = try #require(try ConversationStore.onDisk(at: src.conversationsDB).ledger.run(id: pendingId))
        #expect(srcRun.approvedAt == nil)
    }

    @Test("a staged store that cannot be opened names itself as the release store, with its path, and still fails closed")
    func unreadableStagedStoreNamesItself() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        try Data("not a sqlite file".utf8).write(to: src.conversationsDB)
        do {
            _ = try DevHomeSeeder.seed(from: src, to: dst, identity: .dev,
                                       sourceKeychain: .init(serviceSuffix: ""), destKeychain: .init(serviceSuffix: ".dev"))
            Issue.record("expected seeding to fail on an unreadable store")
        } catch DevHomeSeeder.Failure.storeUnreadable(let path) {
            #expect(path.contains("conversations.sqlite"))
            #expect("\(DevHomeSeeder.Failure.storeUnreadable(path))".contains("release store"))
        } catch {
            Issue.record("expected .storeUnreadable, got \(error)")
        }
        // Same atomicity as every other failure: nothing half-seeded is left behind.
        #expect(!FileManager.default.fileExists(atPath: dst.root.path))
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: dst.root.deletingLastPathComponent().path)) ?? []
        #expect(!siblings.contains { $0.hasPrefix(dst.root.lastPathComponent) })
    }

    @Test("a seeded home carries the marker; nothing else does")
    func writesMarker() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        #expect(!FileManager.default.fileExists(atPath: dst.seedMarker.path))
        try seedDefault(src, dst)
        #expect(dst.seedMarker.lastPathComponent == ".seeded-from-release")
        #expect(FileManager.default.fileExists(atPath: dst.seedMarker.path))
        #expect(!FileManager.default.fileExists(atPath: src.seedMarker.path))
    }

    @Test("perf warns when the dev home it copies was never seeded from the release home")
    func unseededPerfWarning() throws {
        let (src, dst, cleanup) = try tempHomes(); defer { cleanup() }
        try dst.ensureDirectories()   // what a dev launch before run-dev.sh leaves
        let warning = try #require(DevHomeSeeder.unseededCopyWarning(standard: dst, release: src))
        #expect(warning.contains("not seeded"))
        #expect(warning.contains("baselines"))
        // The installed app copies its own home: nothing to warn about.
        #expect(DevHomeSeeder.unseededCopyWarning(standard: src, release: src) == nil)
        // No release home: the dev home is all there is.
        let gone = IrisPaths(root: src.root.appendingPathExtension("missing"))
        #expect(DevHomeSeeder.unseededCopyWarning(standard: dst, release: gone) == nil)
        try Data().write(to: dst.seedMarker)
        #expect(DevHomeSeeder.unseededCopyWarning(standard: dst, release: src) == nil)
    }

    /// #578: the seeded `.dev` items trust only the bare `iris`, so Iris Dev.app asks once. The
    /// success line says what that prompt names and how to answer it; a quit app asks again.
    @Test("the success line tells how to answer Iris Dev.app's one Keychain prompt, only when items were copied")
    func successLineNamesThePrompt() {
        let services = ["com.iris.secrets.dev", "iris.mcp.dev", "iris.plugin.github.dev"]
        let line = DevHomeSeeder.successLine(DevHomeSeeder.Report(keychainServicesCopied: 3, keychainServices: services),
                                             displayRoot: "~/.iris-dev")
        #expect(line.hasPrefix("seeded ~/.iris-dev from ~/.iris (3 Keychain services)"))
        for service in services { #expect(line.contains(service), "every item gets its own prompt: \(service)") }
        #expect(line.contains("once for each of these"))
        #expect(line.contains("Always Allow each time"))
        #expect(line.contains("Keep the app open"))
        #expect(line.contains("asks again at the next launch"))

        let none = DevHomeSeeder.successLine(DevHomeSeeder.Report(), displayRoot: "~/.iris-dev")
        #expect(none == "seeded ~/.iris-dev from ~/.iris (0 Keychain services)", "no prompt to explain")
    }
}
