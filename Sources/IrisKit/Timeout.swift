import Foundation

struct TimeoutError: Error, Equatable {}

/// Runs `operation` with a wall-clock timeout, and returns at the deadline whether or not the
/// operation has finished: past `seconds` it throws `TimeoutError`, and cancelling the caller
/// throws `CancellationError` at once.
///
/// Either way the operation's task is cancelled, before this returns. That is all it is: work that
/// ignores cancellation (a native local-model inference, a bare `withCheckedContinuation`) keeps
/// running in the background after the deadline, and whatever it eventually returns or throws is
/// discarded. Work that must be *stopped*, not just abandoned, has to answer cancellation itself,
/// as `run_command` does by terminating its process.
///
/// Not a task group: a group does not return until every child has finished, so an operation
/// that ignored cancellation used to hold this for its whole duration (#345).
///
/// `deadline`, when given, is the bound instead of `seconds`, and the work may move it later while it runs (#1713).
func withTimeout<T: Sendable>(seconds: Double, deadline: ExtendableDeadline? = nil,
                              _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        // Unstructured on purpose, so nothing here waits for it; `Task {}` rather than detached
        // keeps the caller's priority and task-locals (the guard tiers' test seams ride on those).
        race.start(
            work: { Task { race.settle(await Result(awaiting: operation)) } },
            timer: {
                // A dispatch timer, not a `Task.sleep`: a sleeping task wakes only when a pool
                // thread is free, so a pool held by blocking work held the deadline with it, and
                // `run_command`'s kill with that (#372). This fires on a thread of its own, and
                // `settle` cancels the work from there — which runs its `onCancel` synchronously.
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "iris.timeout"))
                timer.setEventHandler { race.settle(.failure(TimeoutError())) }
                if let deadline { deadline.attach(timer) } else { timer.schedule(deadline: .now() + clampedSeconds(seconds)) }
                timer.resume()
                return timer
            })
        return try await race.wait()
    } onCancel: {
        race.settle(.failure(CancellationError()))
    }
}

private func clampedSeconds(_ seconds: Double) -> Double { min(max(0, seconds.isNaN ? 0 : seconds), 1e9) }

/// A `withTimeout` bound the work may push later, never earlier (#1713): a routed Vibecop call keeps its own bound, and only a
/// fallback to a cold Ollama stand-in moves it out, to the cold budget. On dispatch time, so a sleep doesn't count (#608).
final class ExtendableDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private let start = DispatchTime.now()
    private var deadline: DispatchTime
    private var timer: DispatchSourceTimer?

    init(seconds: Double) { deadline = start + clampedSeconds(seconds) }

    /// The bound as it stands, in seconds from its start.
    var seconds: Double { lock.withLock { Double(deadline.uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 } }

    /// Moves the deadline to `seconds` from now, if that is later than it is.
    func extend(toAtLeast seconds: Double) {
        lock.withLock {
            let later = DispatchTime.now() + clampedSeconds(seconds)
            guard later > deadline else { return }
            deadline = later
            timer?.schedule(deadline: later)
        }
    }

    /// Under the lock, so an extension can't land between reading the deadline and scheduling it.
    fileprivate func attach(_ timer: DispatchSourceTimer) {
        lock.withLock {
            self.timer = timer
            timer.schedule(deadline: deadline)
        }
    }
}

/// The first of result, deadline and caller cancellation wins; everything after it is dropped.
/// One lock-guarded outcome, so the continuation is resumed exactly once.
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<T, Error>?
    private var waiter: CheckedContinuation<T, Error>?
    private var work: Task<Void, Never>?
    private var timer: DispatchSourceTimer?

    /// Starts the work and the timer, unless the race is already settled — a caller cancelled
    /// before this point — in which case the operation never starts (no process spawned only to
    /// be killed). Under the lock, so `settle` cannot slip between the check and the hand-over;
    /// creating a `Task` does not run its body here, so the lock is never held across the
    /// operation, and a timer that fires at once waits in `settle` until the hand-over is done.
    func start(work: () -> Task<Void, Never>, timer: () -> DispatchSourceTimer) {
        lock.lock()
        defer { lock.unlock() }
        guard outcome == nil else { return }
        self.work = work()
        self.timer = timer()
    }

    func settle(_ result: Result<T, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let w = waiter, work = self.work, timer = self.timer
        waiter = nil; self.work = nil; self.timer = nil
        lock.unlock()
        // Cancel before resuming, so an operation that answers cancellation synchronously (a
        // process terminated in its handler) has been told by the time the caller moves on.
        work?.cancel()
        timer?.cancel()
        w?.resume(with: result)
    }

    func wait() async throws -> T {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            if let outcome {
                lock.unlock()
                c.resume(with: outcome)
            } else {
                waiter = c
                lock.unlock()
            }
        }
    }
}

private extension Result where Failure == Error {
    init(awaiting body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
