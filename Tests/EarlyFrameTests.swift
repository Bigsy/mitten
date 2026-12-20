import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class EarlyFrameTests: XCTestCase {
    private var fixture: SpoolFixture!

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    /// A run with this test as its engine, connected and accepted but waiting for ready.
    private func startedRun(store: FlowStore? = nil) async throws -> (CaptureSession, FakeEngine, BodySpool, String, EventSocket) {
        let bodies = try fixture.spool()
        let capture = CaptureSession(store: store, terminating: Notification.Name("EngineControlTests.\(UUID().uuidString)"))
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket, bodies: bodies)
        let engine = try FakeEngine(path: socket.path)
        // Commands reach the engine once the socket has accepted it.
        await eventually("the socket to accept the engine", timeout: .seconds(2)) { await write(socket, "probe\n") == nil }
        let probe = await engine.nextLine()
        XCTAssertEqual(probe, Data("probe".utf8))
        XCTAssertEqual(capture.phase, .starting)
        return (capture, engine, bodies, session, socket)
    }

    private func response(_ flow: String, _ session: String) -> String {
        #"{"v":1,"type":"response","sessionID":"\#(session)","flowID":"\#(flow)","status":200,"statusReason":"OK","ended":3,"response":{"body":{"kind":"text","text":"hello world","byteCount":11}}}"#
    }

    private func stored(_ flow: String, _ session: String) -> String {
        WireLine.stored(session, StoredRecord(flowID: flow, side: .response, bytes: 11, complete: true))
    }

    /// Decode fixture lines before choosing the exact boundaries of the socket deliveries.
    private func frames(_ lines: [String]) -> [EventFrame] {
        var reader = FrameReader()
        return reader.feed(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private func preview(_ flow: String, _ session: String, _ text: String) -> String {
        WireLine.event("preview", session, #","flowID":"\#(flow)","response":{"body":{"kind":"text","text":"\#(text)"}}"#)
    }

    func testReadyKeepsTheSameTrafficAtEverySplitOfTheBatch() {
        func lines(for id: String) -> (prefix: [String], suffix: [String]) {
            let prefix = [
                WireLine.ready("other-session"),
                WireLine.diagnostic("other-session", "rulesUnavailable"),
                WireLine.ready(id, #","mode":"localProject","listenerPort":40222"#),
                WireLine.ready(id, #","listenerPort":40222"#),
                "malformed before ready",
                request("before", id, started: 1), preview("before", id, "early"),
                WireLine.event("paused", id, #","flowID":"before","phase":"request""#),
                request("bridged", id, started: 2), preview("bridged", id, "early"),
            ]
            let suffix = [
                WireLine.ready(id, #","scopedLocalhost":true"#),
                preview("bridged", id, "live"), request("after", id, started: 3),
                WireLine.diagnostic(id, "rulesUnavailable"), "malformed after ready",
            ]
            return (prefix, suffix)
        }

        let sample = lines(for: "fixture")
        for split in 0...(sample.prefix.count + sample.suffix.count) {
            let capture = CaptureSession(savedRuleStore: nil)
            let current = capture.beginRun()
            defer { capture.stop() }
            let control = EngineControl(session: current.id) { _, done in done(.closed) }
            current.control = control
            let batch = lines(for: current.id)
            let all = frames(batch.prefix + batch.suffix)
            capture.receive(Array(all.prefix(split)), end: nil, from: current)
            if split <= batch.prefix.count {
                XCTAssertEqual(capture.phase, .starting, "split \(split)")
                XCTAssertEqual(capture.store.retainedCount, 0, "split \(split)")
            }
            capture.receive(Array(all.dropFirst(split)), end: nil, from: current)

            XCTAssertEqual(capture.phase, .live, "split \(split)")
            XCTAssertTrue(capture.supportsScopedLocalhost, "split \(split)")
            XCTAssertNil(capture.issue, "split \(split)")
            XCTAssertEqual(capture.store.order, ["before", "bridged", "after"], "split \(split)")
            XCTAssertNil(capture.store.flows["before"]?.response.streamPreview, "split \(split)")
            XCTAssertEqual(capture.store.flows["bridged"]?.response.streamPreview?.text, "live", "split \(split)")
            XCTAssertEqual(control.paused, ["before": .request], "split \(split)")
            XCTAssertEqual(capture.store.malformed, 1, "split \(split)")
            XCTAssertEqual(capture.store.diagnostics["rulesUnavailable"], 1, "split \(split)")
        }
    }

    func testStartupFailureBeforeReadyWinsAcrossBatchSplits() {
        for split in [false, true] {
            let capture = CaptureSession(savedRuleStore: nil)
            let previous = capture.store.presentationID
            let current = capture.beginRun()
            let id = current.id
            let failure = frames([request("before", id, started: 1), WireLine.diagnostic(id, "rulesUnavailable")])
            let readiness = frames([ready(id), request("after", id, started: 2)])
            if split { capture.receive(failure, end: nil, from: current) }
            capture.receive(split ? readiness : failure + readiness, end: nil, from: current)

            XCTAssertEqual(capture.phase, .idle)
            XCTAssertEqual(capture.issue?.action, .reinstall)
            XCTAssertEqual(capture.store.presentationID, previous)
            XCTAssertEqual(capture.store.retainedCount, 0)
        }
    }

    func testEarlyLimitAppliesToThePrefixOfTheReadyBatch() {
        let limit = CaptureSession.earlyFrameLimit
        for count in [limit - 2, limit - 1, limit] {
            for split in [false, true] {
                let capture = CaptureSession(savedRuleStore: nil)
                let current = capture.beginRun()
                defer { capture.stop() }
                let id = current.id
                let first = (0..<count).map { request("early-\($0)", id, started: Double($0 + 1)) }
                capture.receive(frames(first), end: nil, from: current)
                let earlyTail = frames([request("tail", id, started: Double(count + 1)), response("tail", id)])
                let live = frames([ready(id), request("live", id, started: Double(count + 2))])
                if split { capture.receive(earlyTail, end: nil, from: current) }
                capture.receive(split ? live : earlyTail + live, end: nil, from: current)

                XCTAssertEqual(capture.phase, .live)
                if count + 2 == limit {
                    XCTAssertEqual(capture.store.order, (0..<count).map { "early-\($0)" } + ["tail", "live"])
                    XCTAssertEqual(capture.store.flows["tail"]?.status, 200)
                } else {
                    XCTAssertEqual(capture.store.order, ["live"], "The overflowing startup prefix is discarded together")
                }
            }
        }
    }

    func testTerminalSignalsStillStopANewlyReadyRun() {
        for transportOverflow in [false, true] {
            for split in [false, true] {
                let capture = CaptureSession(savedRuleStore: nil)
                let current = capture.beginRun()
                let id = current.id
                let prefix = frames([request("before", id, started: 1)])
                let suffix = frames([ready(id), response("before", id)])
                let terminal = transportOverflow ? [] : frames([WireLine.diagnostic(id, "providerTimeout")])
                if split { capture.receive(prefix + suffix, end: nil, from: current) }
                capture.receive((split ? [] : prefix + suffix) + terminal,
                                end: transportOverflow ? .overflow : nil, from: current)

                XCTAssertEqual(capture.phase, .idle)
                XCTAssertEqual(capture.store.flows["before"]?.status, 200)
                if transportOverflow {
                    XCTAssertEqual(capture.issue?.message, "Capture stopped because the traffic buffer filled. Start again to resume.")
                } else {
                    XCTAssertEqual(capture.issue?.message, CaptureSession.policyTimeoutIssue.message)
                }
            }
        }
    }

    func testWindowCloseChargesPostedAndUnreportedCaptureFilesAfterEngineCompletion() async throws {
        let bytes = Data(repeating: 7, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(storedLimit: 2 * disk)
        let (capture, engine, bodies, session, socket) = try await startedRun(store: store)
        defer { store.discardBodiesNow() }
        engine.send(ready(session))
        await eventually { capture.phase == .live && !socket.hasPendingDeliveryForTesting }

        let names = ["posted.response", "unreported.response"]
        let paths = names.map { bodies.directory.appendingPathComponent($0).path }
        defer { for path in paths { _ = chflags(path, 0) } }
        for (name, path) in zip(names, paths) {
            try bodies.write(name, contents: bytes)
            XCTAssertEqual(chflags(path, UInt32(UF_IMMUTABLE)), 0)
        }
        let blocked = DispatchSemaphore(value: 0)
        var reopenInventory = true
        defer { if reopenInventory { blocked.signal() } }
        await withCheckedContinuation { continuation in
            bodies.delete([], completion: {
                continuation.resume()
                blocked.wait()
            })
        }

        // Keep main occupied until the socket has posted its batch. Closing the window here
        // completes the fake engine before the queued handler runs.
        let event = #"{"v":1,"type":"stored","sessionID":"\#(session)","bodies":[{"flowID":"posted","side":"response","bytes":70000,"diskBytes":\#(disk),"complete":true}]}"#
        engine.send(event)
        spin("the socket's batch", timeout: .seconds(1)) { socket.hasPendingDeliveryForTesting }
        capture.closeWindow()
        XCTAssertEqual(capture.phase, .stopping)
        await eventually { capture.phase == .idle }
        XCTAssertEqual(store.reservedReplayBytes, disk, "The posted record reached the detached spool before the inventory")
        XCTAssertTrue(store.order.isEmpty)

        blocked.signal()
        reopenInventory = false
        await eventually { store.reservedReplayBytes == 2 * disk }
        for path in paths { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/?marker=slice5-repair-late-capture"
        try store.sendRequest(draft)
        XCTAssertNil(try store.bodySpool(for: XCTUnwrap(store.selected)))
        XCTAssertEqual(store.reservedReplayBytes, 2 * disk)
        for path in paths { XCTAssertEqual(chflags(path, 0), 0) }
        await eventually { store.reservedReplayBytes == 0 && !FileManager.default.fileExists(atPath: bodies.path) }
    }

    func testFlowsReportedBeforeReadyBecomeRowsUpToTheLimit() async throws {
        let (capture, engine, _, session, _) = try await startedRun()
        let flows = (0..<CaptureSession.earlyFrameLimit).map { _ in UUID().uuidString.lowercased() }
        engine.send(contentsOf: flows.enumerated().map { request($1, session, started: Double($0 + 1)) })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(capture.phase, .starting)
        engine.send(ready(session))
        await eventually { capture.phase == .live }
        await eventually { capture.store.retainedCount == CaptureSession.earlyFrameLimit }
        XCTAssertTrue(capture.store.order == flows, "Every flow reported before ready, in order, becomes a row")
        capture.stop()
    }

    /// Events from before ready: `fillers` requests, then one exchange with its response and body record.
    private func exitWithEarlyExchange(fillers count: Int) async throws -> (CaptureSession, BodySpool, String) {
        let (capture, engine, bodies, session, _) = try await startedRun()
        let last = UUID().uuidString.lowercased()
        fixture.write("\(last).response", bytes: 64, in: bodies)
        let fillers = (0..<count).map { _ in UUID().uuidString.lowercased() }
        engine.send(contentsOf: fillers.enumerated().map { request($1, session, started: Double($0 + 1)) }
                    + [request(last, session, started: Double(count + 1)), response(last, session), stored(last, session)])
        try await Task.sleep(for: .milliseconds(200))
        engine.send(ready(session))
        await eventually { capture.phase == .live }
        Darwin.shutdown(engine.fd, SHUT_WR)
        await eventually { capture.phase == .idle }
        return (capture, bodies, last)
    }

    /// No row reads Interrupted for an exchange that completed, and no kept row points at a deleted body.
    private func assertNoRowContradictsTheEngine(_ capture: CaptureSession, _ bodies: BodySpool, last: String) {
        if let row = capture.store.flows[last] {
            XCTAssertEqual(row.status, 200, "A completed exchange was kept without its response")
            XCTAssertFalse(row.interrupted)
            XCTAssertEqual(row.response.stored?.onDisk, true, "A completed exchange was kept without its body record")
        }
        for flow in capture.store.flows.values {
            for (side, message) in [("request", flow.request), ("response", flow.response)] where message.stored?.onDisk == true {
                XCTAssertTrue(fixture.exists("\(flow.id).\(side)", in: bodies), "A kept row points at a body settlement deleted")
            }
        }
    }

    func testAnEarlyBufferThatWouldOverflowKeepsNoneOfIt() async throws {
        // 255 requests, then an exchange whose response and record would fall past the limit.
        let (capture, bodies, last) = try await exitWithEarlyExchange(fillers: CaptureSession.earlyFrameLimit - 1)
        assertNoRowContradictsTheEngine(capture, bodies, last: last)
        XCTAssertEqual(capture.store.retainedCount, 0, "Past the limit nothing from before ready is kept")
    }

    func testAnEarlyBufferWithinTheLimitKeepsEveryExchange() async throws {
        let (capture, bodies, last) = try await exitWithEarlyExchange(fillers: 10)
        assertNoRowContradictsTheEngine(capture, bodies, last: last)
        XCTAssertEqual(capture.store.retainedCount, 11)
        XCTAssertEqual(capture.store.flows[last]?.response.stored, StoredBody(bytes: 11, complete: true))
        XCTAssertTrue(fixture.exists("\(last).response", in: bodies))
    }

    func testSpoolDiscardedBeforeReadyStillForgetsTheBodies() throws {
        for split in [false, true] {
            let capture = CaptureSession(savedRuleStore: nil)
            let current = capture.beginRun()
            defer { capture.stop() }
            let id = current.id
            let bodies = try fixture.spool()
            current.bodies = bodies
            let first = try bodies.keep(Data("hello world".utf8), "before")
            let last = try bodies.keep(Data("hello world".utf8), "after")
            let prefix = frames([request(first.flowID, id, started: 1), response(first.flowID, id), WireLine.stored(id, first),
                                 WireLine.diagnostic(id, "spoolDiscarded")])
            let suffix = frames([ready(id), request(last.flowID, id, started: 2), response(last.flowID, id), WireLine.stored(id, last)])
            if split { capture.receive(prefix, end: nil, from: current) }
            capture.receive(split ? suffix : prefix + suffix, end: nil, from: current)

            XCTAssertEqual(capture.phase, .live)
            XCTAssertEqual(capture.store.order, [first.flowID, last.flowID])
            for body in [first, last] {
                XCTAssertEqual(capture.store.flows[body.flowID]?.status, 200)
                XCTAssertNil(capture.store.flows[body.flowID]?.response.stored)
            }
            XCTAssertEqual(capture.store.diagnostics["spoolDiscarded"], 1)
            XCTAssertEqual(capture.store.completeBodies, .unavailable)
        }
    }
}
