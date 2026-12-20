import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class BodyStoreTests: BodyStoreTestCase {
    // MARK: Spool directory

    func testSpoolDirectoryIsPrivateLockedAndExcluded() throws {
        let spool = try fixture.spool()
        XCTAssertEqual(try mode(root.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(try mode(spool.directory), 0o700)
        XCTAssertEqual(try mode(spool.directory.appendingPathComponent(BodySpool.lockName)), 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".metadata_never_index").path))
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // The owner lock is held while the presentation lasts.
        let probe = open(spool.directory.appendingPathComponent(BodySpool.lockName).path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        XCTAssertEqual(probe, -1)
        XCTAssertEqual(errno, EWOULDBLOCK)
        XCTAssertThrowsError(try BodySpool(root: root, id: spool.id), "A second spool must not share a directory")
        XCTAssertThrowsError(try BodySpool(root: root, id: "../escape"))
    }

    func testRootRefusesASymlinkOrAWiderDirectory() throws {
        let elsewhere = base.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try fixture.spool())
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        chmod(root.path, 0o755)
        XCTAssertThrowsError(try fixture.spool())
        chmod(root.path, 0o700)
        XCTAssertNoThrow(try fixture.spool())
    }

    func testDiscardRemovesEveryBodyAndTheDirectory() throws {
        let spool = try fixture.spool()
        fixture.write("flow-1.response", bytes: 10, in: spool)
        spool.discard()
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
        let quitting = try fixture.spool()
        fixture.write("flow-2.request", bytes: 10, in: quitting)
        quitting.discardNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: quitting.directory.path))
    }

    func testQuitDiscardsSpoolsTogetherAndStopsWaitingAtItsDeadline() throws {
        let busy = try fixture.spool()
        let idle = try fixture.spool()
        fixture.write("flow-1.response", bytes: 10, in: busy)
        fixture.write("flow-2.response", bytes: 10, in: idle)
        let parked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        busy.delete([], completion: {
            parked.signal()
            _ = release.wait(timeout: .now() + .seconds(10))
        })
        XCTAssertEqual(parked.wait(timeout: .now() + .seconds(2)), .success)
        let started = Date()
        XCTAssertFalse(BodySpool.discardAll([busy, idle], by: .now() + .milliseconds(200)))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        // The idle spool is not held up by the busy one.
        XCTAssertTrue(BodySpool.discardAll([idle], by: .now() + .seconds(5)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: idle.directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: busy.directory.path))
        // The busy spool's deletion was queued, and runs once its earlier work ends.
        release.signal()
        XCTAssertTrue(BodySpool.discardAll([busy], by: .now() + .seconds(5)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: busy.directory.path))
    }

    func testDeleteAndRemoveUnreferencedTouchOnlyBodies() throws {
        let spool = try fixture.spool()
        for name in ["a.response", "b.response", "c.request"] { fixture.write(name, bytes: 4, in: spool) }
        spool.delete(["a.response", "../outside.response"])
        XCTAssertFalse(fixture.exists("a.response", in: spool))
        spool.removeUnreferenced(keeping: ["c.request"])
        XCTAssertFalse(fixture.exists("b.response", in: spool))
        XCTAssertTrue(fixture.exists("c.request", in: spool))
        XCTAssertTrue(fixture.exists(BodySpool.lockName, in: spool))
    }

    func testOpenReadsOnlyRegularBodyFiles() throws {
        let spool = try fixture.spool()
        try spool.write("kept.response", contents: Data("hello".utf8))
        XCTAssertEqual(try spool.open("kept.response").readAll(), Data("hello".utf8))
        let outside = base.appendingPathComponent("secret")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: spool.directory.appendingPathComponent("link.response"), withDestinationURL: outside)
        XCTAssertThrowsError(try spool.open("link.response"))
        XCTAssertThrowsError(try spool.open("../secret"))
        XCTAssertThrowsError(try spool.open(BodySpool.lockName))
    }

    func testSweepRemovesOrphansAndKeepsLiveDirectories() throws {
        let live = try fixture.spool()
        fixture.write("live.response", bytes: 3, in: live)
        // An orphan: its owner died, leaving an unlocked lock file.
        let orphan = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: orphan.appendingPathComponent(BodySpool.lockName).path, contents: nil)
        FileManager.default.createFile(atPath: orphan.appendingPathComponent("old.response").path, contents: Data([1]))
        // Being created by another instance: no published lock yet, and recent. Once old, it is an owner
        // that died before publishing its lock.
        let young = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: young, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: young.appendingPathComponent(BodySpool.unpublishedLockName).path, contents: nil)
        let foreign = root.appendingPathComponent("not-a-session", isDirectory: true)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        BodySpool.sweep(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: young.path))
        XCTAssertTrue(fixture.exists("live.response", in: live))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))

        BodySpool.sweep(root: root, now: Date().addingTimeInterval(BodySpoolPolicy.orphanAge + 5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: young.path))
        XCTAssertTrue(fixture.exists("live.response", in: live))
    }

    /// BUG-17: every CaptureSession sweeps the shared root as it starts, and other Mitten processes sweep it too.
    /// A sweep that runs while a spool is being created must leave it, and its lock, to the owner.
    func testASweepDuringCreationLeavesTheNewSpoolAndItsLock() throws {
        var swept = false
        let spool = try BodySpool(root: root, id: UUID().uuidString, beforePublishingLock: {
            BodySpool.sweep(root: root)
            swept = true
        })
        addTeardownBlock { spool.discardNow() }
        XCTAssertTrue(swept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spool.directory.path))
        let lock = spool.directory.appendingPathComponent(BodySpool.lockName).path
        let probe = open(lock, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        if probe >= 0 { close(probe) }
        XCTAssertEqual(probe, -1, "The owner holds its published lock")
        XCTAssertEqual(errno, EWOULDBLOCK)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: spool.directory.path), [BodySpool.lockName])
        BodySpool.sweep(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: spool.directory.path))
    }

    // MARK: Policy and labels

    func testPolicyMatchesTheEngineFormat() {
        let policy = BodySpoolPolicy()
        XCTAssertEqual(policy.engineLimits, "body=67108864,ceiling=1342177280,floor=2147483648,queue=33554432")
        XCTAssertEqual(policy.sessionLimit, 1 << 30)
        XCTAssertEqual(policy.replacementOverlapLimit, 64 * 1024 * 1024)
        var constrained = policy
        constrained.ceiling = constrained.sessionLimit + 70_073
        XCTAssertEqual(constrained.replacementOverlapLimit, 70_073)
        constrained.ceiling = constrained.sessionLimit
        XCTAssertEqual(constrained.replacementOverlapLimit, 0)
        XCTAssertEqual(BodySpoolPolicy(engineLimits: policy.engineLimits), policy)
        for bad in ["", "body=1", "body=0,ceiling=1,floor=0,queue=65536", "body=2,ceiling=1,floor=0,queue=65536",
                    "body=1,ceiling=1,floor=0,queue=1", "body=1,body=1,ceiling=1,floor=0,queue=65536"] {
            XCTAssertNil(BodySpoolPolicy(engineLimits: bad), bad)
        }
    }

    func testLabelsDescribeWhatWasKept() {
        let size = StoredBody.size
        XCTAssertEqual(StoredBody(bytes: 2_411_724, complete: true, encoding: "gzip").label(),
                       "Complete body kept · \(size(2_411_724)) · gzip")
        XCTAssertEqual(StoredBody(bytes: 64 << 20, complete: false, reason: .bodyLimit).label(),
                       "First \(size(64 << 20)) kept: body larger than \(size(BodySpoolPolicy.current.bodyLimit))")
        XCTAssertEqual(StoredBody(bytes: 0, complete: false, reason: .diskLow).label(), "Complete body not kept: disk space is low")
        XCTAssertEqual(StoredBody(bytes: 0, complete: false, reason: .streamUnavailable).label(),
                       "Complete body not kept: the engine could not follow this stream")
        let preview = BodyPreview(kind: .text, text: "{}")
        XCTAssertEqual(CompleteBodies.unavailable.note(for: nil, body: preview), "Complete bodies are unavailable for this capture")
        XCTAssertNil(CompleteBodies.unavailable.note(for: nil, body: BodyPreview(kind: .empty)))
        XCTAssertNil(CompleteBodies.kept.note(for: nil, body: preview))
    }
}
