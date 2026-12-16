import Foundation
import Testing
@testable import IrisKit

/// #1747 (Brian's (d)): the peer's principal shows in the clear where only the owner reads it, Settings and
/// `iris --a2a-status` (and the status file both read), and stays hashed in the unified log.
@Suite("A2A: the peer in the clear for the owner, hashed in the log (#1747)", .timeLimit(.minutes(1)))
struct A2APeerInTheClearTests {
    private static let deadline = A2AStats.Deadline(taskId: "clomp--0123456789ab", peer: "clomp", deadline: "2026-12-15T01:00:00Z",
                                                    when: "before it finished", at: Date(timeIntervalSince1970: 1_800_000_000))

    @Test("the last deadline that passed is a line of its own, naming the peer in the clear; none says so")
    func deadlineLine() {
        var s = A2AStats.Snapshot()
        #expect(A2AStats.lines(s).contains("Last deadline passed: none"))
        s.lastDeadline = Self.deadline
        let line = A2AStats.lines(s).first { $0.hasPrefix("Last deadline passed:") }
        #expect(line == "Last deadline passed: task clomp--0123456789ab with clomp, deadline 2026-12-15T01:00:00Z, before it finished, at 2027-01-15T08:00:00Z")
    }

    /// #1770: the deadline is a moment like the line's `at`, so Settings shows it local with an age and the CLI in UTC,
    /// rather than the stored RFC 3339 string the owner had to convert.
    @Test("the deadline is shown through the line's time: local with an age in Settings, UTC in the CLI, as written if unparseable")
    func deadlineThroughTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let locale = Locale(identifier: "en_US")
        // 2027-01-15 20:00 UTC, 12:00 PM in Los Angeles; the deadline was twelve minutes earlier.
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 12 * 3600)
        let due = now.addingTimeInterval(-12 * 60)
        func line(_ deadline: String, settings: Bool) -> String? {
            var s = A2AStats.Snapshot()
            s.lastDeadline = .init(taskId: "clomp--0123456789ab", peer: "clomp", deadline: deadline, when: "before it finished", at: now)
            let lines = settings ? A2AStats.lines(s, time: { A2AStats.localTime($0, now: now, calendar: calendar, locale: locale) })
                                 : A2AStats.lines(s)
            return lines.first { $0.hasPrefix("Last deadline passed:") }
        }
        var clock = Date.FormatStyle(date: .omitted, time: .standard, locale: locale, calendar: calendar)
        clock.timeZone = calendar.timeZone
        // As Iris writes it, with fractional seconds, and with an offset: each is the same moment.
        for stored in ["2027-01-15T19:48:00Z", "2027-01-15T19:48:00.000Z", "2027-01-15T11:48:00-08:00"] {
            let settings = try #require(line(stored, settings: true))
            #expect(settings.contains("deadline \(due.formatted(clock)) (") && settings.contains("ago), before it finished"), "\(settings)")
            #expect(!settings.contains(stored), "not the stored string: \(settings)")
            #expect(line(stored, settings: false)?.contains("deadline 2027-01-15T19:48:00Z, before it finished") == true, "the CLI's is UTC")
        }
        for unparseable in ["tomorrow-ish", ""] {
            #expect(line(unparseable, settings: true)?.contains("deadline \(unparseable), before it finished") == true)
            #expect(line(unparseable, settings: false)?.contains("deadline \(unparseable), before it finished") == true)
        }
    }

    /// #1779: in Settings the deadline's own age repeated `at`'s, seconds apart, so it's a clock time there and the line
    /// says how late the deadline was seen to pass. The CLI's line is #1770's, byte for byte.
    @Test("Settings: the deadline as a clock time and how late it was seen; the CLI's line unchanged", arguments: [
        (3.0, "3 s"), (2 * 3600 + 5 * 60.0, "2 h 5 min"),
    ])
    func deadlineGapInSettings(_ late: TimeInterval, _ said: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let locale = Locale(identifier: "en_US")
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 12 * 3600)
        let due = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15 08:00 UTC
        let stored = "2027-01-15T08:00:00Z"
        var s = A2AStats.Snapshot()
        s.lastDeadline = .init(taskId: "clomp--0123456789ab", peer: "clomp", deadline: stored, when: "before it finished",
                               at: due.addingTimeInterval(late))
        let settings = A2AStats.lines(s, time: { A2AStats.localTime($0, now: now, calendar: calendar, locale: locale) },
                                      clock: { A2AStats.localClock($0, now: now, calendar: calendar, locale: locale) })
            .first { $0.hasPrefix("Last deadline passed:") }
        var clock = Date.FormatStyle(date: .omitted, time: .standard, locale: locale, calendar: calendar)
        clock.timeZone = calendar.timeZone
        let at = A2AStats.localTime(due.addingTimeInterval(late), now: now, calendar: calendar, locale: locale)
        #expect(settings == "Last deadline passed: task clomp--0123456789ab with clomp, deadline \(due.formatted(clock)), before it finished, \(said) after it, at \(at)")
        #expect(settings?.components(separatedBy: " ago)").count == 2, "one age, on at: \(settings ?? "")")
        let cli = A2AStats.lines(s).first { $0.hasPrefix("Last deadline passed:") }
        #expect(cli == "Last deadline passed: task clomp--0123456789ab with clomp, deadline \(stored), before it finished, at \(A2AStats.time(s.lastDeadline?.at))")
    }

    @Test("Settings: an unparseable deadline is shown as written, with no gap")
    func unparseableDeadlineHasNoGap() {
        var s = A2AStats.Snapshot()
        s.lastDeadline = .init(taskId: "clomp--0123456789ab", peer: "clomp", deadline: "tomorrow-ish", when: "before it ran",
                               at: Date(timeIntervalSince1970: 1_800_000_000))
        let line = A2AStats.lines(s, time: { _ in "AT" }, clock: { _ in "CLOCK" }).first { $0.hasPrefix("Last deadline passed:") }
        #expect(line == "Last deadline passed: task clomp--0123456789ab with clomp, deadline tomorrow-ish, before it ran, at AT")
    }

    @Test("the gap is whole seconds, minutes or hours, and none when the deadline was seen before it", arguments: [
        (0.4, "0 s"), (3.0, "3 s"), (59.4, "59 s"), (60.0, "1 min"), (3599.0, "59 min"), (3600.0, "1 h"),
        (3 * 3600 + 120.0, "3 h 2 min"), (-5.0, nil),
    ] as [(TimeInterval, String?)])
    func gapUnits(_ seconds: TimeInterval, _ said: String?) {
        #expect(A2AStats.gap(seconds) == said)
    }

    @Test("A2ALog.deadlinePassed keeps it in the stats it's given, stamped with their clock")
    func keptInStats() {
        let stats = A2AStats()
        let at = Date(timeIntervalSince1970: 1_900_000_000)
        stats.now = { at }
        A2ALog.deadlinePassed(.init(taskId: "rune--cccccccccccc", peer: "rune", deadline: "2026-12-15T01:00:00Z", when: "before it ran"), stats: stats)
        #expect(stats.snapshot.lastDeadline == .init(taskId: "rune--cccccccccccc", peer: "rune", deadline: "2026-12-15T01:00:00Z",
                                                     when: "before it ran", at: at))
    }

    @Test("the status file carries it, mode 600 under the home, and `iris --a2a-status` prints the peer in the clear")
    func statusFileAndCLI() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-clear-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = IrisPaths(root: root)
        var s = A2AStats.Snapshot()
        s.lastDeadline = Self.deadline
        let contents = A2AStatusFile.Contents(pid: 42, updatedAt: Date(timeIntervalSince1970: 1_800_000_000), stats: s)
        try A2AStatusFile.write(contents, to: paths.a2aStatusFile)
        let mode = try FileManager.default.attributesOfItem(atPath: paths.a2aStatusFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600, "the owner's own: it names who Iris talks to")
        #expect(paths.a2aStatusFile.path.hasPrefix(root.path), "under the home")
        let data = try #require(FileManager.default.contents(atPath: paths.a2aStatusFile.path))
        #expect(try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: data).stats.lastDeadline == Self.deadline)
        #expect(A2AStatusCLI.render(contents).contains("with clomp, deadline 2026-12-15T01:00:00Z"))
    }

    @Test("a status file written before the field still reads, with no deadline")
    func olderFileReads() throws {
        var json = try JSONSerialization.jsonObject(with: A2AStatusFile.encoder().encode(
            A2AStatusFile.Contents(pid: 42, updatedAt: Date(), stats: .init()))) as! [String: Any]
        var stats = json["stats"] as! [String: Any]
        stats.removeValue(forKey: "lastDeadline")
        json["stats"] = stats
        let decoded = try A2AStatusFile.decoder().decode(A2AStatusFile.Contents.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.stats.lastDeadline == nil)
    }

    /// The gateway's own failure on the deadline (unsigned, from `a2a-gateway`), as `A2AClientTests` streams it.
    private static func deadlineExpired(taskId: String) -> String {
        let frame = #"{"protocol":"a2a-jetstream/0.4","envelopeId":"sup-1","taskId":"\#(taskId)","ts":"\#(A2AClient.rfc3339(Date()))","from":{"session":"a2a-gateway","profile":"a2a-gateway"},"to":null,"identity":null,"authority":null,"kind":"status-update","payload":{"taskId":"\#(taskId)","status":{"state":"failed","message":{"role":"agent","messageId":"sup-x","parts":[{"kind":"text","text":"TaskDeadlineExpired"}]}},"final":true}}"#
        return "id: 7\nevent: status-update\ndata: \(frame)\n\n: keepalive\n\n"
    }

    /// Accepts the send and answers the follow with the gateway's deadline failure. Built outside the `@MainActor` test, so
    /// the loader's thread can call it.
    private static func gateway(_ task: A2AInboxTests.Box<String?>) -> @Sendable (URLRequest) throws -> (HTTPURLResponse, Data) {
        { request in
            let body = try #require(request.bodyData.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            func reply(_ type: String, _ text: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, Data(text.utf8))
            }
            if body["method"] as? String == "message/send" {
                let frame = try JSONSerialization.data(withJSONObject: try #require((body["params"] as? [String: Any])?["frame"]))
                let id = try A2AEnvelope.decode(try A2AWireFrame.parts(from: frame).envelopeBytes).taskId ?? ""
                task.value = id
                return reply("application/json", #"{"jsonrpc":"2.0","id":"\#(body["id"] as? String ?? "")","result":{"kind":"task","id":"\#(id)","status":{"state":"submitted"}}}"#)
            }
            return reply("text/event-stream", deadlineExpired(taskId: try #require(task.value)))
        }
    }

    /// `/a2a`'s client on the fake gateway, made off the main actor as the ask makes it.
    private static func client(session: URLSession, registry: PeerKeyRegistry) -> @Sendable () throws -> A2AClient {
        let iris = IrisSigningKey()
        return {
            var client = A2AClient(transport: A2ATransport(baseURL: URL(string: "https://gateway.test")!, bearerToken: "t", session: session),
                                   principal: "iris-dev", signingKey: { iris }, registry: registry)
            // The gateway's unsigned failure is only a hint (#1761), so the ask runs to its bound: on an uptime that moves
            // only when it pauses, that's at once.
            let uptime = A2AClientTests.FakeUptime()
            client.clock = uptime.clock
            client.pause = { uptime.pause($0) }
            return client
        }
    }

    @MainActor
    @Test("an /a2a ask that ends on its deadline leaves the peer, in the clear, in the app's stats")
    func askThroughTheComposer() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("iris-a2a-clear-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        _ = state.createNewConversation(isBackground: false, select: true)
        let task = A2AInboxTests.Box<String?>(nil)
        let scoped = MockURLProtocol.scopedSession(Self.gateway(task))
        defer { scoped.remove() }
        state.a2aClient = Self.client(session: scoped.session,
                                      registry: PeerKeyRegistry(paths: IrisPaths(root: root.appendingPathComponent("peers"))))
        state.sendMessage("/a2a ask clomp hello")
        let deadline = TestClock.deadline(10)
        while state.a2aStats.snapshot.lastDeadline == nil, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let kept = try #require(state.a2aStats.snapshot.lastDeadline)
        #expect(kept.peer == "clomp" && kept.when == "at the gateway (TaskDeadlineExpired)", "\(kept)")
        #expect(kept.taskId == task.value)
        // #1761 (the minder's review): while it waited, the conversation showed the gateway's word as a progress line.
        let shown = state.conversations.first { $0.id == state.selectedConversationId }?.messages.map(\.content) ?? []
        #expect(shown.contains { $0.hasPrefix("A2A · clomp · waiting") && $0.contains("TaskDeadlineExpired (unverified)") }, "\(shown)")
    }

    /// Every `\(…, privacy: …)` in `text`: its expression and its privacy, nested parentheses and string literals read
    /// through, so `\(peer.lowercased(), …)` and `\(String(describing: peer), …)` are seen whole (dev-2's review).
    static func interpolations(_ text: String) -> [(expr: String, privacy: String)] {
        let chars = Array(text)
        var found: [(String, String)] = []
        var i = 0
        while i + 1 < chars.count {
            guard chars[i] == "\\", chars[i + 1] == "(" else { i += 1; continue }
            var k = i + 2, depth = 1, quoted = false
            while k < chars.count, depth > 0 {
                if chars[k] == "\"" { quoted.toggle() } else if !quoted { depth += chars[k] == "(" ? 1 : chars[k] == ")" ? -1 : 0 }
                k += 1
            }
            let body = String(chars[(i + 2)..<max(i + 2, k - 1)])
            if let r = body.range(of: #",\s*privacy:\s*"#, options: [.regularExpression, .backwards]) {
                found.append((String(body[..<r.lowerBound]), String(body[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            i += 2
        }
        return found
    }

    /// Words that name who Iris talks to: a peer, an addressee, a profile or session, the token's owner, this Iris's own.
    static let namesSomeone = try! NSRegularExpression(
        pattern: #"peer|principal|addressee|addressed|profile|owner|sender|session|signer|identity|\bfrom\b"#, options: [.caseInsensitive])

    @Test("the scan reads whole interpolations and flags every shape that names someone", arguments: [
        (#"\(held.peer, privacy: .public)"#, true), (#"\(envelope.fromProfile, privacy: .public)"#, true),
        (#"\(e.from.profile, privacy: .public)"#, true), (#"\(String(describing: peer), privacy: .public)"#, true),
        (#"\(peer.lowercased(), privacy: .public)"#, true), (#"\(owner, privacy: .public)"#, true),
        (#"\(route.taskId, privacy: .public)"#, false), (#"\(held.peer, privacy: .private(mask: .hash))"#, false),
        (#"\(reason.prefix(3), privacy: .public)"#, false),
    ])
    func scanShapes(_ line: String, _ flagged: Bool) throws {
        let found = Self.interpolations("log(\"x \(line) y\")")
        let one = try #require(found.first, "\(line)")
        #expect(found.count == 1)
        let names = Self.namesSomeone.firstMatch(in: one.expr, range: NSRange(one.expr.startIndex..., in: one.expr)) != nil
        #expect((one.privacy.hasPrefix(".public") && names) == flagged, "\(one)")
    }

    /// The unified log reaches any process of the user and every sysdiagnose, so a principal is logged hashed, and an edit
    /// that logs one `.public` fails here. A pin on the source, as the log can't be read back in a test. Inverted, so a
    /// spelling nobody listed still has to clear it: every public interpolation is checked for a name (dev-2's review).
    @Test("no a2a log line names a peer, an addressee or a principal in public; those that name one hash it")
    func logHashesPrincipals() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IrisKit/A2A")
        let files = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            .filter { $0.pathExtension == "swift" }
        #expect(files.count >= 10, "found the a2a sources: \(files.count)")
        var publics = 0, hashed = 0
        for file in files {
            for (expr, privacy) in Self.interpolations(try String(contentsOf: file, encoding: .utf8)) {
                let names = Self.namesSomeone.firstMatch(in: expr, range: NSRange(expr.startIndex..., in: expr)) != nil
                if privacy.hasPrefix(".public") {
                    publics += 1
                    #expect(!names, "\(file.lastPathComponent): \(expr) is public")
                } else if names {
                    #expect(privacy == ".private(mask: .hash)", "\(file.lastPathComponent): \(expr) is \(privacy)")
                    hashed += 1
                }
            }
        }
        #expect(publics >= 20 && hashed >= 6, "the scan saw the lines it pins: \(publics) public, \(hashed) hashed")
    }
}
