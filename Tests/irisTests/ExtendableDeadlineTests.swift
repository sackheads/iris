import Testing
import Foundation
@testable import IrisKit

/// #1713: a `withTimeout` bound the work can push later while it runs, never earlier.
@Suite("A deadline the bounded work can move out (#1713)", .timeLimit(.minutes(1)))
struct ExtendableDeadlineTests {
    @Test("work that moves the deadline out finishes past the first bound")
    func extendedWorkFinishes() async throws {
        let deadline = ExtendableDeadline(seconds: 0.5)
        // The move runs on a queue of its own, as the timer does, never on the cooperative pool or a
        // global queue: either can be held past the first bound by blocking work, and on CI's serial
        // run a move from inside the work landed after the timer had fired (#1812). It is queued
        // before `withTimeout`, which arms the timer without suspending, so the move reschedules it.
        DispatchQueue(label: "iris.test.extend").asyncAfter(deadline: .now() + 0.05) {
            deadline.extend(toAtLeast: 30)
        }
        let started = TestClock.now()
        let value = try await withTimeout(seconds: 0.5, deadline: deadline) {
            try await Task.sleep(for: .seconds(1))
            return 7
        }
        #expect(value == 7)
        #expect(deadline.seconds >= 30)
        #expect(TestClock.seconds(since: started) > 0.5)
    }

    @Test("control: the same work without the move times out at the first bound")
    func unextendedWorkTimesOut() async {
        let deadline = ExtendableDeadline(seconds: 0.2)
        let started = TestClock.now()
        await #expect(throws: TimeoutError.self) {
            try await withTimeout(seconds: 0.2, deadline: deadline) {
                try await Task.sleep(for: .seconds(10))
                return 7
            }
        }
        // Far short of the work's 10 s, and far past the bound, since the throw reaches this task
        // only when the pool gives it a thread.
        #expect(TestClock.seconds(since: started) < 5)
    }

    @Test("a move to earlier than the deadline leaves it")
    func neverEarlier() {
        let deadline = ExtendableDeadline(seconds: 5)
        deadline.extend(toAtLeast: 0.1)
        #expect(abs(deadline.seconds - 5) < 0.01)
    }
}
