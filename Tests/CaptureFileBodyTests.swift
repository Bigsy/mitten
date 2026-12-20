import CryptoKit
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureFileBodyTests: XCTestCase {
    private func spoolDirectories(_ root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: $0) != nil }
    }

    private func bodyRecord(_ id: String, _ side: StoredRecord.Side, _ data: Data, in spool: BodySpool,
                            encoding: String? = nil, reason: StoredBody.Reason? = nil,
                            contentType: String? = nil) throws -> StoredRecord {
        let record = StoredRecord(flowID: id, side: side, bytes: data.count, diskBytes: BodyFormat.diskSize(data.count),
                                  complete: reason == nil, reason: reason, encoding: encoding, contentType: contentType)
        XCTAssertEqual(try spool.write(record.name, contents: data), record.diskBytes)
        return record
    }

    func testNativeCaptureReopensLiveSettledAndUnavailableBodies() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let first = try BodySpool(root: root, id: UUID().uuidString)
        let live = try BodySpool(root: root, id: UUID().uuidString)
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root))
        defer { capture.store.discardBodiesNow() }
        let store = capture.store
        let wire = PreviewFixture.gzip(Data(String(repeating: "Parcel body text\n", count: 80_000).utf8))
        let prefix = Data((0..<(CaptureFile.bodyChunkSize + 17)).map { UInt8(truncatingIfNeeded: $0) })
        let complete = try bodyRecord("settled", .response, wire, in: first, encoding: "gzip", contentType: "text/plain")
        let incomplete = try bodyRecord("live", .response, prefix, in: live, reason: .interrupted,
                                        contentType: "application/octet-stream")
        let missing = try bodyRecord("live", .request, Data("removed from disk".utf8), in: live)
        store.begin(first.id, bodies: first)
        store.apply([.event(FlowEvent(sessionID: first.id, type: .response, flowID: "settled", status: 200)),
                     .event(FlowEvent(sessionID: first.id, type: .stored, bodies: [complete]))], from: first.id)
        store.begin(live.id, bodies: live, continuingCapture: true)
        store.apply([.event(FlowEvent(sessionID: live.id, type: .request, flowID: "live")),
                     .event(FlowEvent(sessionID: live.id, type: .stored, bodies: [incomplete, missing]))], from: live.id)
        live.delete([missing.name])
        live.settle()
        store.selectedID = "live"
        let noteTarget = try XCTUnwrap(store.noteTarget(for: "live"))
        try store.applyNote("Partial response from Parcel", to: noteTarget)
        let estimate = store.captureSizeEstimate()
        XCTAssertGreaterThan(estimate.withBodies - estimate.withoutBodies, (wire.count + prefix.count) / 3 * 4)

        let url = folder.appendingPathComponent("native.mitten")
        try await capture.saveCapture(to: url)
        XCTAssertThrowsError(try LegacyCaptureFileV1.read(from: url)) { error in
            guard case CaptureFileError.version(2) = error else { return XCTFail("Expected v2 rejection, got \(error)") }
        }
        capture.closeWindow()
        try await capture.openCapture(from: url)
        XCTAssertEqual(store.order, ["settled", "live"])
        XCTAssertEqual(store.selectedID, "live")
        XCTAssertEqual(store.selected?.interrupted, true)
        XCTAssertEqual(store.storedBytes, complete.diskBytes + incomplete.diskBytes)
        XCTAssertEqual(store.storedIDs, ["settled", "live"])
        let restored = try XCTUnwrap(store.flows["settled"])
        let partial = try XCTUnwrap(store.selected)
        XCTAssertEqual(partial.note, "Partial response from Parcel")
        let spool = try XCTUnwrap(store.bodySpool(for: restored))
        XCTAssertTrue(store.bodySpool(for: partial) === spool)
        XCTAssertNotEqual(spool.id, first.id)
        XCTAssertNotEqual(spool.id, live.id)
        XCTAssertEqual(restored.response.stored, complete.body)
        XCTAssertEqual(partial.response.stored, incomplete.body)
        XCTAssertEqual(partial.request.stored, StoredBody(bytes: 0, complete: false, reason: .unavailable))
        XCTAssertEqual(try spool.open(complete.name).readAll(), wire)
        XCTAssertEqual(try spool.open(incomplete.name).readAll(), prefix)
        let ciphertext = try Data(contentsOf: spool.directory.appendingPathComponent(incomplete.name))
        XCTAssertEqual(ciphertext.count, incomplete.diskBytes)
        XCTAssertTrue(ciphertext.starts(with: BodyFormat.magic))
        XCTAssertNil(ciphertext.range(of: prefix.prefix(64)))
        let request = try XCTUnwrap(BodyRequest(flow: restored, side: .response))
        let text = try await BodyLoader.loadDetached(request, spool)
        XCTAssertTrue(text.text?.hasPrefix("Parcel body text\n") == true)
        let hex = try XCTUnwrap(HexPager.request(flowID: partial.id, side: .response, message: partial.response, showing: true))
        let source = try await HexPager.openDetached(hex, spool)
        let page = try await ReplayInput.offMain { try HexPager.readPage(0, of: source) }
        XCTAssertEqual(page, prefix.prefix(HexLayout.pageBytes))

        try await capture.saveCapture(to: url, includingBodies: false)
        XCTAssertEqual(try LegacyCaptureFileV1.read(from: url).selectedID, "live")
        try await capture.openCapture(from: url)
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertNil(store.selected?.response.stored)
        XCTAssertEqual(store.selected?.note, "Partial response from Parcel")
    }

    func testOpenCaptureWaitsForClosingCaptureInventory() async throws {
        try await openWithPendingInventory()
    }

    func testCancellingOpenDiscardsStagedBodiesBeforeInventoryEnds() async throws {
        try await openWithPendingInventory(interrupt: { _, opening in opening.cancel() })
    }

    func testClosingWindowDiscardsStagedBodiesBeforeInventoryEnds() async throws {
        try await openWithPendingInventory(interrupt: { capture, _ in capture.closeWindow() })
    }

    private func openWithPendingInventory(interrupt: ((CaptureSession, Task<Void, Error>) -> Void)? = nil) async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let staged = expectation(description: "Read completed with the archive staged")
        let store = FlowStore(replaySpoolRoot: root)
        defer { store.discardBodiesNow() }
        let capture = CaptureSession(store: store, readCapture: { url, root, limit in
            let archive = try CaptureFile.read(from: url, spoolRoot: root, storedLimit: limit)
            staged.fulfill()
            return archive
        })
        let bytes = Data(repeating: 0x7a, count: 65_536)
        let record = try bodyRecord("old", .response, bytes, in: spool)
        store.begin(spool.id, bodies: spool)
        store.apply([.event(.init(sessionID: spool.id, type: .response, flowID: record.flowID, status: 200)),
                     .event(.init(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        let url = folder.appendingPathComponent("retiring.mitten")
        try await capture.saveCapture(to: url)

        let parked = expectation(description: "Old spool queue parked ahead of inventory")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        spool.delete([], completion: {
            parked.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + .seconds(10)), .success)
        })
        await fulfillment(of: [parked], timeout: 5)
        capture.closeWindow()

        let premature = expectation(description: "Import completed before the old inventory ran")
        premature.isInverted = true
        var checkedPending = false
        let opening = Task {
            defer { if !checkedPending { premature.fulfill() } }
            try await capture.openCapture(from: url)
        }
        await fulfillment(of: [staged], timeout: 5)
        await fulfillment(of: [premature], timeout: 0.2)
        checkedPending = true
        if let interrupt {
            let cancelled = expectation(description: "Import ended while the old spool is still parked")
            let observer = Task {
                let result = await opening.result
                cancelled.fulfill()
                return result
            }
            interrupt(capture, opening)
            await fulfillment(of: [cancelled], timeout: 5)
            XCTAssertFalse(capture.fileBusy)
            XCTAssertNil(store.presentationID)
            XCTAssertEqual(try spoolDirectories(root), [spool.id])
            release.signal()
            do {
                try await observer.value.get()
                XCTFail("Interrupted import replaced the capture")
            } catch is CancellationError {}
            return
        }
        release.signal()
        try await opening.value
        XCTAssertEqual(try spoolDirectories(root), [try XCTUnwrap(store.presentationID)])
        XCTAssertEqual(store.storedBytes, record.diskBytes)
        let restored = try XCTUnwrap(store.flows[record.flowID])
        XCTAssertEqual(try store.bodySpool(for: restored)?.open(record.name).readAll(), bytes)
    }

    func testCaptureConfirmationFreezesNotesInBothNativeModes() async throws {
        let folder = try makeTemporaryDirectory()
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: folder.appendingPathComponent("bodies")))
        let store = capture.store
        let note = "  Quantity was zero.\r\n The order API requires a positive quantity. 📦 cafe\u{301}  "
        let tunnelNote = "Parcel TLS connection"
        for includesBodies in [false, true] {
            PreviewFixture.seed(store)
            let order = try XCTUnwrap(store.selected)
            let estimate = store.captureSizeEstimate()
            let target = try XCTUnwrap(store.noteTarget(for: order.id))
            try store.applyNote(note, to: target)
            let notedEstimate = store.captureSizeEstimate()
            XCTAssertEqual(notedEstimate.withBodies - estimate.withBodies, note.utf8.count)
            XCTAssertEqual(notedEstimate.withoutBodies - estimate.withoutBodies, note.utf8.count)

            store.apply([.event(.init(sessionID: PreviewFixture.session, type: .tunnel, flowID: "parcel-tls",
                                      state: "open", key: "parcel.test"))], from: PreviewFixture.session)
            store.selectedID = "parcel-tls"
            try store.applyNote(tunnelNote, to: XCTUnwrap(store.noteTarget(for: "parcel-tls")))
            store.selectedID = order.id
            let savedTarget = try XCTUnwrap(store.noteTarget(for: order.id))
            store.setFilter("method:GET")
            XCTAssertNil(store.selected)

            let confirmation = try capture.confirmCaptureSave(includingBodies: includesBodies)
            try store.applyNote("A later edit", to: savedTarget)
            let url = folder.appendingPathComponent(includesBodies ? "bodies.mitten" : "previews.mitten")
            try await capture.saveCapture(confirmation, to: url)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            if !includesBodies {
                let frozen = try LegacyCaptureFileV1.read(from: url)
                XCTAssertEqual(frozen.selectedID, order.id)
                XCTAssertEqual(frozen.flows.count, store.order.count)
            }

            try await capture.openCapture(from: url)
            XCTAssertEqual(store.filter, "method:GET")
            XCTAssertEqual(store.selectedID, order.id)
            XCTAssertNil(store.selected)
            XCTAssertEqual(store.flows["parcel-tls"]?.note, tunnelNote)
            XCTAssertNil(store.flows["parcel-0"]?.note)
            store.setFilter("")
            XCTAssertEqual(store.selected?.request.body, order.request.body)
            XCTAssertEqual(store.selected?.response.body, order.response.body)
            XCTAssertEqual(store.selected?.note.map { Data($0.utf8) }, Data(note.utf8))
            try store.applyNote("\n \t", to: XCTUnwrap(store.noteTarget(for: order.id)))
            try await capture.saveCapture(to: url, includingBodies: includesBodies)
            try await capture.openCapture(from: url)
            XCTAssertNil(store.selected?.note)
            XCTAssertEqual(store.flows["parcel-tls"]?.note, tunnelNote)
        }
    }

    func testMalformedNoteRecordsLeaveCaptureAndDestinationIntact() async throws {
        let folder = try makeTemporaryDirectory()
        let capture = CaptureSession()
        PreviewFixture.seed(capture.store)
        let target = try XCTUnwrap(capture.store.noteTarget(for: "order-17"))
        try capture.store.applyNote("Retained note", to: target)
        let presentation = capture.store.presentationID
        let oversized = String(repeating: "📦", count: TrafficFlow.noteByteLimit / 4 + 1)
        for includesBodies in [false, true] {
            var file = try capture.store.captureSnapshot(includingBodies: includesBodies).capture
            file.flows = [try XCTUnwrap(capture.store.selected)]
            let url = folder.appendingPathComponent("protected.mitten")
            try capture.store.captureSnapshot(includingBodies: includesBodies).stage(to: url).commit()
            let original = try Data(contentsOf: url)
            let lines = original.split(separator: 10)
            let rowIndex = try XCTUnwrap(capture.store.order.firstIndex(of: "order-17")) + 1
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[rowIndex])) as? [String: Any])
            file.flows[0].note = oversized
            XCTAssertThrowsError(try file.write(to: url))
            file.flows[0].note = "HAR annotation"
            file.flows[0].request.harBody = .absent
            XCTAssertThrowsError(try file.write(to: url))
            XCTAssertEqual(try Data(contentsOf: url), original)

            var harRow = row
            var request = try XCTUnwrap(harRow["request"] as? [String: Any])
            request["harBody"] = "absent"
            harRow["request"] = request
            let malformedRows = [row.merging(["note": oversized]) { _, new in new },
                                 row.merging(["note": ["text": "Wrong type"]]) { _, new in new }, harRow]
            for malformedRow in malformedRows {
                var records = lines.map { Data($0) }
                records[rowIndex] = try JSONSerialization.data(withJSONObject: malformedRow)
                var contents = Data(records.joined(separator: [UInt8(10)]))
                contents.append(10)
                let malformed = folder.appendingPathComponent("malformed.mitten")
                try contents.write(to: malformed)
                do { try await capture.openCapture(from: malformed); XCTFail("Malformed note opened") } catch {}
                XCTAssertEqual(capture.store.presentationID, presentation)
                XCTAssertEqual(capture.store.selected?.note, "Retained note")
            }
        }
    }

    func testNativeCaptureStreamsNearCapAndKeepsEmptyReleasedAndAbsentStates() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let length = BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit)
        let writer = try spool.startWrite("large.response")
        let block = Data((0..<CaptureFile.bodyChunkSize).map { UInt8(truncatingIfNeeded: $0) })
        var digest = SHA256()
        for (index, offset) in stride(from: 0, to: length, by: block.count).enumerated() {
            var bytes = Data(block.prefix(length - offset))
            bytes[0] = UInt8(truncatingIfNeeded: index)
            digest.update(data: bytes)
            try writer.append(bytes)
        }
        let diskBytes = try writer.finish()
        let large = StoredBody(bytes: length, complete: true, contentType: "application/octet-stream")
        let released = StoredBody(bytes: 512, complete: false, reason: .bodyLimit, released: true)
        let empty = StoredBody(bytes: 0, complete: true)
        let file = CaptureFile(version: 2, flows: [
            TrafficFlow(id: "large", request: .init(stored: released), response: .init(stored: large)),
            TrafficFlow(id: "empty", request: .init(body: .init(kind: .empty), stored: empty)),
        ], filter: "", scope: .all, evicted: 0, released: 0)
        let url = folder.appendingPathComponent("near-cap.mitten")
        try file.write(to: url, bodyReader: spool.open)
        let archive = try CaptureFile.read(from: url, spoolRoot: root)
        XCTAssertEqual(archive.storedBytes, diskBytes)
        XCTAssertEqual(archive.capture.flows, file.flows)
        let reopened = try XCTUnwrap(archive.spool)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: reopened.path)),
                       ["large.response", BodySpool.lockName])
        let reader = try reopened.open("large.response")
        var importedDigest = SHA256()
        for index in 0..<reader.chunkCount { importedDigest.update(data: try reader.chunk(index)) }
        XCTAssertEqual(importedDigest.finalize(), digest.finalize())
        let wireStart = try FileHandle(forReadingFrom: spool.directory.appendingPathComponent("large.response"))
        defer { try? wireStart.close() }
        let importedStart = try FileHandle(forReadingFrom: reopened.directory.appendingPathComponent("large.response"))
        defer { try? importedStart.close() }
        XCTAssertNotEqual(try wireStart.read(upToCount: 256), try importedStart.read(upToCount: 256))
    }

    func testNativeCaptureKeepsPendingAndFailedStreamPreviewsSeparateFromBody() async throws {
        let folder = try makeTemporaryDirectory()
        let spool = try BodySpool(root: folder.appendingPathComponent("private/bodies"), id: UUID().uuidString)
        let capture = CaptureSession()
        let store = capture.store
        let session = spool.id
        let request = BodyPreview(kind: .text, text: "upload in progress", mime: "text/plain")
        let response = BodyPreview(kind: .text, text: "response started", mime: "text/plain",
                                   contentType: "text/plain; charset=windows-1252")
        store.begin(session, bodies: spool)
        store.apply([
            .event(FlowEvent(sessionID: session, type: .request, flowID: "pending")),
            .event(FlowEvent(sessionID: session, type: .preview, flowID: "pending",
                             request: .init(body: request), response: .init(body: response))),
            .event(FlowEvent(sessionID: session, type: .request, flowID: "failed")),
            .event(FlowEvent(sessionID: session, type: .preview, flowID: "failed", response: .init(body: response))),
            .event(FlowEvent(sessionID: session, type: .error, flowID: "failed", reason: "Transfer reset")),
            .event(FlowEvent(sessionID: session, type: .stored, bodies: [
                StoredRecord(flowID: "failed", side: .response, bytes: 0, complete: false, reason: .writeFailed),
            ])),
        ], from: session)

        let file = folder.appendingPathComponent("stream-previews.mitten")
        try await capture.saveCapture(to: file)
        try await capture.openCapture(from: file)
        let pending = try XCTUnwrap(store.flows["pending"])
        let failed = try XCTUnwrap(store.flows["failed"])
        XCTAssertTrue(pending.interrupted)
        XCTAssertEqual(pending.request.streamPreview?.text, request.text)
        XCTAssertEqual(pending.response.streamPreview?.text, response.text)
        XCTAssertEqual(pending.response.streamPreview?.contentType, response.contentType)
        XCTAssertEqual(pending.response.streamPreview?.truncated, true)
        XCTAssertNil(pending.request.body)
        XCTAssertNil(pending.response.body)
        XCTAssertEqual(pending.request.stored?.reason, .unavailable)
        XCTAssertEqual(pending.response.stored?.reason, .unavailable)
        XCTAssertEqual(failed.error, "Transfer reset")
        XCTAssertEqual(failed.response.streamPreview?.text, response.text)
        XCTAssertEqual(failed.response.stored?.reason, .writeFailed)
        XCTAssertEqual(store.streamPreviewBytes, request.size + response.size * 2)
        XCTAssertEqual(store.storedBytes, 0)

        let har = folder.appendingPathComponent("stream-previews.har")
        try HARExport(flows: [pending, failed], redacted: false).write(to: har)
        let contents = try String(contentsOf: har, encoding: .utf8)
        XCTAssertFalse(contents.contains("upload in progress"))
        XCTAssertFalse(contents.contains("response started"))

        let limited = FlowStore(streamPreviewLimit: request.size)
        PreviewFixture.seed(limited)
        let imported = try CaptureFile.read(from: file)
        XCTAssertThrowsError(try limited.restore(imported, name: "over-budget.mitten"))
        XCTAssertEqual(limited.presentationID, PreviewFixture.session)

        try await capture.saveCapture(to: file, includingBodies: false)
        try await capture.openCapture(from: file)
        XCTAssertNil(store.flows["pending"]?.response.streamPreview)
        XCTAssertEqual(store.streamPreviewBytes, 0)
    }

    func testMalformedBodyArchiveLeavesPresentationAndNoScratch() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: folder.appendingPathComponent("private/source"), id: UUID().uuidString)
        let bytes = Data(repeating: 0xab, count: CaptureFile.bodyChunkSize + 1)
        let record = try bodyRecord("binary", .response, bytes, in: spool)
        let small = try bodyRecord("binary", .request, Data([0x42]), in: spool)
        let file = CaptureFile(version: 2, flows: [
            TrafficFlow(id: "binary", request: .init(stored: small.body), response: .init(stored: record.body)),
            TrafficFlow(id: "metadata"),
        ], filter: "", scope: .all, evicted: 0, released: 0)
        let valid = folder.appendingPathComponent("valid.mitten")
        try file.write(to: valid, bodyReader: spool.open)
        let lines = try Data(contentsOf: valid).split(separator: 10).map { Data($0) }
        XCTAssertEqual(lines.count, 6)

        func changed(_ index: Int, _ change: (inout [String: Any]) -> Void) throws -> [Data] {
            var output = lines
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: output[index]) as? [String: Any])
            change(&json)
            output[index] = try JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
            return output
        }
        func changeBody(_ fields: [String: Any]) throws -> [Data] {
            try changed(1) { flow in
                var response = flow["response"] as? [String: Any] ?? [:]
                var body = response["stored"] as? [String: Any] ?? [:]
                body.merge(fields) { _, new in new }
                response["stored"] = body
                flow["response"] = response
            }
        }
        var swapped = lines
        swapped.swapAt(4, 5)
        let malformed: [(name: String, records: [Data], newline: Bool)] = [
            ("unknown-side", try changed(4) { $0["side"] = "other" }, true),
            ("wrong-side", try changed(4) { $0["side"] = "request" }, true),
            ("unknown-flow", try changed(4) { $0["flow"] = 8 }, true),
            ("sequence-gap", try changed(4) { $0["index"] = 1 }, true),
            ("reordered", swapped, true),
            ("extra-record", lines + [lines[5]], true),
            ("duplicate-chunk", Array(lines.prefix(5)) + [lines[4], lines[5]], true),
            ("missing-final-record", Array(lines.dropLast()), true),
            ("missing-newline", lines, false),
            ("missing-digest", try changed(5) { $0.removeValue(forKey: "sha256") }, true),
            ("digest-mismatch", try changed(5) { $0["base64"] = "qg==" }, true),
            ("invalid-base64", try changed(5) { $0["base64"] = "!!!!" }, true),
            ("wrong-length", try changed(5) { $0["base64"] = "q6s=" }, true),
            ("oversized-chunk", try changed(5) { $0["base64"] = String(repeating: "A", count: 400_000) }, true),
            ("manifest-count-overflow", try changed(0) { $0["count"] = Int.max }, true),
            ("body-length-overflow", try changeBody(["bytes": Int.max]), true),
            ("body-cap", try changeBody(["bytes": BodySpoolPolicy.current.bodyLimit]), true),
            ("unknown-completeness", try changeBody(["complete": false]), true),
            ("duplicate-flow", try changed(2) { $0["id"] = "binary" }, true),
            ("unsafe-id", try changed(1) { $0["id"] = "../binary" }, true),
        ]

        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root))
        PreviewFixture.seed(capture.store)
        let previous = capture.store.presentationID
        for item in malformed {
            let url = folder.appendingPathComponent(item.name + ".mitten")
            var data = Data(item.records.joined(separator: [UInt8(10)]))
            if item.newline { data.append(10) }
            try data.write(to: url)
            do { try await capture.openCapture(from: url); XCTFail("Opened \(item.name)") } catch { }
            XCTAssertEqual(capture.store.presentationID, previous, item.name)
            XCTAssertEqual(capture.store.selectedID, "order-17", item.name)
            XCTAssertTrue(try spoolDirectories(root).isEmpty, item.name)
        }
        // Each file fits this budget alone, but their encrypted sizes together exceed it.
        XCTAssertThrowsError(try CaptureFile.read(from: valid, spoolRoot: root, storedLimit: record.diskBytes))
        XCTAssertTrue(try spoolDirectories(root).isEmpty)
        XCTAssertFalse(capture.fileBusy)
    }

    func testNativeSnapshotSurvivesEvictionButRejectsCorruptPromisedBytes() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let store = FlowStore(rowLimit: 1)
        store.begin(spool.id, bodies: spool)
        let bytes = Data(repeating: 0x77, count: 2 * BodyFormat.chunkSize)
        let record = try bodyRecord("before", .response, bytes, in: spool)
        store.apply([.event(FlowEvent(sessionID: spool.id, type: .request, flowID: "before")),
                     .event(FlowEvent(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        let original = try store.captureSnapshot(includingBodies: true)
        let file = try FileHandle(forWritingTo: spool.directory.appendingPathComponent(record.name))
        try file.seek(toOffset: UInt64(BodyFormat.headerSize))
        try file.write(contentsOf: Data([0xff, 0xff, 0xff, 0xff]))
        try file.close()
        let corrupt = try store.captureSnapshot(includingBodies: true)
        store.apply([.event(FlowEvent(sessionID: spool.id, type: .request, flowID: "after"))], from: spool.id)
        spool.settle()
        XCTAssertEqual(store.order, ["after"])
        XCTAssertThrowsError(try spool.open(record.name))

        let url = folder.appendingPathComponent("snapshot.mitten")
        try original.stage(to: url).commit()
        let saved = try Data(contentsOf: url)
        let archive = try CaptureFile.read(from: url, spoolRoot: root)
        XCTAssertEqual(try archive.spool?.open(record.name).readAll(), bytes)
        XCTAssertThrowsError(try corrupt.stage(to: url))
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       ["private", "snapshot.mitten"])
    }

    func testCancelledImportDisposesStagedBodiesAndKeepsExistingRows() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/imported")
        let source = try BodySpool(root: folder.appendingPathComponent("private/source"), id: UUID().uuidString)
        let record = try bodyRecord("test", .response, Data(repeating: 1, count: 65_536), in: source)
        let file = CaptureFile(version: 2, flows: [TrafficFlow(id: "test", response: .init(stored: record.body))],
                               filter: "", scope: .all, evicted: 0, released: 0)
        let url = folder.appendingPathComponent("cancel.mitten")
        try file.write(to: url, bodyReader: source.open)

        let staged = expectation(description: "Import has an encrypted spool")
        let gate = DispatchSemaphore(value: 0)
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root), readCapture: { url, root, limit in
            let archive = try CaptureFile.read(from: url, spoolRoot: root, storedLimit: limit)
            staged.fulfill()
            guard gate.wait(timeout: .now() + 10) == .success else { throw CaptureFileError.changed }
            return archive
        })
        PreviewFixture.seed(capture.store)
        let presentation = capture.store.presentationID
        let opening = Task { try await capture.openCapture(from: url) }
        await fulfillment(of: [staged], timeout: 5)
        XCTAssertEqual(try spoolDirectories(root).count, 1)
        XCTAssertFalse(capture.canRequestCapture)
        opening.cancel()
        gate.signal()
        do { try await opening.value; XCTFail("Cancelled import replaced the presentation") } catch is CancellationError { }
        XCTAssertEqual(capture.store.presentationID, presentation)
        XCTAssertEqual(capture.store.selectedID, "order-17")
        XCTAssertTrue(try spoolDirectories(root).isEmpty)
        XCTAssertFalse(capture.fileBusy)
    }

    func testImportRefusesPinnedRetiredBytesAndSucceedsAfterTheReaderCloses() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/imported")
        let spool = try BodySpool(root: folder.appendingPathComponent("private/current"), id: UUID().uuidString)
        let bytes = Data(repeating: 0xab, count: 65_536)
        let record = try bodyRecord("pinned", .response, bytes, in: spool)
        let file = CaptureFile(version: 2, flows: [TrafficFlow(id: record.flowID, response: .init(stored: record.body))],
                               selectedID: record.flowID, filter: "", scope: .all, evicted: 0, released: 0)
        let url = folder.appendingPathComponent("pinned.mitten")
        try file.write(to: url, bodyReader: spool.open)
        let store = FlowStore(rowLimit: 1, storedLimit: record.diskBytes, replaySpoolRoot: root)
        let capture = CaptureSession(store: store)
        defer { store.discardBodiesNow() }
        store.begin(spool.id, bodies: spool)
        store.apply([.event(FlowEvent(sessionID: spool.id, type: .request, flowID: record.flowID)),
                     .event(FlowEvent(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        var reader: BodyReader? = try spool.open(record.name)
        store.apply([.event(FlowEvent(sessionID: spool.id, type: .request, flowID: "current"))], from: spool.id)
        store.end()
        store.selectedID = "current"
        let presentation = store.presentationID
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertEqual(store.reservedReplayBytes, record.diskBytes)
        do {
            try await capture.openCapture(from: url)
            XCTFail("Import replaced the presentation over the aggregate body limit")
        } catch CaptureFileError.bodyBudget {}
        XCTAssertEqual(store.presentationID, presentation)
        XCTAssertEqual(store.selectedID, "current")
        XCTAssertEqual(try reader?.readAll(), bytes)
        try await eventually("the import's spool removal", timeout: .seconds(1)) { try spoolDirectories(root).isEmpty }

        reader = nil
        await eventually("the reservation's release", timeout: .seconds(1)) { store.reservedReplayBytes == 0 }
        try await capture.openCapture(from: url)
        XCTAssertEqual(store.selectedID, record.flowID)
        XCTAssertEqual(store.storedBytes, record.diskBytes)
        let restored = try XCTUnwrap(store.selected)
        XCTAssertEqual(try store.bodySpool(for: restored)?.open(record.name).readAll(), bytes)
    }

    func testReopeningAtTheBodyLimitWaitsForAReaderOfTheCurrentCapture() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let bytes = Data(repeating: 0x7a, count: 65_536)
        let record = try bodyRecord("retained", .response, bytes, in: spool)
        let store = FlowStore(storedLimit: record.diskBytes, replaySpoolRoot: root)
        let capture = CaptureSession(store: store)
        defer { store.discardBodiesNow() }
        store.begin(spool.id, bodies: spool)
        store.apply([.event(FlowEvent(sessionID: spool.id, type: .response, flowID: record.flowID, status: 200)),
                     .event(FlowEvent(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        store.end()
        store.selectedID = record.flowID
        let url = folder.appendingPathComponent("retained.mitten")
        try await capture.saveCapture(to: url)

        func openDuringAdmission(shouldReadOldBody: Bool) -> XCTestExpectation {
            let completed = expectation(description: "Concurrent body read finished after admission")
            store.bodyReplacementPreparedForTesting = {
                let opening = DispatchSemaphore(value: 0)
                let finished = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    opening.signal()
                    defer {
                        finished.signal()
                        completed.fulfill()
                    }
                    do {
                        let contents = try spool.open(record.name).readAll()
                        XCTAssertTrue(shouldReadOldBody, "Successful replacement exposed the old body")
                        XCTAssertEqual(contents, bytes)
                    } catch {
                        XCTAssertFalse(shouldReadOldBody, "Rejected replacement interrupted the read")
                        XCTAssertEqual((error as? POSIXError)?.code, .ENOENT)
                    }
                }
                XCTAssertEqual(opening.wait(timeout: .now() + .seconds(2)), .success)
                XCTAssertEqual(finished.wait(timeout: .now() + .milliseconds(100)), .timedOut)
            }
            return completed
        }

        var reader: BodyReader? = try spool.open(record.name)
        let refusedRead = openDuringAdmission(shouldReadOldBody: true)
        do {
            try await capture.openCapture(from: url)
            XCTFail("Import replaced a presentation whose retained bytes were still pinned")
        } catch CaptureFileError.bodyBudget {}
        await fulfillment(of: [refusedRead], timeout: 2)
        XCTAssertEqual(store.presentationID, spool.id)
        XCTAssertEqual(store.selectedID, record.flowID)
        XCTAssertEqual(try reader?.readAll(), bytes)
        XCTAssertEqual(try spool.open(record.name).readAll(), bytes)

        reader = nil
        let retiredRead = openDuringAdmission(shouldReadOldBody: false)
        try await capture.openCapture(from: url)
        await fulfillment(of: [retiredRead], timeout: 2)
        XCTAssertEqual(store.selectedID, record.flowID)
        XCTAssertNotEqual(store.presentationID, spool.id)
        XCTAssertEqual(store.storedBytes, record.diskBytes)
        let restored = try XCTUnwrap(store.selected)
        XCTAssertEqual(try store.bodySpool(for: restored)?.open(record.name).readAll(), bytes)
    }

    func testImportRefusesPendingReplayReservation() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        defer { spool.discardNow() }
        let record = try bodyRecord("archived", .response, Data(repeating: 0x7a, count: 65_536), in: spool)
        let file = CaptureFile(version: 2, flows: [TrafficFlow(id: record.flowID, response: .init(stored: record.body))],
                               selectedID: record.flowID, filter: "", scope: .all, evicted: 0, released: 0)
        let url = folder.appendingPathComponent("reserved.mitten")
        try file.write(to: url, bodyReader: spool.open)
        let store = FlowStore(storedLimit: record.diskBytes, replaySpoolRoot: root)
        defer { store.discardBodiesNow() }
        let staged = try CaptureFile.read(from: url, spoolRoot: root, storedLimit: record.diskBytes)
        defer { staged.spool?.discardNow() }
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/"
        // The reply cannot settle the reservation until this main-actor check returns.
        try store.sendRequest(draft)
        let selected = store.selectedID
        XCTAssertEqual(store.reservedReplayBytes, record.diskBytes)
        XCTAssertThrowsError(try store.restore(staged, name: url.lastPathComponent)) { error in
            guard case CaptureFileError.bodyBudget = error else { return XCTFail("Expected a budget error, got \(error)") }
        }
        XCTAssertEqual(store.selectedID, selected)
    }
}
