import Foundation
import GRDB

/// `iris --seed-dev-home`: gives a dev build a copy of the installed app's home and secrets, once,
/// so moving dev to `~/.iris-dev` does not mean re-entering every key. Secrets are copied
/// in-process: the dev binary is the identity that created them, while `/usr/bin/security` would
/// prompt per item and an "Always Allow" there would open them to every script.
enum DevHomeSeeder {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case releaseBuild
        case destinationNotEmpty(String)
        case sourceMissing(String)
        case sourceInUse(pid: Int32?)
        /// A pre-#463 build's bare pid, still live. The one holder whose file may be deleted: the
        /// pid may have been reused by something that is not Iris (spec §1 row 7).
        case sourceHeldByOlderBuild(pid: Int32, lockPath: String)
        case sourceLockFailed(String)
        /// The copied `conversations.sqlite` will not open for the rewrite pass — corrupt, or not
        /// a database at all. Named for the release store, not "the staged copy": the copy is
        /// byte-for-byte the release content at this point, so whatever is wrong with it was
        /// already wrong in `~/.iris`, and that is the directory a person can actually go fix.
        case storeUnreadable(String)

        var description: String {
            switch self {
            case .releaseBuild: "refusing: this is the installed release build; only dev builds seed"
            case .destinationNotEmpty(let p): "refusing: \(p) already has content; remove it first to reseed"
            case .sourceMissing(let p): "nothing to seed from: \(p) does not exist"
            case .sourceInUse(let pid?): "refusing: Iris (pid \(pid)) has the source store open; quit it and retry"
            case .sourceInUse(nil): "refusing: another Iris process has the source store open; quit it and retry"
            case .sourceHeldByOlderBuild(let pid, let path):
                "refusing: an older Iris build (pid \(pid)) has the source store open; quit it and retry. "
                    + "If pid \(pid) is not Iris, the pid was reused: delete \(path) and try again."
            case .sourceLockFailed(let detail): "refusing: could not lock the source store (\(detail))"
            case .storeUnreadable(let p): "refusing: the release store could not be opened: \(p)"
            }
        }
    }

    struct Report: Equatable {
        var keychainServicesCopied = 0
        /// The `.dev` services written, in copy order: Iris Dev.app asks once for each (#578).
        var keychainServices: [String] = []
    }

    /// Every copied job is paused with this, so a job does not fire in both apps once dev and
    /// release run side by side.
    static let copiedJobPausedReason = "copied into the dev home; unpause to run it here"

    static func seed(from source: IrisPaths, to dest: IrisPaths, identity: BuildIdentity,
                     sourceKeychain: KeychainManager, destKeychain: KeychainManager,
                     copyKeychain: Bool = true,
                     whileHeld: (() -> Void)? = nil) throws -> Report {
        guard identity == .dev else { throw Failure.releaseBuild }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.root.path) else { throw Failure.sourceMissing(source.root.path) }
        if let contents = try? fm.contentsOfDirectory(atPath: dest.root.path), !contents.isEmpty {
            throw Failure.destinationNotEmpty(dest.root.path)
        }
        // Held as `seed-dev-home` for the rest of this process (#463 decision 18), so an app
        // launched mid-seed waits rather than opening the store under the copy. Not vacated
        // here: IrisMain's seed branch vacates just before exit (P6), so the payload names this
        // process for as long as it runs.
        switch StoreLock.claimSettling(at: source.storeLockFile, kind: .seedDevHome) {
        case .acquired: break
        case .held(let holder): throw Failure.sourceInUse(pid: holder?.pid)
        case .legacy(let pid): throw Failure.sourceHeldByOlderBuild(pid: pid, lockPath: source.storeLockFile.path)
        case .failed(let detail): throw Failure.sourceLockFailed(detail)
        }
        whileHeld?()

        // Built in a sibling staging directory, same volume as `dest.root`, and renamed into
        // place only once every step below — copy, rewrite, Keychain — has succeeded. A failure
        // partway (an unreadable source file, a Keychain error) must never leave a half-seeded
        // `dest.root` for the dev app to open; `moveItem` on the same volume is the atomic step.
        let stagingRoot = dest.root.deletingLastPathComponent()
            .appendingPathComponent(dest.root.lastPathComponent + ".seeding-\(UUID().uuidString)")
        let staging = IrisPaths(root: stagingRoot)
        do {
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            try copyTree(from: source, into: staging, finalDest: dest)
            // #1013: the dev build mints its own signing key, so the release key's marker stays behind: copied, it would
            // read as a lost key and refuse to mint (the key itself is never in the copied Keychain services).
            try? fm.removeItem(at: staging.a2aIdentityMarker)
            try rewriteHomeReferences(in: [staging.memoryDir, staging.rulesDir, staging.configDir], to: dest)
            try rewriteStore(at: staging.conversationsDB, from: source.root, to: dest.root)
            try Data().write(to: staging.seedMarker)

            var report = Report()
            let services = [KeychainManager.legacyService, KeychainManager.mcpFileService, KeychainManager.githubService]
                + (try sourceKeychain.storedServicesOrThrow(withPrefix: "iris.plugin."))
            // #1478: an IRIS_DEV_HOME override that isolates its state keeps secrets in memory, so nothing is copied.
            for service in copyKeychain ? services : [] {
                let secrets = try sourceKeychain.secretsOrThrow(service: service)
                guard !secrets.isEmpty else { continue }
                try destKeychain.replaceSecretsOrThrow(secrets, service: service)   // a whole item, copied
                report.keychainServicesCopied += 1
                report.keychainServices.append(destKeychain.resolvedService(service))
            }

            // `dest.root` may already exist as the empty directory `destinationNotEmpty` just
            // accepted; `moveItem` refuses onto an existing path, so clear it first.
            if fm.fileExists(atPath: dest.root.path) { try fm.removeItem(at: dest.root) }
            try fm.moveItem(at: stagingRoot, to: dest.root)
            return report
        } catch {
            try? fm.removeItem(at: stagingRoot)
            throw error
        }
    }

    /// Copies `source.root`'s entries into `staging.root`, except `models/` (symlinked to the
    /// original, gigabytes, read-only) and the source's own store lock (meaningless, and
    /// possibly live, at the new home).
    private static func copyTree(from source: IrisPaths, into staging: IrisPaths, finalDest: IrisPaths) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: source.root.path) {
            let from = source.root.appendingPathComponent(name)
            let to = staging.root.appendingPathComponent(name)
            if name == source.modelsDir.lastPathComponent {
                try fm.createSymbolicLink(at: to, withDestinationURL: from)
            } else if from.path != source.storeLockFile.path {
                try copyEntry(from: from, to: to, sourceRoot: source.root, destRoot: finalDest.root)
            }
        }
    }

    /// Recursive copy that re-points a symlink whose target resolves inside `sourceRoot` at the
    /// analogous location under `destRoot` — otherwise it would keep pointing back at the
    /// release tree once this entry lands in the dev home. `destRoot` is the FINAL destination,
    /// not the staging directory this is physically written into: the text is correct only once
    /// `moveItem` lands the tree at `destRoot`, which is exactly where it ends up. A symlink
    /// whose target resolves outside `sourceRoot` is copied with its original target unchanged.
    private static func copyEntry(from: URL, to: URL, sourceRoot: URL, destRoot: URL) throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: from.path)
        if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            let target = try fm.destinationOfSymbolicLink(atPath: from.path)
            let resolved = URL(fileURLWithPath: target, relativeTo: from.deletingLastPathComponent()).standardizedFileURL
            let sourceRootPath = sourceRoot.standardizedFileURL.path
            if resolved.path == sourceRootPath || resolved.path.hasPrefix(sourceRootPath + "/") {
                let suffix = resolved.path.dropFirst(sourceRootPath.count)   // "" or "/memory/..."
                try fm.createSymbolicLink(atPath: to.path, withDestinationPath: destRoot.path + suffix)
            } else {
                try fm.createSymbolicLink(atPath: to.path, withDestinationPath: target)
            }
            return
        }
        if attrs[.type] as? FileAttributeType == .typeDirectory {
            try fm.createDirectory(at: to, withIntermediateDirectories: true)
            for name in try fm.contentsOfDirectory(atPath: from.path) {
                try copyEntry(from: from.appendingPathComponent(name), to: to.appendingPathComponent(name),
                             sourceRoot: sourceRoot, destRoot: destRoot)
            }
            return
        }
        try fm.copyItem(at: from, to: to)
    }

    /// Copied memory, rules and config text still says `~/.iris`; the dev agent should read its
    /// own home there. `config/*.json` carries the same bundled-text problem as the `.md` files —
    /// `permissions.json`'s allowlist entries are paths spelled against the old home.
    private static func rewriteHomeReferences(in dirs: [URL], to dest: IrisPaths) throws {
        let fm = FileManager.default
        let extensions: Set<String> = ["md", "json"]
        for dir in dirs {
            guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where extensions.contains(url.pathExtension) {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let rewritten = dest.agentFacing(text)
                if rewritten != text { try rewritten.write(to: url, atomically: true, encoding: .utf8) }
            }
        }
    }

    /// The copied store still names the release home in absolute paths: a goal workspace under
    /// `~/.iris/workspaces` would have the dev agent working in the release tree. Rewrites the
    /// workspace column by prefix, and the JSON columns that can carry a path (goal contract,
    /// sandbox settings and grant, job trigger and policy, a run's blocked call) wherever the root
    /// appears as a whole path component. Transcripts (`messages`, `history`) are left as written:
    /// they record what was said. Then pauses every job (`copiedJobPausedReason`).
    private static func rewriteStore(at url: URL, from sourceRoot: URL, to destRoot: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let src = sourceRoot.standardizedFileURL.path, dst = destRoot.standardizedFileURL.path
        let queue: DatabaseQueue
        do { queue = try DatabaseQueue(path: url.path) }
        catch { throw Failure.storeUnreadable(url.path) }
        try queue.write { db in
            let prefixColumns = [("conversations", "workspacePath")]
            let jsonColumns = [("conversations", "goalContract"), ("conversations", "mainAgentSandbox"),
                               ("conversations", "sandboxGrant"), ("jobs", "trigger"), ("jobs", "policy"),
                               ("job_runs", "blockedCall")]
            for (table, column) in prefixColumns + jsonColumns {
                guard try db.tableExists(table),
                      try db.columns(in: table).contains(where: { $0.name == column }) else { continue }
                let rows = try Row.fetchAll(db, sql: "SELECT rowid, \(column) FROM \(table) WHERE \(column) IS NOT NULL")
                let isPrefix = prefixColumns.contains { $0 == (table, column) }
                for row in rows {
                    guard let value = row[1] as String? else { continue }
                    let rewritten = isPrefix ? rewritingPrefix(value, from: src, to: dst)
                                             : rewritingRoot(in: value, from: src, to: dst)
                    guard rewritten != value else { continue }
                    try db.execute(sql: "UPDATE \(table) SET \(column) = ? WHERE rowid = ?",
                                   arguments: [rewritten, row[0] as Int64])
                }
            }
            if try db.tableExists("jobs") {
                // D6: a copied job's URL opt-in and digest go too, in the same statement, so the
                // release link's token cannot find the dev copy. A store from a release older
                // than v19 has neither column, and nothing to clear.
                let hasURLTrigger = try db.columns(in: "jobs").contains { $0.name == "urlTokenHash" }
                try db.execute(sql: hasURLTrigger
                                   ? "UPDATE jobs SET pausedReason = ?, urlTrigger = NULL, urlTokenHash = NULL"
                                   : "UPDATE jobs SET pausedReason = ?",
                               arguments: [copiedJobPausedReason])
            }
            // A copied `blockedOnApproval` run still has a live "Approve and run" button on its
            // old card in the copied transcript (transcripts are left as written, above) — and
            // unlike a paused job, nothing stops a click on it from re-dispatching the call in the
            // dev copy. `JobRunner.runApproved`'s one-shot claim (`JobLedger.markApproved`) refuses
            // once `approvedAt` is already set, the same gate a second click on a real approval
            // hits, so stamping it here pre-expires every copied pending approval before anyone can
            // click it. The call's details stay on the row (and on the card) for a person to read;
            // only the ability to dispatch it again is removed.
            if try db.tableExists("job_runs") {
                try db.execute(sql: "UPDATE job_runs SET approvedAt = ? WHERE blockedCall IS NOT NULL AND approvedAt IS NULL",
                               arguments: [Date()])
            }
            // #611: the person let the sandbox write a home folder in the release app's
            // conversation, not in this copy, so the copy asks again. A store older than v22 has
            // no such column, and nothing to clear.
            if try db.tableExists("conversations"),
               try db.columns(in: "conversations").contains(where: { $0.name == "homeWritableOptIn" }) {
                try db.execute(sql: "UPDATE conversations SET homeWritableOptIn = NULL")
            }
            // #925 F3: likewise the owner's outside-input opt-out, a decision about the release app's conversation.
            if try db.tableExists("conversations"),
               try db.columns(in: "conversations").contains(where: { $0.name == "outsideInputOptOut" }) {
                try db.execute(sql: "UPDATE conversations SET outsideInputOptOut = NULL")
            }
        }
    }

    /// `value` with a leading `src` (the whole value, or followed by `/`) replaced by `dst`.
    static func rewritingPrefix(_ value: String, from src: String, to dst: String) -> String {
        if value == src { return dst }
        if value.hasPrefix(src + "/") { return dst + value.dropFirst(src.count) }
        return value
    }

    /// Every occurrence of `src` as a whole path in `text` — not inside a longer name such as
    /// `.iris-other` — replaced by `dst`, in both the plain spelling and `JSONEncoder`'s
    /// escaped-slash one (`\/Users\/me\/.iris`).
    static func rewritingRoot(in text: String, from src: String, to dst: String) -> String {
        func escaped(_ path: String) -> String { path.replacingOccurrences(of: "/", with: "\\/") }
        var out = text
        for (from, to) in [(src, dst), (escaped(src), escaped(dst))] {
            let pattern = "(?<![A-Za-z0-9_.\\-/\\\\])" + NSRegularExpression.escapedPattern(for: from)
                + "(?![A-Za-z0-9_.\\-])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: NSRegularExpression.escapedTemplate(for: to))
        }
        return out
    }

    /// One line for `--perf run` when the home it is about to copy is a dev home that was never
    /// seeded while a release home exists: the copy's prompts then lack the user's memory and
    /// skills, so its sizes will not match baselines recorded against a seeded one. nil otherwise.
    static func unseededCopyWarning(standard: IrisPaths, release: IrisPaths) -> String? {
        let fm = FileManager.default
        guard standard.root.standardizedFileURL.path != release.root.standardizedFileURL.path,
              fm.fileExists(atPath: release.root.path),
              !fm.fileExists(atPath: standard.seedMarker.path) else { return nil }
        return "perf: warning: \(standard.displayRoot) was not seeded from \(release.displayRoot), so this run copies an unseeded dev home; prompt sizes will not match baselines"
    }

    /// Maps a finished seed attempt to the exit code `run-dev.sh` branches on: 0 seeded, 3
    /// nothing to seed (no release home yet — expected on a fresh machine, not a failure), 1
    /// anything else. Pure function of the `Result`, so the mapping is unit-testable without a
    /// real seed attempt.
    static func exitCode(for result: Result<Report, Error>) -> Int32 {
        switch result {
        case .success: return 0
        case .failure(let error):
            if case Failure.sourceMissing = error { return 3 }
            return 1
        }
    }

    /// What a successful seed prints. Each `.dev` Keychain item it made trusts only this binary,
    /// so Iris Dev.app asks once per item, the first time it reads that one; the line names them
    /// and says how to answer, because an app quit before the answer reached an item asks again at
    /// every launch (#578).
    static func successLine(_ report: Report, displayRoot: String) -> String {
        var line = "seeded \(displayRoot) from ~/.iris (\(report.keychainServicesCopied) Keychain services)"
        if !report.keychainServices.isEmpty {
            let names = report.keychainServices.joined(separator: ", ")
            line += ". Iris Dev.app will ask for your login password once for each of these, the first time it "
                + "reads it: \(names). Keep the app open and choose Always Allow each time. Deny, or quitting "
                + "before you answer, means that one asks again at the next launch."
        }
        return line
    }

    static func runCLI() -> Int32 {
        let result: Result<Report, Error>
        do {
            let report = try seed(from: .release, to: .standard, identity: .current,
                                  sourceKeychain: KeychainManager(serviceSuffix: BuildIdentity.release.keychainServiceSuffix),
                                  destKeychain: .shared,
                                  copyKeychain: !DevHomeOverride.isolatesState)
            result = .success(report)
        } catch {
            result = .failure(error)
        }
        switch result {
        case .success(let report):
            print(successLine(report, displayRoot: IrisPaths.standard.displayRoot))
        case .failure(let error):
            if case Failure.sourceMissing = error {
                print("iris --seed-dev-home: \(error)")
            } else {
                FileHandle.standardError.write(Data("iris --seed-dev-home: \(error)\n".utf8))
            }
        }
        return exitCode(for: result)
    }
}
