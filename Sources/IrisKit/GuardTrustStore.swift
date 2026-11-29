import CryptoKit
import Foundation

/// #1295 (b'): which library/ and artifacts/ contents Iris itself wrote from a clean conversation, so a later
/// `read_file` of exactly those bytes may skip the guard as a first-party read does. Everything else there (a
/// `run_command` write, a tainted turn's write, an outside edit) is judged.
///
/// Trust is per content, not per path: the list is `sha256(content)`s. It lives in `config/`, a protected
/// directory (Brian, #1369: "no HMAC, protected file"): `write_file` there is a protected write and a host
/// command naming it is a person's call, even under YOLO (#1315, #1326). Best effort for a command that builds
/// the path at run time, like every command-text check: a variable-built path, a glob, a decoded path or a link
/// made earlier runs unasked under YOLO, a residual Brian accepted (#1373, with the HMAC option). A missing or unreadable list trusts nothing, so the
/// reads it covered are judged: it fails closed.
final class GuardTrustStore: @unchecked Sendable {
    static let shared = GuardTrustStore(file: IrisPaths.default.configDir.appendingPathComponent("guard-trust.json"))

    private let file: URL
    private let lock = NSLock()
    /// How long a write waits for others before the list is saved (#1402): a flood of writes is one encode, not one each.
    /// Nil saves at once (write-through), for a caller that reads the file straight after.
    private let debounce: TimeInterval?
    /// On a dispatch queue, never `Task.sleep`, so a held cooperative pool can't hold the save (Invariant 4, planner).
    private let saveQueue = DispatchQueue(label: "iris.guard-trust.save")

    /// #1402: the list as last read from the file, or written to it, with a reverse index so replacing a path's entry
    /// is O(1). Never trusted beyond the file: every call re-stats it, and a change on disk (a revocation by hand, a
    /// `--run-job`'s writes) is reloaded before the answer.
    private var byHash: [String: String] = [:]
    private var byPath: [String: String] = [:]
    private var stamp: FileStamp?
    private var loaded = false
    /// This process's writes not yet saved, `[path: hash]`. The only records a reload re-applies, so an entry the file
    /// dropped is never put back (the planner's #1402 condition: Brian's revocation wins).
    private var pending: [String: String] = [:]
    private var saveScheduled = false
    /// For tests: runs just after a save's rename and before its stamp is kept, still under the lock: where another
    /// writer's rename could land.
    var afterSaveForTesting: (() -> Void)?
    /// For tests: how often the file was decoded and encoded.
    private(set) var decodes = 0
    private(set) var encodes = 0

    init(file: URL, debounce: TimeInterval? = 1) {
        self.file = file
        self.debounce = debounce
    }

