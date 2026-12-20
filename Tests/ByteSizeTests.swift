import XCTest
@testable import Mitten

/// Mitten/Support/ByteSize.swift: the one byte-size format.
final class ByteSizeTests: XCTestCase {
    func testBytes() {
        XCTAssertEqual(ByteSize.text(0), "0 bytes")
        XCTAssertEqual(ByteSize.text(1), "1 byte")
        XCTAssertEqual(ByteSize.text(1023), "1023 bytes")
        XCTAssertEqual(ByteSize.text(Int64(512), compactBytes: true), "512 B")
        XCTAssertEqual(ByteSize.text(Int64(2048), compactBytes: true), "2 KiB")
    }

    func testRounding() {
        XCTAssertEqual(ByteSize.text(1024), "1 KiB")
        XCTAssertEqual(ByteSize.text(1536), "1.5 KiB")
        XCTAssertEqual(ByteSize.text(10 * 1024 - 52), "9.9 KiB")
        XCTAssertEqual(ByteSize.text(10 * 1024), "10 KiB")
        XCTAssertEqual(ByteSize.text(812 * 1024), "812 KiB")
        XCTAssertEqual(ByteSize.text(4 << 20), "4 MiB")
        XCTAssertEqual(ByteSize.text(Int(4.6 * 1_048_576)), "4.6 MiB")
        XCTAssertEqual(ByteSize.text(Int(37.5 * 1_048_576)), "38 MiB")
        XCTAssertEqual(ByteSize.text(Int(1.2 * 1_073_741_824)), "1.2 GiB")
    }

    func testAValueThatRoundsTo1024MovesUpAUnit() {
        // BUG-6: these printed "1024 KiB" and "1024 MiB".
        XCTAssertEqual(ByteSize.text(1_048_575), "1 MiB")
        XCTAssertEqual(ByteSize.text(1_048_576 - 512), "1 MiB")
        XCTAssertEqual(ByteSize.text((1 << 30) - 1), "1 GiB")
        XCTAssertEqual(ByteSize.text(1023 * 1024 + 511), "1023 KiB")
        XCTAssertEqual(ByteSize.text(Int64(1) << 40), "1024 GiB", "GiB is the largest unit")
    }

    func testTheOlderNamesUseIt() {
        XCTAssertEqual(BodyText.size(1_048_575), "1 MiB")
        XCTAssertEqual(StoredBody.size(64 << 20), "64 MiB")
        XCTAssertEqual(TrafficRow.byteCount(58 * 1024), "58 KiB")
        XCTAssertEqual(TrafficRow.byteCount(51), "51 B")
    }
}
