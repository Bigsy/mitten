import XCTest
@testable import Mitten

/// Mitten/Support/MessageLimits.swift, and messages that read their limits from constants.
final class MessageLimitsTests: XCTestCase {
    func testTheLimits() {
        XCTAssertEqual(MessageLimits.headerCount, 128)
        XCTAssertEqual(MessageLimits.headerBytes, 32_768)
        XCTAssertEqual(MessageLimits.flowID, 256)
        XCTAssertEqual(MessageLimits.method, 128)
        XCTAssertEqual(MessageLimits.url, 65_536)
        XCTAssertEqual(CaptureFile.headerCountLimit, MessageLimits.headerCount)
        XCTAssertEqual(CaptureFile.headerBytesLimit, MessageLimits.headerBytes)
    }

    func testMessagesKeepTheirText() {
        XCTAssertEqual(HARImport.Problem.tooLarge.errorDescription, "HAR files must be no larger than 256 MiB.")
        XCTAssertEqual(CaptureFileError.tooLarge.errorDescription, "Mitten captures must be no larger than 4 GiB.")
        XCTAssertEqual(SavedFilterTransfer.Issue.tooLarge.errorDescription, "Saved filter transfer files must be 16 MiB or smaller.")
        XCTAssertEqual(MultipartForm.Problem.wireLimit.errorDescription, "Form Data has a 4 MiB wire size limit")
        XCTAssertEqual(MultipartForm.Problem.decodedLimit.errorDescription, "Form Data has a 4 MiB decoded size limit")
        XCTAssertEqual(MultipartForm.Problem.parts.errorDescription, "Form Data has a 128-part limit")
        XCTAssertEqual(MultipartForm.Problem.partHeaders.errorDescription, "Form Data has an 8 KiB header limit per part")
        XCTAssertEqual(MultipartForm.Problem.totalHeaders.errorDescription, "Form Data has a 64 KiB total part header limit")
    }

    func testLiveHeaderLimitsAreInclusiveAndMeasureUTF8() {
        let count = Array(repeating: Header("X", "v"), count: MessageLimits.headerCount)
        let text = String(repeating: "é", count: MessageLimits.headerBytes / 2 - 1)
        let bytes = [Header("X", text + "v")]
        for headers in [count, bytes] {
            let event = FlowEvent(sessionID: "s", type: .request, flowID: "f", request: .init(headers: headers))
            XCTAssertTrue(event.isValid)
        }
        for headers in [count + [Header("Y", "")], [Header("X", text + "é")]] {
            let event = FlowEvent(sessionID: "s", type: .request, flowID: "f", request: .init(headers: headers))
            XCTAssertFalse(event.isValid)
        }
    }
}
