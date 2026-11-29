import Testing
import Foundation
@testable import IrisKit

/// #1412: the kept verdicts are held in memory, checked against their file on every call, and saved on a short
/// debounce; a hit never writes on its own. Counts, not clocks (#1460): a decode or an encode is the cost this pins.
@Suite("The guard's kept verdicts are cached and checked against their file (#1412)", .timeLimit(.minutes(1)))
struct GuardVerdictCacheTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
        func tick() { now = now.addingTimeInterval(1) }
    }

    private let clock = Clock()

    private func temp() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1412-\(UUID().uuidString).json")
    }

    /// Debounced past the test's life unless it says otherwise, so only `flush` saves.
    private func store(_ file: URL, capacity: Int = GuardVerdictStore.defaultCapacity,
                       debounce: TimeInterval? = 3600) -> GuardVerdictStore {
        let clock = clock
        return GuardVerdictStore(file: file, now: { clock.now }, version: { _, _ in "v" }, capacity: capacity, debounce: debounce)
    }

    private func entries(_ file: URL) -> [String: GuardVerdictStore.Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode([String: GuardVerdictStore.Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// Writes the file as another writer would (a person, a `--run-job`): a new file, so its stamp changes.
    private func write(_ list: [String: GuardVerdictStore.Entry], to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(list).write(to: file, options: .atomic)
    }

    @Test("hits decode the file once, and never write it on their own")
    func hitsDecodeOnceAndNeverWrite() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        kept.flush()
        let judged = clock.now
        for _ in 0..<100 { clock.tick(); #expect(kept.safeVerdict("k") != nil) }
        #expect(kept.decodes == 0 && kept.encodes == 1, "a hit read or wrote the file")
        #expect(entries(file)["k"]?.used == judged, "a hit wrote its own save")
        kept.flush()
        #expect(kept.encodes == 2 && entries(file)["k"]?.used == clock.now, "the hits rode the next save")
    }

    @Test("a flood of new verdicts is one encode, made on flush, with every verdict in it")
    func floodIsOneEncode() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        for i in 0..<500 { kept.recordSafe("k\(i)", tier2Skipped: false) }
        #expect(kept.encodes == 0 && kept.safeVerdict("k499") != nil, "held in memory until the save")
        kept.flush()
        #expect(kept.encodes == 1 && entries(file).count == 500)
    }

    @Test("a new verdict is saved by itself a debounce later")
    func debouncedSaveFires() async throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        store(file, debounce: 0.05).recordSafe("k", tier2Skipped: false)
        let deadline = TestClock.deadline(10)
        while entries(file).isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(entries(file)["k"] != nil)
    }

    @Test("a verdict deleted on disk isn't served, and a pending hit doesn't put it back")
    func deleteOnDiskWinsOverPendingHit() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        kept.recordSafe("other", tier2Skipped: false)
        kept.flush()
        clock.tick()
        #expect(kept.safeVerdict("k") != nil)   // a pending `used`
        var onDisk = entries(file)
        onDisk["k"] = nil
        try write(onDisk, to: file)
        #expect(kept.safeVerdict("k") == nil, "served a verdict deleted on disk")
        kept.flush()
        #expect(entries(file)["k"] == nil, "the pending hit resurrected it")
        #expect(entries(file)["other"] != nil)
    }

    @Test("the whole file deleted serves nothing")
    func fileDeletedServesNothing() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        kept.flush()
        try FileManager.default.removeItem(at: file)
        #expect(kept.safeVerdict("k") == nil)
    }

    @Test("a reload keeps another writer's verdicts and puts back this process's unsaved ones")
    func otherWriterIsKept() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("ours-saved", tier2Skipped: false)
        kept.flush()
        kept.recordSafe("ours-pending", tier2Skipped: false)
        store(file, debounce: nil).recordSafe("theirs", tier2Skipped: false)
        #expect(kept.safeVerdict("theirs") != nil && kept.safeVerdict("ours-pending") != nil)
        kept.flush()
        #expect(Set(entries(file).keys) == ["ours-saved", "ours-pending", "theirs"])
    }

    @Test("a forget is saved at once, so another process's next SAFE can't confirm a first SAFE a block dropped (dev-1)")
    func forgetIsSavedAtOnce() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false, runs: 2)   // unconfirmed
        kept.flush()
        kept.forget("k")   // a block
        #expect(entries(file)["k"] == nil, "the forget waited for the debounce")
        let other = store(file, debounce: nil)   // a `--run-job` beside the app
        other.recordSafe("k", tier2Skipped: false, runs: 2)
        #expect(other.safeVerdict("k") == nil, "another process confirmed the first SAFE the block dropped")
    }

    @Test("a flush re-reads the file first, so another process's forget since the last call isn't written back (dev-3)")
    func flushReloadsFirst() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        kept.flush()
        kept.recordSafe("x", tier2Skipped: false)   // pending
        store(file, debounce: nil).forget("k")   // another process's block
        kept.flush()
        #expect(entries(file)["k"] == nil, "the flush wrote back a verdict another process forgot")
        #expect(entries(file)["x"] != nil)
    }

    @Test("another process's forget landing just after this one's save is seen, not taken for this save (dev-3)")
    func forgetRightAfterSaveIsSeen() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        let other = store(file, debounce: nil)
        var fired = false
        kept.afterSaveForTesting = {
            guard !fired else { return }
            fired = true
            other.forget("k")   // between this save's rename and its stamp
        }
        kept.flush()
        #expect(fired && entries(file)["k"] == nil)
        #expect(kept.safeVerdict("k") == nil, "served a verdict another process forgot just after this save")
    }

    @Test("a forget whose save failed stays forgotten across a reload, and is saved by the next save")
    func failedForgetIsReapplied() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-1412-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("guard-verdicts.json")
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false, runs: 2)   // unconfirmed
        kept.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        kept.forget("k")   // a block, its save refused
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        #expect(entries(file)["k"] != nil, "the save wasn't refused, so this pins nothing")
        try write(entries(file), to: file)   // another writer's save, still holding k
        kept.recordSafe("k", tier2Skipped: false, runs: 2)
        #expect(kept.safeVerdict("k") == nil, "the forget was lost to the reload, and the next SAFE confirmed")
        kept.flush()
        #expect(entries(file)["k"]?.confirmed == false)
    }

    @Test("over the cap after a reload, a pending hit counts before the least recently served is dropped")
    func hitMergesBeforeEviction() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file, capacity: 2)
        kept.recordSafe("k0", tier2Skipped: false)
        clock.tick()
        kept.recordSafe("k1", tier2Skipped: false)
        kept.flush()
        clock.tick()
        #expect(kept.safeVerdict("k0") != nil)   // k1 is now the least recently served, in memory only
        clock.tick()
        store(file, debounce: nil).recordSafe("theirs", tier2Skipped: false)   // three on disk
        #expect(kept.safeVerdict("k0") != nil, "evicted on its on-disk use, before its pending hit counted")
        #expect(kept.safeVerdict("k1") == nil)
        kept.flush()
        #expect(Set(entries(file).keys) == ["k0", "theirs"])
    }

    @Test("a file that doesn't decode serves nothing")
    func corruptServesNothing() throws {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        kept.flush()
        try Data("{garbled".utf8).write(to: file)
        #expect(kept.safeVerdict("k") == nil)
    }

    @Test("a bounded flush saves what's pending")
    func boundedFlushSaves() {
        let file = temp(); defer { try? FileManager.default.removeItem(at: file) }
        let kept = store(file)
        kept.recordSafe("k", tier2Skipped: false)
        #expect(kept.flush(within: 0.5))
        #expect(entries(file)["k"] != nil)
    }
}
