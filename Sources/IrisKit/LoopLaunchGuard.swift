import Foundation

/// #1424 (planner): the crash-loop guard for loops that resume after a relaunch. While a turn runs in such a loop's
/// conversation, its id is in `state/loop-turns-in-flight.json` in the home, written when the turn starts and again
/// when it ends, not on the debounced save, which a quick crash would beat. A clean quit removes the file, so one
/// left at the next launch names the loops whose last turn Iris never finished: those stay paused, so a turn that
/// crashes Iris can't crash it again on every launch.
@MainActor
final class LoopLaunchGuard {
    let url: URL
    private var inFlight: Set<UUID> = []

    init(paths: IrisPaths = .default) {
        url = paths.root.appendingPathComponent("state").appendingPathComponent("loop-turns-in-flight.json")
    }

    func turnStarted(_ id: UUID) { if inFlight.insert(id).inserted { write() } }
    func turnEnded(_ id: UUID) { if inFlight.remove(id) != nil { write() } }

    /// `applicationWillTerminate`: a clean quit, even mid-turn, resumes as usual next launch.
    func cleanQuit() {
        inFlight = []
        try? FileManager.default.removeItem(at: url)
    }

    /// The conversations whose loop turn the previous launch never ended. Read once, at launch; the file is gone after.
    func takeUnfinished() -> Set<UUID> {
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url), let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
        return Set(ids)
    }

    private func write() {
        guard !inFlight.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let ids = inFlight.sorted { $0.uuidString < $1.uuidString }
        try? JSONEncoder().encode(ids).write(to: url, options: .atomic)
    }
}

/// #1424: what a loop's conversation says about resuming after a relaunch.
enum LoopResume {
    static let turnedOnNotice = "This loop now resumes by itself after Iris relaunches (its first tick a minute or two in). `/loop resume-on-launch off` turns that off."
    static let turnedOffNotice = "This loop comes back paused after a relaunch again."
    static let notResumedNotice = "↻ Loop not resumed: Iris quit during its last turn. `/loop resume` starts it again."
    static func resumedNotice(firstTickIn seconds: Double) -> String {
        "↻ Resumed after relaunch (resume on launch is on): next tick in \(ConversationLoop.describe(seconds: seconds))."
    }
}
