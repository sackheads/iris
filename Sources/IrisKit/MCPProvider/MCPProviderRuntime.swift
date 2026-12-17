import Foundation
import os

/// The app's one composition root for the loopback MCP provider (#1067, Task 8). `start()` runs at
/// launch, and Settings → Guest access calls `apply()` when either switch changes (#1088 S0), so turning
/// the provider on starts it with no restart, and turning it off stops it and ends every guest session.
/// Settings and the server share one `ProviderTokenRegistry` (`registry()`), so a token issued there works
/// at once.
@MainActor
final class MCPProviderRuntime {
    static let shared = MCPProviderRuntime()

    /// Where the provider stands, so a person who turned the feature on can tell "not listening,
    /// and why" from "working" (#1080). Both start failures are deliberate fail-closed choices (a
    /// provider that cannot authenticate anyone, or cannot bind, must not half-start); this only
    /// makes them visible. Not a `DiagnosticEventRing` event: the ring is read through the very
    /// provider that failed to start.
    enum Status: Equatable, Sendable {
        /// The feature is off (the default), or `start()` has not run.
        case off
        case running(port: UInt16)
        case failed(Failure)
    }

    enum Failure: Equatable, Sendable {
        /// The token store could not be read, so no token can be trusted.
        case keychainLoad(String)
        /// The loopback listener could not bind (a port already in use, say).
        case bind(port: UInt16, reason: String)
    }

    private(set) var status: Status = .off
    private var server: IrisMCPProviderServer?
    /// Set across the awaited bind, so a second `start()` that arrives meanwhile does not build a
    /// second server (the `server == nil` guard alone is checked before the await).
    private var isStarting = false
    /// How many starts got past the guards and built a server; a test reads it.
    private(set) var startsBegun = 0
    /// The one token registry, shared by the server and Settings. Rebuilt only by `start()` after its Keychain
    /// load failed, never by a Settings read, so a refused item isn't asked again on every refresh.
    private var tokenRegistry: ProviderTokenRegistry?
    /// The guests the last start couldn't copy into the access-profile store: they have no roles until it can.
    private(set) var unmigratedGuests: [String] = []

    private let isEnabled: @MainActor () -> Bool
    private let guestSessionsEnabled: @MainActor () -> Bool
    private let makeRegistry: @MainActor () -> ProviderTokenRegistry
    private let configuredPort: @MainActor () -> UInt16
    private let artifactRoot: URL
    private let report: @MainActor (String) -> Void
    private let makeGuestRegistry: @MainActor () -> GuestSessionRegistry?
    /// The live guest sessions (#1066 Task 7); nil until `start()` has built the server.
    private(set) var guestSessions: GuestSessionRegistry?
    /// Runs guest turns for `iris_send`; nil until `start()` has built the server.
    private(set) var guestDriver: GuestSessionDriver?
    /// The driver the running server was handed; a test checks it is the one `start()` built.
    var serverGuestDriver: GuestSessionDriver? { server?.guestDriver }
    /// Test-only: the port each bind got, before the switch is read again. A test asks for port 0 and learns
    /// the real one here, so no other process can take it first (#1794). Nil in the app.
    var onBound: ((UInt16) -> Void)?

    /// Production defaults read the real settings, Keychain and home; a test injects its own.
    init(isEnabled: @escaping @MainActor () -> Bool = { ConfigManager.shared.mcpProviderEnabled },
         guestSessionsEnabled: @escaping @MainActor () -> Bool = { ConfigManager.shared.mcpGuestSessionsEnabled },
         makeRegistry: @escaping @MainActor () -> ProviderTokenRegistry = { ProviderTokenRegistry(accessPaths: .default) },
         configuredPort: @escaping @MainActor () -> UInt16 = { UInt16(clamping: ConfigManager.shared.mcpProviderPort) },
         artifactRoot: URL = IrisPaths.default.root.appendingPathComponent("mcp-provider-artifacts", isDirectory: true),
         report: @escaping @MainActor (String) -> Void = MCPProviderRuntime.logToConsole,
         makeGuestRegistry: @escaping @MainActor () -> GuestSessionRegistry? = {
             GuestSessionRegistry(state: AppState.shared, makeEngine: { IrisEngine.makeGuestEngine(state: $0, clientId: $1) })
         }) {
        self.isEnabled = isEnabled
        self.guestSessionsEnabled = guestSessionsEnabled
        self.makeRegistry = makeRegistry
        self.configuredPort = configuredPort
        self.artifactRoot = artifactRoot
        self.report = report
        self.makeGuestRegistry = makeGuestRegistry
    }

