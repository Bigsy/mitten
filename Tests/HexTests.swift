import CryptoKit
import XCTest
@testable import Mitten

/// Mitten/Support/Hex.swift: byte sequences as hex, and the lowercase hex checks.
final class HexTests: XCTestCase {
    func testHexMatchesTheFormatterItReplaces() {
        let bytes = (0...255).map(UInt8.init)
        XCTAssertEqual(bytes.hex(), bytes.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(bytes.hex(uppercase: true), bytes.map { String(format: "%02X", $0) }.joined())
        XCTAssertEqual([UInt8]().hex(), "")
        XCTAssertEqual(Data([0x00, 0x0f, 0xf0, 0xff]).hex(), "000ff0ff")
        XCTAssertEqual(Data([0xab]).hex(uppercase: true), "AB")
    }

    func testHexOfADigest() {
        let digest = SHA256.hash(data: Data("abc".utf8))
        XCTAssertEqual(digest.hex(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertTrue(digest.hex().isLowercaseSHA256)
    }

    func testLowercaseHexChecksLengthAndDigits() {
        XCTAssertTrue(String(repeating: "0123456789abcdef", count: 4).isLowercaseSHA256)
        XCTAssertFalse(String(repeating: "0123456789ABCDEF", count: 4).isLowercaseSHA256)
        XCTAssertFalse(String(repeating: "a", count: 63).isLowercaseSHA256)
        XCTAssertFalse(String(repeating: "a", count: 65).isLowercaseSHA256)
        XCTAssertFalse((String(repeating: "a", count: 63) + "g").isLowercaseSHA256)
        // Counted in UTF-8 bytes, so a multi-byte character never passes for a digit.
        XCTAssertFalse((String(repeating: "a", count: 62) + "é").isLowercaseSHA256)
        XCTAssertTrue(String(repeating: "f", count: 40).isLowercaseHex(length: 40))
        XCTAssertFalse(String(repeating: "f", count: 40).isLowercaseHex(length: 64))
        XCTAssertTrue("".isLowercaseHex(length: 0))
    }
}
