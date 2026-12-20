import XCTest
@testable import Mitten

/// Mitten/Support/TextCharset.swift: the UTF-8 and ASCII spellings.
final class TextCharsetTests: XCTestCase {
    func testSpellings() {
        XCTAssertEqual(TextCharset("utf-8"), .utf8)
        XCTAssertEqual(TextCharset("utf8"), .utf8)
        XCTAssertEqual(TextCharset("us-ascii"), .ascii)
        XCTAssertEqual(TextCharset("ascii"), .ascii)
        XCTAssertNil(TextCharset("iso-8859-1"))
        XCTAssertNil(TextCharset("UTF-8"), "names arrive lowercased")
        XCTAssertNil(TextCharset(""))
    }

    func testNoDeclaredCharsetReadsAsUTF8() {
        XCTAssertEqual(TextCharset(declared: nil), .utf8)
        XCTAssertEqual(TextCharset(declared: "ascii"), .ascii)
        XCTAssertNil(TextCharset(declared: "utf-16"))
    }
}
