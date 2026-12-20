import Foundation
import XCTest

/// Polling waits. Each fails the test when its condition still does not hold at the timeout, and returns
/// whether it held, so a caller can stop early.
@MainActor
extension XCTestCase {
    /// Polls every 10 ms, suspending in between so the main actor can run what the condition waits for.
    @discardableResult
    func eventually(_ description: String = "the condition", timeout: Duration = .seconds(3),
                    file: StaticString = #filePath, line: UInt = #line,
                    until condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !(try await condition()) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                XCTFail("Timed out after \(timeout) waiting for \(description)", file: file, line: line)
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Polls every millisecond without leaving the current thread, so work queued for the main actor
    /// stays queued while it waits.
    @discardableResult
    func spin(_ description: String = "the condition", timeout: Duration = .seconds(3),
              file: StaticString = #filePath, line: UInt = #line, until condition: () throws -> Bool) rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !(try condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out after \(timeout) waiting for \(description)", file: file, line: line)
                return false
            }
            usleep(1_000)
        }
        return true
    }
}
