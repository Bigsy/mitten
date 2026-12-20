import Foundation
import XCTest
@testable import Mitten

@MainActor
final class RequestStreamedTests: XCTestCase {
    private let session = "streamed-upload"

    private func event(_ type: FlowEvent.Kind, _ id: String, streamed: Bool? = nil) -> EventFrame {
        .event(FlowEvent(sessionID: session, type: type, flowID: id, method: "POST", url: "https://parcel.test/\(id)",
                         started: 1, ended: type == .request ? nil : 2, status: type == .response ? 201 : nil,
                         requestStreamed: streamed))
    }

    func testBufferedResponseSeedsOnlyAResponseBreakpointForAStreamedUpload() throws {
        let store = FlowStore()
        store.begin(session)
        var reader = FrameReader()
        let response = #"{"v":1,"sessionID":"streamed-upload","type":"response","flowID":"upload","status":413,"anyAppResponseBreakpointEligible":true}"#
        store.apply([event(.request, "upload", streamed: true)] + reader.feed(Data((response + "\n").utf8)),
                    from: session)
        let upload = try XCTUnwrap(store.flows["upload"])
        XCTAssertTrue(upload.canSeedAnyAppBreakpoint(.response, in: session))
        XCTAssertFalse(upload.canSeedAnyAppBreakpoint(.request, in: session))
        XCTAssertFalse(upload.canSeedAnyAppBreakpoint(.response, in: "another-session"))
        XCTAssertFalse(upload.canSeedAnyAppBreakpoint(.response, in: nil))
    }

    func testStreamedMarkerIsStickyShownAndKeptInSavedCaptures() throws {
        let store = FlowStore()
        store.begin(session)
        // A chunked upload is only known to stream at completion; later events never clear the marker.
        store.apply([event(.request, "upload"), event(.request, "small")], from: session)
        XCTAssertNil(store.flows["upload"]?.requestStreamed)
        store.apply([event(.request, "upload", streamed: true), event(.request, "small"),
                     event(.response, "upload"), event(.response, "small")], from: session)
        store.apply([event(.response, "upload", streamed: false)], from: session)
        let upload = try XCTUnwrap(store.flows["upload"])
        let small = try XCTUnwrap(store.flows["small"])
        XCTAssertEqual(upload.requestStreamed, true)
        XCTAssertNil(small.requestStreamed)

        XCTAssertEqual(TrafficInspector.streamedNote(for: upload),
                       "Streamed: forwarded while arriving, bypassing request breakpoints and mocks.")
        XCTAssertNil(TrafficInspector.streamedNote(for: small))

        let directory = try makeTemporaryDirectory()
        store.end()
        let saved = directory.appending(path: "Streamed.mitten")
        try store.snapshot().write(to: saved)
        let restored = FlowStore()
        try restored.restore(try CaptureFile.read(from: saved), name: saved.lastPathComponent)
        XCTAssertEqual(restored.flows["upload"]?.requestStreamed, true)
        XCTAssertNil(restored.flows["small"]?.requestStreamed)

        // A capture saved before the marker has no key and still opens.
        let old = directory.appending(path: "Old.mitten")
        try LegacyCaptureFileV1(target: nil, flows: [LegacyTrafficFlow(id: "old", method: "POST", url: "https://parcel.test/old",
                                                                       started: 1, ended: 2, status: 201)],
                                selectedID: "old", filter: "", scope: .all, evicted: 0, released: 0).write(to: old)
        XCTAssertFalse(try String(contentsOf: old, encoding: .utf8).contains("requestStreamed"))
        let reopened = FlowStore()
        try reopened.restore(try CaptureFile.read(from: old), name: old.lastPathComponent)
        XCTAssertEqual(reopened.flows["old"]?.statusText, "201")
        XCTAssertNil(reopened.flows["old"]?.requestStreamed)
    }
}
