import Darwin
import Foundation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class EventSocketTests: XCTestCase {
    private let session = "control-session"

    func testFenceDeliversMultiReadPrefixBeforeSplitNewlineAndLaterFrames() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let engine = try FakeEngine(path: socket.path, sendBuffer: 512 * 1024)
        let padding = String(repeating: "p", count: 24 * 1024)
        let lines = (0..<3).map {
            #"{"v":1,"type":"diagnostic","sessionID":"\#(session)","category":"prefix-\#($0)","pad":"\#(padding)"}"#
        }
        let crossing = WireLine.diagnostic(session, "crossing")
        let prefix = Data((lines.joined(separator: "\n") + "\n" + crossing).utf8)
        let suffix = Data(("\n" + WireLine.diagnostic(session, "later") + "\n").utf8)
        XCTAssertGreaterThan(prefix.count, 64 * 1024)
        let counts = Mutex((sent: 0, sampled: 0, late: 0, admitted: 0))
        var acknowledgeFirst: (@Sendable () -> Void)?
        var heldFirst = false
        var order: [String] = []
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledge in
            if heldFirst { acknowledge() }
            else {
                heldFirst = true
                acknowledgeFirst = acknowledge
            }
        }, beforeInputFenceSample: {
            let sent = engine.sendAvailable(prefix)
            counts.withLock { $0.sent = sent }
        }, didSampleInputFence: { sampled in
            let late = engine.sendAvailable(suffix)
            counts.withLock { $0.sampled = sampled; $0.late = late }
        }) { [weak socket] observation in
            guard case .admitted(.event(let event), _, _) = observation else { return }
            counts.withLock { $0.admitted += 1 }
            if event.category == "prefix-2" {
                // Queue a read before this final prefix read reaches the cut and suspends its source.
                socket?.enqueueReadForTesting()
            }
        })
        socket.start { frames, end in
            XCTAssertNil(end)
            for case .event(let event) in frames {
                if let category = event.category { order.append(category) }
            }
        }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.diagnostic(session, "first"))
        await eventually("first frame parsed") { counts.withLock { $0.admitted == 1 } }
        socket.flushPreviewForTesting()
        await eventually("first delivery held") { acknowledgeFirst != nil }

        socket.fenceInput(id: UUID(), until: .now + .seconds(5)) { delivered in
            XCTAssertTrue(delivered)
            order.append("fence")
        }
        await eventually("complete prefix waits behind the outstanding delivery") { socket.isInputFenceSuspendedForTesting }
        // The reader queue round trip also lets the already-enqueued read attempt run while suspended.
        XCTAssertTrue(socket.isInputFenceSuspendedForTesting)
        let written = counts.withLock { $0 }
        XCTAssertEqual(written.sent, prefix.count)
        XCTAssertEqual(written.sampled, prefix.count)
        XCTAssertEqual(written.late, suffix.count)
        XCTAssertEqual(written.admitted, 4)
        XCTAssertEqual(order, ["first"])
        try XCTUnwrap(acknowledgeFirst)()
        await eventually("fence runs after the prefix handler") { order.last == "fence" }
        XCTAssertEqual(order, ["first", "prefix-0", "prefix-1", "prefix-2", "fence"])
        await eventually("remaining frames parsed") { counts.withLock { $0.admitted == 6 } }
        await eventually("prefix delivery acknowledged") { !socket.hasPendingDeliveryForTesting }
        socket.flushPreviewForTesting()
        await eventually("late frames still reach the ordinary handler") { order.last == "later" }
        XCTAssertEqual(order.suffix(2), ["crossing", "later"])
    }

    func testFenceDefersToEOFAndDeliversTheTerminalPrefix() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let engine = try FakeEngine(path: socket.path)
        let final = Data((WireLine.diagnostic(session, "final") + "\n").utf8)
        let ended = expectation(description: "terminal prefix")
        socket.observePreview(.init(automaticFlush: false, beforeInputFenceSample: {
            XCTAssertEqual(engine.sendAvailable(final), final.count)
            XCTAssertEqual(shutdown(engine.fd, SHUT_WR), 0)
        }) { _ in })
        socket.start { frames, end in
            guard case .eof? = end else { return XCTFail("Expected EOF with the final batch") }
            XCTAssertEqual(frames.count, 1)
            if case .event(let event)? = frames.first { XCTAssertEqual(event.category, "final") }
            else { XCTFail("Missing final event") }
            ended.fulfill()
        }
        XCTAssertTrue(socket.confirmPreviewConnection())
        socket.fenceInput(id: UUID(), until: .now + .seconds(5)) { _ in
            XCTFail("Transport termination takes precedence over the fence")
        }
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertFalse(socket.claimProjectReadiness())
    }

    func testOverflowOrStopReleasesAnActiveFenceAndPreservesTerminalDeliveryRules() async throws {
        for overflow in [true, false] {
            let socket = try EventSocket()
            defer { socket.stop() }
            let engine = try FakeEngine(path: socket.path, sendBuffer: 128 * 1024)
            let count = overflow ? EventSocket.batchFrameLimit + 1 : 1
            let labels = (0..<count).map { "queued-\($0)" }
            let prefix = Data((labels.map { WireLine.diagnostic(session, $0) }.joined(separator: "\n") + "\n").utf8)
            let parsed = Mutex(0)
            var acknowledgeFirst: (@Sendable () -> Void)?
            var order: [String] = []
            socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledge in
                if acknowledgeFirst == nil { acknowledgeFirst = acknowledge }
                else { acknowledge() }
            }, beforeInputFenceSample: {
                XCTAssertEqual(engine.sendAvailable(prefix), prefix.count)
            }) { observation in
                if case .admitted = observation { parsed.withLock { $0 += 1 } }
            })
            socket.start { frames, end in
                for case .event(let event) in frames {
                    if let category = event.category { order.append(category) }
                }
                if case .overflow? = end { order.append("overflow") }
                else { XCTAssertNil(end) }
            }
            XCTAssertTrue(socket.confirmPreviewConnection())
            engine.send(WireLine.diagnostic(session, "first"))
            await eventually("first frame parsed") { parsed.withLock { $0 == 1 } }
            socket.flushPreviewForTesting()
            await eventually("first ACK is held") { acknowledgeFirst != nil }

            socket.fenceInput(id: UUID(), until: .now + .seconds(5)) { _ in
                XCTFail("Socket termination must discard this fence")
            }
            if overflow {
                await eventually("overflow detected while ACK is held") { !socket.claimProjectReadiness() }
                await eventually("terminal delivery follows accepted frames without waiting for the ACK") { order.last == "overflow" }
                XCTAssertEqual(order, ["first"] + labels.dropLast() + ["overflow"])
                XCTAssertEqual(parsed.withLock { $0 }, 1 + EventSocket.batchFrameLimit)
                try XCTUnwrap(acknowledgeFirst)()
            } else {
                await eventually("the fence suspends the reader") { socket.isInputFenceSuspendedForTesting }
                socket.stop()
                let closed = expectation(description: "a stopped source closes even without an ACK")
                let waiter = Task {
                    await socket.waitUntilClosed()
                    closed.fulfill()
                }
                await fulfillment(of: [closed], timeout: 3)
                waiter.cancel()
                XCTAssertFalse(socket.isInputFenceSuspendedForTesting)
                try XCTUnwrap(acknowledgeFirst)()
                let settled = expectation(description: "reader and main finish pending work")
                socket.afterPendingDelivery { settled.fulfill() }
                await fulfillment(of: [settled], timeout: 3)
                XCTAssertEqual(order, ["first"])
            }
        }
    }

    func testStalledEngineKeepsAcceptedFramesInOrderAndRefusesTheRest() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let ended = expectation(description: "channel ended")
        let ready = expectation(description: "engine ready")
        socket.start { frames, end in
            if frames.contains(where: { if case .event(let event) = $0 { event.type == .ready } else { false } }) { ready.fulfill() }
            if end != nil { ended.fulfill() }
        }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [ready], timeout: 2)

        func write(_ frame: Data) async -> EventSocket.WriteFailure? {
            await withCheckedContinuation { continuation in socket.write(frame) { continuation.resume(returning: $0) } }
        }
        // The engine stops reading. Kernel buffers take a little, then the 1 MiB queue fills.
        var outcomes: [EventSocket.WriteFailure?] = []
        for index in 0..<40 {
            let frame = Data((String(format: "%04d:", index) + String(repeating: "x", count: 64 * 1024 - 6) + "\n").utf8)
            outcomes.append(await write(frame))
        }
        let accepted = outcomes.prefix { $0 == nil }.count
        XCTAssertGreaterThanOrEqual(accepted, EventSocket.outgoingLimit / (64 * 1024))
        XCTAssertLessThan(accepted, 40)
        XCTAssertTrue(outcomes.dropFirst(accepted).allSatisfy { $0 == .full })

        // Once the engine reads again, it receives every accepted frame whole and in order.
        for index in 0..<accepted {
            let line = await engine.nextLine()
            let text = String(decoding: try XCTUnwrap(line), as: UTF8.self)
            XCTAssertTrue(text.hasPrefix(String(format: "%04d:", index)))
            XCTAssertEqual(text.utf8.count, 64 * 1024 - 1)
        }
        let after = await write(Data("next\n".utf8))
        XCTAssertNil(after)
        let next = await engine.nextLine()
        XCTAssertEqual(next, Data("next".utf8))

        // When the engine goes away the channel ends, and later writes are refused as closed.
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await fulfillment(of: [ended], timeout: 2)
        let closed = await write(Data("late\n".utf8))
        XCTAssertEqual(closed, .closed)
    }

    /// Collects diagnostic categories in arrival order and whether the channel ended after "final".
    private func observe(_ socket: EventSocket, ready: XCTestExpectation, ended: XCTestExpectation) -> () -> ([String], Bool) {
        var categories: [String] = []
        var endedAfterFinal = false
        socket.start { frames, end in
            for case .event(let event) in frames {
                if event.type == .ready { ready.fulfill() }
                if let category = event.category { categories.append(category) }
            }
            if end != nil {
                endedAfterFinal = categories.last == "final"
                ended.fulfill()
            }
        }
        return { (categories, endedAfterFinal) }
    }

    func testFinalFrameSurvivesAWriteThatFailsWithEPIPE() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let ready = expectation(description: "engine ready")
        let ended = expectation(description: "channel ended")
        let observed = observe(socket, ready: ready, ended: ended)
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [ready], timeout: 2)

        // The completion runs on the socket's queue just before the write itself. The engine sends
        // a final frame and goes there, so the write meets EPIPE while that frame is still unread.
        let final = WireLine.diagnostic(session, "final")
        let queued = await withCheckedContinuation { continuation in
            socket.write(Data("command\n".utf8)) { failure in
                engine.send(final)
                engine.close()
                continuation.resume(returning: failure)
            }
        }
        XCTAssertNil(queued)
        let refused = await write(socket, "later\n")
        XCTAssertEqual(refused, .closed, "Commands end as soon as a write fails")
        await fulfillment(of: [ended], timeout: 3)
        let (categories, endedAfterFinal) = observed()
        XCTAssertEqual(categories, ["final"])
        XCTAssertTrue(endedAfterFinal, "The final frame arrives before the channel ends")
    }

    func testBacklogSentBeforeTheEngineLeftIsDelivered() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let ready = expectation(description: "engine ready")
        let ended = expectation(description: "channel ended")
        let observed = observe(socket, ready: ready, ended: ended)
        let engine = try FakeEngine(path: socket.path)
        engine.bufferUnread(4 << 20)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [ready], timeout: 2)

        // The engine sends a backlog the app reads 64 KiB at a time, then a final frame, then goes.
        let pad = String(repeating: "x", count: 8000)
        let filler = #"{"v":1,"type":"diagnostic","sessionID":"\#(session)","category":"filler","pad":"\#(pad)"}"#
        engine.send(contentsOf: Array(repeating: filler, count: 240) + [WireLine.diagnostic(session, "final")])
        engine.close()

        // No command follows: this is ordinary draining to end of file. The forced-EPIPE test covers a failed write.
        await fulfillment(of: [ended], timeout: 3)
        let (categories, endedAfterFinal) = observed()
        XCTAssertEqual(categories.filter { $0 == "filler" }.count, 240)
        XCTAssertTrue(endedAfterFinal, "The final frame arrives before the channel ends")
    }

    func testSocketAcceptsOnlyTheExpectedProcess() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let delivered = expectation(description: "expected peer delivered")
        delivered.assertForOverFulfill = false
        var sessions: [String] = []
        socket.start(peer: getpid()) { frames, _ in
            for case .event(let event) in frames { sessions.append(event.sessionID) }
            if !sessions.isEmpty { delivered.fulfill() }
        }
        // Another process of this user connects first and writes an event. The socket refuses it by
        // closing the connection, which the impostor can meet while writing (EPIPE or ECONNRESET, or
        // ENOTCONN when macOS has already torn the connection down) or while reading (end of file or
        // ECONNRESET), depending on how soon the refusal lands. Each of those is closure. Data, a
        // timeout or any other error is not.
        let impostor = Process()
        impostor.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        impostor.arguments = ["-c", """
            import errno, socket, sys
            s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(3)
            try:
                s.sendall(b'{"v":1,"type":"ready","sessionID":"impostor"}\\n')
                verdict = "closed" if s.recv(1) == b"" else "open"
            except socket.timeout:
                verdict = "timeout"
            except (BrokenPipeError, ConnectionResetError):
                verdict = "closed"
            except OSError as error:
                verdict = "closed" if error.errno == errno.ENOTCONN else "error " + repr(error)
            print(verdict)
            """, socket.path]
        let output = Pipe()
        let errors = Pipe()
        impostor.standardOutput = output
        impostor.standardError = errors
        try impostor.run()
        let (verdict, diagnostics) = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                impostor.waitUntilExit()
                continuation.resume(returning: (String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                                                String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
            }
        }
        XCTAssertEqual(verdict.trimmingCharacters(in: .whitespacesAndNewlines), "closed", diagnostics)

        // The listener still accepts the expected process afterwards.
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(sessions, [session])
    }

    func testSocketRefusesThisProcessWhenAnotherIsExpected() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        socket.start(peer: getpid() == 1 ? 2 : 1) { frames, _ in
            XCTAssertTrue(frames.isEmpty, "An unexpected peer delivered frames")
        }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        let end = await engine.nextLine()
        XCTAssertNil(end, "The socket closes the connection")
    }
}
