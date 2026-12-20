import XCTest
@testable import Mitten

/// Mitten/Support/PreviewFlags.swift: preview launch flags and their values.
final class PreviewFlagsTests: XCTestCase {
    func testFlagsAndValues() {
        let flags = PreviewFlags(["Mitten", "--preview", "--select", "order-17", "--startup-panel"])
        XCTAssertTrue(flags.contains("--preview"))
        XCTAssertFalse(flags.contains("--busy-fixture"))
        XCTAssertEqual(flags.value(after: "--select"), "order-17")
        XCTAssertNil(flags.value(after: "--startup-panel"), "nothing follows it")
        XCTAssertNil(flags.value(after: "--live-guide-preview"))
    }
}
