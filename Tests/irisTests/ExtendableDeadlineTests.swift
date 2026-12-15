import Testing
import Foundation
@testable import IrisKit

/// #1713: a `withTimeout` bound the work can push later while it runs, never earlier.
@Suite("A deadline the bounded work can move out (#1713)", .timeLimit(.minutes(1)))
struct ExtendableDeadlineTests {
    @Test("work that moves the deadline out finishes past the first bound")
    func extendedWorkFinishes() async throws {
        let deadline = ExtendableDeadline(seconds: 0.2)
        let value = try await withTimeout(seconds: 0.2, deadline: deadline) {
            // After the timer is armed, so the move has to reschedule it (the reviews).
            try await Task.sleep(for: .milliseconds(50))
            deadline.extend(toAtLeast: 3)
            try await Task.sleep(for: .milliseconds(600))
            return 7
        }
        #expect(value == 7)
        #expect(deadline.seconds >= 3)
    }

    @Test("control: the same work without the move times out at the first bound")
    func unextendedWorkTimesOut() async {
        let deadline = ExtendableDeadline(seconds: 0.2)
        let started = TestClock.now()
        await #expect(throws: TimeoutError.self) {
            try await withTimeout(seconds: 0.2, deadline: deadline) {
                try await Task.sleep(for: .milliseconds(600))
                return 7
            }
        }
        #expect(TestClock.seconds(since: started) < 0.55)
    }

    @Test("a move to earlier than the deadline leaves it")
    func neverEarlier() {
        let deadline = ExtendableDeadline(seconds: 5)
        deadline.extend(toAtLeast: 0.1)
        #expect(abs(deadline.seconds - 5) < 0.01)
    }
}
