import XCTest
@testable import Mitten

/// Mitten/Support/WaitUntil.swift: a blocking poll with a deadline.
final class WaitUntilTests: XCTestCase {
    func testReturnsAsSoonAsTheConditionHolds() {
        var checks = 0
        let started = ContinuousClock.now
        XCTAssertTrue(waitUntil(started + .seconds(5), interval: .milliseconds(10)) {
            checks += 1
            return checks == 3
        })
        XCTAssertEqual(checks, 3)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    func testGivesUpAtTheDeadlineAfterCheckingAtLeastOnce() {
        var checks = 0
        let started = ContinuousClock.now
        XCTAssertFalse(waitUntil(started + .milliseconds(50), interval: .milliseconds(10)) {
            checks += 1
            return false
        })
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(50))
        XCTAssertGreaterThan(checks, 1)
        checks = 0
        XCTAssertFalse(waitUntil(started, interval: .seconds(10)) {
            checks += 1
            return false
        })
        XCTAssertEqual(checks, 1, "A passed deadline still checks once and never sleeps")
    }

    func testAnErrorFromTheConditionEndsTheWait() {
        struct Stop: Error {}
        XCTAssertThrowsError(try waitUntil(.now + .seconds(5), interval: .milliseconds(10)) { throw Stop() }) {
            XCTAssertTrue($0 is Stop)
        }
    }
}
