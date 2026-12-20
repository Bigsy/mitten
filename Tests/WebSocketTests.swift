import Foundation
import Observation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class WebSocketTests: XCTestCase {
    private let session = "socket-session"

    func testWireValidationAndResendEligibility() throws {
        let wire = #"{"v":1,"sessionID":"socket-session","type":"websocket","flowID":"socket","webSocket":{"kind":"text","sequence":1,"timestamp":1001,"fromClient":true,"byteCount":3,"originalByteCount":5,"payload":"4piD","edited":true}}"#
        var reader = FrameReader()
        guard case .event(let decoded)? = reader.feed(Data((wire + "\n").utf8)).first else { return XCTFail() }
        XCTAssertEqual(decoded.webSocket?.payload, Data("☃".utf8))
        XCTAssertEqual(decoded.webSocket?.edited, true)
        XCTAssertEqual(decoded.webSocket?.originalByteCount, 5)
        XCTAssertEqual(decoded.webSocket?.isTruncated, false)
        XCTAssertEqual(decoded.webSocket?.canResend, true)

        let limit = WebSocketEvent.payloadLimit
        let truncated = WebSocketEvent(kind: .text, sequence: 1, timestamp: 1000, fromClient: true,
                                       byteCount: limit + 1, payload: Data(repeating: 0xE2, count: limit))
        XCTAssertTrue(truncated.isValid)
        XCTAssertTrue(truncated.isTruncated)
        XCTAssertFalse(truncated.canResend)
        XCTAssertTrue(message(1, bytes: Data()).canResend)
        XCTAssertFalse(WebSocketEvent(kind: .text, sequence: 1, timestamp: 1000, fromClient: true,
                                     byteCount: 1, payload: Data([0xFF])).canResend)

        let invalid = [
            WebSocketEvent(kind: .open, sequence: 1, timestamp: 1000),
            WebSocketEvent(kind: .binary, sequence: 0, timestamp: 1000, fromClient: true, byteCount: 0, payload: Data()),
            WebSocketEvent(kind: .binary, sequence: 1, timestamp: 1000, byteCount: 0, payload: Data()),
            WebSocketEvent(kind: .binary, sequence: 1, timestamp: 1000, fromClient: true, byteCount: 0),
            WebSocketEvent(kind: .binary, sequence: 1, timestamp: 1000, fromClient: true, byteCount: -1, payload: Data()),
            WebSocketEvent(kind: .binary, sequence: 1, timestamp: 1000, fromClient: true, byteCount: 1, payload: Data()),
            WebSocketEvent(kind: .binary, sequence: 1, timestamp: 1000, fromClient: false, byteCount: limit + 1,
                           payload: Data(repeating: 0, count: limit + 1)),
            WebSocketEvent(kind: .close, sequence: 2, timestamp: -1, code: 1000),
            WebSocketEvent(kind: .close, sequence: 2, timestamp: 1000, code: 65536),
            WebSocketEvent(kind: .close, sequence: 2, timestamp: 1000, code: 1000, reason: String(repeating: "☃", count: 171)),
        ]
        for event in invalid {
            let envelope = FlowEvent(sessionID: session, type: .websocket, flowID: "socket", webSocket: event)
            XCTAssertFalse(envelope.isValid, "\(event.kind) sequence \(event.sequence)")
        }
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocket, webSocket: open).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocket, flowID: "socket").isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocketControl, flowID: "socket", state: "unknown").isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocketControl, state: "idle").isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocketControl, flowID: "socket", expires: 1030,
                                 state: "held", webSocket: open).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocketControl, flowID: "socket",
                                 state: "held", webSocket: message(1)).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .websocketControl, flowID: "socket", expires: .infinity,
                                 state: "held", webSocket: message(1)).isValid)
        XCTAssertTrue(FlowEvent(sessionID: session, type: .websocketControl, flowID: "socket", expires: 1030,
                                state: "held", webSocket: message(1)).isValid)
    }

    func testHistoryKeepsTheHandshakeAndInspectorSeparateFromControlAndMessages() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([handshake("one", at: 1000), handshake("two", at: 1001)], from: session)
        store.setFilter("status:101")
        store.selectedID = "one"
        let rows = store.visibleRows
        let headerRevision = store.headerSnapshotRevision
        let filter = store.filterApplication.id
        let cliRevision = store.cliContentRevision

        store.apply([socket(open, id: "one"), socket(open, id: "two")], from: session)
        let held = FlowEvent(sessionID: session, type: .websocketControl, flowID: "one", expires: 1030,
                             state: "held", webSocket: message(2))
        store.apply([.event(held)], from: session)
        XCTAssertEqual(store.selected?.webSocket?.messages, [])

        let binary = message(2, fromClient: false, bytes: Data([2, 5]))
        let text = WebSocketEvent(kind: .text, sequence: 4, timestamp: 1004, fromClient: true,
                                  byteCount: 2, payload: Data("ok".utf8), injected: true, edited: true, dropped: true)
        let close = WebSocketEvent(kind: .close, sequence: 6, timestamp: 1006, code: 1000, reason: "Finished")
        store.apply([socket(binary, id: "one"), socket(message(1), id: "two"), socket(text, id: "one"),
                     socket(message(3), id: "one"), socket(text, id: "one"), socket(close, id: "one"),
                     socket(message(7), id: "one"), socket(open, id: "one")], from: session)

        let history = try XCTUnwrap(store.selected?.webSocket)
        XCTAssertEqual(history.opened, open)
        XCTAssertEqual(history.messages, [binary, text])
        XCTAssertEqual(history.omitted, 3)
        XCTAssertEqual(history.closed, close)
        XCTAssertTrue(history.ended)
        XCTAssertEqual(store.mountedInspectorFlow?.webSocket, history)
        XCTAssertEqual(store.flows["two"]?.webSocket?.messages.map(\.sequence), [1])
        XCTAssertFalse(try XCTUnwrap(store.flows["two"]?.webSocket).ended)
        XCTAssertEqual(store.visibleRows, rows)
        XCTAssertEqual(store.headerSnapshotRevision, headerRevision)
        XCTAssertEqual(store.filterApplication.id, filter)
        XCTAssertEqual(store.cliContentRevision, cliRevision)
        XCTAssertEqual(store.selected?.status, 101)
        XCTAssertEqual(store.selected?.ended, 1000)
    }

    func testOpenConfirmsProtocolEvenWhenUpgradeHeadersWereNotRetained() {
        let store = FlowStore()
        store.begin(session)
        store.apply([handshake("socket", at: 1000)], from: session)
        store.setFilter("protocol:websocket")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.apply([socket(open, id: "socket")], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["socket"])
        store.setFilter("protocol:https")
        XCTAssertTrue(store.visibleRows.isEmpty)
    }

    func testLiveMessagesUpdatePayloadWithoutInvalidatingTableSelection() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([handshake("one", at: 1000), socket(open, id: "one")], from: session)
        store.selectedID = "one"
        XCTAssertEqual(store.tableSelection?.hasWebSocket, true)
        let invalidated = Mutex(false)
        withObservationTracking {
            _ = store.tableSelection
            _ = store.selectedMembership
            _ = store.mountedWebSocket
            _ = store.selectedResponseReference
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        for id in 1...257 {
            store.apply([socket(message(id), id: "one")], from: session)
        }
        XCTAssertFalse(invalidated.withLock { $0 })
        XCTAssertEqual(store.selected?.webSocket?.messages.first?.id, 2)
        XCTAssertEqual(store.mountedInspectorFlow?.webSocket?.messages.last?.id, 257)
        store.selectedID = nil
        XCTAssertTrue(invalidated.withLock { $0 })
        XCTAssertNil(store.tableSelection)
    }

    func testMessagesCannotAdmitOrReopenRowsAndCaptureReplacementEndsHistory() throws {
        let store = FlowStore(rowLimit: 1)
        store.begin(session)
        store.apply([socket(open, id: "paused"), socket(message(1), id: "paused")], from: session)
        XCTAssertTrue(store.order.isEmpty)
        store.apply([handshake("evicted", at: 1000), socket(open, id: "evicted")], from: session)
        store.apply([handshake("retained", at: 1001), socket(open, id: "retained")], from: session)
        store.apply([socket(open, id: "evicted"), socket(message(1), id: "evicted")], from: session)
        XCTAssertEqual(store.order, ["retained"])
        XCTAssertNil(store.flows["evicted"])
        store.selectedID = "retained"
        store.end()
        XCTAssertTrue(try XCTUnwrap(store.selected?.webSocket).ended)
        XCTAssertNil(store.selected?.webSocket?.closed)

        store.apply([socket(message(1), id: "retained")], from: session)
        let replacement = "replacement"
        store.begin(replacement, continuingCapture: true, preserveView: true)
        store.apply([socket(open, id: "retained", session: replacement),
                     socket(message(1), id: "retained", session: replacement),
                     socket(message(1), id: "retained")], from: replacement)
        XCTAssertTrue(try XCTUnwrap(store.selected?.webSocket).ended)
        XCTAssertEqual(store.selected?.webSocket?.messages, [])
        XCTAssertEqual(store.order, ["retained"])
    }

    func testCountLimitsRetainNewestMessagesAndProtectSelectedHistory() throws {
        let store = FlowStore()
        store.begin(session)
        let maximum = WebSocketHistory.flowMessageLimit
        let flows = WebSocketHistory.sessionMessageLimit / maximum + 1
        for index in 1...flows {
            let id = "socket-\(index)"
            store.apply([handshake(id, at: 1000 + Double(index)), socket(open, id: id)], from: session)
            if index == 1 { store.selectedID = id }
            store.apply((1...(maximum + 1)).map { socket(message($0, bytes: Data()), id: id) }, from: session)
        }
        let selected = try XCTUnwrap(store.selected?.webSocket)
        XCTAssertEqual(selected.messages.count, maximum)
        XCTAssertEqual(selected.messages.first?.sequence, 2)
        XCTAssertEqual(selected.omitted, 1)
        let discarded = try XCTUnwrap(store.flows["socket-2"]?.webSocket)
        XCTAssertTrue(discarded.messages.isEmpty)
        XCTAssertEqual(discarded.omitted, maximum + 1)
        XCTAssertEqual(store.flows.values.compactMap(\.webSocket).reduce(0) { $0 + $1.messages.count },
                       WebSocketHistory.sessionMessageLimit)
        store.apply([socket(message(maximum + 1), id: "socket-2")], from: session)
        XCTAssertTrue(try XCTUnwrap(store.flows["socket-2"]?.webSocket).messages.isEmpty)
    }

    func testEchoBurstsStayInTheSameTranscriptAndNativeRecording() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([handshake("socket", at: 1000), socket(open, id: "socket")], from: session)
        var sequence = 0
        for (count, size) in [(40, 4_000), (20, 12_000)] {
            var frames = [EventFrame]()
            for _ in 0..<count {
                for fromClient in [true, false] {
                    sequence += 1
                    let payload = Data(repeating: UInt8(sequence), count: size)
                    frames.append(socket(message(sequence, fromClient: fromClient, bytes: payload), id: "socket"))
                }
            }
            store.apply(frames, from: session)
        }
        let snapshot = store.snapshot()
        try snapshot.validate()
        let history = try XCTUnwrap(snapshot.flows.first?.webSocket)
        XCTAssertEqual(history.messages.map(\.sequence), Array(1...120))
        XCTAssertEqual(history.omitted, 0)
        XCTAssertEqual(history.payloadBytes, 800_000)
    }

    func testByteLimitsAccountForPayloadPreviewsDuringCaptureAndFileValidation() throws {
        let store = FlowStore()
        store.begin(session)
        let payload = Data(repeating: 0xFF, count: WebSocketEvent.payloadLimit)
        let messages = WebSocketHistory.flowByteLimit / payload.count
        let flows = WebSocketHistory.sessionByteLimit / WebSocketHistory.flowByteLimit + 1
        for index in 1...flows {
            let id = "socket-\(index)"
            store.apply([handshake(id, at: 1000 + Double(index)), socket(open, id: id)], from: session)
            store.apply((1...(messages + 1)).map { socket(message($0, bytes: payload), id: id) }, from: session)
        }
        let histories = store.flows.values.compactMap(\.webSocket)
        XCTAssertEqual(histories.reduce(0) { $0 + $1.payloadBytes }, WebSocketHistory.sessionByteLimit)
        XCTAssertTrue(histories.allSatisfy { $0.payloadBytes <= WebSocketHistory.flowByteLimit })
        XCTAssertEqual(store.flows["socket-1"]?.webSocket?.omitted, messages + 1)
        XCTAssertEqual(store.flows["socket-\(flows)"]?.webSocket?.messages.first?.sequence, 2)

        var file = store.snapshot()
        XCTAssertNoThrow(try file.validate())
        var extra = TrafficFlow(id: "extra", status: 101)
        extra.webSocket = file.flows.last?.webSocket
        file.flows.append(extra)
        XCTAssertThrowsError(try file.validate())
    }

    func testNativeCaptureRoundTripsOfflinePreviewsInBothModesAndHAROnlyExportsHandshake() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([handshake("socket", at: 1000), socket(open, id: "socket"), socket(message(3), id: "socket")], from: session)
        store.selectedID = "socket"
        let current = try XCTUnwrap(store.selected?.webSocket)
        XCTAssertFalse(current.ended)
        let directory = try makeTemporaryDirectory()
        for includingBodies in [false, true] {
            let snapshot = try store.captureSnapshot(includingBodies: includingBodies)
            let file = directory.appendingPathComponent("traffic-\(includingBodies).mitten")
            try snapshot.stage(to: file).commit()
            let imported = try CaptureFile.read(from: file)
            let restored = FlowStore()
            try restored.restore(imported, name: file.lastPathComponent)
            let history = try XCTUnwrap(restored.selected?.webSocket)
            XCTAssertTrue(history.ended)
            XCTAssertNil(history.closed)
            XCTAssertEqual(history.messages, current.messages)
            XCTAssertEqual(history.omitted, 2)
            XCTAssertEqual(history.opened, current.opened)
            restored.apply([socket(message(4), id: "socket")], from: session)
            XCTAssertEqual(restored.selected?.webSocket, history)
        }
        XCTAssertFalse(try XCTUnwrap(store.selected?.webSocket).ended)

        let har = directory.appendingPathComponent("traffic.har")
        try HARExport(flows: HARScope.selection.snapshot(in: store)).write(to: har)
        let data = try String(contentsOf: har, encoding: .utf8)
        XCTAssertTrue(data.contains(#""status":101"#))
        XCTAssertFalse(data.contains("webSocket"))
        XCTAssertFalse(data.contains("eA=="))
    }

    func testCaptureRejectsInconsistentHistoryAndHistoryOnNonupgradeRows() throws {
        var history = try XCTUnwrap(WebSocketHistory(opened: open))
        history.append(message(2))
        history.append(WebSocketEvent(kind: .close, sequence: 3, timestamp: 1003, code: 1000))
        let encoded = try JSONEncoder().encode(history)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let messages = try XCTUnwrap(fields["messages"] as? [[String: Any]])
        for changes: [String: Any] in [["ended": false], ["omitted": 0], ["omitted": Int.max],
                                       ["messages": messages + messages]] {
            let invalid = try JSONSerialization.data(withJSONObject: fields.merging(changes) { _, new in new })
            XCTAssertThrowsError(try JSONDecoder().decode(WebSocketHistory.self, from: invalid))
        }
        var flow = TrafficFlow(id: "ordinary", status: 200)
        flow.webSocket = history
        let file = CaptureFile(flows: [flow], filter: "", scope: .all, evicted: 0, released: 0)
        XCTAssertThrowsError(try file.validate())
    }

    private var open: WebSocketEvent { WebSocketEvent(kind: .open, sequence: 0, timestamp: 1000) }

    private func handshake(_ id: String, at time: Double) -> EventFrame {
        .event(.init(sessionID: session, type: .response, flowID: id, method: "GET", url: "https://parcel.test/socket",
                     started: time, ended: time, status: 101, statusReason: "Switching Protocols"))
    }

    private func message(_ sequence: Int, fromClient: Bool = true, bytes: Data = Data("x".utf8)) -> WebSocketEvent {
        WebSocketEvent(kind: .binary, sequence: sequence, timestamp: 1000 + Double(sequence), fromClient: fromClient,
                       byteCount: bytes.count, payload: bytes)
    }

    private func socket(_ event: WebSocketEvent, id: String, session: String? = nil) -> EventFrame {
        .event(.init(sessionID: session ?? self.session, type: .websocket, flowID: id, webSocket: event))
    }
}
