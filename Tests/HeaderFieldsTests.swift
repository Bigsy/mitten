import XCTest
@testable import Mitten

/// Mitten/Support/HeaderFields.swift: tokens, values, header lines and lookups.
final class HeaderFieldsTests: XCTestCase {
    func testTokens() {
        XCTAssertTrue(Header.isToken("Content-Type"))
        XCTAssertTrue(Header.isToken("x!#$%&'*+-.^_`|~9"))
        XCTAssertFalse(Header.isToken(""))
        XCTAssertFalse(Header.isToken("Bad Name"))
        XCTAssertFalse(Header.isToken("Bad:Name"))
        XCTAssertFalse(Header.isToken("Naïve"))
    }

    func testValuesFitOnOneLine() {
        XCTAssertTrue(Header.isValidValue("text/plain; charset=utf-8\tx"))
        XCTAssertTrue(Header.isValidValue("caf\u{e9}"))
        XCTAssertTrue(Header.isValidValue(""))
        XCTAssertFalse(Header.isValidValue("a\nb"))
        XCTAssertFalse(Header.isValidValue("a\u{7f}"))
        XCTAssertFalse(Header.isValidValue("\u{100}"))
        XCTAssertFalse(Header.isValidValue("\u{0}"))
    }

    func testCapturedHeaderEqualityPreservesUnicodeSpelling() {
        XCTAssertNotEqual(Header("X-Name", "café"), Header("X-Name", "cafe\u{301}"))
        XCTAssertNotEqual(Header("X-é", "same"), Header("X-e\u{301}", "same"))
    }

    func testLinesParseAndRender() {
        XCTAssertEqual(Header(line: "Accept:  application/json \t"), Header("Accept", "application/json"))
        XCTAssertEqual(Header(line: "X-Time: 10:30"), Header("X-Time", "10:30"))
        XCTAssertEqual(Header(line: " Spaced : v"), Header(" Spaced ", "v"))
        XCTAssertEqual(Header(line: "Empty:"), Header("Empty", ""))
        XCTAssertNil(Header(line: "no colon"))
        let headers = [Header("A", "1"), Header("B", "2")]
        XCTAssertEqual(Header.lines(headers), "A: 1\nB: 2")
        XCTAssertEqual(Header.lines([]), "")
    }

    func testLookupsAndConnectionNominees() {
        let headers = [Header("Content-Type", "text/plain"), Header("connection", "Keep-Alive, X-Hop"),
                       Header("CONTENT-TYPE", "application/json"), Header("Connection", "close")]
        XCTAssertEqual(headers.first(named: "content-type")?.value, "text/plain")
        XCTAssertEqual(headers.last(named: "Content-Type")?.value, "application/json")
        XCTAssertNil(headers.first(named: "accept"))
        XCTAssertEqual(headers.connectionNominated, ["keep-alive", "x-hop", "close"])
    }
}
