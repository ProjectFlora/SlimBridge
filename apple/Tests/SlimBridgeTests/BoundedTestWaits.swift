//
// Bounded waits shared by the Apple test suites: a bound on every await of
// a call the test expects to settle, so that a regression fails the test
// within the test deadline instead of hanging the CI job.
//

import Foundation
import os
import XCTest

/// The test bound fired: the call the test waits for never settled.
struct TestBoundExceeded: Error {}

/// A flag an observer task raises when a task settles: the way a test
/// observes that a task has completed without awaiting it, which would
/// suspend forever when the task never settles.
final class SettledFlag: @unchecked Sendable {
    private let settled = OSAllocatedUnfairLock<Bool>(initialState: false)

    var isSettled: Bool {
        settled.withLock { $0 }
    }

    func markSettled() {
        settled.withLock { $0 = true }
    }
}

/// Waits until the call `task` has settled, or fails after 5 seconds: a
/// bound on every await of a call the test expects to settle, so that a
/// regression fails the test instead of hanging the CI job.
///
/// Shared by the Apple test suites (the core sending tests, the API tests,
/// and the WebKit integration tests): a call whose timeout is disabled
/// (`.zero`) never settles on its own, so without this bound a shim that
/// regressed — for example, one that treats a missing receiver as a
/// successful delivery — would stall the CI job before the test could
/// assert its error.
@MainActor
func awaitSettled<T>(
    _ task: Task<T, any Error>,
    _ expectation: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> T {
    // An observer task raises the flag when the call settles: awaiting
    // `task.result` here would suspend forever when the call never
    // settles, which is exactly the regression this bounds.
    let flag = SettledFlag()
    Task.detached {
        _ = await task.result
        flag.markSettled()
    }
    let clock = ContinuousClock()
    let limit = clock.now.advanced(by: .seconds(5))
    while !flag.isSettled {
        guard clock.now < limit else {
            XCTFail("The call did not settle within 5 seconds: \(expectation)", file: file, line: line)
            throw TestBoundExceeded()
        }
        await Task.yield()
    }
    // Settled: the await below returns or throws at once.
    return try await task.value
}
