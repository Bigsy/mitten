import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class EngineLiveExitTests: XCTestCase {
    @MainActor private struct Pending {
        let capture: CaptureSession
        let socket: EventSocket
        let engine: FakeEngine
        let current: CaptureSession.Run
        let spool: BodySpool
        let record: StoredRecord
        let acknowledge: @Sendable () -> Void
        func close() { capture.stop(); engine.close(); acknowledge() }
    }

    /// Admit one request, hold its ACK, then admit the response and body in the next batch.
    private func pending(project: Bool, prepare: @MainActor (CaptureSession) throws -> Void = { _ in },
                         afterDelivery: @escaping @MainActor () -> Void = {}) async throws -> Pending {
        let spool = try SpoolFixture(self).spool()
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let socket = try EventSocket()
        let session: String
        if project {
            let request = try LocalProjectRequest(name: "Synthetic", http: "31015", https: "", upstreamCA: nil)
            let files = try LocalProjectFiles.prepare(request, engine: capture.executable, audit: false)
            session = capture.startForTesting(.localProject(request, files: files), socket: socket, bodies: spool)
        } else { session = capture.startForTesting(socket: socket, bodies: spool) }
        let current = try XCTUnwrap(capture.run)
        let engine = try FakeEngine(path: socket.path)
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.ready(session, #","spool":2"# + (project ? #","mode":"localProject","listenerPort":40222"# : "")))
        await eventually { capture.phase == .live && !socket.hasPendingDeliveryForTesting }
        try prepare(capture)
        var acknowledge: (@Sendable () -> Void)?
        let admitted = expectation(description: "final body admitted")
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: {
            if acknowledge == nil { acknowledge = $0 } else { $0() }
            afterDelivery()
        }, observe: {
            if case .admitted(.event(let event), _, _) = $0, event.type == .stored { admitted.fulfill() }
        }))
        engine.send(WireLine.event("request", session, #","flowID":"completed","method":"GET","url":"https://fixture.test/completed","started":1"#))
        socket.enqueueReadForTesting()
        socket.flushPreviewForTesting()
        await eventually { acknowledge != nil }
        let record = try spool.keep(Data("synthetic final body".utf8), "completed")
        engine.send(WireLine.event("response", session, #","flowID":"completed","status":200,"ended":2"#), WireLine.stored(session, record))
        await fulfillment(of: [admitted], timeout: 2)
        return Pending(capture: capture, socket: socket, engine: engine, current: current, spool: spool,
                       record: record, acknowledge: try XCTUnwrap(acknowledge))
    }

    func testLocalProjectExitAppliesFinalResponseBeforeSettlementWithOrWithoutEOF() async throws {
        for eof in [false, true] {
            let run = try await pending(project: true)
            defer { run.close() }
            if eof { _ = shutdown(run.engine.fd, SHUT_WR) }
            let started = ContinuousClock.now
            await run.capture.childExited(run.current)
            await eventually { run.capture.phase == .idle && !run.capture.store.checkingCaptureFiles }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
            XCTAssertEqual(run.capture.store.flows["completed"]?.status, 200)
            XCTAssertEqual(run.capture.store.flows["completed"]?.interrupted, false)
            XCTAssertEqual(run.capture.store.flows["completed"]?.response.stored, run.record.body)
            XCTAssertEqual(try run.spool.open(run.record.name).read(0..<run.record.bytes), Data("synthetic final body".utf8))
        }
    }

    func testManualStopPreservesImmediateCancellationAndRemovesUnreferencedBody() async throws {
        for project in [false, true] {
            let run = try await pending(project: project)
            defer { run.close() }
            run.capture.stop()
            await eventually { run.capture.phase == .idle && !run.capture.store.checkingCaptureFiles }
            XCTAssertNil(run.capture.store.flows["completed"]?.status)
            XCTAssertEqual(run.capture.store.flows["completed"]?.interrupted, true)
            XCTAssertNil(run.capture.store.flows["completed"]?.response.stored)
            run.spool.settle()
            XCTAssertFalse(FileManager.default.fileExists(atPath: run.spool.directory.appendingPathComponent(run.record.name).path))
            run.acknowledge()
            run.socket.flushPreviewForTesting()
            XCTAssertNil(run.capture.store.flows["completed"]?.status)
        }
    }

    func testEOFFinishesWithoutAProcessExitOrDeliveryAcknowledgement() async throws {
        for project in [false, true] {
            let run = try await pending(project: project)
            defer { run.close() }
            XCTAssertEqual(shutdown(run.engine.fd, SHUT_WR), 0)
            await eventually("EOF final delivery and cleanup without any ACK", timeout: .seconds(2)) {
                run.capture.phase == .idle && !run.capture.store.checkingCaptureFiles
            }
            XCTAssertEqual(run.capture.store.flows["completed"]?.status, 200)
            XCTAssertEqual(run.capture.store.flows["completed"]?.response.stored, run.record.body)
        }
    }

    func testFinalDeliveryIsOneBatchAndLateAcknowledgementsCannotReleaseMore() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        let session = UUID().uuidString
        var acknowledgements: [@Sendable () -> Void] = []
        var delivered: [String] = []
        let admitted = expectation(description: "full final batch admitted")
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledgements.append($0) }, observe: {
            if case .admitted(.event(let event), _, _) = $0, event.category == "pending-255" { admitted.fulfill() }
        }))
        socket.start { frames, _ in
            for case .event(let event) in frames { if let category = event.category { delivered.append(category) } }
        }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.diagnostic(session, "first"))
        socket.enqueueReadForTesting()
        socket.flushPreviewForTesting()
        await eventually { acknowledgements.count == 1 }
        let labels = (0..<EventSocket.batchFrameLimit).map { "pending-\($0)" }
        engine.send(contentsOf: labels.map { WireLine.diagnostic(session, $0) })
        await fulfillment(of: [admitted], timeout: 2)
        await socket.deliverPendingBeforeExit()
        XCTAssertEqual(delivered, ["first"] + labels)
        XCTAssertEqual(acknowledgements.count, 2)
        engine.send(WireLine.diagnostic(session, "late"))
        socket.enqueueReadForTesting()
        await socket.deliverPendingBeforeExit()
        acknowledgements[0]()
        socket.flushPreviewForTesting()
        XCTAssertTrue(socket.hasPendingDeliveryForTesting)
        acknowledgements[1]()
        socket.flushPreviewForTesting()
        XCTAssertFalse(socket.hasPendingDeliveryForTesting)
        XCTAssertEqual(delivered, ["first"] + labels)
    }

    func testManualStopAndReplacementOvertakeExitWithoutLateMutation() async throws {
        let run = try await pending(project: false)
        defer { run.close() }
        let exiting = Task { await run.capture.childExited(run.current) }
        run.capture.stop()
        await eventually { run.capture.run == nil }
        let next = run.capture.startForTesting(socket: try EventSocket())
        run.capture.receiveForTesting([.init(sessionID: next, type: .ready)])
        run.acknowledge()
        await exiting.value
        XCTAssertEqual(run.capture.phase, .live)
        XCTAssertEqual(run.capture.run?.id, next)
        XCTAssertEqual(run.capture.store.presentationID, next)
        XCTAssertTrue(run.capture.store.order.isEmpty)
        XCTAssertNil(run.capture.issue)
    }

    func testStopCancelsAFinalBatchAlreadyQueuedOnMainBeforeReplacement() async throws {
        let run = try await pending(project: false)
        defer { run.close() }
        // Keep main occupied while the reader posts the final batch, then cancel before that
        // handler runs. No socket hook or captured continuation owns the replacement run.
        let handoff = Task.detached { await run.socket.deliverPendingBeforeExit() }
        spin("the final batch to be posted") { run.socket.hasFinalDeliveryForTesting }
        run.capture.stop()
        await eventually { run.capture.run == nil }
        let next = run.capture.startForTesting(socket: try EventSocket())
        run.capture.receiveForTesting([.init(sessionID: next, type: .ready)])
        await handoff.value
        run.acknowledge()
        XCTAssertEqual(run.capture.run?.id, next)
        XCTAssertEqual(run.capture.store.presentationID, next)
        XCTAssertTrue(run.capture.store.order.isEmpty)
        XCTAssertNil(run.capture.issue)
    }

    func testCLIReadsFinalMetadataBeforeExitRevokesAccess() async throws {
        var access: CLIInspector?
        var snapshots: [CLIReply] = []
        let run = try await pending(project: false, prepare: { capture in
            try CLIInspector.start(capture: capture, host: "fixture.test", allowsError: false)
            access = capture.cliAccess
        }, afterDelivery: {
            if let access { snapshots.append(access.reply(.init(action: "list"))) }
        })
        defer { run.close() }
        await run.capture.childExited(run.current)
        await eventually { run.capture.phase == .idle }
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(snapshots.first?.rows.first?.state, "pending")
        XCTAssertEqual(snapshots.last?.rows.first?.state, "decoded")
        XCTAssertEqual(snapshots.last?.rows.first?.status, 200)
        XCTAssertEqual(snapshots.first?.rows.first?.id, snapshots.last?.rows.first?.id)
        XCTAssertEqual(run.capture.store.flows["completed"]?.status, 200)
        XCTAssertNil(run.capture.cliAccess)
        XCTAssertEqual(access?.reply(.init(action: "status")).error, "staleSession")
    }
    func testAbruptExitPreservesAdmittedResponseAndBodyBehindHeldAcknowledgement() async throws {
        let fixture = try SpoolFixture(self)
        let spool = try fixture.spool()
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket, bodies: spool)
        let current = try XCTUnwrap(capture.run)
        let engine = try FakeEngine(path: socket.path)
        defer { capture.stop(); engine.close() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.ready(session, #","spool":2"#))
        await eventually { capture.phase == .live && !socket.hasPendingDeliveryForTesting }

        var acknowledge: (@Sendable () -> Void)?
        let admitted = expectation(description: "final stored record admitted behind held delivery")
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: {
            if acknowledge == nil { acknowledge = $0 } else { $0() }
        }, observe: {
            if case .admitted(.event(let event), _, _) = $0, event.type == .stored { admitted.fulfill() }
        }))
        engine.send(WireLine.event("request", session, #","flowID":"completed","method":"GET","url":"http://fixture.test/completed","started":1"#))
        socket.enqueueReadForTesting()
        socket.flushPreviewForTesting()
        await eventually { acknowledge != nil }
        let body = Data("synthetic final body".utf8)
        let record = try spool.keep(body, "completed")
        engine.send(WireLine.event("response", session, #","flowID":"completed","status":200,"ended":2"#),
                    WireLine.stored(session, record),
                    WireLine.event("request", session, #","flowID":"tail","method":"GET","url":"http://fixture.test/tail","started":3"#))
        await fulfillment(of: [admitted], timeout: 2)
        await capture.childExited(current)
        await eventually { capture.phase == .idle && !capture.store.checkingCaptureFiles }
        XCTAssertEqual(capture.store.flows["completed"]?.status, 200)
        XCTAssertEqual(capture.store.flows["completed"]?.interrupted, false)
        XCTAssertEqual(capture.store.flows["completed"]?.response.stored, record.body)
        XCTAssertNotNil(capture.store.flows["tail"])
        XCTAssertTrue(fixture.exists(record.name, in: spool))
        acknowledge?()
    }
}