    /// Whether `path` (resolved) is under library/ or artifacts/: the folders written unheld (#814), the only
    /// ones this list vouches for. Iris's other first-party files are trusted by `IrisEngine.isFirstPartyRead`.
    static func covers(_ path: String, paths: IrisPaths = .default) -> Bool {
        let target = IrisPaths.realPath(path).lowercased()
        return [paths.libraryDir, paths.artifactsDir].contains { dir in
            target.hasPrefix(IrisPaths.realPath(dir.path).lowercased() + "/")
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Records `content` as written to `path` by a clean conversation. One entry per path: a later write to the
    /// same path replaces it, so the list stays the size of the folders. Saved shortly after (`debounce`); a crash
    /// before then loses the record, and that note is judged again: it fails closed.
    func recordCleanWrite(path: String, content: String) {
        let hash = Self.sha256(Data(content.utf8))
        let resolved = IrisPaths.realPath(path)
        lock.withLock {
            refreshIfChanged()
            set(hash, for: resolved)
            pending[resolved] = hash
            guard let debounce else { save(); pending = [:]; return }
            guard !saveScheduled else { return }
            saveScheduled = true
            // Held strongly until it runs, so a store dropped before its save still saves.
            saveQueue.asyncAfter(deadline: .now() + debounce) { self.flush() }
        }
    }

    /// Whether `data` is content a clean conversation wrote.
    func isClean(_ data: Data) -> Bool {
        let hash = Self.sha256(data)
        return lock.withLock {
            refreshIfChanged()
            return byHash[hash] != nil
        }
    }

    /// Saves this process's pending writes now, re-reading the file first so another writer's changes are kept and a
    /// revocation on disk stays revoked. `within`: how long to wait for the lock (the CLI's exit path bounds it); a
    /// flush that can't get it in time is skipped, and those records are judged again next time. Returns whether
    /// there was nothing left to save.
    @discardableResult
    func flush(within: TimeInterval? = nil) -> Bool {
        if let within {
            // `Date()` because `NSLock.lock(before:)` takes only a Date; a sleep inside half a second fails closed.
            guard lock.lock(before: Date().addingTimeInterval(within)) else { return false }
        } else {
            lock.lock()
        }
        defer { lock.unlock() }
        saveScheduled = false
        guard !pending.isEmpty else { return true }
        refreshIfChanged()
        save()
        pending = [:]
        return true
    }

    /// #1374: drops each entry whose file is gone or no longer hashes to its key, so a deleted or edited note's
    /// entry doesn't stay forever. At launch only (`IrisApp.openStore`, off main). It only ever removes trust: a
    /// missing or undecodable list is left as it is, still trusting nothing. Returns how many entries it dropped.
    @discardableResult
    func pruneStale() -> Int {
        lock.withLock {
            refreshIfChanged()
            guard stamp != nil else { return 0 }
            let stale = byHash.filter { hash, path in
                !(FileManager.default.contents(atPath: path).map { Self.sha256($0) == hash } ?? false)
            }
            guard !stale.isEmpty else { return 0 }
            for (hash, path) in stale {
                byHash[hash] = nil
                if byPath[path] == hash { byPath[path] = nil }
                if pending[path] == hash { pending[path] = nil }
            }
            save()
            return stale.count
        }
    }

    // MARK: Under `lock`

    private func set(_ hash: String, for path: String) {
        // Only if that hash still names this path: the same bytes written to another path since moved it there (dev-1).
        if let old = byPath[path], byHash[old] == path { byHash[old] = nil }
        byHash[hash] = path
        byPath[path] = hash
    }

    /// Reloads the list when the file isn't what this process last read or wrote, then re-applies only this process's
    /// pending writes. A file that's missing or doesn't decode trusts nothing beyond those (it fails closed).
    private func refreshIfChanged() {
        let now = FileStamp(of: file)
        guard !loaded || now != stamp else { return }
        loaded = true
        stamp = now
        byHash = [:]
        byPath = [:]
        if now != nil, let data = try? Data(contentsOf: file) {
            decodes += 1
            if let entries = try? JSONDecoder().decode([String: String].self, from: data) {
                for (hash, path) in entries { set(hash, for: path) }
            } else {
                print("[guard-trust] \(file.lastPathComponent) doesn't decode; it trusts nothing until it's rewritten.")
            }
        }
        for (path, hash) in pending { set(hash, for: path) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(byHash) else { return }
        encodes += 1
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Stamped before the rename (dev-3, #1487): stamping the file after it would take another writer's rename in
        // between, a revocation say, for ours, and keep trusting what it dropped. A rename keeps the stamp.
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        guard (try? data.write(to: temp)) != nil else { return }
        let written = FileStamp(of: temp)
        guard rename(temp.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        afterSaveForTesting?()   // between the rename and the stamp: where a stat of the file would take another's rename
        stamp = written
    }
}

/// What tells this process the trust file changed under it: size, modification time to the nanosecond, and inode (an
/// atomic write is a new inode). Nil when the file isn't there.
struct FileStamp: Equatable {
    let size: Int64
    let modified: timespec
    let inode: UInt64

    init?(of url: URL) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        size = Int64(st.st_size)
        modified = st.st_mtimespec
        inode = UInt64(st.st_ino)
    }

    static func == (a: FileStamp, b: FileStamp) -> Bool {
        a.size == b.size && a.inode == b.inode && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
    }
}