    /// One line per failure, readable in Console.app or `log stream --predicate 'subsystem ==
    /// "com.bnaylor.iris"'`, in every build. The subsystem matches the rest of the codebase.
    nonisolated private static let logger = Logger(subsystem: "com.bnaylor.iris", category: "mcp-provider")
    nonisolated static func logToConsole(_ line: String) { logger.error("\(line, privacy: .public)") }

    /// Call from `AppDelegate.applicationDidFinishLaunching`. A no-op when the feature is off.
    func start() async {
        guard isEnabled() else { return }
        guard server == nil, !isStarting else { return }
        isStarting = true
        startsBegun += 1
        defer { isStarting = false }

        // A start retries a registry whose Keychain load failed (the item may be readable now).
        if let existing = self.tokenRegistry, existing.keychainLoadError != nil { self.tokenRegistry = makeRegistry() }
        let tokenRegistry = registry()
        // A registry that failed to load its durable token store can authenticate nobody
        // correctly (every `clientId(forToken:)` lookup runs against whatever partial/empty
        // state construction left behind) — fail closed rather than silently start broken.
        if let loadError = tokenRegistry.keychainLoadError {
            fail(.keychainLoad(Self.summary(of: loadError)),
                 "MCP provider not started: the token store could not be read (\(Self.summary(of: loadError))), so no client can authenticate")
            return
        }

        let mailbox = ProviderMailbox(registry: tokenRegistry)
        let artifactStore = ProviderArtifactStore(root: artifactRoot, isRegistered: { tokenRegistry.isRegistered(clientId: $0) })
        let door = SelfReportDoor.live()
        let doorGate = ProviderRequestGate(registry: tokenRegistry, capacity: Self.doorGateCapacity, refillInterval: Self.refillInterval(forCapacity: Self.doorGateCapacity))
        let mailboxGate = ProviderRequestGate(registry: tokenRegistry, capacity: Self.mailboxGateCapacity, refillInterval: Self.refillInterval(forCapacity: Self.mailboxGateCapacity))
        let port = configuredPort()
        let guests = makeGuestRegistry()
        // #974 Task 16 S3: the guests' addressing reach comes from the access-profile store alone (#1088 S0),
        // read on every call; an old install's Keychain roles are copied in here, and the item is then deleted.
        let skipped = tokenRegistry.migrateRolesToAccessStore()
        unmigratedGuests = skipped
        if !skipped.isEmpty {
            report("MCP provider: guest roles for \(skipped.joined(separator: ", ")) were not copied into the access-profile store, so those guests have no roles until it can be")
        }
        guests?.state.guestRoleAllowlist = { tokenRegistry.guestRoles(forClientId: $0) }
        let driver = guests.map { registry in
            GuestSessionDriver(state: registry.state, registry: registry, mailbox: mailbox,
                               turnGate: ProviderRequestGate(registry: tokenRegistry, capacity: GuestSessionDriver.turnsPerHour,
                                                             refillInterval: GuestSessionDriver.turnRefillInterval),
                               // #1135: the day's count survives a restart.
                               spend: GuestSpendLedger(persistence: StoreGuestSpendPersistence(store: registry.state.store)),
                               report: { [report] in report("MCP provider: \($0)") })
        }

        let server = IrisMCPProviderServer(tokenRegistry: tokenRegistry, mailbox: mailbox, artifactStore: artifactStore,
                                           door: door, doorGate: doorGate, mailboxGate: mailboxGate, port: port,
                                           closeGuestSession: { clientId in
                                               await MainActor.run { guests?.close(clientId: clientId) }
                                               await driver?.forget(clientId: clientId)
                                           },
                                           guestDriver: driver)
        do {
            try await server.start()
            onBound?(server.boundPort ?? port)
            // Switched off while it bound: it never serves (#1088 S0).
            guard isEnabled() else {
                await server.stop()
                return
            }
            self.server = server
            guestSessions = guests
            guestDriver = driver
            guests?.startReaper()
            // #1417: an answer to a guest's Inbox item waits for this driver (the mailbox lives here, and a restart
            // emptied it), so the pending ones are filed now rather than at the next role change.
            if driver != nil { _ = guests?.state.redeliverInboxAnswers() }
            status = .running(port: server.boundPort ?? port)
        } catch {
            // Loopback-only, best-effort: a port already in use (another Iris process, or a
            // stale listener) must not block the rest of app launch, but it is no longer silent.
            fail(.bind(port: port, reason: Self.summary(of: error)),
                 "MCP provider not started: could not listen on 127.0.0.1:\(port) (\(Self.summary(of: error)))")
        }
    }

