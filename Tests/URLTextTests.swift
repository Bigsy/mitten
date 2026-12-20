import XCTest
@testable import Mitten

/// Mitten/Support/URLText.swift: the whitespace test and the import entry limit.
final class URLTextTests: XCTestCase {
    func testWhitespace() {
        XCTAssertFalse("https://api.parcel.test/v1/orders?x=1".containsWhitespace)
        XCTAssertTrue("https://api.parcel.test/v1 orders".containsWhitespace)
        XCTAssertTrue("/v1/\torders".containsWhitespace)
        XCTAssertTrue("/v1/orders\n".containsWhitespace)
        XCTAssertTrue("/v1/\u{00A0}orders".containsWhitespace, "a no-break space counts")
        XCTAssertFalse("".containsWhitespace)
    }

    func testEntryLimit() {
        XCTAssertEqual(RequestImport.entryLimit, 2_000)
    }
}
