import Foundation

/// #1482 (Brian: "some trigger that fires. Having it be like reflect is fine"): what a compaction's summary call found
/// worth keeping from the turns it replaced, staged for the next reflection to consolidate. The file is read by nothing
/// but that reflection: it reaches no prompt, so a staged note is never live until reflection takes it in.
///
/// One file per memory owner: `staging/pending-notes.jsonl` for the owner, `profiles/<id>/pending.jsonl` for a bound
/// profile's own memory. Both are protected writes, so no model tool can forge a note (an untainted one would be folded
/// in without a hold). A note keeps its source conversation's name and whether that conversation had read outside text.
/// The owner's file holds tainted notes, so it isn't under `config/`, whose reads are first-party and never taint (#1514).
struct PendingNote: Codable, Equatable, Sendable {
    var id: UUID
    var at: Date
    var conversationId: UUID
    var conversationTitle: String
    var tainted: Bool
    var text: String
}

final class PendingNotes: @unchecked Sendable {
    let url: URL
    /// One for every instance: the engine stages and `AppState` consumes through instances of their own.
    private static let lock = NSLock()
    private var lock: NSLock { Self.lock }

    init(url: URL) { self.url = url }

    static func owner(_ paths: IrisPaths) -> PendingNotes {
        let notes = PendingNotes(url: paths.stagingDir.appendingPathComponent("pending-notes.jsonl"))
        notes.migrate(from: legacyOwnerURL(paths))
        return notes
    }

    /// #1514: where the owner's notes were staged before, under first-party `config/`.
    static func legacyOwnerURL(_ paths: IrisPaths) -> URL { paths.configDir.appendingPathComponent("pending-notes.jsonl") }

    /// #1514: moves the notes staged at `legacy` into this file, once, under the shared lock. The merge is by note id, the
    /// result is written atomically, and only then is `legacy` removed: a crash between the two leaves both files, and the
    /// next call merges them again without a duplicate. A pending note is never lost. If the removal itself fails while
    /// the process runs on, the old file stays, and once its notes are taken a later call merges them back in: they're
    /// folded in again, the safe side of losing one (dev-2). `afterWrite` (tests) runs between the merged write and the
    /// removal, where a crash would leave both files.
    func migrate(from legacy: URL, afterWrite: () -> Void = {}) {
        lock.withLock {
            guard let old = FileManager.default.contents(atPath: legacy.path) else { return }
            let current = Self.decode(FileManager.default.contents(atPath: url.path) ?? Data())
            let seen = Set(current.map(\.id))
            let merged = (current + Self.decode(old).filter { !seen.contains($0.id) }).sorted { $0.at < $1.at }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.encode(merged).write(to: url, options: .atomic)
            } catch {
                return   // `legacy` stays, and the next call tries again
            }
            afterWrite()
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    private static func encode(_ notes: [PendingNote]) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for note in notes { if let line = try? encoder.encode(note) { data.append(line); data.append(0x0A) } }
        return data
    }

    static func profile(_ id: String, paths: IrisPaths) -> PendingNotes {
        PendingNotes(url: paths.profilesDir.appendingPathComponent(id).appendingPathComponent("pending.jsonl"))
    }

    /// Appends `notes`; false when the file couldn't be written.
    @discardableResult
    func append(_ notes: [PendingNote]) -> Bool {
        guard !notes.isEmpty else { return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for note in notes {
            guard let line = try? encoder.encode(note) else { return false }
            data.append(line)
            data.append(0x0A)
        }
        return lock.withLock {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } else {
                    try data.write(to: url, options: .atomic)
                }
                return true
            } catch {
                return false
            }
        }
    }

    /// Every note staged so far, oldest first. A line that doesn't decode is skipped, not fatal.
    func load() -> [PendingNote] {
        lock.withLock { Self.decode(FileManager.default.contents(atPath: url.path) ?? Data()) }
    }

    /// Takes every tainted note and at most `cleanLimit` clean ones (oldest first) out of the file, in one step under the
    /// lock, so two reflections at once never both take the same note (dev-2's #1494 review). A reflection that
    /// doesn't finish puts its clean ones back (`append`).
    func take(cleanLimit: Int) -> (clean: [PendingNote], tainted: [PendingNote]) {
        let (clean, tainted): ([PendingNote], [PendingNote]) = lock.withLock {
            let all = Self.decode(FileManager.default.contents(atPath: url.path) ?? Data())
            let clean = Array(all.filter { !$0.tainted }.prefix(cleanLimit)), tainted = all.filter(\.tainted)
            let taken = Set((clean + tainted).map(\.id))
            let kept = all.filter { !taken.contains($0.id) }
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                var data = Data()
                for note in kept { if let line = try? encoder.encode(note) { data.append(line); data.append(0x0A) } }
                try? data.write(to: url, options: .atomic)
            }
            return (clean, tainted)
        }
        return (clean, tainted)
    }

    /// Removes the notes with these ids, keeping any staged since they were read.
    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        lock.withLock {
            let kept = Self.decode(FileManager.default.contents(atPath: url.path) ?? Data()).filter { !ids.contains($0.id) }
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: url)
                return
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var data = Data()
            for note in kept {
                guard let line = try? encoder.encode(note) else { continue }
                data.append(line)
                data.append(0x0A)
            }
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func decode(_ data: Data) -> [PendingNote] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(PendingNote.self, from: Data($0)) }
    }
}
