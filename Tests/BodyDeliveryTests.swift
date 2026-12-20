import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class BodyDeliveryTests: XCTestCase {
    private var fixture: SpoolFixture!

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    private func loaded(_ pane: BodyPane, file: StaticString = #filePath, line: UInt = #line) -> BodyText? {
        guard case .loaded(let text) = pane.state else {
            XCTFail("Expected a loaded body, found \(pane.state)", file: file, line: line)
            return nil
        }
        return text
    }

    // MARK: Previews and the capture's start and end

    private func startRun(bodies: BodySpool, admitted: (@Sendable (FlowEvent) -> Void)? = nil) throws
        -> (CaptureSession, FakeEngine, String, EventSocket) {
        let capture = CaptureSession(terminating: Notification.Name("BodyDeliveryTests.\(UUID().uuidString)"))
        let socket = try EventSocket()
        if let admitted {
            socket.observePreview(.init { observation in
                if case .admitted(.event(let event), frames: _, bytes: _) = observation { admitted(event) }
            })
        }
        let session = capture.startForTesting(socket: socket, bodies: bodies)
        let engine = try FakeEngine(path: socket.path, sendBuffer: 4 << 20)
        XCTAssertTrue(socket.confirmPreviewConnection())
        return (capture, engine, session, socket)
    }

    private func line(_ type: String, _ session: String, _ flow: String, _ fields: String = "") -> String {
        WireLine.event(type, session, #","flowID":"\#(flow)""# + fields)
    }

    private func previewLine(_ session: String, _ flow: String, _ text: String, mime: String = "application/json") -> String {
        line("preview", session, flow, #","response":{"body":{"kind":"text","text":"\#(text)","truncated":true,"mime":"\#(mime)"}}"#)
    }

    func testPreviewsBeforeReadyAreNotKeptAndNeverCrowdOutTheRows() async throws {
        let spool = try fixture.spool()
        let (capture, engine, session, _) = try startRun(bodies: spool)
        let flow = UUID().uuidString.lowercased()
        let record = try spool.keep(Data(#"{"done":true}"#.utf8), flow)
        // More previews than the early buffer holds frames, between a request and its response and record.
        var lines = [line("request", session, flow, #","method":"GET","url":"http://127.0.0.1:8787/feed","started":1"#)]
        lines += (0..<(CaptureSession.earlyFrameLimit + 40)).map { previewLine(session, flow, "[\($0),") }
        lines.append(line("response", session, flow, #","status":200,"statusReason":"OK","ended":2,"response":{"body":{"kind":"unavailable","byteCount":13}}"#))
        lines.append(WireLine.stored(session, record))
        engine.send(contentsOf: lines)
        await eventually("the request, response and stored record in the early buffer") {
            capture.run?.early.contains { frame in
                guard case .event(let event) = frame else { return false }
                return event.type == .stored && event.bodies?.contains(record) == true
            } == true
        }
        engine.send(contentsOf: [WireLine.ready(session, #","spool":2"#)])
        await eventually(timeout: .seconds(5)) { capture.phase == .live && capture.store.flows[flow]?.response.stored != nil }
        let row = try XCTUnwrap(capture.store.flows[flow])
        XCTAssertEqual(row.status, 200)
        XCTAssertEqual(row.response.stored, record.body)
        // Previews are optional and not kept from before ready: the complete body is there to read.
        XCTAssertNil(row.response.streamPreview)
        XCTAssertEqual(capture.store.retainedCount, 1)
        // Once live, previews apply.
        let later = UUID().uuidString.lowercased()
        engine.send(contentsOf: [line("request", session, later, #","method":"GET","url":"http://127.0.0.1:8787/later","started":3"#),
                     previewLine(session, later, "[1,")])
        await eventually(timeout: .seconds(5)) { capture.store.flows[later]?.response.streamPreview != nil }
        capture.stop()
    }

    func testEngineExitAfterAStreamedResponseKeepsItsRowPreviewAndBody() async throws {
        let spool = try fixture.spool()
        let (capture, engine, session, _) = try startRun(bodies: spool)
        engine.send(contentsOf: [WireLine.ready(session, #","spool":2"#)])
        await eventually(timeout: .seconds(5)) { capture.phase == .live }
        let flow = UUID().uuidString.lowercased()
        let firstLine = #"{"id":1,"name":"café"}"# + "\n"
        let body = Data(String(repeating: firstLine, count: 10_000).utf8)
        let mime = "application/x-ndjson"
        let record = try spool.keep(body, flow)
        // The engine closes the connection after it sends the final stored body record.
        engine.send(contentsOf: [line("request", session, flow, #","method":"GET","url":"http://127.0.0.1:8787/stream","started":1"#),
                     previewLine(session, flow, #"{\"id\":1,\"name\":\"café\"}\n"#, mime: mime),
                     line("response", session, flow, #","status":200,"statusReason":"OK","ended":2,"response":{"body":{"kind":"unavailable","mime":"\#(mime)"}}"#)])
        await eventually(timeout: .seconds(5)) { capture.store.flows[flow]?.status == 200 }
        engine.send(contentsOf: [WireLine.stored(session, record)])
        Darwin.shutdown(engine.fd, SHUT_WR)
        await eventually(timeout: .seconds(5)) { capture.phase == .idle }
        let row = try XCTUnwrap(capture.store.flows[flow])
        XCTAssertEqual(row.status, 200)
        XCTAssertFalse(row.interrupted)
        XCTAssertEqual(row.response.streamPreview?.text, firstLine)
        XCTAssertEqual(row.response.stored, record.body)
        spool.settle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: spool.directory.appendingPathComponent(record.name).path))
        // And the complete body reads back after the run has ended.
        let pane = BodyPane()
        pane.show(BodyPane.request(flowID: flow, side: .response, message: row.response, showingBody: true), in: spool)
        await pane.settle()
        XCTAssertEqual(try XCTUnwrap(loaded(pane)).text.map { Data($0.utf8) }, body)
    }

    /// Writes `lines` off main while main waits for evidence from the reader, holding delivery.
    private func burst(_ engine: FakeEngine, _ lines: [String], whileHeld: () -> Void) {
        let sent = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            engine.send(contentsOf: lines)
            sent.signal()
        }
        whileHeld()
        XCTAssertEqual(sent.wait(timeout: .now() + 5), .success, "The burst writer did not finish")
    }

    /// The final required frame is evidence the ordered reader handled all earlier frames while
    /// delivery remained held. A completed write alone only means the socket accepted the bytes.
    private func expectAdmittedTail(_ admitted: DispatchSemaphore, on socket: EventSocket) {
        XCTAssertEqual(admitted.wait(timeout: .now() + 5), .success, "The reader did not admit the burst's final frame")
        XCTAssertTrue(socket.claimProjectReadiness(), "The burst ended input")
        XCTAssertGreaterThan(socket.projectDroppedPreviews, 0, "The burst did not exercise preview shedding")
    }

    private func previewBurst(_ session: String, rows: Int, last: StoredRecord) -> [String] {
        let big = String(repeating: "x", count: 64 * 1024)
        var lines: [String] = []
        for index in 0..<rows {
            let flow = index == rows - 1 ? last.flowID : "row-\(index)"
            lines.append(line("request", session, flow, #","method":"GET","url":"http://127.0.0.1:8787/\#(index)","started":\#(index + 1)"#))
            lines.append(previewLine(session, flow, big))
        }
        lines.append(line("response", session, last.flowID, #","status":200,"statusReason":"OK","ended":500,"response":{"body":{"kind":"unavailable","mime":"application/json"}}"#))
        lines.append(WireLine.stored(session, last))
        return lines
    }

    func testWebSocketBurstSharesOneBatchWithAFullHTTPPreviewAllowance() async throws {
        let socket = try EventSocket()
        let capture = CaptureSession(terminating: Notification.Name("BodyDeliveryTests.\(UUID().uuidString)"))
        defer { capture.stop() }
        let admitted = DispatchSemaphore(value: 0)
        socket.observePreview(.init(automaticFlush: false) { observation in
            if case .admitted(.event(let event), _, _) = observation, event.webSocket?.kind == .close {
                admitted.signal()
            }
        })
        let session = capture.startForTesting(socket: socket)
        let engine = try FakeEngine(path: socket.path, sendBuffer: 512 * 1024)
        XCTAssertTrue(socket.confirmPreviewConnection())
        let flow = "parcel-subscription"
        var lines = [WireLine.ready(session),
                     line("request", session, "http", #","method":"GET","url":"https://api.parcel.test/feed""#),
                     line("response", session, flow, #","method":"GET","url":"https://api.parcel.test/ws","status":101"#),
                     line("websocket", session, flow, #","webSocket":{"kind":"open","sequence":0,"timestamp":1}"#)]
        lines += (0..<EventSocket.previewFrameAllowance).map { previewLine(session, "http", "data-\($0)") }
        lines += (1...200).map { number in
            line("websocket", session, flow, #","webSocket":{"kind":"text","fromClient":false,"sequence":\#(number),"timestamp":2,"byteCount":1,"payload":"eA=="}"#)
        }
        lines.append(line("websocket", session, flow,
                          #","webSocket":{"kind":"close","sequence":201,"timestamp":3,"code":1000}"#))
        burst(engine, lines) { XCTAssertEqual(admitted.wait(timeout: .now() + 5), .success) }
        socket.flushPreviewForTesting()
        await eventually("complete subscription batch") { capture.store.flows[flow]?.webSocket?.ended == true }
        let history = try XCTUnwrap(capture.store.flows[flow]?.webSocket)
        XCTAssertEqual(history.messages.map(\.sequence), Array(1...200))
        XCTAssertEqual(history.omitted, 0)
        XCTAssertEqual(socket.projectDroppedPreviews, 0)
    }

    func testWebSocketBurstKeepsTheUpgradeAndCloseWhilePreviewDeliveryIsBlocked() async throws {
        // Fill the batch just before Close, then just before an ordinary message, then
        // send enough messages to exhaust even the slots freed by the HTTP previews.
        let available = EventSocket.batchFrameLimit - EventSocket.previewFrameAllowance
        for count in [available + 2, available + 4, EventSocket.batchFrameLimit + 20] {
            try await checkBlockedWebSocketBurst(count)
        }
    }

    private func checkBlockedWebSocketBurst(_ count: Int) async throws {
        let admitted = DispatchSemaphore(value: 0)
        let (capture, engine, session, socket) = try startRun(bodies: fixture.spool()) { event in
            if event.webSocket?.kind == .close { admitted.signal() }
        }
        defer { capture.stop() }
        let flow = "parcel-updates"
        let upgrade = line("response", session, flow,
            #","method":"GET","url":"https://api.parcel.test/updates","status":101,"response":{"headers":[["Upgrade","websocket"]]}"#)
        let open = line("websocket", session, flow, #","webSocket":{"kind":"open","sequence":0,"timestamp":1}"#)
        engine.send(contentsOf: [upgrade, open, message(1), WireLine.ready(session, #","spool":2"#)])
        await eventually("upgrade before ready") {
            capture.store.flows[flow]?.webSocket != nil && !socket.hasPendingDeliveryForTesting
        }
        func message(_ number: Int, extra: String = "") -> String {
            line("websocket", session, flow, #","webSocket":{"kind":"text","fromClient":true,"sequence":\#(number),"timestamp":2,"byteCount":1,"payload":"eA=="\#(extra)}"#)
        }
        XCTAssertEqual(capture.store.flows[flow]?.webSocket?.messages.first?.sequence, 1)
        var rest = (3..<count).map { message($0) }
        let previews = (0..<EventSocket.previewFrameAllowance).map { previewLine(session, "feed", "part-\($0)") }
        rest.insert(contentsOf: previews, at: 8)
        rest.append(message(count, extra: #","edited":true"#))
        rest.append(line("websocket", session, flow,
                         #","webSocket":{"kind":"close","sequence":\#(count + 1),"timestamp":3,"code":1000}"#))
        burstBehindADelivery(engine, socket, first: message(2), rest: rest) {
            expectAdmittedTail(admitted, on: socket)
        }
        await eventually("socket closed") { capture.store.flows[flow]?.webSocket?.ended == true }
        let history = try XCTUnwrap(capture.store.flows[flow]?.webSocket)
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(history.messages.last?.edited, true)
        XCTAssertEqual(history.messages.count + history.omitted, count)
        XCTAssertEqual(history.closed?.code, 1000)
        // Two early messages plus the blocked batch, which gives up one slot for Close.
        XCTAssertEqual(history.messages.count, min(count, WebSocketHistory.flowMessageLimit, EventSocket.batchFrameLimit + 1))
        let excess = max(0, count - EventSocket.batchFrameLimit - 1)
        XCTAssertEqual(socket.projectDroppedPreviews, previews.count + excess)
    }

    func testABurstOfPreviewsWhileDeliveryIsHeldKeepsCaptureAndEveryRow() async throws {
        let rows = 132
        for beforeReady in [false, true] {
            let spool = try fixture.spool()
            let last = try spool.keep(Data(#"{"last":true}"#.utf8), "last-\(beforeReady)")
            let admitted = DispatchSemaphore(value: 0)
            let (capture, engine, session, socket) = try startRun(bodies: spool) { event in
                if event.type == .stored, event.bodies?.contains(last) == true { admitted.signal() }
            }
            let readyLine = WireLine.ready(session, #","spool":2"#)
            if !beforeReady {
                engine.send(contentsOf: [readyLine])
                await eventually(timeout: .seconds(5)) { capture.phase == .live }
            }
            burst(engine, previewBurst(session, rows: rows, last: last)) {
                expectAdmittedTail(admitted, on: socket)
            }
            if beforeReady {
                await eventually("the burst in the early buffer") { capture.run?.early.count == rows + 2 }
                engine.send(contentsOf: [readyLine])
            }
            await eventually(timeout: .seconds(5)) { capture.store.flows[last.flowID]?.response.stored != nil || capture.phase == .idle }
            XCTAssertEqual(capture.phase, .live, "Optional previews ended the capture (before ready: \(beforeReady))")
            XCTAssertEqual(capture.store.retainedCount, rows)
            let row = try XCTUnwrap(capture.store.flows[last.flowID])
            XCTAssertEqual(row.status, 200)
            XCTAssertEqual(row.response.stored, last.body)
            // Whether or not its preview was dropped, the row shows its body once the record has arrived.
            let pane = BodyPane()
            pane.show(BodyPane.request(flowID: last.flowID, side: .response, message: row.response, showingBody: true), in: spool)
            await pane.settle()
            XCTAssertEqual(try XCTUnwrap(loaded(pane)).text, #"{"last":true}"#)
            capture.stop()
        }
    }

    /// Queues the first request for delivery before writing the rest into the next batch.
    private func burstBehindADelivery(_ engine: FakeEngine, _ socket: EventSocket, first: String, rest: [String],
                                      whileHeld: () -> Void) {
        engine.send(contentsOf: [first])
        guard spin("the first request's delivery", timeout: .seconds(2), until: { socket.hasPendingDeliveryForTesting }) else { return }
        burst(engine, rest, whileHeld: whileHeld)
    }

    func testPreviewsNearTheLimitsNeverCostARequiredFrameItsRoom() async throws {
        for (label, rows, headerBytes, previews) in [("frames", 250, 0, 12), ("bytes", 120, 30 * 1024, 14)] {
            let spool = try fixture.spool()
            let last = "\(label)-\(rows)"
            let admitted = DispatchSemaphore(value: 0)
            let (capture, engine, session, socket) = try startRun(bodies: spool) { event in
                if event.type == .response, event.flowID == last { admitted.signal() }
            }
            engine.send(contentsOf: [WireLine.ready(session, #","spool":2"#)])
            await eventually("ready delivery to finish", timeout: .seconds(5)) {
                capture.phase == .live && !socket.hasPendingDeliveryForTesting
            }
            let header = headerBytes > 0 ? #","request":{"headers":[["X-Pad","\#(String(repeating: "p", count: headerBytes))"]]}"# : ""
            let previewText = String(repeating: "x", count: headerBytes > 0 ? 64 * 1024 : 24)
            var rest: [String] = []
            for index in 1...rows {
                rest.append(line("request", session, "\(label)-\(index)", #","method":"GET","url":"http://127.0.0.1:8787/\#(index)","started":\#(index + 1)"# + header))
                if index <= previews { rest.append(previewLine(session, "\(label)-\(index)", previewText)) }
            }
            rest.append(line("response", session, last, #","status":200,"statusReason":"OK","ended":900"#))
            burstBehindADelivery(engine, socket, first: line("request", session, "\(label)-0", #","method":"GET","url":"http://127.0.0.1:8787/0","started":1"#),
                                 rest: rest) {
                expectAdmittedTail(admitted, on: socket)
            }
            await eventually(timeout: .seconds(5)) { capture.store.flows[last]?.status == 200 || capture.phase == .idle }
            XCTAssertEqual(capture.phase, .live, "Previews cost a required frame its room (\(label))")
            XCTAssertEqual(capture.store.retainedCount, rows + 1, label)
            XCTAssertEqual(capture.store.flows[last]?.status, 200, label)
            capture.stop()
        }
    }

    func testRequiredFramesPastTheLimitsStillEndTheCaptureWithPreviewsMixedIn() async throws {
        // The other side of the threshold: previews are dropped first, but more required frames than a batch
        // holds still overflow, exactly as without previews.
        let spool = try fixture.spool()
        let (capture, engine, session, socket) = try startRun(bodies: spool)
        engine.send(contentsOf: [WireLine.ready(session, #","spool":2"#)])
        await eventually("ready delivery to finish", timeout: .seconds(5)) {
            capture.phase == .live && !socket.hasPendingDeliveryForTesting
        }
        var rest: [String] = []
        for index in 1...(EventSocket.batchFrameLimit + 20) {
            rest.append(line("request", session, "over-\(index)", #","method":"GET","url":"http://127.0.0.1:8787/\#(index)","started":\#(index + 1)"#))
            if index <= 12 { rest.append(previewLine(session, "over-\(index)", "[1,")) }
        }
        // Held until the reader refuses the frame past the limit and ends its input.
        burstBehindADelivery(engine, socket, first: line("request", session, "over-0", #","method":"GET","url":"http://127.0.0.1:8787/0","started":1"#),
                             rest: rest) {
            spin("the reader to end its input", timeout: .seconds(5)) { !socket.claimProjectReadiness() }
        }
        await eventually(timeout: .seconds(5)) { capture.phase == .idle }
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNotNil(capture.issue)
    }

    func testABurstOfOrdinaryFramesPastTheLimitsStillEndsTheCapture() async throws {
        let spool = try fixture.spool()
        let (capture, engine, session, socket) = try startRun(bodies: spool)
        engine.send(contentsOf: [WireLine.ready(session, #","spool":2"#)])
        await eventually(timeout: .seconds(5)) { capture.phase == .live }
        // One batch goes to the held main actor; the next fills past the limit, and the reader ends its input.
        let lines = (0..<(2 * EventSocket.batchFrameLimit + 50)).map {
            line("request", session, "plain-\($0)", #","method":"GET","url":"http://127.0.0.1:8787/\#($0)","started":\#($0 + 1)"#)
        }
        burst(engine, lines) {
            spin("the reader to end its input", timeout: .seconds(5)) { !socket.claimProjectReadiness() }
        }
        await eventually(timeout: .seconds(5)) { capture.phase == .idle }
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNotNil(capture.issue)
    }
}
