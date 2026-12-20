import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class BodyStoreExportTests: BodyStoreTestCase {
    private func spoolIDs() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: $0) != nil })
    }

    func testExportSnapshotSurvivesRowEvictionAndPresentationTeardown() throws {
        let spool = try fixture.spool()
        let store = store(spool, rowLimit: 2)
        let bytes = pattern(BodyFormat.chunkSize + 1)
        let names = ["first.response", "second.response"]
        for (id, name) in zip(["first", "second"], names) {
            try spool.write(name, contents: bytes)
            store.apply([response(id), stored([record(id, bytes: bytes.count)])], from: session)
        }
        let snapshot = try spool.makeExportSnapshot(for: [
            names[0]: XCTUnwrap(store.flows["first"]?.response.stored),
            names[1]: XCTUnwrap(store.flows["second"]?.response.stored),
        ])
        let cloneID = try XCTUnwrap(spoolIDs().subtracting([spool.id]).first)
        let scratch = root.appendingPathComponent(cloneID, isDirectory: true)
        let clonedFile = scratch.appendingPathComponent(names[1])
        XCTAssertEqual(try mode(scratch), 0o700)
        XCTAssertEqual(try mode(clonedFile), 0o600)
        XCTAssertEqual(try Data(contentsOf: clonedFile), try Data(contentsOf: spool.directory.appendingPathComponent(names[1])))
        BodySpool.sweep(root: root)
        XCTAssertEqual(try spoolIDs(), [spool.id, cloneID])

        // A clone holds the ciphertext at export start, even if an original changes before removal.
        try flip(names[1], at: BodyFormat.headerSize, in: spool)
        try spool.write("third.response", contents: bytes)
        store.apply([response("third"), stored([record("third", bytes: bytes.count)])], from: session)
        XCTAssertNil(store.flows["first"])
        XCTAssertFalse(fixture.exists(names[0], in: spool))
        XCTAssertEqual(try XCTUnwrap(snapshot.open(names[0])).readAll(), bytes)
        store.reset()
        spool.settle()
        XCTAssertEqual(try spoolIDs(), [cloneID])
        XCTAssertEqual(store.storedBytes, 0)

        let scratchSpool = try XCTUnwrap(snapshot.scratchForTesting)
        var reader: BodyReader? = try XCTUnwrap(snapshot.open(names[1]))
        XCTAssertEqual(reader?.file.name, names[1])
        snapshot.discard()
        snapshot.discard()
        XCTAssertTrue(try spoolIDs().isEmpty)
        XCTAssertNil(try snapshot.open(names[1]))
        XCTAssertEqual(try reader?.readAll(), bytes)
        reader = nil
        scratchSpool.settle()
        spool.settle()
    }

    func testExportSnapshotSeparatesMissingFromUnsafeAndAuthenticatesChunksLazily() throws {
        let spool = try fixture.spool()
        let bytes = pattern(BodyFormat.chunkSize + 1)
        let complete = StoredBody(bytes: bytes.count, complete: true)
        var records: [String: StoredBody] = ["missing.response": complete, "link.response": complete, "fifo.response": complete,
                                             "released.response": .init(bytes: bytes.count, complete: true, released: true),
                                             "partial.response": .init(bytes: bytes.count, complete: false, reason: .interrupted)]
        for name in ["partial.response", "released.response", "final.response", "first.response", "public.response", "locked.response"] {
            try spool.write(name, contents: bytes)
        }
        try flip("final.response", at: BodyFormat.headerSize + BodyFormat.sealedChunk, in: spool)
        try flip("first.response", at: BodyFormat.headerSize, in: spool)
        for name in ["final.response", "first.response", "public.response", "locked.response"] { records[name] = complete }
        records["size.response"] = .init(bytes: bytes.count - 1, complete: true)
        try spool.write("size.response", contents: bytes)
        let target = spool.directory.appendingPathComponent("public.response")
        XCTAssertEqual(chmod(target.path, 0o644), 0)
        let immutable = spool.directory.appendingPathComponent("locked.response").path
        XCTAssertEqual(chflags(immutable, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(immutable, 0) }
        try FileManager.default.createSymbolicLink(at: spool.directory.appendingPathComponent("link.response"), withDestinationURL: target)
        XCTAssertEqual(mkfifo(spool.directory.appendingPathComponent("fifo.response").path, 0o600), 0)

        let snapshot = try spool.makeExportSnapshot(for: records)
        defer { snapshot.discard() }
        for name in ["missing.response", "released.response", "partial.response", "unlisted.response"] {
            XCTAssertNil(try snapshot.open(name), name)
        }
        let unsafe: [(String, POSIXErrorCode)] = [("link.response", .ELOOP), ("fifo.response", .EPERM),
                                                  ("public.response", .EPERM), ("locked.response", .EPERM)]
        for (name, code) in unsafe {
            XCTAssertThrowsError(try snapshot.open(name), name) { XCTAssertEqual(($0 as? POSIXError)?.code, code) }
        }
        XCTAssertEqual(failure { try snapshot.open("size.response") as Any }, .corrupt)
        XCTAssertEqual(failure { try snapshot.open("final.response") as Any }, .corrupt)
        var reader: BodyReader? = try XCTUnwrap(snapshot.open("first.response"))
        XCTAssertEqual(try reader?.chunk(1), Data(bytes.suffix(1)))
        XCTAssertEqual(failure { try reader?.chunk(0) as Any }, .corrupt)
        reader = nil
    }

    func testExportSnapshotReadsManyBodiesWithAConstantDescriptorCount() throws {
        let spool = try fixture.spool()
        let bytes = Data([7, 8, 9])
        let body = StoredBody(bytes: bytes.count, complete: true)
        var records: [String: StoredBody] = [:]
        for index in 0..<300 {
            let name = "body-\(index).request"
            try spool.write(name, contents: bytes)
            records[name] = body
        }
        let before = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        var snapshot: BodySpool.ExportSnapshot? = try spool.makeExportSnapshot(for: records, didClone: {
            guard let count = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count else {
                return XCTFail("Could not measure open descriptors")
            }
            XCTAssertLessThanOrEqual(count - before, 8)
        })
        XCTAssertEqual(spool.openCount, 0)
        XCTAssertLessThanOrEqual(try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count - before, 8)
        for name in records.keys {
            XCTAssertEqual(try XCTUnwrap(snapshot?.open(name)).readAll(), bytes)
        }
        snapshot = nil
        XCTAssertEqual(try spoolIDs(), [spool.id])
    }

    private func sparseBodies(filling bytes: Int, in spool: BodySpool) throws -> [String: StoredBody] {
        let policy = BodySpoolPolicy.current
        var records: [String: StoredBody] = [:]
        var remaining = bytes
        while remaining >= BodyFormat.diskSize(1) {
            let name = "sparse-\(records.count).response"
            let bytes = BodyFormat.plaintextLimit(min(remaining, policy.bodyLimit))
            let body = StoredBody(bytes: bytes, complete: true)
            // Snapshot creation clones the file without reading it. Sparse fixtures hit the logical
            // quota without writing gigabytes or requiring a volume with little free space.
            let fd = open(spool.directory.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            XCTAssertEqual(ftruncate(fd, off_t(body.diskBytes)), 0)
            records[name] = body
            remaining -= body.diskBytes
        }
        return records
    }

    func testExportSnapshotCleansPartialClonesAndCountsSharedExtentsOnce() throws {
        let spool = try fixture.spool()
        let records = try sparseBodies(filling: BodySpoolPolicy.current.sessionLimit, in: spool)
        let bytes = Data(repeating: 42, count: BodyFormat.diskSize(1))
        try spool.write("small.response", contents: bytes)
        let small = ["small.response": StoredBody(bytes: bytes.count, complete: true)]
        let overBudget = records.merging(small) { _, last in last }
        XCTAssertThrowsError(try spool.makeExportSnapshot(for: overBudget)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try spoolIDs(), [spool.id])

        let full = try spool.makeExportSnapshot(for: records)
        let shared = try spool.makeExportSnapshot(for: records)
        full.discard()
        XCTAssertEqual(try spoolIDs().count, 2)
        XCTAssertThrowsError(try spool.makeExportSnapshot(for: small)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try spoolIDs().count, 2)
        shared.discard()
        let next = try spool.makeExportSnapshot(for: small)
        XCTAssertEqual(try XCTUnwrap(next.open("small.response")).readAll(), bytes)
        next.discard()
        XCTAssertEqual(try spoolIDs(), [spool.id])
    }

    func testExportSnapshotQuotaWaitsForAnUnlinkedCloneToReleaseItsCharge() throws {
        let source = try fixture.spool()
        let competing = try fixture.spool()
        let name = "pending.response"
        let body = StoredBody(bytes: 1, complete: true)
        let records = try sparseBodies(filling: BodySpoolPolicy.current.sessionLimit, in: competing)
        try source.write(name, contents: Data([1]))
        let snapshot = try source.makeExportSnapshot(for: [name: body])
        let parked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        source.delete([], completion: {
            parked.signal()
            XCTAssertEqual(release.wait(timeout: .now() + .seconds(10)), .success)
        })
        XCTAssertEqual(parked.wait(timeout: .now() + .seconds(2)), .success)
        snapshot.discard()
        XCTAssertEqual(Set(try spoolIDs()), [source.id, competing.id])

        XCTAssertTrue(competing.hasSpaceForReplay(0))
        XCTAssertThrowsError(try competing.makeExportSnapshot(for: records)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        release.signal()
        source.settle()
        try competing.makeExportSnapshot(for: records).discard()
    }

    func testExportSnapshotReleasesUnpinnedClonesAndRetriesFailedCleanup() async throws {
        let spool = try fixture.spool()
        let competingSpool = try fixture.spool()
        let body = StoredBody(bytes: 1, complete: true)
        let largeBudget = BodySpoolPolicy.current.sessionLimit - body.diskBytes
        var records = try sparseBodies(filling: largeBudget, in: spool)
        let competing = try sparseBodies(filling: largeBudget, in: competingSpool)
        try spool.write("pin.response", contents: Data([1]))
        try competingSpool.write("extra.response", contents: Data([2]))
        records["pin.response"] = body
        let snapshot = try spool.makeExportSnapshot(for: records)
        let scratchID = try XCTUnwrap(spoolIDs().subtracting([spool.id, competingSpool.id]).first)
        let scratch = root.appendingPathComponent(scratchID, isDirectory: true).path
        var reader: BodyReader? = try snapshot.open("pin.response")
        XCTAssertEqual(try reader?.readAll(), Data([1]))
        XCTAssertEqual(chmod(scratch, 0o500), 0)
        defer { _ = chmod(scratch, 0o700) }
        snapshot.discard()
        XCTAssertEqual(try spoolIDs().count, 3)
        XCTAssertThrowsError(try competingSpool.makeExportSnapshot(for: competing)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(chmod(scratch, 0o700), 0)
        try await eventually("snapshot cleanup") { try !spoolIDs().contains(scratchID) }
        spool.settle()
        let next = try competingSpool.makeExportSnapshot(for: competing)
        let extra = ["extra.response": body]
        XCTAssertThrowsError(try competingSpool.makeExportSnapshot(for: extra)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try reader?.readAll(), Data([1]))
        reader = nil
        var last: BodySpool.ExportSnapshot?
        await eventually("snapshot cleanup") {
            last = try? competingSpool.makeExportSnapshot(for: extra)
            return last != nil
        }
        XCTAssertEqual(try XCTUnwrap(last?.open("extra.response")).readAll(), Data([2]))
        last?.discard()
        next.discard()
    }

    func testExportSnapshotChecksTheFloorWithoutChargingSharedDataBlocks() throws {
        let spool = try fixture.spool()
        let bytes = pattern(BodyFormat.chunkSize)
        try spool.write("large.response", contents: bytes)
        let records = ["large.response": StoredBody(bytes: bytes.count, complete: true)]
        var space = statfs()
        space.f_bsize = 4_096
        space.f_bavail = UInt64(BodySpoolPolicy.current.freeSpaceFloor) / UInt64(space.f_bsize)
        XCTAssertThrowsError(try spool.makeExportSnapshot(for: records, measureVolume: { _ in space }, didClone: {})) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        space.f_bavail += 1
        let snapshot = try spool.makeExportSnapshot(for: records, measureVolume: { _ in space }, didClone: {})
        XCTAssertEqual(try XCTUnwrap(snapshot.open("large.response")).readAll(), bytes)
    }

    func testCancelledExportSnapshotRemovesItsPartialClones() async throws {
        let spool = try fixture.spool()
        let records = ["first.response": StoredBody(bytes: 1, complete: true),
                       "second.response": StoredBody(bytes: 1, complete: true)]
        for name in records.keys { try spool.write(name, contents: Data([1])) }
        let work = Task.detached {
            var cloned = 0
            defer { XCTAssertEqual(cloned, 1) }
            return try spool.makeExportSnapshot(for: records, didClone: {
                cloned += 1
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await work.value
            XCTFail("A cancelled export created a snapshot")
        } catch is CancellationError {
            XCTAssertEqual(try spoolIDs(), [spool.id])
        }
    }
}
