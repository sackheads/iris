import Foundation

/// One-time move from the UserDefaults JSON blob to the conversation store (#163, spec §6).
enum LegacyConversationBlob {
    static let key = "iris_conversations"
    static let legacyKey = "iris_conversations_legacy"

    enum Outcome: Equatable {
        case nothingToDo
        case imported(Int)
        /// The store's `legacy_import_done` marker was already set, so this blob is a leftover
        /// copy of an import that has already happened: nothing is written, but the stale live
        /// key is still moved out of the way.
        case alreadyImported
        /// The blob's JSON could not be decoded at all. A timestamped backup is kept and the live
        /// key is removed — the data is presumed lost, so there is nothing to retry, and leaving
        /// the key in place would re-run (and re-notify) this on every single launch.
        case undecodable
        /// The blob decoded fine but the write into the store failed (disk full, some other
        /// transient condition). The live key is left in place so the next launch retries.
        case importFailed
        /// The store is the memory fallback for an on-disk store that would not open. Importing
        /// into it and retiring the live key would lose the blob at quit, so nothing is touched.
        case storeUnavailable
    }

    static func migrateIfNeeded(into store: ConversationStore, defaults: UserDefaults, now: Date = Date()) -> Outcome {
        guard let data = defaults.data(forKey: key) else { return .nothingToDo }
        guard store.openFailure == nil else { return .storeUnavailable }
        let decoded: [Conversation]
        do {
            decoded = try JSONDecoder().decode([Conversation].self, from: data)
        } catch {
            // Park a copy under a timestamped key and stop reading the live key: the data is
            // presumed lost, and leaving the key in place made the old loader re-back-up (and,
            // with #163's notice, re-tell the user) on every single launch instead of once.
            print("Failed to decode legacy conversations: \(error)")
            defaults.set(data, forKey: "iris_conversations_backup_\(now.timeIntervalSince1970)")
            defaults.removeObject(forKey: key)
            return .undecodable
        }
        let durable = AppState.durableConversations(decoded)
        // nil: the marker says an import already ran. Otherwise, how many were actually written —
        // conversations whose id the store already holds are skipped, and reporting them as
        // imported would overstate what the user got.
        let imported: Int?
        do {
            imported = try store.importLegacy(durable)
        } catch {
            // Unlike an undecodable blob, this is worth retrying: the data is fine, only the write
            // failed. Leave the live key in place so the next launch tries again.
            print("Legacy conversation import failed; will retry at the next launch: \(error)")
            return .importFailed
        }
        // Only after the transaction committed: park the blob and stop reading it.
        defaults.set(data, forKey: legacyKey)
        defaults.removeObject(forKey: key)
        return imported.map { Outcome.imported($0) } ?? .alreadyImported
    }
}

/// #184: the old blob's last traces leave the app settings, where `cfprefsd` keeps each multi-megabyte value resident.
/// `iris_conversations_legacy` is a copy of what the store already holds, so it's deleted. Each
/// `iris_conversations_backup_*` holds conversations an earlier version couldn't read, and the person was told a copy was
/// kept, so its exact bytes move to a file under the home first and the key goes only once that file reads back the same.
/// Runs only once the store has loaded this launch; the marker is set only when nothing is left to move, so a failed
/// write keeps its key and is retried at the next launch.
enum LegacyBlobRetirement {
    static let marker = "iris_legacy_conversation_keys_retired"
    static let backupPrefix = "iris_conversations_backup_"

    struct Outcome: Equatable {
        /// The files backups were moved to this launch, in key order.
        var moved: [URL] = []
        /// Backups whose file couldn't be written and checked: their keys stay.
        var failed = 0
        var removedLegacy = false
    }

    /// Only once the on-disk store opened and loaded this launch: a store that failed (the memory fallback, or a load that
    /// threw) may still need the old copies, so they're kept. Never from a --bench/--perf copy of the settings.
    static func isDue(storeOpened: Bool, loaded: Bool, volatileSettings: Bool) -> Bool {
        storeOpened && loaded && !volatileSettings
    }

    /// `force` runs it even with the marker set: this launch's migration just wrote a new backup key.
    static func run(defaults: UserDefaults, recoveredDirectory: URL, force: Bool = false,
                    write: (Data, URL) throws -> Void = writePrivate) -> Outcome {
        guard force || !defaults.bool(forKey: marker) else { return Outcome() }
        var outcome = Outcome()
        if defaults.object(forKey: LegacyConversationBlob.legacyKey) != nil {
            defaults.removeObject(forKey: LegacyConversationBlob.legacyKey)
            outcome.removedLegacy = true
        }
        let backups = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(backupPrefix) }.sorted()
        for key in backups {
            guard let bytes = bytes(of: defaults.object(forKey: key)) else { outcome.failed += 1; continue }
            let file = recoveredDirectory.appendingPathComponent(key + ".json")
            do {
                try write(bytes, file)
                guard try Data(contentsOf: file) == bytes else { outcome.failed += 1; continue }
            } catch {
                print("Couldn't move \(key) out of the app settings; it stays there and is retried at the next launch: \(error)")
                outcome.failed += 1
                continue
            }
            defaults.removeObject(forKey: key)
            outcome.moved.append(file)
        }
        if outcome.failed == 0 { defaults.set(true, forKey: marker) }
        return outcome
    }

    /// The blob as it was stored: its `Data`, or a string's UTF-8 from a build that stored one that way.
    static func bytes(of value: Any?) -> Data? {
        if let data = value as? Data { return data }
        if let string = value as? String { return Data(string.utf8) }
        return nil
    }

    /// A 0600 file in a 0700 directory. An existing file is replaced only when it already holds these bytes (a move that
    /// was interrupted after its write), never otherwise.
    static func writePrivate(_ bytes: Data, to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: file.path) {
            guard (try? Data(contentsOf: file)) == bytes else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        guard fm.createFile(atPath: file.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// The one-time launch notice, or nil when nothing moved.
    static func notice(_ outcome: Outcome) -> String? {
        guard !outcome.moved.isEmpty else { return nil }
        let one = outcome.moved.count == 1
        return "The saved conversations an earlier version couldn't read were moved out of the app settings, unchanged, to "
            + outcome.moved.map(\.path).joined(separator: ", ") + (one ? " (the copy" : " (the copies") + " Iris said it kept)."
    }
}
