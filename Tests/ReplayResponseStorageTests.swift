import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ReplayResponseStorageTests: XCTestCase {
    func testComparisonUsesEachResponsesSpoolAndReopensFromSnapshots() async throws {
        let base = try startReplayOrigin()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        let captured = try SpoolFixture(self).spool()
        let root = "compare-parcel"
        let headers = [
            Header("Content-Type", "application/json"), Header("X-Parcel-Validation", "quantity"),
            Header("X-Parcel-Stage", "one"), Header("x-parcel-stage", "two")
        ]
        let body = Data(PreviewFixture.response.utf8)
        let record = StoredRecord(flowID: root, side: .response, bytes: body.count, complete: true)
        try captured.write(record.name, contents: body)
        store.begin("compare-capture", bodies: captured)
        store.apply([
            .event(.init(sessionID: "compare-capture", type: .request, flowID: root, method: "POST",
                         url: base + "/v1/orders", request: .init(headers: [
                            Header("Content-Type", "application/json"), Header("X-Mitten-Test", "compare-replay")
                         ], body: .init(kind: .text, text: PreviewFixture.request, replayUTF8: true)))),
            .event(.init(sessionID: "compare-capture", type: .response, flowID: root, status: 422,
                         response: .init(headers: headers, body: .init(kind: .text, text: PreviewFixture.response, truncated: false)))),
            .event(.init(sessionID: "compare-capture", type: .stored, bodies: [record]))
        ], from: "compare-capture")
        store.selectedID = root
        XCTAssertNil(ResponseComparison(replay: try XCTUnwrap(store.selected), in: store))
        let nextCapture = try SpoolFixture(self).spool()
        store.begin("compare-recovery", bodies: nextCapture, continuingCapture: true)
        var draft = try await store.editRequest(root)
        try store.sendRequest(draft)
        let pending = try XCTUnwrap(ResponseComparison(replay: XCTUnwrap(store.selected), in: store))
        XCTAssertEqual(pending.statusChange, "Status unavailable")
        XCTAssertEqual(pending.replay.statusLabel, "Pending")
        let sameReplay = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        let same = try XCTUnwrap(ResponseComparison(replay: sameReplay, in: store))
        let identical = try await same.bodies.compare()
        XCTAssertEqual(identical, .identical(empty: false))
        XCTAssertEqual(same.replay.status, 422)

        draft.body = #"{"quantity":12}"#
        try await store.sendEditedRequest(draft)
        let revised = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        let replaySpool = try XCTUnwrap(store.bodySpool(for: revised))
        XCTAssertFalse(replaySpool === captured || replaySpool === nextCapture)
        let comparison = try XCTUnwrap(ResponseComparison(replay: revised, in: store))
        XCTAssertEqual(comparison.original.status, 422)
        XCTAssertEqual(comparison.replay.status, 201)
        XCTAssertEqual(comparison.headerChanges.first { $0.id == "x-parcel-validation" }?.kind, "Removed")
        let combined = try XCTUnwrap(comparison.headerChanges.first { $0.id == "x-parcel-stage" })
        XCTAssertEqual(combined.original, ["one", "two"])
        XCTAssertEqual(combined.replay.count, 1)
        let reported = try XCTUnwrap(combined.replay.first)
        XCTAssertTrue(reported.contains("one"))
        XCTAssertTrue(reported.contains("two"))
        XCTAssertEqual(combined.kind, "Reported values differ")
        XCTAssertTrue(comparison.headersMayBeCombined)
        let changed = try await comparison.bodies.compare()
        guard case .changed = changed else { return XCTFail("Expected a changed body, got \(changed)") }
        XCTAssertEqual(captured.openCount, 2)
        XCTAssertEqual(nextCapture.openCount, 0)
        XCTAssertEqual(replaySpool.openCount, 2)
        let requests = try await originJSON([[String: String]].self, base + "/requests")
        XCTAssertEqual(requests.map { $0["marker"] }, ["compare-replay", "compare-replay"])

        let savedURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mitten")
        defer { try? FileManager.default.removeItem(at: savedURL) }
        try store.snapshot().write(to: savedURL)
        store.reset()
        XCTAssertNil(store.selectedOriginal)
        try store.restore(CaptureFile.read(from: savedURL), name: savedURL.lastPathComponent)
        let reopened = try XCTUnwrap(store.selected)
        XCTAssertNil(store.bodySpool(for: reopened))
        let offline = try XCTUnwrap(ResponseComparison(replay: reopened, in: store))
        XCTAssertTrue(offline.headersMayBeCombined)
        XCTAssertEqual(offline.headerChanges.first { $0.id == "x-parcel-stage" }?.kind, "Reported values differ")
        let offlineResult = try await offline.bodies.compare()
        XCTAssertEqual(offlineResult, changed)
    }

    func testReadinessKeepsARequestSentOverAnOlderCaptureOrFile() async throws {
        for showingFile in [false, true] {
            let base = try startReplayOrigin()
            let store = FlowStore()
            defer { store.discardBodiesNow() }
            PreviewFixture.seed(store)
            if showingFile { try store.restore(store.snapshot(), name: "Previous.mitten") }
            else { store.end() }
            let previous = Set(store.order)
            var draft = ReplayDraft()
            draft.url = base + "/gated"
            try store.sendRequest(draft)
            let id = try XCTUnwrap(store.selectedID)
            try await waitForGatedRequest(at: base)
            XCTAssertTrue(store.flows[id]?.isPending == true)
            store.begin("new-run", rowsBeforeSetup: previous)
            XCTAssertEqual(store.order, [id])
            XCTAssertNil(store.openedFileName)
            XCTAssertEqual(store.selectedID, id)
            XCTAssertTrue(store.flows[id]?.isPending == true)

            _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
            let response = try await finishedReplay(store, id)
            XCTAssertEqual(response.status, 200)
            let spool = try XCTUnwrap(store.bodySpool(for: response))
            XCTAssertEqual(try spool.open(id + ".response").readAll(), Data("response".utf8))
        }
    }

    func testReadinessKeepsASetupReplayAndItsOriginalWhileRetiringOldBodies() async throws {
        let base = try startReplayOrigin()
        let store = FlowStore()
        let oldSpool = try SpoolFixture(self).spool()
        defer { store.discardBodiesNow() }
        store.begin("previous", bodies: oldSpool)
        let oldBytes = Data(repeating: 0x61, count: 70_000)
        try storedRequest(store, spool: oldSpool, id: "retired", url: base + "/previous", bytes: oldBytes, coding: "identity")
        var reader: BodyReader? = try oldSpool.open("retired.request")
        let original = FlowEvent(sessionID: "previous", type: .request, flowID: "original", method: "GET",
                                 url: base + "/gated",
                                 request: .init(headers: [], body: .init(kind: .empty, byteCount: 0)))
        store.apply([.event(original)], from: "previous")
        store.end()
        var prior = ReplayDraft()
        prior.url = base + "/prior"
        try store.sendRequest(prior)
        let previousLocal = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        let localSpool = try XCTUnwrap(store.bodySpool(for: previousLocal))
        let previousRows = Set(store.order)

        try store.sendRequest(ReplayDraft(try XCTUnwrap(store.flows["original"])))
        let replay = try XCTUnwrap(store.selectedID)
        try await waitForGatedRequest(at: base)
        XCTAssertTrue(store.flows[replay]?.isPending == true)
        store.begin("next", rowsBeforeSetup: previousRows)
        XCTAssertEqual(store.order, [replay, "original"])
        XCTAssertEqual(store.selectedID, replay)
        XCTAssertTrue(store.flows[replay]?.isPending == true)
        XCTAssertEqual(store.flows[replay]?.replayOf, "original")
        XCTAssertEqual(try reader?.readAll(), oldBytes)

        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
        let response = try await finishedReplay(store, replay)
        XCTAssertEqual(try localSpool.open(replay + ".response").readAll(), Data("response".utf8))
        let responseDisk = try XCTUnwrap(response.response.stored?.diskBytes)
        let pinnedDisk = BodyFormat.diskSize(oldBytes.count)
        await eventually("only the pinned capture file remains charged for retirement") {
            store.storedBytes == responseDisk && store.reservedReplayBytes == pinnedDisk
        }
        reader = nil
        await eventually("the last old capture reader released its charge") {
            store.storedBytes == responseDisk && store.reservedReplayBytes == 0
        }
    }

    private func waitForGatedRequest(at base: String) async throws {
        try await eventually("the origin to receive the gated request", timeout: .seconds(2)) {
            try await originJSON([String: Int].self, base + "/counts")["/gated"] == 1
        }
    }

    func testReplayResponseKeepsDeliveredBytesAndMarksInterruptedAndCappedFiles() async throws {
        let base = try startReplayOrigin()
        let delivered = Data(String(repeating: "Parcel complete replay response\n", count: 4096).utf8)
        // Every CaptureSession sweeps the shared spool root as it starts, and a sweep can take the lock of a
        // spool being created there, so the save below would fail with EAGAIN. A private root is not swept.
        let bodies = try makeTemporaryDirectory().appendingPathComponent("private/bodies")
        for (path, budget, reason) in [("/gzip-response", 262144, nil), ("/cut-response", 262144, .interrupted),
                                       ("/large-response", 90000, .sessionLimit)] as [(String, Int, StoredBody.Reason?)] {
            let store = FlowStore(storedLimit: budget, replaySpoolRoot: bodies)
            defer { store.discardBodiesNow() }
            var draft = ReplayDraft()
            draft.url = base + path + "?marker=slice5-host-delivered"
            try store.sendRequest(draft)
            let id = try XCTUnwrap(store.selectedID)
            if reason == .interrupted {
                let spool = try XCTUnwrap(store.bodySpool(for: XCTUnwrap(store.selected)))
                let path = spool.directory.appendingPathComponent(id + ".response").path
                await eventually("the response file") { FileManager.default.fileExists(atPath: path) }
                _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
            }
            let row = try await finishedReplay(store, id)
            let record = try XCTUnwrap(row.response.stored)
            let spool = try XCTUnwrap(store.bodySpool(for: row))
            let bytes = try spool.open(row.id + ".response").readAll()
            XCTAssertEqual(row.response.body?.truncated, true)
            XCTAssertEqual(record.urlSessionDelivered, true)
            XCTAssertEqual(record.complete, reason == nil)
            XCTAssertEqual(record.reason, reason)
            if reason == .interrupted {
                XCTAssertGreaterThan(bytes.count, 0)
                XCTAssertEqual(bytes, delivered.prefix(bytes.count))
            } else {
                XCTAssertEqual(bytes, delivered.prefix(BodyFormat.plaintextLimit(budget)))
            }
            XCTAssertLessThanOrEqual(store.storedBytes, budget)
            if path == "/gzip-response" {
                func header(_ name: String) -> String? {
                    row.response.headers?.first { $0.name.lowercased() == name }?.value
                }
                XCTAssertEqual(header("content-encoding"), "gzip")
                XCTAssertEqual(header("x-received-accept-encoding"), "identity")
                XCTAssertNotEqual(header("x-origin-sha256"), hash(bytes))
                XCTAssertEqual(hash(bytes), hash(delivered))
                XCTAssertTrue(record.opaqueDelivery)

                let capture = CaptureSession(store: store)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mitten")
                defer { try? FileManager.default.removeItem(at: file) }
                try await capture.saveCapture(to: file)
                try await capture.openCapture(from: file)
                let restored = try XCTUnwrap(store.selected)
                let imported = try XCTUnwrap(store.bodySpool(for: restored))
                XCTAssertTrue(restored.isLocallySent)
                XCTAssertEqual(restored.response.stored, record)
                XCTAssertEqual(try imported.open(row.id + ".response").readAll(), delivered)
                XCTAssertNotEqual(spool.id, imported.id)
            }
        }
    }

    func testCaptureStopDuringReplayWritePreservesReplayAndResetRemovesItsSpool() async throws {
        let base = try startReplayOrigin()
        let engineSpool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("capture-stop", bodies: engineSpool)
        var draft = ReplayDraft()
        let path = "/held-response?marker=slice5-stop-write"
        draft.url = base + path
        try store.sendRequest(draft)
        let id = try XCTUnwrap(store.selectedID)
        let spool = try XCTUnwrap(store.bodySpool(for: XCTUnwrap(store.selected)))
        let file = spool.directory.appendingPathComponent(id + ".response")
        await eventually("the response file") { FileManager.default.fileExists(atPath: file.path) }
        store.end()
        store.settleBodies("capture-stop")
        engineSpool.settle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
        let row = try await finishedReplay(store, id)
        XCTAssertEqual(row.response.stored?.complete, true)
        XCTAssertNotEqual(spool.id, engineSpool.id)
        store.reset()
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.path))
        XCTAssertTrue(store.order.isEmpty)
    }

    func testEvictionAndResetCancelInFlightReplayStorage() async throws {
        for reset in [false, true] {
            let base = try startReplayOrigin()
            let budget = 140_000
            let store = FlowStore(rowLimit: 1, storedLimit: budget)
            defer { store.discardBodiesNow() }
            var draft = ReplayDraft()
            draft.url = base + "/held-response?marker=slice5-host-dispose-\(reset)"
            try store.sendRequest(draft)
            let id = try XCTUnwrap(store.selectedID)
            let spool = try XCTUnwrap(store.bodySpool(for: XCTUnwrap(store.selected)))
            let path = spool.directory.appendingPathComponent(id + ".response").path
            await eventually("the response file") { FileManager.default.fileExists(atPath: path) }
            XCTAssertEqual(store.reservedReplayBytes, budget)
            if reset {
                let releaseDeletion = DispatchSemaphore(value: 0)
                await withCheckedContinuation { continuation in
                    spool.delete(["test-hold.response"], completion: {
                        continuation.resume()
                        releaseDeletion.wait()
                    })
                }
                store.reset()
                XCTAssertEqual(store.reservedReplayBytes, budget)
                XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                draft.url = base + "/?marker=slice5-host-resend-during-reset-cleanup"
                do {
                    defer { releaseDeletion.signal() }
                    try store.sendRequest(draft)
                    XCTAssertEqual(store.reservedReplayBytes, budget)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                }
                let next = try await finishedReplay(store, XCTUnwrap(store.selectedID))
                XCTAssertEqual(next.response.body?.text, "response")
                XCTAssertEqual(next.response.stored?.bytes, 0)
                XCTAssertEqual(next.response.stored?.reason, .sessionLimit)
            } else {
                draft.url = base + "/?marker=slice5-host-evict-by-new-request"
                try store.sendRequest(draft)
                XCTAssertLessThanOrEqual(store.storedBytes + store.reservedReplayBytes, budget)
                let next = try await finishedReplay(store, XCTUnwrap(store.selectedID))
                XCTAssertEqual(next.response.body?.text, "response")
                XCTAssertEqual(next.response.stored?.bytes, 0)
                XCTAssertEqual(next.response.stored?.reason, .sessionLimit)
            }
            _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
            await eventually("the response file's removal") { !FileManager.default.fileExists(atPath: path) }
            XCTAssertNil(store.flows[id])
            await eventually("the reservation's release") { store.reservedReplayBytes == 0 }
        }
    }

    func testReplaySpoolWriteFailurePreservesTheResponsePreview() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        defer { spool.discardNow() }
        let target = ReplayBodyDestination(spool: spool, row: "occupied", side: .response, diskBudget: 256 * 1024)
        try spool.write(target.name, contents: Data("existing".utf8))
        var draft = ReplayDraft()
        draft.url = base + "/large-response?marker=slice5-host-write-failed"
        let request = try draft.prepared()
        let (snapshot, record) = await withCheckedContinuation { continuation in
            ReplayTransport(reader: nil, responseDestination: target) { snapshot, _, _, record in
                continuation.resume(returning: (snapshot, record))
            }.send(request)
        }
        XCTAssertEqual(record?.reason, .writeFailed)
        XCTAssertEqual(record?.bytes, 0)
        XCTAssertTrue(snapshot.body?.text?.hasPrefix("Parcel complete replay response\n") == true)
        XCTAssertEqual(snapshot.body?.truncated, true)
        XCTAssertEqual(try spool.open(target.name).readAll(), Data("existing".utf8))
    }
}