    private func fail(_ failure: Failure, _ line: String) {
        status = .failed(failure)
        report(line)
    }

    /// A bounded, secret-free description of an error: its domain and code, never a payload.
    static func summary(of error: Error) -> String {
        let ns = error as NSError
        return String("\(ns.domain) \(ns.code)".prefix(120))
    }

    /// Call from `AppDelegate.applicationWillTerminate`, before `_exit`.
    func stop() async {
        await server?.stop()
        guestSessions?.stopReaper()
        // A guest session does not outlive the runtime that served it.
        guestSessions?.closeAll()
        guestSessions = nil
        guestDriver = nil
        server = nil
        if case .running = status { status = .off }
    }

    /// The registry the server uses, or will use at its next start. Settings issues and revokes tokens and
    /// writes grants through this one, so the running server's cache sees them at once. Built once; only
    /// `start()` replaces one whose load failed.
    func registry() -> ProviderTokenRegistry {
        if let tokenRegistry { return tokenRegistry }
        let made = makeRegistry()
        tokenRegistry = made
        return made
    }

    /// Brings the provider in line with its two switches (#1088 S0): on starts it, off stops it (no listener,
    /// so no token works) and closes every guest session; guest sessions off closes them too.
    func apply() async {
        if isEnabled() {
            await start()
            if !guestSessionsEnabled() { guestSessions?.closeAll() }
        } else {
            if server != nil { await stop() }
            status = .off
        }
    }

    /// Revokes `clientId`: through the server's one teardown path when it runs (which also ends its session and
    /// purges what it left), and in the registry alone when it doesn't.
    func revoke(clientId: String) async throws {
        if let server { try await server.revoke(clientId: clientId) } else { try registry().revokeToken(forClientId: clientId) }
    }

    /// Mirrors `AppState.sweepArtifacts`'s own cadence (called beside it in
    /// `IrisEngine.applyRetention(ledger:)`). A no-op when the provider was never started.
    func sweepExpired() async {
        await server?.sweepExpired()
    }

    /// Sustained requests per minute before each gate refuses — distinct budgets (Task 3's
    /// Global Constraints: each gate's capacity is independent). `ProviderRequestGate`'s
    /// `refillInterval` is the time to refill *one* token, not the window `capacity` is spent
    /// over, so a 120/minute sustained rate needs one token every 1/120 of a minute, not
    /// `capacity: 120, refillInterval: .seconds(60)` (which refills to only 1/minute once the
    /// initial burst of 120 is spent).
    static let doorGateCapacity = 120
    static let mailboxGateCapacity = 60
    nonisolated static func refillInterval(forCapacity capacity: Int) -> Duration {
        .seconds(60) / capacity
    }
}
