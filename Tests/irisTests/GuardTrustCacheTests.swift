import Testing
import Foundation
@testable import IrisKit

/// #1402: the trust list is held in memory, checked against its file on every call, and saved on a short debounce.
/// Counts, not clocks (#1460): a decode or an encode is the cost this pins.
@Suite("The guard trust list is cached and checked against its file (#1402)", .timeLimit(.minutes(1)))
struct GuardTrustCacheTests {
    private func temp() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1402-\(UUID().uuidString).json")
    }

    private func entries(_ file: URL) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
    }

    private func hash(_ text: String) -> String { GuardTrustStore.sha256(Data(text.utf8)) }

    /// Writes the list as another writer (a person, a `--run-job`) would: a new file, so its stamp changes.
    private func writeList(_ list: [String: String], to file: URL) throws {
        try JSONEncoder().encode(list).write(to: file, options: .atomic)
    }

    @Test("reads decode the list once, not once per read")
    func readsDecodeOnce() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        try writeList([hash("a"): "/x/a.md", hash("b"): "/x/b.md"], to: file)
        let store = GuardTrustStore(file: file)
        for _ in 0..<100 { #expect(store.isClean(Data("a".utf8))) }
        #expect(!store.isClean(Data("c".utf8)))
        #expect(store.decodes == 1)
    }

    @Test("a flood of writes is one encode, made on flush, with every record in it")
    func floodIsOneEncode() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: 60)
        for i in 0..<500 { store.recordCleanWrite(path: "/x/\(i).md", content: "note \(i)") }
        #expect(store.encodes == 0 && store.isClean(Data("note 499".utf8)), "held in memory until the save")
        store.flush()
        #expect(store.encodes == 1)
        #expect(entries(file).count == 500)
        // One entry per path: a rewrite of a path replaces its old hash.
        store.recordCleanWrite(path: "/x/0.md", content: "note 0, edited")
        store.flush()
        #expect(entries(file).count == 500 && !store.isClean(Data("note 0".utf8)))
    }

    /// dev-1's #1487 review: the same bytes at two paths, then one path rewritten, keeps the other's trust, as main did.
    @Test("rewriting one of two paths that held the same bytes keeps the other's trust")
    func sharedContentSurvivesRewrite() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: nil)
        store.recordCleanWrite(path: "/x/a.md", content: "X")
        store.recordCleanWrite(path: "/x/b.md", content: "X")
        store.recordCleanWrite(path: "/x/a.md", content: "Y")
        #expect(store.isClean(Data("X".utf8)), "b.md still holds X")
        #expect(entries(file) == [hash("X"): "/x/b.md", hash("Y"): "/x/a.md"])
    }

    @Test("the debounced save happens on its own, on a dispatch queue")
    func debouncedSaveFires() async throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: 0.05)
        store.recordCleanWrite(path: "/x/a.md", content: "a")
        let deadline = TestClock.deadline(10)
        while entries(file).isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(entries(file) == [hash("a"): "/x/a.md"])
    }

    @Test("an entry removed on disk is untrusted at the next read")
    func revocationOnDiskIsHonoured() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: nil)
        store.recordCleanWrite(path: "/x/a.md", content: "a")
        #expect(store.isClean(Data("a".utf8)))
        try writeList([:], to: file)
        #expect(!store.isClean(Data("a".utf8)), "the file no longer lists it, so neither does the cache")
    }

    /// The planner's #1402 row: a reload before a save re-applies only this process's pending records, so an entry the
    /// file dropped while a write was pending stays dropped.
    @Test("a revocation made while a write is pending survives the flush")
    func revocationWinsOverPendingFlush() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: 60)
        store.recordCleanWrite(path: "/x/a.md", content: "a")
        store.flush()
        store.recordCleanWrite(path: "/x/b.md", content: "b")   // pending
        try writeList([:], to: file)                              // "a" revoked by hand
        store.flush()
        #expect(entries(file) == [hash("b"): "/x/b.md"], "\(entries(file))")
        #expect(!store.isClean(Data("a".utf8)) && store.isClean(Data("b".utf8)))
    }

    /// dev-3's #1487 note: another writer's rename landing just after this one's must not be taken for this save.
    @Test("a revocation renamed in just after a save is still seen at the next read")
    func revocationRightAfterSaveIsSeen() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: nil)
        store.recordCleanWrite(path: "/x/a.md", content: "a")
        store.afterSaveForTesting = { [self] in try? writeList([:], to: file) }
        store.recordCleanWrite(path: "/x/b.md", content: "b")
        store.afterSaveForTesting = nil
        #expect(!store.isClean(Data("a".utf8)) && !store.isClean(Data("b".utf8)), "the revoked file was taken for this save")
    }

    @Test("another process's write is kept when this one saves")
    func otherWriterIsKept() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let app = GuardTrustStore(file: file, debounce: 60), job = GuardTrustStore(file: file, debounce: nil)
        app.recordCleanWrite(path: "/x/a.md", content: "a")
        job.recordCleanWrite(path: "/x/z.md", content: "z")
        app.flush()
        #expect(entries(file) == [hash("a"): "/x/a.md", hash("z"): "/x/z.md"])
        #expect(app.isClean(Data("z".utf8)), "and this process now trusts it too, as the file does")
    }

    @Test("a list that doesn't decode trusts nothing, and a later save keeps only this process's writes")
    func corruptListTrustsNothing() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        try Data("{not json".utf8).write(to: file)
        let store = GuardTrustStore(file: file, debounce: 60)
        #expect(!store.isClean(Data("a".utf8)))
        store.recordCleanWrite(path: "/x/w.md", content: "w")
        store.flush()
        #expect(entries(file) == [hash("w"): "/x/w.md"])
    }

    @Test("a bounded flush returns, and saves, when the lock is free")
    func boundedFlushSaves() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let store = GuardTrustStore(file: file, debounce: 60)
        store.recordCleanWrite(path: "/x/a.md", content: "a")
        #expect(store.flush(within: 0.5))
        #expect(entries(file) == [hash("a"): "/x/a.md"])
    }
}
