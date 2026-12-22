import Testing
import Foundation
@testable import IrisKit

/// #184: the old conversation blob's settings keys are retired once the store has loaded: the legacy copy is deleted, and
/// each backup moves to a file byte for byte before its key goes. Every test runs on a suite and a directory of its own.
@Suite("Retiring the old conversation blob's settings keys (#184)", .timeLimit(.minutes(1)))
struct LegacyBlobRetirementTests {
    struct Fixture {
        let name = "iris-184-\(UUID().uuidString)"
        let defaults: UserDefaults
        let dir: URL

        init() {
            defaults = UserDefaults(suiteName: name)!
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("iris-184-\(UUID().uuidString)/recovered")
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: name)
            IrisDefaults.removeSuiteFile(named: name, in: IrisDefaults.preferencesDirectory)
            try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
        }

        /// The suite's own keys, without the global domain `dictionaryRepresentation` mixes in.
        var ownKeys: [String: Any] { defaults.persistentDomain(forName: name) ?? [:] }
    }

    static let backupBytes = Data("[{\"not\": \"a conversation\"}]".utf8)

    @Test("the legacy key is deleted, each backup's exact bytes move to a private file, and no other key is touched")
    func movesAndDeletes() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.defaults.set(Data("legacy".utf8), forKey: LegacyConversationBlob.legacyKey)
        f.defaults.set(Self.backupBytes, forKey: "iris_conversations_backup_1700000000.0")
        f.defaults.set("hydrogen", forKey: "GEMINI_MODEL_HARD")
        f.defaults.set(Data([1, 2, 3]), forKey: "iris_conversations_backupish")
        let before = f.ownKeys

        let outcome = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir)

        #expect(outcome.removedLegacy)
        #expect(outcome.failed == 0)
        let file = f.dir.appendingPathComponent("iris_conversations_backup_1700000000.0.json")
        #expect(outcome.moved == [file])
        #expect(try Data(contentsOf: file) == Self.backupBytes)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)
        #expect((try FileManager.default.attributesOfItem(atPath: f.dir.path)[.posixPermissions] as? Int) == 0o700)
        let after = f.ownKeys
        #expect(after[LegacyConversationBlob.legacyKey] == nil)
        #expect(after["iris_conversations_backup_1700000000.0"] == nil)
        #expect(after[LegacyBlobRetirement.marker] as? Bool == true)
        // Everything else is exactly as it was, the near-miss key included.
        let untouched = before.keys.filter { $0 != LegacyConversationBlob.legacyKey && !$0.hasPrefix(LegacyBlobRetirement.backupPrefix) }
        #expect(Set(untouched) == Set(after.keys).subtracting([LegacyBlobRetirement.marker]))
        #expect(after["GEMINI_MODEL_HARD"] as? String == "hydrogen")
        #expect(after["iris_conversations_backupish"] as? Data == Data([1, 2, 3]))
        #expect(LegacyBlobRetirement.notice(outcome)?.contains(file.path) == true)
    }

    @Test("a backup whose file can't be written keeps its key, sets no marker, and is moved on a later launch")
    func failedWriteKeepsTheKey() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.defaults.set(Self.backupBytes, forKey: "iris_conversations_backup_1.0")
        f.defaults.set(Data("legacy".utf8), forKey: LegacyConversationBlob.legacyKey)

        let failed = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir) { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        #expect(failed.failed == 1 && failed.moved.isEmpty)
        #expect(f.defaults.data(forKey: "iris_conversations_backup_1.0") == Self.backupBytes)
        #expect(f.ownKeys[LegacyBlobRetirement.marker] == nil)
        #expect(LegacyBlobRetirement.notice(failed) == nil)

        let retried = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir)
        #expect(retried.moved.count == 1 && retried.failed == 0)
        #expect(f.defaults.data(forKey: "iris_conversations_backup_1.0") == nil)
        #expect(f.defaults.bool(forKey: LegacyBlobRetirement.marker))
    }

    @Test("a write that reads back different bytes keeps the key")
    func mismatchedReadBackKeepsTheKey() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.defaults.set(Self.backupBytes, forKey: "iris_conversations_backup_2.0")
        let outcome = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir) { _, file in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("truncated".utf8).write(to: file)
        }
        #expect(outcome.failed == 1 && outcome.moved.isEmpty)
        #expect(f.defaults.data(forKey: "iris_conversations_backup_2.0") == Self.backupBytes)
    }

    @Test("an existing file with other bytes is never overwritten")
    func neverOverwrites() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let file = f.dir.appendingPathComponent("iris_conversations_backup_3.0.json")
        try FileManager.default.createDirectory(at: f.dir, withIntermediateDirectories: true)
        try Data("someone else's".utf8).write(to: file)
        f.defaults.set(Self.backupBytes, forKey: "iris_conversations_backup_3.0")
        let outcome = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir)
        #expect(outcome.failed == 1)
        #expect(try Data(contentsOf: file) == Data("someone else's".utf8))
        #expect(f.defaults.data(forKey: "iris_conversations_backup_3.0") == Self.backupBytes)
    }

    @Test("with the marker set it does nothing, unless this launch wrote a new backup")
    func markerRunsItOnce() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.defaults.set(true, forKey: LegacyBlobRetirement.marker)
        f.defaults.set(Self.backupBytes, forKey: "iris_conversations_backup_4.0")
        #expect(LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir) == LegacyBlobRetirement.Outcome())
        #expect(f.defaults.data(forKey: "iris_conversations_backup_4.0") == Self.backupBytes)
        let forced = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir, force: true)
        #expect(forced.moved.count == 1)
    }

    @Test("nothing to retire: no notice, no file, only the marker")
    func nothingToDo() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        f.defaults.set("x", forKey: "OTHER")
        let outcome = LegacyBlobRetirement.run(defaults: f.defaults, recoveredDirectory: f.dir)
        #expect(outcome == LegacyBlobRetirement.Outcome())
        #expect(LegacyBlobRetirement.notice(outcome) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.dir.path))
        #expect(Set(f.ownKeys.keys) == ["OTHER", LegacyBlobRetirement.marker])
    }
}

extension LegacyBlobRetirementTests {
    /// The launch's gate (`AppState.loadConversations` asks it): a store that didn't open or didn't load keeps the keys.
    @Test("it's due only after the on-disk store opened and loaded, and never on a --bench copy of the settings")
    func dueOnlyAfterALoadedStore() {
        #expect(LegacyBlobRetirement.isDue(storeOpened: true, loaded: true, volatileSettings: false))
        #expect(!LegacyBlobRetirement.isDue(storeOpened: false, loaded: true, volatileSettings: false), "the memory fallback")
        #expect(!LegacyBlobRetirement.isDue(storeOpened: true, loaded: false, volatileSettings: false), "loadAll threw")
        #expect(!LegacyBlobRetirement.isDue(storeOpened: true, loaded: true, volatileSettings: true))
    }
}
