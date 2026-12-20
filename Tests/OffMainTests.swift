import XCTest
@testable import Mitten

/// Mitten/Support/OffMain.swift: work off the main thread that follows its caller's cancellation.
final class OffMainTests: XCTestCase {
    private struct Failure: Error, Equatable {}

    @MainActor
    func testWorkRunsOffTheMainThread() async throws {
        let onMain = try await offMain { () throws -> Bool in Thread.isMainThread }
        XCTAssertFalse(onMain)
        let alsoOnMain = await offMain { Thread.isMainThread }
        XCTAssertFalse(alsoOnMain)
    }

    func testValuesAndErrorsComeBack() async throws {
        let value = try await offMain { () throws -> Int in 42 }
        XCTAssertEqual(value, 42)
        do {
            _ = try await offMain { () throws -> Int in throw Failure() }
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? Failure, Failure())
        }
        let result = await offMainResult { () throws -> Int in throw Failure() }
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(error as? Failure, Failure())
        guard case .success(7) = await offMainResult({ 7 }) else { return XCTFail("expected 7") }
    }

    func testCancellingTheCallerCancelsTheWork() async throws {
        let started = expectation(description: "started")
        let waiter = Task {
            try await offMain { () throws -> Int in
                started.fulfill()
                while true {
                    try Task.checkCancellation()
                    usleep(1_000)
                }
            }
        }
        await fulfillment(of: [started], timeout: 10)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
