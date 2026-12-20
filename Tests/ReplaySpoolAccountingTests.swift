import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ReplaySpoolAccountingTests: XCTestCase {
    private func assertReplayActions(_ store: FlowStore, row: TrafficFlow, bytes: Data) async throws {
        let draft = try await store.editRequest(row.id)
        XCTAssertEqual(draft.wire?.request.stored.bytes, bytes.count)
        let copied = try await store.curlRequest(row.id)
        XCTAssertTrue(copied.text.contains(bytes.base64EncodedString()))
    }

    private func assertUploads(_ base: String, paths: [String], bytes: Data, coding: String? = nil) async throws {
        let attempts = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(attempts.map(\.path), paths)
        for attempt in attempts {
            XCTAssertEqual(attempt.bytes, bytes.count)
            XCTAssertEqual(attempt.length, bytes.count)
            XCTAssertEqual(attempt.coding, coding)
            XCTAssertNil(attempt.framing)
            XCTAssertEqual(attempt.sha256, hash(bytes))
        }
    }

    func testFirstReplayWaitsForCapturedEvictionBeforeCreatingItsSpool() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(rowLimit: 2, storedLimit: 2 * disk)
        defer { store.discardBodiesNow() }
        store.begin("first-spool", bodies: spool)
        let path = "/upload?marker=slice5-repair-first"
        for id in ["victim", "root"] {
            try storedRequest(store, spool: spool, id: id, url: base + path, bytes: bytes, coding: "x-parcel")
        }
        XCTAssertEqual(store.storedBytes, 140_146)
        XCTAssertEqual(chmod(spool.path, 0o500), 0)
        defer { _ = chmod(spool.path, 0o700) }
        try await store.sendEditedRequest(store.editRequest("root"))
        let id = try XCTUnwrap(store.selectedID)
        let pending = try await finishedReplay(store, id)
        XCTAssertEqual(pending.status, 200)
        XCTAssertNil(pending.request.stored)
        XCTAssertNil(store.bodySpool(for: pending))
        XCTAssertNil(store.flows["victim"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: spool.directory.appendingPathComponent("victim.request").path))
        XCTAssertEqual(store.pendingOutgoingCount, 1)
        XCTAssertEqual(store.reservedReplayBytes, disk)
        XCTAssertEqual(chmod(spool.path, 0o700), 0)
        let row = try await finishedReplay(store, id, outgoing: true)
        try await assertReplayActions(store, row: row, bytes: bytes)
        try await assertUploads(base, paths: [path], bytes: bytes, coding: "x-parcel")
    }

    func testCancelledResponseKeepsItsChargeUntilTheLateFileCanBeRemoved() async throws {
        for reset in [false, true] {
            let base = try startReplayOrigin()
            let spool = try SpoolFixture(self).spool()
            let bytes = Data(repeating: 0xb2, count: 70_000)
            let disk = BodyFormat.diskSize(bytes.count)
            let store = FlowStore(rowLimit: 2, storedLimit: 2 * disk)
            defer { store.discardBodiesNow() }
            store.begin("cancel-response", bodies: spool)
            let path = "/upload?marker=slice5-repair-cancel-\(reset)"
            try storedRequest(store, spool: spool, id: "root", url: base + path, bytes: bytes, coding: "x-parcel")
            var held = ReplayDraft()
            held.url = base + "/held-response?marker=slice5-repair-cancel-victim"
            try store.sendRequest(held)
            let victim = try XCTUnwrap(store.selected)
            let local = try XCTUnwrap(store.bodySpool(for: victim))
            let file = local.directory.appendingPathComponent(victim.id + ".response").path
            await eventually("held response file") { FileManager.default.fileExists(atPath: file) }
            XCTAssertNil(store.flows[victim.id]?.response.stored)
            XCTAssertEqual(store.reservedReplayBytes, disk)

            // The response has opened its writer. Leave the file linked when cancellation settles.
            XCTAssertEqual(chmod(local.path, 0o500), 0)
            defer { _ = chmod(local.path, 0o700) }
            store.selectedID = "root"
            try await store.sendEditedRequest(store.editRequest("root"))
            let id = try XCTUnwrap(store.selectedID)
            let pending = try await finishedReplay(store, id)
            XCTAssertEqual(pending.status, 200)
            XCTAssertNil(pending.request.stored)
            XCTAssertNil(store.flows[victim.id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: file))
            XCTAssertGreaterThan(store.reservedReplayBytes, 0)
            XCTAssertEqual(store.pendingOutgoingCount, 1)
            if reset {
                store.reset()
                XCTAssertEqual(store.pendingOutgoingCount, 0)
                XCTAssertNil(store.flows[id])
                XCTAssertGreaterThan(store.reservedReplayBytes, 0)
            }
            XCTAssertEqual(chmod(local.path, 0o700), 0)
            if reset {
                await eventually("old response and directory cleanup after reset") {
                    store.reservedReplayBytes == 0 && !FileManager.default.fileExists(atPath: local.path)
                }
                XCTAssertTrue(store.order.isEmpty)
            } else {
                let row = try await finishedReplay(store, id, outgoing: true)
                try await assertReplayActions(store, row: row, bytes: bytes)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file))
            try await assertUploads(base, paths: [path], bytes: bytes, coding: "x-parcel")
        }
    }

    func testReadyOutgoingCopyCanPassAnIntentWaitingForCleanup() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let bytes = Data(repeating: 0x61, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(rowLimit: 3, storedLimit: 2 * disk + 67_000)
        defer {
            _ = chmod(spool.path, 0o700)
            store.discardBodiesNow()
        }
        let session = "outgoing-queue"
        store.begin(session, bodies: spool)
        let firstPath = "/upload?marker=slice5-repair-waiting"
        try storedRequest(store, spool: spool, id: "victim", url: base + firstPath, bytes: bytes)
        try storedRequest(store, spool: spool, id: "root", url: base + firstPath, bytes: bytes)
        store.apply(["victim", "root", "extra"].enumerated().map { index, id in
            .event(.init(sessionID: session, type: .request, flowID: id, started: Double(index)))
        }, from: session)
        XCTAssertEqual(chmod(spool.path, 0o500), 0)

        try await store.sendEditedRequest(store.editRequest("root"))
        let firstID = try XCTUnwrap(store.selectedID)
        let first = try await finishedReplay(store, firstID)
        XCTAssertEqual(first.status, 200)
        XCTAssertNil(first.request.stored)
        XCTAssertEqual(store.pendingOutgoingCount, 1)

        let secondPath = "/upload?marker=slice5-repair-ready"
        store.selectedID = "root"
        var draft = try await store.editRequest("root")
        draft.url = base + secondPath
        draft.body = String(repeating: "b", count: 66_000)
        try await store.sendEditedRequest(draft)
        let second = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        XCTAssertEqual(second.request.stored?.bytes, 66_000)
        XCTAssertEqual(store.pendingOutgoingCount, 1)
        XCTAssertNil(store.flows[firstID]?.request.stored)

        XCTAssertEqual(chmod(spool.path, 0o700), 0)
        let complete = try await finishedReplay(store, firstID, outgoing: true)
        XCTAssertEqual(complete.request.stored?.bytes, bytes.count)
        XCTAssertEqual(store.pendingOutgoingCount, 0)
        let uploads = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(uploads.map(\.path), [firstPath, secondPath])
        XCTAssertEqual(uploads.map(\.sha256), [hash(bytes), hash(Data(draft.body.utf8))])
    }

    private func descriptors(for inode: BodyInode) -> [stat] {
        (0..<1024).compactMap { fd in
            var info = stat()
            guard fstat(Int32(fd), &info) == 0, BodyInode(info) == inode else { return nil }
            return info
        }
    }

    func testReplacementOverlapCountsTheWholeInodeThroughTheLastIndependentClose() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(rowLimit: 2, storedLimit: 2 * disk, replacementOverlapLimit: disk)
        defer { store.discardBodiesNow() }
        store.begin("overlap", bodies: spool)
        let firstPath = "/upload?marker=slice5-repair-overlap-first"
        try storedRequest(store, spool: spool, id: "root", url: base + firstPath, bytes: bytes, coding: "x-parcel")
        try await store.sendEditedRequest(store.editRequest("root"))
        let first = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        let local = try XCTUnwrap(store.bodySpool(for: first))
        let name = first.id + ".request"
        let file = local.directory.appendingPathComponent(name).path
        var original = stat()
        XCTAssertEqual(lstat(file, &original), 0)
        XCTAssertEqual(original.st_size, off_t(disk))
        XCTAssertEqual(original.st_nlink, 1)
        var one: BodyReader? = try local.open(name)
        var two: BodyReader? = try local.open(name)
        let inode = BodyInode(original)
        XCTAssertEqual(one?.inode, inode)
        XCTAssertEqual(two?.inode, inode)
        XCTAssertEqual(store.storedBytes, 140_146)
        XCTAssertEqual(store.replacementOverlapBytes, 0)
        let secondPath = "/upload-held?marker=slice5-repair-overlap-held"
        var draft = try await store.editRequest(first.id)
        draft.url = base + secondPath
        try await store.sendEditedRequest(draft)
        let secondID = try XCTUnwrap(store.selectedID)
        await eventually("replacement beside the pinned source") { store.flows[secondID]?.request.stored?.complete == true }

        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        let pins = descriptors(for: inode)
        XCTAssertGreaterThanOrEqual(pins.count, 2)
        XCTAssertTrue(pins.allSatisfy { $0.st_nlink == 0 && $0.st_size == disk })
        XCTAssertEqual(store.storedBytes + store.reservedReplayBytes, 140_146)
        XCTAssertEqual(store.replacementOverlapBytes, 70_073)
        XCTAssertEqual(store.storedBytes + store.reservedReplayBytes + store.replacementOverlapBytes, 210_219)
        XCTAssertEqual(try one?.readAll(), bytes)
        XCTAssertEqual(try two?.readAll(), bytes)

        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
        let second = try await finishedReplay(store, secondID, outgoing: true)
        try await assertReplayActions(store, row: second, bytes: bytes)
        await eventually("the transport and copy's shared reader to close") { self.descriptors(for: inode).count == 2 }
        one = nil
        local.settle()
        XCTAssertEqual(descriptors(for: inode).count, 1)
        XCTAssertEqual(store.replacementOverlapBytes, 70_073)

        var competitor = try await store.editRequest(secondID)
        let competitorPath = "/upload?marker=slice5-repair-overlap-competitor"
        competitor.url = base + competitorPath
        try await store.sendEditedRequest(competitor)
        let third = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        XCTAssertEqual(third.status, 200)
        XCTAssertEqual(third.request.stored?.bytes, 0)
        XCTAssertEqual(third.request.stored?.reason, .sessionLimit)
        XCTAssertEqual(third.request.body?.byteCount, bytes.count)
        XCTAssertEqual(store.replacementOverlapBytes, 70_073)
        store.reset()
        XCTAssertEqual(store.replacementOverlapBytes, 70_073)
        XCTAssertEqual(try two?.readAll(), bytes)
        two = nil
        await eventually("the final reader's accounting release") {
            store.replacementOverlapBytes == 0 && store.reservedReplayBytes == 0
        }
        XCTAssertTrue(descriptors(for: inode).isEmpty)
        try await assertUploads(base, paths: [firstPath, secondPath, competitorPath], bytes: bytes, coding: "x-parcel")
    }

    func testExportedCaptureExtentsStillUseRetentionAndReplayRoomAfterEviction() async throws {
        let base = try startReplayOrigin()
        let fixture = try makeTemporaryDirectory(mode: 0o700)
        let root = fixture.appendingPathComponent("Mitten/Bodies", isDirectory: true)
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let budget = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(rowLimit: 1, storedLimit: budget, replaySpoolRoot: root)
        defer { store.discardBodiesNow() }
        store.begin("export-refill", bodies: spool)
        try storedRequest(store, spool: spool, id: "exported", url: base, bytes: bytes)
        let body = try XCTUnwrap(store.flows["exported"]?.request.stored)
        let snapshot = try spool.makeExportSnapshot(for: ["exported.request": body])
        XCTAssertEqual(store.storedBytes, budget)
        XCTAssertEqual(store.reservedReplayBytes, 0)

        let exportedPath = spool.directory.appendingPathComponent("exported.request").path
        XCTAssertEqual(chflags(exportedPath, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(exportedPath, 0) }
        store.selectedID = nil
        try storedRequest(store, spool: spool, id: "refill", url: base, bytes: bytes)
        XCTAssertNil(store.flows["exported"])
        await eventually("the refill to release while the snapshot holds the budget") {
            store.storedBytes == 0 && store.reservedReplayBytes == budget
        }
        XCTAssertEqual(store.flows["refill"]?.request.stored?.released, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedPath))
        XCTAssertEqual(chflags(exportedPath, 0), 0)
        await eventually("the evicted source to unlink") { !FileManager.default.fileExists(atPath: exportedPath) }
        XCTAssertEqual(store.reservedReplayBytes, budget)

        var reader: BodyReader? = try snapshot.open("exported.request")
        snapshot.discard()
        var draft = ReplayDraft()
        draft.url = base + "/?marker=har-export-pinned"
        try store.sendRequest(draft)
        let blocked = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        XCTAssertEqual(blocked.response.body?.text, "response")
        XCTAssertEqual(blocked.response.stored?.reason, .sessionLimit)
        XCTAssertEqual(try reader?.readAll(), bytes)

        reader = nil
        await eventually("the export reader's final release") { store.reservedReplayBytes == 0 }
        draft.url = base + "/?marker=har-export-released"
        try store.sendRequest(draft)
        let admitted = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        XCTAssertEqual(admitted.response.stored?.complete, true)
    }

    func testDetachedCaptureRetriesPartialRemovalAndKeepsAnAbsentNamePinned() async throws {
        let spool = try SpoolFixture(self).spool()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        let store = FlowStore(storedLimit: 2 * disk)
        defer { store.discardBodiesNow() }
        let session = "detach-cleanup"
        store.begin(session, bodies: spool)
        for id in ["pinned", "stuck"] {
            try storedRequest(store, spool: spool, id: id, url: "http://127.0.0.1:1/", bytes: bytes)
        }
        let pinned = spool.directory.appendingPathComponent("pinned.request").path
        let stuck = spool.directory.appendingPathComponent("stuck.request").path
        var reader: BodyReader? = try spool.open("pinned.request")
        let inode = try XCTUnwrap(reader?.inode)
        XCTAssertEqual(unlink(pinned), 0)
        XCTAssertEqual(chflags(stuck, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(stuck, 0) }

        store.detachBodies(waitingForEngine: true)
        store.reset()
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertEqual(store.reservedReplayBytes, 2 * disk)
        let late = StoredRecord(flowID: "late", side: .request, bytes: bytes.count, complete: true)
        try spool.write(late.name, contents: bytes)
        store.apply([.event(.init(sessionID: session, type: .stored, bodies: [late]))], from: session)
        XCTAssertEqual(store.reservedReplayBytes, 3 * disk)
        store.discardDetachedBodies(session)
        await eventually("partial cleanup") { store.reservedReplayBytes == 2 * disk }
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stuck))
        XCTAssertTrue(FileManager.default.fileExists(atPath: spool.path))
        XCTAssertEqual(descriptors(for: inode).first?.st_nlink, 0)
        XCTAssertEqual(try reader?.readAll(), bytes)
        reader = nil
        await eventually("the absent file's last close") { store.reservedReplayBytes == disk }
        XCTAssertTrue(descriptors(for: inode).isEmpty)
        XCTAssertEqual(chflags(stuck, 0), 0)
        await eventually("retry of the remaining file and directory") {
            store.reservedReplayBytes == 0 && !FileManager.default.fileExists(atPath: spool.path)
        }
    }

    func testFirstResponseReportsUnavailableStorageWithoutCreatingASpool() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let full = FlowStore(storedLimit: BodyFormat.diskSize(bytes.count))
        defer { full.discardBodiesNow() }
        full.begin("response-full", bodies: spool)
        try storedRequest(full, spool: spool, id: "root", url: base, bytes: bytes)
        // BodySpool cannot open its base directory here. No global storage settings change.
        let missing = spool.directory.appendingPathComponent("missing/body-spools/bodies")
        let cannotCreate = FlowStore(replaySpoolRoot: missing)
        defer { cannotCreate.discardBodiesNow() }
        for (store, reason) in [(full, StoredBody.Reason.sessionLimit), (cannotCreate, .writeFailed)] {
            var draft = ReplayDraft()
            draft.url = base + "/gzip-response?marker=slice5-repair-\(reason.rawValue)"
            try store.sendRequest(draft)
            let row = try await finishedReplay(store, XCTUnwrap(store.selectedID))
            XCTAssertEqual(row.status, 200)
            XCTAssertEqual(row.response.body?.byteCount, 131_072)
            XCTAssertEqual(row.response.body?.truncated, true)
            XCTAssertEqual(row.response.stored?.bytes, 0)
            XCTAssertEqual(row.response.stored?.complete, false)
            XCTAssertEqual(row.response.stored?.reason, reason)
            XCTAssertEqual(row.response.stored?.urlSessionDelivered, true)
            XCTAssertNil(store.bodySpool(for: row))

            // An empty successful response does not report a storage error.
            var empty = ReplayDraft()
            empty.method = "POST"
            empty.headers = "Content-Type: text/plain"
            empty.body = "Parcel"
            empty.url = base + "/upload?marker=slice5-repair-empty-\(reason.rawValue)"
            try store.sendRequest(empty)
            let emptyRow = try await finishedReplay(store, XCTUnwrap(store.selectedID))
            XCTAssertEqual(emptyRow.status, 200)
            XCTAssertEqual(emptyRow.response.body?.byteCount, 0)
            XCTAssertNil(emptyRow.response.stored)
        }
    }

    func testRetiredDirectoryRetriesOnlyABoundedNumberOfNames() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let body = Data([1])
        let count = 80
        let budget = count * BodyFormat.diskSize(body.count)
        let store = FlowStore(storedLimit: budget)
        defer {
            _ = chmod(spool.path, 0o700)
            store.discardBodiesNow()
        }
        store.begin("directory-retry", bodies: spool)
        for index in 0..<count { try spool.write("late-\(index).response", contents: body) }
        XCTAssertEqual(chmod(spool.path, 0o500), 0)
        store.reset()
        spool.settle()
        let initial = spool.unlinkAttemptsForTesting
        XCTAssertEqual(initial, count)
        await eventually("inventory of the retired files") { store.reservedReplayBytes == budget }

        var draft = ReplayDraft()
        draft.url = base + "/?marker=slice5-repair-directory-retry"
        try store.sendRequest(draft)
        let row = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        XCTAssertEqual(row.status, 200)
        XCTAssertEqual(row.response.body?.text, "response")
        XCTAssertEqual(row.response.stored?.reason, .sessionLimit)
        await eventually("first bounded retry") { spool.unlinkAttemptsForTesting > initial }
        XCTAssertEqual(spool.unlinkAttemptsForTesting - initial, 64)
        XCTAssertEqual(store.reservedReplayBytes, budget)

        XCTAssertEqual(chmod(spool.path, 0o700), 0)
        await eventually("all names and the directory") {
            store.reservedReplayBytes == 0 && !FileManager.default.fileExists(atPath: spool.path)
        }
    }

    func testFailedCaptureInventoryBlocksStorageUntilUnreportedFilesAreAccounted() async throws {
        let base = try startReplayOrigin()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        for retire in [false, true] {
            let store = FlowStore(storedLimit: disk)
            let spool = try SpoolFixture(self).spool()
            defer { store.discardBodiesNow() }
            let session = "inventory-\(retire)"
            store.begin(session, bodies: spool)
            let name = "unreported.response"
            let path = spool.directory.appendingPathComponent(name).path
            try spool.write(name, contents: bytes)
            guard chflags(path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
            defer { _ = chflags(path, 0) }

            // Fail the actual directory descriptor duplication without doing network work
            // under the lowered limit. Existing descriptors remain valid.
            do {
                var original = rlimit()
                guard getrlimit(RLIMIT_NOFILE, &original) == 0 else { throw POSIXError(.EIO) }
                var limited = original
                limited.rlim_cur = 3
                guard setrlimit(RLIMIT_NOFILE, &limited) == 0 else { throw POSIXError(.EIO) }
                defer { XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &original), 0) }
                if retire { store.reset() }
                else {
                    store.end()
                    store.settleBodies(session)
                }
                spool.settle()
            }
            XCTAssertEqual(spool.unlinkAttemptsForTesting, 0, "A failed inventory has not reached any body name")

            // Hold the successful retry long enough to receive a response during the freeze.
            let release = DispatchSemaphore(value: 0)
            var held = true
            defer { if held { release.signal() } }
            await withCheckedContinuation { continuation in
                spool.delete([], completion: {
                    continuation.resume()
                    release.wait()
                })
            }
            var draft = ReplayDraft()
            draft.url = base + "/large-response?marker=slice5-inventory-blocked-\(retire)"
            try store.sendRequest(draft)
            let interim = try await finishedReplay(store, XCTUnwrap(store.selectedID))
            XCTAssertEqual(interim.status, 200)
            XCTAssertEqual(interim.response.body?.byteCount, 131_072)
            XCTAssertEqual(interim.response.stored?.bytes, 0)
            XCTAssertEqual(interim.response.stored?.reason, .sessionLimit)
            XCTAssertNil(store.bodySpool(for: interim))
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            XCTAssertEqual(store.reservedReplayBytes, 0, "The old file has yet to be seen")

            release.signal()
            held = false
            await eventually("the recovered inventory") { store.reservedReplayBytes == disk }
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            draft.url = base + "/large-response?marker=slice5-inventory-accounted-\(retire)"
            try store.sendRequest(draft)
            let denied = try await finishedReplay(store, XCTUnwrap(store.selectedID))
            XCTAssertEqual(denied.status, 200)
            XCTAssertEqual(denied.response.stored?.reason, .sessionLimit)
            XCTAssertNil(store.bodySpool(for: denied))

            XCTAssertEqual(chflags(path, 0), 0)
            await eventually("cleanup after the recovered inventory") {
                store.reservedReplayBytes == 0 && !FileManager.default.fileExists(atPath: path)
            }
            draft.url = base + "/large-response?marker=slice5-inventory-recovered-\(retire)"
            try store.sendRequest(draft)
            let recovered = try await finishedReplay(store, XCTUnwrap(store.selectedID))
            XCTAssertEqual(recovered.status, 200)
            XCTAssertEqual(recovered.response.stored?.diskBytes, disk)
            XCTAssertEqual(recovered.response.stored?.reason, .sessionLimit)
        }
    }

    func testOutgoingWaitEndsAtTheDeadlineAndWithNoIndependentCleanup() async throws {
        let base = try startReplayOrigin()
        let bytes = Data(repeating: 0xb2, count: 70_000)
        let disk = BodyFormat.diskSize(bytes.count)
        var paths: [String] = []
        for hasVictim in [true, false] {
            let spool = try SpoolFixture(self).spool()
            let store = FlowStore(rowLimit: 2, storedLimit: hasVictim ? 2 * disk : disk, outgoingWait: .milliseconds(150))
            defer {
                _ = chmod(spool.path, 0o700)
                store.discardBodiesNow()
            }
            store.begin("expiry", bodies: spool)
            let path = "/upload?marker=slice5-repair-expiry-\(hasVictim)"
            paths.append(path)
            if hasVictim { try storedRequest(store, spool: spool, id: "victim", url: base + path, bytes: bytes) }
            try storedRequest(store, spool: spool, id: "root", url: base + path, bytes: bytes)
            if hasVictim { XCTAssertEqual(chmod(spool.path, 0o500), 0) }
            try await store.sendEditedRequest(store.editRequest("root"))
            XCTAssertEqual(store.pendingOutgoingCount, hasVictim ? 1 : 0)
            let row = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
            XCTAssertEqual(store.pendingOutgoingCount, 0)
            XCTAssertEqual(row.status, 200)
            XCTAssertEqual(row.request.body?.byteCount, bytes.count)
            XCTAssertEqual(row.request.stored?.bytes, 0)
            XCTAssertEqual(row.request.stored?.reason, hasVictim ? .writeFailed : .sessionLimit)
            XCTAssertNil(store.bodySpool(for: row))
            if hasVictim {
                XCTAssertEqual(store.reservedReplayBytes, disk)
                XCTAssertEqual(chmod(spool.path, 0o700), 0)
                await eventually("cleanup after the expired request") { store.reservedReplayBytes == 0 }
                XCTAssertNil(store.bodySpool(for: row))
            }
        }
        try await assertUploads(base, paths: paths, bytes: bytes)
    }
}
