import Testing
import Foundation
import Network
@testable import IrisKit

/// A test client's connection to a loopback listener, ready, within `seconds` in all (#1340).
///
/// #1641: Network reports a connect that can't get a usable local port as `.waiting`, then waits for a path change
/// that never comes. EADDRINUSE: the 4-tuple is still in TIME_WAIT from an earlier connection the listener closed
/// (three consecutive listener ports about every 2,700 connects, measured). Network picks the same local port for the
/// same destination every time, so a plain retry collides again: a retry binds a local port `freeLoopbackPort` just
/// found free instead. EADDRNOTAVAIL: the ephemeral range is used up, so a retry waits a moment for it to drain. Both
/// stay within the one bound; any other `.waiting` runs to it, and a connect that never comes up says where it stuck.
func connectLoopback(port: UInt16, within seconds: Double = 10,
                     sourceLocation: SourceLocation = #_sourceLocation) async throws -> NWConnection {
    let deadline = TestClock.deadline(seconds)
    var localPort: UInt16?
    while true {
        let parameters = NWParameters.tcp
        if let localPort { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: localPort)!) }
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        let states = StateLog()
        let ready = Task<Void, any Error> {
            // hang-ok: [bounded] inside a Task awaited with value(of:within:)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumer = ConnectResumer(continuation)
                connection.stateUpdateHandler = { state in
                    states.set("\(state)")
                    switch state {
                    case .ready: resumer.resume()
                    case .failed(let error): resumer.resume(throwing: error)
                    case .cancelled: resumer.resume(throwing: CancellationError())
                    case .waiting(let error):
                        if let pause = localPortPause(error) { resumer.resume(throwing: LocalPortUnavailable(pause: pause)) }
                    default: break
                    }
                }
                connection.start(queue: .global())
            }
        }
        do {
            try await value(of: ready, within: max(TestClock.seconds(from: TestClock.now(), to: deadline), 0.1),
                            sourceLocation: sourceLocation)
            return connection
        } catch let unavailable as LocalPortUnavailable
                    where TestClock.seconds(from: TestClock.now(), to: deadline) > unavailable.pause {
            connection.cancel()
            try await Task.sleep(for: .seconds(unavailable.pause))
            localPort = try freeLoopbackPort()
        } catch {
            connection.cancel()
            if error is BoundedWaitTimeout || error is LocalPortUnavailable {
                Issue.record("the connect to 127.0.0.1:\(port) was left in \(states.last)", sourceLocation: sourceLocation)
            }
            throw error
        }
    }
}

/// How long to pause before a retry when `.waiting` is for want of a local port, or nil for any other wait.
func localPortPause(_ error: NWError) -> Double? {
    switch error {
    case .posix(.EADDRINUSE): return 0          // this 4-tuple is taken; another local port isn't
    case .posix(.EADDRNOTAVAIL): return 0.5     // the range is used up: TIME_WAIT has to drain
    default: return nil
    }
}

private struct LocalPortUnavailable: Error { let pause: Double }

private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "none"
    func set(_ state: String) { lock.withLock { value = state } }
    var last: String { lock.withLock { value } }
}

private final class ConnectResumer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }

    func resume() {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume()
    }

    func resume(throwing error: Error) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(throwing: error)
    }
}

/// #1641's reproduction, opt-in: `IRIS_LOOPBACK_STRESS=N` does what the refusal tests do N times: a fresh port-0
/// listener, a connect, a request it refuses, and the listener closing first, which leaves the TIME_WAIT on its side.
/// Connecting once, 40,000 hung in `.waiting` on EADDRINUSE in runs of three, the first at about 2,700; every connect
/// must now come up. Far more than that within TIME_WAIT's 30 s uses up the ephemeral range itself, which no retry
/// within the bound outlasts.
@Suite("loopback connects survive a local-port collision (#1641, opt-in)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["IRIS_LOOPBACK_STRESS"] != nil))
struct LoopbackConnectStressTests {
    @Test("every connect comes up")
    func everyConnectComesUp() async throws {
        let n = Int(ProcessInfo.processInfo.environment["IRIS_LOOPBACK_STRESS"] ?? "") ?? 6_000
        for _ in 0..<n {
            let listener = LoopbackHTTPListener(port: 0) { _ in .ok() }
            try await listener.start()
            defer { listener.stop() }
            let port = try #require(listener.boundPort)
            let connection = try await connectLoopback(port: port)
            let closed = Task<Void, any Error> {
                // hang-ok: [bounded] inside a Task awaited with value(of:within:)
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let resumer = ConnectResumer(continuation)
                    let refused = "POST / HTTP/1.1\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n"
                    connection.send(content: Data(refused.utf8), completion: .contentProcessed { _ in })
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in resumer.resume() }
                }
            }
            try await value(of: closed, within: 10)
            connection.cancel()
        }
    }
}
