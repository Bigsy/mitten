import XCTest
@testable import Mitten

/// Mitten/Support/JSONBytes.swift: JSON whitespace, hex digits, UTF-8 lead bytes and the depth limit.
final class JSONBytesTests: XCTestCase {
    func testWhitespaceIsTheFourJSONBytes() {
        let whitespace = (0...255).map(UInt8.init).filter(JSONBytes.isWhitespace)
        XCTAssertEqual(whitespace, [9, 10, 13, 32])
    }

    func testHexDigits() {
        for (index, byte) in Array("0123456789abcdef".utf8).enumerated() {
            XCTAssertEqual(JSONBytes.hexDigit(byte), UInt8(index))
        }
        for (index, byte) in Array("ABCDEF".utf8).enumerated() {
            XCTAssertEqual(JSONBytes.hexDigit(byte), UInt8(index + 10))
        }
        let digits = Set("0123456789abcdefABCDEF".utf8)
        for byte in (0...255).map(UInt8.init) where !digits.contains(byte) {
            XCTAssertNil(JSONBytes.hexDigit(byte), "\(byte)")
        }
    }

    func testLeadByteWidthsMatchFoundation() {
        for byte in (0...255).map(UInt8.init) {
            let width = UTF8Bytes.width(lead: byte)
            switch byte {
            case 0..<0x80: XCTAssertEqual(width, 1)
            case 0x80...0xc1, 0xf5...0xff: XCTAssertNil(width, "\(byte)")
            default:
                // A lead byte followed by the smallest continuation it allows forms one scalar.
                let continuation: UInt8 = byte == 0xe0 ? 0xa0 : byte == 0xf0 ? 0x90 : 0x80
                let sequence = [byte] + Array(repeating: continuation, count: (width ?? 1) - 1)
                XCTAssertNotNil(String(bytes: sequence, encoding: .utf8), "\(byte)")
            }
        }
    }

    func testPreviewPrefixStopsBeforeASplitScalar() {
        let value = "aé€📦"
        for (limit, prefix) in ["", "a", "a", "aé", "aé", "aé", "aé€", "aé€", "aé€", "aé€", value].enumerated() {
            XCTAssertEqual(UTF8Bytes.prefix(value, limit: limit), prefix)
        }
        XCTAssertEqual(UTF8Bytes.prefix("e\u{301}", limit: 1), "e")
        XCTAssertEqual(UTF8Bytes.prefix("", limit: 0), "")
    }

    func testTheDepthLimit() {
        XCTAssertEqual(JSONLimits.depth, 64)
        XCTAssertEqual(JSONFormatter.depthLimit, JSONLimits.depth)
    }
}
