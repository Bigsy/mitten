import XCTest
@testable import Mitten

/// Mitten/Support/MessageSide.swift: body names, side titles and a flow's message by side.
final class MessageSideTests: XCTestCase {
    func testBodyFileNames() {
        XCTAssertEqual(BodySpool.bodyName(flowID: "f1", side: .request), "f1.request")
        XCTAssertEqual(BodySpool.bodyName(flowID: "f1", side: .response), "f1.response")
        XCTAssertTrue(BodySpool.isBodyName(BodySpool.bodyName(flowID: "f1", side: .request)))
        XCTAssertEqual(StoredRecord(flowID: "f2", side: .response, bytes: 1, complete: true).name, "f2.response")
    }

    func testSides() {
        XCTAssertEqual(StoredRecord.Side.allCases, [.request, .response])
        XCTAssertEqual(StoredRecord.Side.allCases.map(\.title), ["Request", "Response"])
        // The header column's side is the same type, persisted by the same raw values.
        XCTAssertEqual(TrafficHeaderColumn.Side.response.rawValue, "response")
    }

    func testDroppingBodyEvidenceClearsRecordsAndPreviewsOnBothSides() {
        var message = MessageSnapshot(headers: [Header("A", "1")])
        message.stored = StoredBody(bytes: 3, complete: true)
        message.streamPreview = BodyPreview(kind: .text, text: "abc", truncated: true)
        var flow = TrafficFlow(id: "f", request: message, response: message)
        flow.dropBodyEvidence()
        for side in StoredRecord.Side.allCases {
            XCTAssertNil(flow.message(side).stored)
            XCTAssertNil(flow.message(side).streamPreview)
            XCTAssertEqual(flow.message(side).headers, [Header("A", "1")])
        }
    }

    func testAFlowsMessageBySide() {
        let flow = TrafficFlow(id: "f", request: MessageSnapshot(headers: [Header("A", "1")]),
                               response: MessageSnapshot(headers: [Header("B", "2")]))
        XCTAssertEqual(flow.message(.request).headers, [Header("A", "1")])
        XCTAssertEqual(flow.message(.response).headers, [Header("B", "2")])
    }
}
