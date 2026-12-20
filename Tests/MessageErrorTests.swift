import XCTest
@testable import Mitten

/// Mitten/Support/MessageError.swift and the names that alias it.
final class MessageErrorTests: XCTestCase {
    func testTheMessageIsWhatTheUserReads() {
        let error: Error = MessageError("Choose a local JSON file.")
        XCTAssertEqual(error.localizedDescription, "Choose a local JSON file.")
        XCTAssertEqual((error as? LocalizedError)?.errorDescription, "Choose a local JSON file.")
        XCTAssertEqual(MessageError(message: "a"), MessageError("a"))
        XCTAssertNotEqual(MessageError("a"), MessageError("b"))
    }
}
