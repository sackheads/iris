import Foundation
import Testing
@testable import IrisKit

/// #1729 S1: the a2a status file another process reads, and `iris --a2a-status`.
@Suite("A2A status file and --a2a-status (#1729 S1)")
struct A2AStatusFileTests {
    private func home() throws -> IrisPaths {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return IrisPaths(root: root)
    }

    @Test("it's written mode 600 in a 700 folder, replaced whole, and reads back as written")
    func writtenPrivately() throws {
        let paths = try home(); defer { try? FileManager.default.removeItem(at: paths.root) }
        var stats = A2AStats.Snapshot()
        stats.state = "open"
        stats.reconnects = 3
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        try A2AStatusFile.write(.init(pid: 42, updatedAt: at, stats: stats), to: paths.a2aStatusFile)
        stats.reconnects = 4
        try A2AStatusFile.write(.init(pid: 42, updatedAt: at, stats: stats), to: paths.a2aStatusFile)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.a2aStatusFile.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: paths.runDir.path)
        #expect((dir[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: paths.runDir.path)
        #expect(leftovers == ["a2a-status.json"], "no temporary file left: \(leftovers)")
        let data = try #require(FileManager.default.contents(atPath: paths.a2aStatusFile.path))
        #expect(try A2AStatusFile.read(data, now: at, isAlive: { _ in true }) == .live(.init(pid: 42, updatedAt: at, stats: stats)))
    }

    @Test("a file whose process is gone, or that stopped being updated, reads as stale, never live")
    func staleIsSaid() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let contents = A2AStatusFile.Contents(pid: 42, updatedAt: at, stats: .init())
        let data = try A2AStatusFile.encoder().encode(contents)
        #expect(try A2AStatusFile.read(data, now: at.addingTimeInterval(5), isAlive: { _ in true }) == .live(contents))
        // A quiet inbox writes only every `interval` (plus the timer's 5 s leeway): a file one write late, or two, is
        // still live, or a healthy app would read as stale between its writes (#1744).
        #expect(try A2AStatusFile.read(data, now: at.addingTimeInterval(2 * A2AStatusFile.interval + 5), isAlive: { _ in true }) == .live(contents))
        guard case .stale(_, let gone) = try A2AStatusFile.read(data, now: at, isAlive: { _ in false }) else {
            Issue.record("a dead pid read as live"); return
        }
        #expect(gone.contains("isn't running"))
        guard case .stale(_, let old) = try A2AStatusFile.read(data, now: at.addingTimeInterval(3 * A2AStatusFile.interval + 1), isAlive: { _ in true }) else {
            Issue.record("an old file read as live"); return
        }
        #expect(old.contains("not updated since"))
    }

    @Test("--a2a-status: no file is 1, a live one 0, a stale one 2")
    func cliExitCodes() throws {
        let paths = try home(); defer { try? FileManager.default.removeItem(at: paths.root) }
        #expect(A2AStatusCLI.run(paths: paths) == 1)
        let now = Date()
        try A2AStatusFile.write(.init(pid: ProcessInfo.processInfo.processIdentifier, updatedAt: now, stats: .init()), to: paths.a2aStatusFile)
        #expect(A2AStatusCLI.run(paths: paths, now: now) == 0)
        #expect(A2AStatusCLI.run(paths: paths, now: now.addingTimeInterval(3 * A2AStatusFile.interval + 1)) == 2)
    }

    private func state(at url: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: url.path),
              let contents = try? A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: data) else { return nil }
        return contents.stats.state
    }

    /// Polls until `done`, failing the test at 5 s: the writer works on its own queue.
    private func waitFor(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = TestClock.deadline(5)
        var happened = done()
        while !happened, TestClock.now() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            happened = done()
        }
        if !happened { Issue.record("waited 5 s and it never happened", sourceLocation: sourceLocation) }
    }

    @Test("the writer writes at start and at once on a change, not at its next 30 s tick, and stopping leaves the last state (#1744)")
    func writesOnChange() async throws {
        let paths = try home(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let stats = A2AStats()
        let writer = A2AStatusWriter(stats: stats, url: paths.a2aStatusFile)
        stats.update { $0.state = "connecting" }
        writer.start()
        try await waitFor { state(at: paths.a2aStatusFile) == "connecting" }
        stats.update { $0.state = "open" }
        writer.writeNow()
        try await waitFor { state(at: paths.a2aStatusFile) == "open" }
        stats.update { $0.state = "stopped" }
        writer.stop()
        try await waitFor { state(at: paths.a2aStatusFile) == "stopped" }
        writer.remove()
    }

    @Test("after remove, nothing writes the file again: not a queued change, not the timer (#1744)")
    func nothingAfterRemove() async throws {
        let paths = try home(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let stats = A2AStats()
        let writer = A2AStatusWriter(stats: stats, url: paths.a2aStatusFile)
        writer.start()
        try await waitFor { state(at: paths.a2aStatusFile) != nil }
        writer.writeNow()
        writer.remove()
        #expect(!FileManager.default.fileExists(atPath: paths.a2aStatusFile.path), "remove waits for queued writes, then removes")
        writer.writeNow()
        writer.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!FileManager.default.fileExists(atPath: paths.a2aStatusFile.path), "written after the quit's removal")
    }

    @Test("Settings' times are local with an age; the file's and the CLI's stay UTC ISO-8601 (#1744)")
    func localTimes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let locale = Locale(identifier: "en_US")
        // 2027-01-15 20:00 UTC, 12:00 PM in Los Angeles: twelve minutes earlier is the same local day.
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 12 * 3600)
        let earlier = now.addingTimeInterval(-12 * 60)
        let today = A2AStats.localTime(earlier, now: now, calendar: calendar, locale: locale)
        var expected = Date.FormatStyle(date: .omitted, time: .standard, locale: locale, calendar: calendar)
        expected.timeZone = calendar.timeZone
        #expect(today.hasPrefix(earlier.formatted(expected)), "\(today)")
        #expect(today.contains("ago") && !today.contains("Z") && !today.contains("2027"), "\(today)")
        let lastWeek = A2AStats.localTime(now.addingTimeInterval(-6 * 86_400), now: now, calendar: calendar, locale: locale)
        #expect(lastWeek.contains("2027"), "another day shows its date: \(lastWeek)")
        #expect(A2AStats.localTime(nil, now: now) == "never")
        var s = A2AStats.Snapshot()
        s.connectedSince = earlier
        #expect(A2AStats.lines(s)[0] == "Connected since: \(ISO8601DateFormatter().string(from: earlier))", "the CLI's lines stay UTC")
    }
}
