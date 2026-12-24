#if DEBUG
import Foundation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class BusyPreviewTests: XCTestCase {
    func testDiagnosticsRequireTheExplicitBusyPreviewAndExactOptIn() {
        let enabled = ["MITTEN_BUSY_DIAGNOSTICS": "1"]
        XCTAssertTrue(BusyPreview.diagnosticsEnabled(arguments: ["--preview", "--busy-fixture"], environment: enabled))
        XCTAssertFalse(BusyPreview.diagnosticsEnabled(arguments: ["--preview"], environment: enabled))
        XCTAssertFalse(BusyPreview.diagnosticsEnabled(arguments: ["--busy-fixture"], environment: enabled))
        XCTAssertFalse(BusyPreview.diagnosticsEnabled(arguments: [], environment: enabled))
        XCTAssertFalse(BusyPreview.diagnosticsEnabled(arguments: ["--preview", "--busy-fixture"], environment: [:]))
        XCTAssertFalse(BusyPreview.diagnosticsEnabled(arguments: ["--preview", "--busy-fixture"], environment: ["MITTEN_BUSY_DIAGNOSTICS": "true"]))
    }

    func testDiagnosticSpansDistinguishMissingUnavailableAndCPUWork() throws {
        var span = BusyPreview.Span()
        XCTAssertEqual(span.cpuState, .notMeasured)
        XCTAssertEqual(span.calls, 0)
        span.add(from: .init(wall: 10, cpu: 4), to: .init(wall: 30, cpu: 9))
        XCTAssertEqual(span.wallNS, 20)
        XCTAssertEqual(span.threadCPUNS, 5)
        XCTAssertEqual(span.cpuState, .available)
        span.add(from: .init(wall: 30, cpu: nil), to: .init(wall: 80, cpu: 10))
        XCTAssertEqual(span.wallNS, 70)
        XCTAssertEqual(span.calls, 2)
        XCTAssertNil(span.threadCPUNS)
        XCTAssertEqual(span.cpuState, .unavailable)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(span)) as? [String: Any])
        XCTAssertEqual(json["cpuState"] as? String, "unavailable")
    }

    func testDiagnosticOccupancyAndRecordOverflowKeepExactTotals() {
        let probe = BusyPreview.Diagnostics()
        let first = probe.enqueue(frames: 1, at: 10)
        probe.occupancy(bytes: EventSocket.batchByteLimit * 9 / 10, at: 20)
        probe.blockedFlush(at: 40)
        probe.drop(allowance: true)
        probe.drop(allowance: false)
        probe.drop(allowance: false, displaced: 3)
        func ack(_ sequence: Int, at now: UInt64) {
            probe.acknowledge(.init(sequence: sequence, frames: 1, bytes: 1, enqueuedNS: now,
                                    enteredNS: now, handledNS: now, acknowledgedNS: now,
                                    oldestPendingAgeNS: 0, handler: .init(), phases: .init()))
        }
        ack(first.sequence, at: 50)
        let second = probe.enqueue(frames: 1, at: 60)
        XCTAssertEqual(second.age, 40)
        ack(second.sequence, at: 70)
        for tick in 0..<BusyPreview.Diagnostics.capacity {
            let now = UInt64(80 + tick)
            let delivery = probe.enqueue(frames: 1, at: now)
            ack(delivery.sequence, at: now)
        }
        let report = probe.report()
        XCTAssertEqual(report.posted, BusyPreview.Diagnostics.capacity + 2)
        XCTAssertEqual(report.acknowledged, report.posted)
        XCTAssertEqual(report.postedFrames, report.acknowledgedFrames)
        XCTAssertEqual(report.deliveries.count, BusyPreview.Diagnostics.capacity)
        XCTAssertEqual(report.omittedRecords, 2)
        XCTAssertEqual(report.deliveries.map(\.sequence), Array(1...BusyPreview.Diagnostics.capacity))
        XCTAssertEqual(report.pendingNS, 40)
        XCTAssertEqual(report.pendingBehindDeliveryNS, 30)
        XCTAssertEqual(report.above75PercentNS, 40)
        XCTAssertEqual(report.above90PercentNS, 40)
        XCTAssertEqual(report.blockedFlushes, 1)
        XCTAssertEqual(report.maxBlockedDeliveryAgeNS, 30)
        XCTAssertEqual(report.allowanceDrops, 1)
        XCTAssertEqual(report.roomDrops, 1)
        XCTAssertEqual(report.displacedPreviews, 3)
        XCTAssertLessThan(MemoryLayout<BusyPreview.DiagnosticDelivery>.stride * BusyPreview.Diagnostics.capacity + MemoryLayout<BusyPreview.DiagnosticReport>.stride, 2 * 1024 * 1024)
    }

    func testDiagnosticTerminalACKCanOvertakeAHeldDeliveryWithoutLosingItsJoin() {
        let probe = BusyPreview.Diagnostics()
        let first = probe.enqueue(frames: 7, at: 10)
        let final = probe.enqueue(frames: 2, at: 20)
        func ack(_ sequence: Int, frames: Int, at now: UInt64) {
            probe.acknowledge(.init(sequence: sequence, frames: frames, bytes: 1, enqueuedNS: 10,
                                    enteredNS: 20, handledNS: 30, acknowledgedNS: now,
                                    oldestPendingAgeNS: 0, handler: .init(), phases: .init()))
        }
        ack(final.sequence, frames: 2, at: 40)
        XCTAssertEqual(probe.report().posted - probe.report().acknowledged, 1)
        XCTAssertEqual(probe.report().postedFrames - probe.report().acknowledgedFrames, 7)
        ack(first.sequence, frames: 7, at: 50)
        let report = probe.report()
        XCTAssertEqual(report.deliveries.map(\.sequence), [2, 1])
        XCTAssertEqual(report.deliveries.map(\.frames), [2, 7])
        XCTAssertEqual(report.posted, report.acknowledged)
        XCTAssertEqual(report.postedFrames, report.acknowledgedFrames)
    }

    func testDiagnosticApplyPhasesAndReleaseCountersUseControlledClocks() throws {
        let (_, id, url) = try fixture()
        let spool = try BodySpool(root: url.deletingLastPathComponent().appendingPathComponent("Bodies"), id: id)
        defer { spool.settle() }
        let store = FlowStore(rowLimit: 2, previewLimit: 4, storedLimit: 0)
        store.begin(id, bodies: spool)
        let tick = Mutex(UInt64(0))
        let probe = BusyPreview.ApplyProbe(clock: {
            tick.withLock { $0 += 10; return .init(wall: $0, cpu: $0 / 2) }
        })
        store.busyDiagnosticProbe = probe
        let bytes = Data("body".utf8)
        let record = StoredRecord(flowID: "last", side: .response, bytes: bytes.count,
                                  diskBytes: BodyFormat.diskSize(bytes.count), complete: true)
        try spool.write(record.name, contents: bytes)
        store.apply([request(id, "first", bytes: 8), request(id, "second", bytes: 8), request(id, "last", bytes: 8), stored(id, record)], from: id)
        let phases = probe.phases
        XCTAssertEqual(phases.applications, 1)
        for span in [phases.ingestion, phases.eviction, phases.storedRelease, phases.previewRelease, phases.refresh] {
            XCTAssertEqual(span.calls, 1)
            XCTAssertEqual(span.wallNS, 10)
            XCTAssertEqual(span.threadCPUNS, 5)
            XCTAssertEqual(span.cpuState, .available)
        }
        XCTAssertEqual(phases.evictedRows, 1)
        XCTAssertEqual(phases.previewReleases, 2)
        XCTAssertEqual(phases.bodyReleases, 1)
        XCTAssertEqual(phases.replayScans, 0)
        XCTAssertEqual(store.order, ["second", "last"])
        store.busyDiagnosticProbe = nil
        store.apply([request(id, "later")], from: id)
        XCTAssertEqual(probe.phases.applications, 1)
    }

    func testDiagnosticDeliveryJoinAndDisplacementBehindHeldACK() async throws {
        try await frameBoundary(withOptional: true, diagnostics: true)
    }

    func testDiagnosticWireDropReasonsReconcileWithTheExistingReceiverLedger() async throws {
        for allowance in [true, false] {
            let (store, id, url) = try fixture()
            let preview = EventFrame.event(.init(sessionID: id, type: .preview, flowID: "order-17",
                                                response: .init(body: .init(kind: .text, text: "fixture"))))
            var frames = allowance ? [] : (0..<255).map { request(id, "room-\($0)") }
            frames += Array(repeating: preview, count: allowance ? 33 : 2)
            frames.append(marker(id))
            let wire = try BusyPreview.encode(frames, first: 1)
            let count = frames.count
            let receipt = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: count) { file, report in
                try report.send(wire, first: 1, count: count, to: file)
            }, ledgerURL: url, diagnostics: true, automaticFlush: false)
            XCTAssertEqual(receipt.outcome, .completed)
            let report = try XCTUnwrap(receipt.diagnostics)
            XCTAssertEqual(report.allowanceDrops, allowance ? 1 : 0)
            XCTAssertEqual(report.roomDrops, allowance ? 0 : 1)
            XCTAssertEqual(report.displacedPreviews, allowance ? 0 : 1)
            XCTAssertEqual(report.allowanceDrops + report.roomDrops + report.displacedPreviews, receipt.receiver.optionalDrops)
            XCTAssertEqual(report.posted, report.acknowledged)
            XCTAssertEqual(report.acknowledgedFrames + receipt.receiver.optionalDrops, count)
        }
    }

    func testShortPreviewWriterAuthenticatesPastAQueuedUnexpectedPeer() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let impostor = Process()
        let output = Pipe()
        impostor.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        impostor.arguments = ["-c", """
            import socket, sys
            with socket.socket(socket.AF_UNIX) as connection:
                connection.connect(sys.argv[1])
                print("ready", flush=True)
                connection.settimeout(5)
                connection.recv(1)
            """, socket.path]
        impostor.standardOutput = output
        try impostor.run()
        defer { if impostor.isRunning { impostor.terminate() } }
        let connected = try await Task.detached { try output.fileHandleForReading.read(upToCount: 1) }.value
        XCTAssertEqual(connected, Data("r".utf8))

        let writer = try PreviewFixture.openWriter(socket.path)
        let confirmed = expectation(description: "authentication passes the unexpected peer before resuming the read source")
        socket.observePreview(.init(checkQueuedPeerForTesting: { allowed in
            XCTAssertTrue(allowed)
            confirmed.fulfill()
        }, observe: { _ in }))
        let ended = expectation(description: "authenticated writer delivered its final marker and EOF")
        var ordinals: [Int] = []
        socket.start { frames, end in
            ordinals += frames.compactMap { frame in
                if case .event(let event) = frame { return event.fixtureOrdinal }
                return nil
            }
            if end == .eof { ended.fulfill() }
        }
        await fulfillment(of: [confirmed], timeout: 5)
        try writer.write(contentsOf: BusyPreview.encode([marker("test")], first: 1))
        try writer.close()
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(ordinals, [1])
    }

    func testCleanEOFRequiresFinalSentinelAndAnExclusiveLedger() async throws {
        let (store, id, url) = try fixture()
        let sentinel = try BusyPreview.encode([marker(id)], first: 2)
        let frame = try BusyPreview.encode([request(id, "tail")], first: 1)
        let first = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: 1) { file, report in
            try report.send(frame, first: 1, count: 1, to: file)
        }, ledgerURL: url)
        XCTAssertEqual(first.outcome, .incomplete)
        XCTAssertEqual(first.receiver.inputEnd, "eof")
        XCTAssertEqual(first.receiver.appliedOrdinals, [1])
        XCTAssertEqual(store.flows["tail"]?.interrupted, true)

        let original = try Data(contentsOf: url)
        store.begin(id)
        do {
            _ = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: 2) { _, _ in
                XCTFail("An existing receipt must prevent a new writer")
            }, ledgerURL: url)
            XCTFail("Opening an existing ledger must fail")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EEXIST)
        }
        XCTAssertEqual(try Data(contentsOf: url), original)

        store.begin(id)
        let secondURL = url.deletingLastPathComponent().appendingPathComponent("complete.json")
        let second = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: 2) { file, report in
            try report.send(frame + sentinel, first: 1, count: 2, to: file)
        }, ledgerURL: secondURL)
        XCTAssertEqual(second.outcome, .completed)
        XCTAssertEqual(second.receiver.sentinelOrdinal, 2)
        XCTAssertEqual(second.receiver.appliedOrdinals, [1, 2])
        XCTAssertEqual(second.receiver.acknowledgements.reduce(0) { $0 + $1.frames }, 2)
        XCTAssertEqual(second.unappliedSuffix, 0)
        XCTAssertNil(second.diagnostics)
        let defaultJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(second)) as? [String: Any])
        XCTAssertNil(defaultJSON["diagnostics"])
        XCTAssertNil(store.diagnostics[BusyPreview.sentinel])
        XCTAssertNil(store.sessionID)
    }

    func testAProducerThatFailsBeforeConnectingStillSettles() async throws {
        let (store, id, url) = try fixture()
        let receipt = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: 12) { _, _ in
            XCTFail("The producer never opened its socket")
        }, ledgerURL: url, openWriter: { _ in throw POSIXError(.ECONNREFUSED) })
        XCTAssertEqual(receipt.outcome, .producerError)
        XCTAssertEqual(receipt.writer.stage, "open")
        XCTAssertEqual(receipt.receiver.inputEnd, "writerFailed")
        XCTAssertEqual(receipt.unappliedSuffix, 12)
        XCTAssertNil(store.sessionID)
        XCTAssertEqual(store.selectedID, "order-17")
    }

    func testAProducerFailureAfterAPartialWriteDoesNotTurnIntoCompletion() async throws {
        let (store, id, url) = try fixture()
        let frame = try BusyPreview.encode([request(id, "written")], first: 1)
        let wire = try frame + BusyPreview.encode([marker(id)], first: 2)
        let receipt = try await BusyPreview.run(in: store, id: id, workload: .init(plannedFrames: 2) { file, report in
            try report.send(wire, first: 1, count: 2, to: file) { file, bytes in
                try file.write(contentsOf: bytes.dropLast(3))
                throw POSIXError(.EPIPE)
            }
        }, ledgerURL: url)
        XCTAssertEqual(receipt.outcome, .producerError)
        XCTAssertEqual(receipt.receiver.inputEnd, "incompleteFrame")
        XCTAssertEqual(receipt.receiver.appliedOrdinals, [1])
        XCTAssertEqual(receipt.receiver.applied["invalid"], 1)
        XCTAssertEqual(receipt.unappliedSuffix, 1)
        XCTAssertEqual(receipt.writeFailures, 1)
        XCTAssertEqual(receipt.appliedFromUnconfirmedWrites, 1)
        XCTAssertEqual(receipt.unappliedFullyWrittenFrames, 0)
        XCTAssertEqual(store.flows["written"]?.interrupted, true)
    }

    func testFrameLimitWithOneFrameToSpare() async throws {
        try await frameBoundary(withOptional: false)
    }

    func testRequiredSentinelCanDisplaceAnOptionalPreviewAtTheFrameLimit() async throws {
        try await frameBoundary(withOptional: true)
    }

    private func frameBoundary(withOptional: Bool, diagnostics: Bool = false) async throws {
        let (store, id, url) = try fixture()
        let requests = EventSocket.batchFrameLimit - (withOptional ? 1 : 2)
        var frames = (0..<requests).map { request(id, "pending-\($0)") }
        if withOptional {
            frames.insert(.event(.init(sessionID: id, type: .preview, flowID: "order-17",
                                        response: .init(body: .init(kind: .text, text: "preview")))), at: 0)
        }
        frames.append(marker(id))
        let last = 1 + frames.count
        let run = try startGated(in: store, id: id, ledger: url, first: [request(id, "first")],
                                 tail: BusyPreview.encode(frames, first: 2), tailCount: frames.count,
                                 admittedThrough: last, diagnostics: diagnostics)
        await run.advance()
        await fulfillment(of: [run.tailMilestone], timeout: 8)
        XCTAssertGreaterThan(store.evicted, 0)
        XCTAssertEqual(store.selectedID, "order-17")
        let receipt = try await run.finish()
        let dropped = withOptional ? [2] : []
        XCTAssertNil(store.busyDiagnosticProbe)
        if diagnostics {
            let report = try XCTUnwrap(receipt.diagnostics)
            XCTAssertEqual(report.posted, report.acknowledged)
            XCTAssertEqual(report.postedFrames, last - dropped.count)
            XCTAssertEqual(report.acknowledgedFrames, report.postedFrames)
            XCTAssertEqual(report.omittedRecords, 0)
            XCTAssertEqual(report.deliveries.map(\.sequence).sorted(), Array(1...report.posted))
            XCTAssertEqual(report.displacedPreviews, 1)
            XCTAssertEqual(report.allowanceDrops + report.roomDrops, 0)
            XCTAssertEqual(report.deliveries.reduce(0) { $0 + $1.phases.evictedRows }, store.evicted)
            for delivery in report.deliveries {
                XCTAssertLessThanOrEqual(delivery.enqueuedNS, delivery.enteredNS)
                XCTAssertLessThanOrEqual(delivery.enteredNS, delivery.handledNS)
                XCTAssertLessThanOrEqual(delivery.handledNS, delivery.acknowledgedNS)
                XCTAssertEqual(delivery.handler.calls, 1)
                if delivery.frames > 0 { XCTAssertEqual(delivery.phases.applications, 1) }
            }
        }
        XCTAssertEqual(receipt.outcome, .completed)
        XCTAssertEqual(receipt.receiver.optionalDrops, dropped.count)
        XCTAssertEqual(receipt.receiver.droppedOrdinals, dropped)
        XCTAssertEqual(receipt.receiver.appliedOrdinals, (1...last).filter { !dropped.contains($0) })
        XCTAssertEqual(receipt.receiver.highWaterFrames, EventSocket.batchFrameLimit - (withOptional ? 0 : 1))
        XCTAssertEqual(receipt.unappliedSuffix, 0)
        XCTAssertEqual(store.selectedID, "order-17")
    }

    func testFrameOverflowDrainsThePrefixAndSettlesAnUnreportedEncryptedBody() async throws {
        let (store, id, url) = try fixture(keepingBodies: true)
        let spool = try XCTUnwrap(store.bodies)
        let bytes = Data("encrypted fixture bytes".utf8)
        let kept = StoredRecord(flowID: "order-17", side: .response, bytes: bytes.count, complete: true)
        let orphan = StoredRecord(flowID: "orphan", side: .response, bytes: bytes.count, complete: true)
        try spool.write(kept.name, contents: bytes)
        var frames = (0..<(EventSocket.batchFrameLimit - 1)).map { request(id, "queued-\($0)") }
        frames += [request(id, orphan.flowID), stored(id, orphan), marker(id)]
        let refused = EventSocket.batchFrameLimit + 2
        let fullyWritten = DispatchSemaphore(value: 0)
        let run = try startGated(in: store, id: id, ledger: url, first: [stored(id, kept)],
                                 tail: BusyPreview.encode(frames, first: 2), tailCount: frames.count,
                                 refusedAt: refused, beforeTail: { try spool.write(orphan.name, contents: bytes) },
                                 afterTail: { _, _ in fullyWritten.signal() }, onRefusal: {
            XCTAssertEqual(fullyWritten.wait(timeout: .now() + 8), .success)
            // Terminal delivery can bypass the held acknowledgement. Check before the
            // refusal callback returns and permits that delivery to settle the spool.
            do {
                let contents = try spool.open(orphan.name).readAll()
                XCTAssertEqual(contents, bytes)
            } catch {
                XCTFail("Could not read the orphan before settlement: \(error)")
            }
        })
        await run.advance()
        await fulfillment(of: [run.tailMilestone], timeout: 8)
        store.setFilter("status:5xx")
        let reveal = SavedFilterReveal()
        reveal.apply("status:4xx", to: store)
        XCTAssertEqual(reveal.pendingRow(in: store), "order-17")
        let receipt = try await run.finish()
        XCTAssertEqual(receipt.outcome, .overflowed)
        XCTAssertEqual(receipt.receiver.firstRefusal?.ordinal, refused)
        XCTAssertEqual(receipt.receiver.firstRefusal?.kind, "stored")
        XCTAssertEqual(receipt.receiver.firstRefusal?.limits, ["frames"])
        XCTAssertEqual(receipt.receiver.admittedOrdinals, Array(1..<refused))
        XCTAssertEqual(receipt.receiver.appliedOrdinals, Array(1..<refused))
        XCTAssertEqual(receipt.unappliedSuffix, 2)
        XCTAssertEqual(receipt.unappliedWithinPrefix, 0)
        XCTAssertEqual(receipt.appliedFromUnconfirmedWrites, 0)
        XCTAssertEqual(receipt.unappliedFullyWrittenFrames, 2)
        XCTAssertNil(receipt.receiver.sentinelOrdinal)
        XCTAssertEqual(store.selectedID, "order-17")
        XCTAssertEqual(store.flows[orphan.flowID]?.interrupted, true)
        XCTAssertEqual(try spool.open(kept.name).readAll(), bytes)
        XCTAssertThrowsError(try spool.open(orphan.name)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOENT)
        }
    }

    func testOneByteBelowThePendingLimit() async throws {
        try await byteBoundary(above: false)
    }

    func testOneByteAboveThePendingLimit() async throws {
        try await byteBoundary(above: true)
    }

    private func byteBoundary(above: Bool) async throws {
        let (store, id, url) = try fixture()
        let limit = EventSocket.batchByteLimit
        var pending = Data()
        var next = 2
        while pending.count < limit - 120 * 1024 {
            pending += try BusyPreview.encode([request(id, "queued-\(next)", bytes: 60 * 1024)], first: next)
            next += 1
        }
        let sentinel = try BusyPreview.encode([marker(id)], first: next + 2)
        let target = limit - sentinel.count - pending.count + (above ? 1 : -1)
        let half = target / 2
        for size in [half, target - half] {
            let overhead = try BusyPreview.encode([request(id, "padding-\(next)", bytes: 0)], first: next).count
            let padding = try BusyPreview.encode([request(id, "padding-\(next)", bytes: size - overhead)], first: next)
            XCTAssertEqual(padding.count, size)
            pending += padding
            next += 1
        }
        let pendingBytes = pending.count
        let run = try startGated(in: store, id: id, ledger: url, first: [request(id, "first")],
                                 tail: pending + sentinel, tailCount: next - 1,
                                 admittedThrough: above ? nil : next, refusedAt: above ? next : nil)
        await run.advance()
        await fulfillment(of: [run.tailMilestone], timeout: 8)
        let receipt = try await run.finish()
        if above {
            XCTAssertEqual(receipt.outcome, .overflowed)
            XCTAssertEqual(receipt.receiver.firstRefusal?.ordinal, next)
            XCTAssertEqual(receipt.receiver.firstRefusal?.limits, ["bytes"])
            XCTAssertEqual(receipt.receiver.firstRefusal?.pendingBytes, pendingBytes)
            XCTAssertEqual(receipt.receiver.firstRefusal?.bytes, sentinel.count)
            XCTAssertEqual(receipt.receiver.highWaterBytes, pendingBytes)
            XCTAssertEqual(receipt.receiver.appliedOrdinals, Array(1..<next))
            XCTAssertEqual(receipt.unappliedSuffix, 1)
        } else {
            XCTAssertEqual(receipt.outcome, .completed)
            XCTAssertEqual(receipt.receiver.highWaterBytes, limit - 1)
            XCTAssertEqual(receipt.receiver.appliedOrdinals, Array(1...next))
            XCTAssertEqual(receipt.unappliedSuffix, 0)
        }
        XCTAssertEqual(store.selectedID, "order-17")
    }

    func testCancellationDeliversTheAdmittedPrefixBeforeEndingTheStore() async throws {
        try await cancelAfterAdmission(replace: false)
    }

    func testACancelledRunCannotAlterItsReplacement() async throws {
        try await cancelAfterAdmission(replace: true)
    }

    func testReadErrorKeepsItsReasonWhenTheWriterAlsoFails() async throws {
        let (store, id, url) = try fixture()
        let writerCanContinue = DispatchSemaphore(value: 0)
        defer { writerCanContinue.signal() }
        let sentinel = try BusyPreview.encode([marker(id)], first: 3)
        let run = try startGated(in: store, id: id, ledger: url, first: [request(id, "first")],
                                 tail: BusyPreview.encode([request(id, "admitted")], first: 2), tailCount: 1,
                                 admittedThrough: 2, plannedBeyondTail: true, afterTail: { file, report in
            guard writerCanContinue.wait(timeout: .now() + 8) == .success else { throw POSIXError(.ETIMEDOUT) }
            try report.send(sentinel, first: 3, count: 1, to: file)
        })
        await run.advance()
        await fulfillment(of: [run.tailMilestone], timeout: 8)
        await run.endInput(.readError(ECONNRESET))
        writerCanContinue.signal()
        let receipt = try await run.finish()
        XCTAssertEqual(receipt.outcome, .readerError)
        XCTAssertEqual(receipt.receiver.inputEnd, "readError")
        XCTAssertEqual(receipt.receiver.readErrno, ECONNRESET)
        XCTAssertNotNil(receipt.writer.error)
        XCTAssertEqual(receipt.receiver.appliedOrdinals, [1, 2])
        XCTAssertEqual(receipt.unappliedSuffix, 1)
        XCTAssertEqual(store.flows["admitted"]?.interrupted, true)
    }

    private func cancelAfterAdmission(replace: Bool) async throws {
        let (store, id, url) = try fixture(keepingBodies: replace)
        let oldSpool = store.bodies
        let oldBody = Data("unreported body".utf8)
        let oldName = "admitted.response"
        let writerCanExit = DispatchSemaphore(value: 0)
        defer { writerCanExit.signal() }
        let run = try startGated(in: store, id: id, ledger: url, first: [request(id, "first")],
                                 tail: BusyPreview.encode([request(id, "admitted")], first: 2), tailCount: 1,
                                 admittedThrough: 2, plannedBeyondTail: true, beforeTail: {
            try oldSpool?.write(oldName, contents: oldBody)
        }, afterTail: { _, _ in
            guard writerCanExit.wait(timeout: .now() + 8) == .success else { throw POSIXError(.ETIMEDOUT) }
            try Task.checkCancellation()
        })
        await run.advance()
        await fulfillment(of: [run.tailMilestone], timeout: 8)
        if replace {
            store.begin("replacement")
            store.apply([request("replacement", "replacement-row")], from: "replacement")
            store.selectedID = "replacement-row"
            // Replacing the rows cannot inventory the old spool while its writer owns it.
            oldSpool?.settle()
            XCTAssertEqual(try oldSpool?.open(oldName).readAll(), oldBody)
        }
        run.task.cancel()
        await fulfillment(of: [run.cancelled], timeout: 8)
        writerCanExit.signal()
        let receipt = try await run.finish()
        XCTAssertEqual(receipt.outcome, .cancelled)
        XCTAssertEqual(receipt.receiver.admittedOrdinals, [1, 2])
        XCTAssertEqual(receipt.receiver.deliveredOrdinals, [1, 2])
        XCTAssertEqual(receipt.receiver.appliedOrdinals, replace ? [1] : [1, 2])
        XCTAssertEqual(store.sessionID, replace ? "replacement" : nil)
        if replace {
            XCTAssertEqual(store.order, ["replacement-row"])
            XCTAssertEqual(store.selectedID, "replacement-row")
            XCTAssertEqual(store.selected?.isPending, true)
            XCTAssertThrowsError(try oldSpool?.open(oldName))
        } else {
            XCTAssertEqual(store.flows["admitted"]?.interrupted, true)
        }
    }

    private final class Gate {
        var socket: EventSocket?
        var release: (@Sendable () -> Void)?
    }

    private struct GatedRun {
        let task: Task<BusyPreview.Receipt, Error>
        let advance: () async -> Void
        let finish: () async throws -> BusyPreview.Receipt
        let endInput: (EventSocket.PreviewInputEnd) async -> Void
        let tailMilestone: XCTestExpectation
        let cancelled: XCTestExpectation
    }

    private func startGated(in store: FlowStore, id: String, ledger: URL, first: [EventFrame], tail: Data,
                            tailCount: Int, admittedThrough: Int? = nil, refusedAt: Int? = nil,
                            diagnostics: Bool = false,
                            plannedBeyondTail: Bool = false, beforeTail: @escaping @Sendable () throws -> Void = {},
                            afterTail: @escaping @Sendable (FileHandle, inout BusyPreview.WriterReport) throws -> Void = { _, _ in },
                            onRefusal: @escaping @Sendable () -> Void = {}) throws -> GatedRun {
        let gate = Gate()
        let firstAdmitted = expectation(description: "reader admitted the initial batch")
        let firstHeld = expectation(description: "initial delivery awaits acknowledgement")
        let tailMilestone = expectation(description: "reader reached the expected ordinal")
        let (tailAllowed, releaseTail) = AsyncStream<Void>.makeStream()
        let cancelled = XCTestExpectation(description: "receiver observed cancellation")
        let firstWire = try BusyPreview.encode(first, first: 1)
        let count = first.count
        let workload = BusyPreview.Workload(plannedFrames: count + tailCount + (plannedBeyondTail ? 1 : 0)) { file, report in
            try report.send(firstWire, first: 1, count: count, to: file)
            var tailGate = tailAllowed.makeAsyncIterator()
            _ = await tailGate.next()
            try Task.checkCancellation()
            try beforeTail()
            try report.send(tail, first: count + 1, count: tailCount, to: file)
            try afterTail(file, &report)
        }
        let task = Task {
            try await BusyPreview.run(in: store, id: id, workload: workload, ledgerURL: ledger, diagnostics: diagnostics, automaticFlush: false,
                                      holdAcknowledgement: { acknowledge in
                if gate.release == nil {
                    gate.release = acknowledge
                    firstHeld.fulfill()
                } else { acknowledge() }
            }, observe: { observation in
                switch observation {
                case .admitted(.event(let event), _, _):
                    if event.fixtureOrdinal == count { firstAdmitted.fulfill() }
                    if event.fixtureOrdinal == admittedThrough { tailMilestone.fulfill() }
                case .refused(.event(let event), _, _, _):
                    if event.fixtureOrdinal == refusedAt {
                        onRefusal()
                        tailMilestone.fulfill()
                    }
                case .inputEnded(.cancelled): cancelled.fulfill()
                default: break
                }
            }, socketReady: { gate.socket = $0 })
        }
        return .init(task: task, advance: {
            await self.fulfillment(of: [firstAdmitted], timeout: 8)
            gate.socket?.flushPreviewForTesting()
            await self.fulfillment(of: [firstHeld], timeout: 8)
            releaseTail.finish()
        }, finish: {
            if let release = gate.release { release() }
            else { task.cancel() }
            return try await task.value
        }, endInput: { reason in
            gate.socket?.finishPreviewInput(reason)
            await gate.socket?.waitUntilClosed()
        }, tailMilestone: tailMilestone, cancelled: cancelled)
    }

    private func fixture(keepingBodies: Bool = false) throws -> (FlowStore, String, URL) {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let spool = keepingBodies ? try BodySpool(root: root.appendingPathComponent("Spool/Bodies"), id: id) : nil
        let store = FlowStore(rowLimit: keepingBodies ? 500 : 40)
        PreviewFixture.seed(store, bodies: spool, session: id)
        return (store, id, root.appendingPathComponent("ledger.json"))
    }

    private func request(_ id: String, _ flow: String, bytes: Int? = nil) -> EventFrame {
        let snapshot = bytes.map { MessageSnapshot(body: .init(kind: .text, text: String(repeating: "a", count: max(0, $0)))) }
        return .event(.init(sessionID: id, type: .request, flowID: flow, method: "GET",
                           url: "https://api.parcel.test/\(flow)", started: 1_000, request: snapshot))
    }

    private func stored(_ id: String, _ record: StoredRecord) -> EventFrame {
        .event(.init(sessionID: id, type: .stored, bodies: [record]))
    }

    private func marker(_ id: String) -> EventFrame {
        .event(.init(sessionID: id, type: .diagnostic, category: BusyPreview.sentinel))
    }
}
#endif
