import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ValueTraceSessionTests: BodyStoreTestCase {
    func testSelectionIsBoundedAndPreservesCaseAndInternalSpaces() {
        XCTAssertEqual(ValueTraceInput.normalized(" \t\"Order  A1\" \n"), "Order  A1")
        XCTAssertEqual(ValueTraceInput.normalized(#""parcel\u002d4821""#), "parcel-4821")
        XCTAssertEqual(ValueTraceInput.normalized(String(repeating: "📦", count: 64)), String(repeating: "📦", count: 64))
        for invalid in ["", " \t ", "\"\"", "a\nb", "a\u{202E}b", String(repeating: "📦", count: 65)] {
            XCTAssertNil(ValueTraceInput.normalized(invalid))
        }
    }

    func testSnapshotNavigatesAcrossHiddenRowsWithoutPersistingTheValue() async throws {
        let spool = try fixture.spool()
        let store = store(spool)
        let value = "parcel-4821"
        let prefix = String(repeating: "a", count: BodyPreview.limit)
        let payload = Data((prefix + " " + value).utf8)
        let saved = try spool.keep(payload, "source")
        let body = BodyPreview(kind: .text, text: prefix, truncated: true, mime: "text/plain", byteCount: payload.count)
        let original = FlowEvent(sessionID: session, type: .response, flowID: "source", method: "GET",
                                 url: "https://parcel.test/receipt", started: 1, ended: 2, status: 200,
                                 response: .init(body: body))
        let later = FlowEvent(sessionID: session, type: .response, flowID: "later", method: "POST",
                              url: "https://parcel.test/\(value)", started: 3, ended: 4, status: 201,
                              request: .init(headers: [.init("Authorization", "Bearer \(value)")]))
        store.apply([.event(original), stored([saved]), .event(later)], from: session)
        store.selectedID = "source"
        store.setFilter("method:GET")
        let source = try XCTUnwrap(store.selectedResponseReference)
        store.traceValue("\"\(value)\"", from: source)
        let trace = try XCTUnwrap(store.valueTrace)
        await trace.task?.value
        let result = try XCTUnwrap(trace.result)
        XCTAssertEqual(result.hits.map(\.location), [.responseBody, .url, .requestHeader(1)])
        XCTAssertEqual(store.snapshot().filter, "method:GET")
        XCTAssertEqual(store.visibleRows.map(\.id), ["source"])
        XCTAssertFalse(String(describing: result).contains(value))
        for hit in result.hits { XCTAssertFalse(ValueTraceView.label(hit.location).contains(value)) }

        trace.open(2, in: store)
        XCTAssertEqual(store.selectedID, "later")
        XCTAssertEqual(trace.destination?.location, .requestHeader(1))
        XCTAssertEqual(store.filter, "")
        let first = trace.destination?.revision
        trace.open(2, in: store)
        XCTAssertNotEqual(trace.destination?.revision, first)
        store.selectedID = "source"
        XCTAssertNil(trace.destination)
        store.dismissValueTrace()
        trace.open(1, in: store)
        XCTAssertEqual(store.selectedID, "source")
        XCTAssertNil(store.valueTrace)
    }

    func testParcelTraceFindsFiveLocationsAndRejectsEvictedMessage() async throws {
        let store = store(nil)
        PreviewFixture.seedTrace(store)
        let trace = try XCTUnwrap(store.valueTrace)
        await trace.task?.value
        let hits = try XCTUnwrap(trace.result?.hits)
        XCTAssertEqual(hits.map(\.location), [.responseBody, .url, .requestHeader(1), .requestBody,
                                             .webSocket(sequence: 7, fromClient: false)])
        XCTAssertTrue(hits.allSatisfy { $0.count == 1 })
        let socket = try XCTUnwrap(hits.last)
        trace.open(4, in: store)
        XCTAssertEqual(store.selectedID, "parcel-tracking")
        XCTAssertEqual(trace.destination?.location, socket.location)
        let frames: [EventFrame] = (8...264).map { sequence in
            let event = WebSocketEvent(kind: .text, sequence: sequence, timestamp: 1_900_000_000,
                                       fromClient: true, byteCount: 1, payload: Data([65]))
            return .event(.init(sessionID: session, type: .websocket, flowID: "parcel-tracking", webSocket: event))
        }
        store.apply([frames[0]], from: session)
        XCTAssertTrue(trace.canOpen(socket))
        store.apply(Array(frames.dropFirst()), from: session)
        XCTAssertFalse(trace.canOpen(socket))
        XCTAssertNil(trace.destination)
        trace.open(0, in: store)
        trace.open(4, in: store)
        XCTAssertEqual(store.selectedID, "trace-order")
    }

    func testRecordingKeepsItsFilterButOnlyCompleteBodiesRetainTheLateMatch() async throws {
        let spool = try fixture.spool()
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root))
        let store = capture.store
        defer { store.discardBodiesNow() }
        store.begin(session, bodies: spool)
        let prefix = String(repeating: " ", count: BodyPreview.limit)
        let wire = Data((prefix + #"{"order":"parcel-4821"}"#).utf8)
        let record = try spool.keep(wire, "created")
        let preview = BodyPreview(kind: .text, text: prefix, truncated: true, mime: "application/json",
                                  byteCount: wire.count)
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "created", method: "POST",
                                 url: "https://parcel.test/create", started: 1, ended: 2, status: 201,
                                 response: .init(body: preview))),
                     stored([record]),
                     .event(.init(sessionID: session, type: .response, flowID: "lookup", method: "GET",
                                 url: "https://parcel.test/orders/parcel-4821", started: 3, ended: 4, status: 200,
                                 request: .init(headers: [Header("X-Order", "parcel-4821")])))], from: session)
        store.selectedID = "lookup"
        store.setFilter("method:GET")
        store.traceValue("parcel-4821", from: try XCTUnwrap(store.selectedResponseReference))
        await store.valueTrace?.task?.value
        for include in [true, false] {
            let url = base.appendingPathComponent("trace-\(include).mitten")
            try await capture.saveCapture(to: url, includingBodies: include)
            let reopened = CaptureSession(store: FlowStore(replaySpoolRoot: root))
            defer { reopened.store.discardBodiesNow() }
            try await reopened.openCapture(from: url)
            let restored = reopened.store
            XCTAssertNil(restored.valueTrace)
            XCTAssertEqual(restored.filter, "method:GET")
            restored.traceValue("parcel-4821", from: try XCTUnwrap(restored.selectedResponseReference))
            await restored.valueTrace?.task?.value
            let result = try XCTUnwrap(restored.valueTrace?.result)
            XCTAssertEqual(result.hits.map(\.location), include ? [.responseBody, .url, .requestHeader(1)] : [.url, .requestHeader(1)])
            XCTAssertEqual(result.partial, include ? 0 : 1)
        }
    }

    func testEvictedOrReplacedRowsCannotBeRevealedEvenDuringScan() async throws {
        let store = store(nil, rowLimit: 2)
        store.apply([response("match"), response("selected")], from: session)
        store.selectedID = "selected"
        let source = try XCTUnwrap(store.selectedResponseReference)
        store.traceValue("match", from: source)
        let trace = try XCTUnwrap(store.valueTrace)
        store.apply([response("new"), response("match")], from: session)
        await trace.task?.value
        let hit = try XCTUnwrap(trace.result?.hits.first)
        XCTAssertFalse(trace.canOpen(hit))
        trace.open(0, in: store)
        XCTAssertEqual(store.selectedID, source.flowID)
        store.traceValue("selected", from: source)
        let other = try XCTUnwrap(store.valueTrace)
        await other.task?.value
        store.apply([response("selected")], from: session)
        XCTAssertFalse(other.canOpen(try XCTUnwrap(other.result?.hits.first)))
    }

    func testNewTraceAndNewPresentationCancelPriorWorkAndRejectStaleSource() async throws {
        let store = store(nil)
        store.apply([response("first"), response("second")], from: session)
        store.selectedID = "first"
        let source = try XCTUnwrap(store.selectedResponseReference)
        store.traceValue("first", from: source)
        let old = try XCTUnwrap(store.valueTrace)
        let task = try XCTUnwrap(old.task)
        store.traceValue("second", from: source)
        let next = try XCTUnwrap(store.valueTrace)
        XCTAssertTrue(task.isCancelled)
        await task.value
        XCTAssertNil(old.result)
        await next.task?.value
        XCTAssertEqual(next.result?.hits.map(\.flowID), ["second"])
        store.traceValue("first", from: source)
        let closing = try XCTUnwrap(store.valueTrace?.task)
        store.begin("new")
        XCTAssertTrue(closing.isCancelled)
        await closing.value
        XCTAssertNil(store.valueTrace)
        store.apply([.event(.init(sessionID: "new", type: .response, flowID: "first", status: 200))], from: "new")
        store.selectedID = "first"
        store.traceValue("first", from: source)
        XCTAssertNil(store.valueTrace)
    }
}
