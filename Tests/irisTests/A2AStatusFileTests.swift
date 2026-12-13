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
        #expect(A2AStatusCLI.run(paths: paths, now: now.addingTimeInterval(60)) == 2)
    }
}
