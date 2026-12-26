import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

final class SavedMockBodyStoreTests: XCTestCase {
    private typealias Store = SavedMockBodyStore
    private typealias Reference = Store.Reference

    /// Stand-in for the future saved-rule codec. Only storage owns the on-disk ordering here.
    private struct Metadata: Codable {
        var version = 2
        var usesKey = false
        var references: [Reference] = []
        var label = ""
    }

    private enum Injected: Error { case stopped }

    private final class Keys: SavedMockBodyKeyProvider {
        var key: SymmetricKey?
        var creates = 0
        var locked = false

        func load() throws -> SymmetricKey? {
            if locked { throw Injected.stopped }
            return key
        }

        func create() throws -> SymmetricKey {
            XCTAssertNil(key)
            creates += 1
            let key = SymmetricKey(size: .bits256)
            self.key = key
            return key
        }
    }

    private let keys = Keys()
    private var base: URL!
    private var rules: URL { base.appendingPathComponent("Rules", isDirectory: true) }
    private var bodies: URL { rules.appendingPathComponent("Bodies", isDirectory: true) }
    private var staging: URL { rules.appendingPathComponent("Staging", isDirectory: true) }
    private var v2: URL { rules.appendingPathComponent("rules.v2.json") }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-saved-mocks-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: base)
    }

    private func store(limits: Store.Limits = .init(), checkpoint: @escaping (Store.Checkpoint) throws -> Void = { _ in }) throws -> Store {
        try Store(supportDirectory: base, keys: keys, limits: limits, checkpoint: checkpoint) { data in
            let value = try JSONDecoder().decode(Metadata.self, from: data)
            guard value.version == 2 else { throw Injected.stopped }
            return .init(ruleCount: value.references.count, usesKey: value.usesKey, bodies: value.references)
        }
    }

    private func document(_ references: [Reference], usesKey: Bool = true, label: String = "") throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Metadata(usesKey: usesKey, references: references, label: label))
    }

    private func fixtureFile(_ data: Data, _ url: URL) {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: data,
                                                     attributes: [.posixPermissions: 0o600]))
    }

    private func names(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func stage(_ data: Data, in draft: Store.Draft, mode: Reference.Mode = .readOnly) throws -> Reference {
        let reference = try draft.stage { emit in
            try emit(data)
            return (.complete, mode)
        }
        return try XCTUnwrap(reference)
    }

    private func save(_ data: Data, in storage: Store) throws -> (Reference, Store.Snapshot) {
        let current = try storage.load()
        let draft = try storage.makeDraft(reserving: data.count, basedOn: current.revision)
        let reference = try stage(data, in: draft)
        let result = try storage.commit(document([reference]), basedOn: current.revision, installing: [draft])
        return (reference, result)
    }

    func testFreshAndMetadataOnlyStoreCanRecoverAndSaveWithLockedKeychain() throws {
        keys.locked = true
        let storage = try store()
        let empty = try storage.recover()
        XCTAssertNil(empty.data)

        let data = try document([], usesKey: false, label: "metadata only")
        let saved = try storage.commit(data, basedOn: empty.revision)
        let reopened = try store()
        XCTAssertEqual(try reopened.recover().revision, saved.revision)
        let draft = try reopened.makeDraft(reserving: 0, basedOn: saved.revision)
        XCTAssertNil(try draft.stage { _ in (.complete, .editable) })
        try draft.cancel()

        let edited = try document([], usesKey: false, label: "updated metadata")
        _ = try reopened.commit(edited, basedOn: saved.revision)
        XCTAssertEqual(try reopened.recover().data, edited)
        XCTAssertEqual(keys.creates, 0)
    }

    func testFirstStagingReusesAnExistingKeyAfterRejectingMalformedKey() throws {
        keys.key = SymmetricKey(size: .bits128)
        let storage = try store()
        let initial = try storage.recover()
        let data = Data([42])
        let draft = try storage.makeDraft(reserving: data.count, basedOn: initial.revision)
        defer { try? draft.cancel() }

        XCTAssertThrowsError(try stage(data, in: draft)) {
            XCTAssertEqual($0 as? Store.Failure, .keychainUnavailable)
        }
        XCTAssertEqual(keys.creates, 0)

        keys.key = SymmetricKey(size: .bits256)
        let reference = try stage(data, in: draft)
        _ = try storage.commit(document([reference]), basedOn: initial.revision, installing: [draft])
        var received = Data()
        try storage.read(reference) { received.append($0) }
        XCTAssertEqual(received, data)
        XCTAssertEqual(keys.creates, 0)
    }

    func testExactBinaryRoundTripAtBodyLimitAndMetadataOnlyReuse() throws {
        let first = try store()
        let initial = try first.load()
        let draft = try first.makeDraft(reserving: Store.bodyLimit, basedOn: initial.revision)
        // Split across the 64 KiB chunk boundary with distinguishable bytes in every piece.
        let chunk = Data((0..<65537).map { UInt8(truncatingIfNeeded: $0) })
        var expectedHash = SHA256()
        let reference = try XCTUnwrap(draft.stage { emit in
            for index in 0..<256 {
                var piece = index == 255 ? Data(chunk.prefix(65536 - 255)) : chunk
                piece[piece.startIndex] = UInt8(index)
                try emit(piece)
                expectedHash.update(data: piece)
            }
            return (.complete, .readOnly)
        })
        XCTAssertEqual(reference.bytes, Store.bodyLimit)
        XCTAssertEqual(reference.sha256, expectedHash.finalize().map { String(format: "%02x", $0) }.joined())
        let saved = try first.commit(document([reference]), basedOn: initial.revision, installing: [draft])
        try draft.cancel()
        let second = try store()
        XCTAssertEqual(try second.recover().revision, saved.revision)
        var readHash = SHA256()
        var received = 0
        try second.read(reference) { piece in
            XCTAssertLessThanOrEqual(piece.count, BodyFormat.chunkSize)
            readHash.update(data: piece)
            received += piece.count
        }
        XCTAssertEqual(received, Store.bodyLimit)
        XCTAssertEqual(readHash.finalize(), expectedHash.finalize())
        let blob = bodies.appendingPathComponent(reference.name)
        let inode = try FileManager.default.attributesOfItem(atPath: blob.path)[.systemFileNumber] as? NSNumber
        let edited = try second.commit(document([reference], label: "new status"), basedOn: saved.revision)
        XCTAssertNotEqual(edited.revision, saved.revision)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: blob.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try names(staging), [])
        for path in [rules, bodies, staging] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int, 0o700)
        }
        XCTAssertEqual(try rules.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertTrue(try names(rules).contains(".metadata_never_index"))
        for path in [v2, blob] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int, 0o600)
        }
    }

    func testEditableBoundaryMatchesReviewedFixture() throws {
        let storage = try store()
        let initial = try storage.load()
        let draft = try storage.makeDraft(reserving: Store.editableLimit + 1, basedOn: initial.revision)
        let pattern = "Parcel café 📦\n"
        let (copies, padding) = Store.editableLimit.quotientAndRemainder(dividingBy: pattern.utf8.count)
        let text = Data((String(repeating: pattern, count: copies) + String(repeating: " ", count: padding)).utf8)
        XCTAssertThrowsError(try stage(text + Data([33]), in: draft, mode: .editable)) {
            XCTAssertEqual($0 as? Store.Failure, .bodyLimit)
        }
        let reference = try stage(text, in: draft, mode: .editable)
        XCTAssertEqual(reference.bytes, Store.editableLimit)
        XCTAssertEqual(reference.sha256, "2f5634d0b89da4ac0f09a5ae86ee67c2689535f19b31ebb884d61c264a7fd022")
        _ = try storage.commit(document([reference]), basedOn: initial.revision, installing: [draft])
        var received = Data()
        try storage.read(reference) { received.append($0) }
        XCTAssertEqual(received, text)
    }

    func testKeyCreationFailureKeepsTheSnapshotAndARestartedRetryCommits() throws {
        var fail = true
        let first = try store { point in
            if fail && point == .keyCreated { throw Injected.stopped }
        }
        let text = "Parcel cafe\u{301} 📦\r\n\0"
        let loaded = try first.load()
        XCTAssertNil(loaded.data)
        let utf8 = Data(text.utf8)
        var draft: Store.Draft? = try first.makeDraft(reserving: utf8.count, basedOn: loaded.revision)
        XCTAssertThrowsError(try stage(utf8, in: XCTUnwrap(draft), mode: .editable))
        XCTAssertEqual(keys.creates, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v2.path))
        fail = false
        _ = try stage(utf8, in: XCTUnwrap(draft), mode: .editable)
        draft = nil
        let restarted = try store()
        XCTAssertEqual(try restarted.recover().revision, loaded.revision)
        XCTAssertEqual(try names(staging), [])
        let retry = try restarted.makeDraft(reserving: utf8.count, basedOn: loaded.revision)
        let reference = try stage(utf8, in: retry, mode: .editable)
        let empty = try restarted.makeDraft(reserving: 0, basedOn: loaded.revision)
        XCTAssertNil(try empty.stage { _ in (.complete, .editable) })
        try empty.cancel()
        let saved = try document([reference], label: "first ID")
        _ = try restarted.commit(saved, basedOn: loaded.revision, installing: [retry])
        try retry.cancel()
        XCTAssertEqual(keys.creates, 1)
        XCTAssertEqual(try restarted.recover().data, saved)
        var output = Data()
        try restarted.read(reference) { output.append($0) }
        XCTAssertEqual(output, utf8)
    }

    func testBeforeRenameFailuresKeepOldSnapshotAndAllowRetryWithSameDraft() throws {
        var failure: Store.Checkpoint?
        let first = try store { point in if point == failure { throw Injected.stopped } }
        let (old, saved) = try save(Data([1, 2, 3]), in: first)
        let draft = try first.makeDraft(reserving: 3, basedOn: saved.revision)
        let new = try stage(Data([4, 0, 255]), in: draft)
        let update = try document([new])
        let observer = try store()
        for checkpoint in [Store.Checkpoint.syncBlob, .syncBodies, .syncMetadata, .renameMetadata] {
            failure = checkpoint
            XCTAssertThrowsError(try first.commit(update, basedOn: saved.revision, installing: [draft])) {
                XCTAssertTrue($0 is Injected)
            }
            XCTAssertEqual(try observer.load().revision, saved.revision)
            XCTAssertEqual(try names(bodies), [old.name, new.name].sorted())
            if checkpoint == .syncBodies {
                // Simulate a crash losing the unsynced final name. The old snapshot still opens.
                try FileManager.default.removeItem(at: bodies.appendingPathComponent(new.name))
            }
            XCTAssertEqual(try observer.recover().revision, saved.revision)
            XCTAssertEqual(try names(bodies), [old.name])
            var output = Data()
            try draft.read { output.append($0) }
            XCTAssertEqual(output, Data([4, 0, 255]))
        }
        failure = nil
        XCTAssertEqual(try first.commit(update, basedOn: saved.revision, installing: [draft]).data, update)
        XCTAssertEqual(try names(bodies), [new.name])
    }

    func testUncertainCommitFencesSweepUntilRereadAndSync() throws {
        var failingCommit = false
        let first = try store { point in
            if failingCommit && point == .syncCommit { throw Injected.stopped }
        }
        let (priorBody, prior) = try save(Data([1]), in: first)
        let draft = try first.makeDraft(reserving: 1, basedOn: prior.revision)
        let nextBody = try stage(Data([2]), in: draft)
        let update = try document([nextBody])
        failingCommit = true
        XCTAssertThrowsError(try first.commit(update, basedOn: prior.revision, installing: [draft])) {
            XCTAssertEqual($0 as? Store.Failure, .uncertainCommit)
        }
        let blocked = try store { point in if point == .syncRecovery { throw Injected.stopped } }
        XCTAssertEqual(try blocked.load().data, update)
        XCTAssertThrowsError(try blocked.recover())
        XCTAssertThrowsError(try blocked.commit(document([]), basedOn: blocked.load().revision))
        XCTAssertEqual(try names(bodies), [priorBody.name, nextBody.name].sorted())
        let restored = try store()
        XCTAssertEqual(try restored.recover().data, update)
        XCTAssertEqual(try names(bodies), [nextBody.name])
        try draft.cancel()
        XCTAssertEqual(try names(staging), [])
        XCTAssertEqual(try names(bodies), [nextBody.name])
    }

    func testAnotherWriterCannotResurrectDeletedRuleAndKeyMarkerSurvives() throws {
        let first = try store()
        let second = try store()
        let (old, saved) = try save(Data([0, 1]), in: first)
        let editor = try first.makeDraft(reserving: 1, basedOn: saved.revision)
        let edit = try stage(Data([2]), in: editor)
        let deletion = try second.commit(document([]), basedOn: saved.revision)
        XCTAssertThrowsError(try first.commit(document([edit]), basedOn: saved.revision, installing: [editor])) {
            XCTAssertEqual($0 as? Store.Failure, .snapshotChanged)
        }
        XCTAssertThrowsError(try second.read(old) { _ in XCTFail("deleted blob was returned") })
        XCTAssertThrowsError(try second.commit(document([], usesKey: false), basedOn: deletion.revision))
        try editor.cancel()
        keys.key = nil
        XCTAssertThrowsError(try second.recover()) { XCTAssertEqual($0 as? Store.Failure, .missingKey) }
        XCTAssertEqual(try second.load().revision, deletion.revision)
        XCTAssertEqual(keys.creates, 1)
    }

    func testCommittedDraftKeepsItsReservationAndBytesUntilEditorCloses() throws {
        let draftCharge = BodyFormat.diskSize(4)
        let nextCharge = BodyFormat.diskSize(1)
        let limits = Store.Limits(total: draftCharge + nextCharge)
        let editor = try store(limits: limits)
        let observer = try store(limits: limits)
        let initial = try editor.load()
        let draft = try editor.makeDraft(reserving: 4, basedOn: initial.revision)
        let reference = try stage(Data([9]), in: draft)
        let saved = try editor.commit(document([reference]), basedOn: initial.revision, installing: [draft])

        // There is room for exactly one additional one-byte reservation. The stage and final
        // names of the committed body share an inode and must not both count toward the limit.
        let concurrent = try observer.makeDraft(reserving: 1, basedOn: saved.revision)
        let deleted = try observer.commit(document([]), basedOn: saved.revision)
        XCTAssertEqual(try names(bodies), [])
        XCTAssertThrowsError(try observer.makeDraft(reserving: 1, basedOn: deleted.revision)) {
            XCTAssertEqual($0 as? Store.Failure, .bodyBudget)
        }
        var output = Data()
        try draft.read { output.append($0) }
        XCTAssertEqual(output, Data([9]))
        try draft.cancel()
        try concurrent.cancel()
        _ = try observer.makeDraft(reserving: 4, basedOn: deleted.revision)
    }

    func testUnavailableKeyLeavesMetadataAndOrphansForRetry() throws {
        let storage = try store()
        let (body, saved) = try save(Data([5]), in: storage)
        let orphan = UUID().uuidString.lowercased()
        fixtureFile(Data([1]), bodies.appendingPathComponent(orphan))
        let key = keys.key
        keys.locked = true
        XCTAssertEqual(try storage.load().revision, saved.revision)
        XCTAssertThrowsError(try storage.recover()) { XCTAssertEqual($0 as? Store.Failure, .keychainUnavailable) }
        keys.locked = false
        keys.key = nil
        XCTAssertThrowsError(try storage.read(body) { _ in XCTFail("read without a key") }) {
            XCTAssertEqual($0 as? Store.Failure, .missingKey)
        }
        XCTAssertThrowsError(try storage.makeDraft(reserving: 1, basedOn: saved.revision))
        XCTAssertEqual(try names(bodies), [body.name, orphan].sorted())
        keys.key = key
        XCTAssertEqual(try storage.recover().revision, saved.revision)
        XCTAssertEqual(try names(bodies), [body.name])
    }

    func testMissingKeyBeforeFirstCommitPreservesAbandonedCiphertext() throws {
        let first = try store()
        let empty = try first.commit(document([], usesKey: false), basedOn: first.load().revision)
        XCTAssertEqual(keys.creates, 0)
        var draft: Store.Draft? = try first.makeDraft(reserving: 1, basedOn: empty.revision)
        _ = try stage(Data([6]), in: XCTUnwrap(draft))
        draft = nil
        keys.key = nil
        XCTAssertThrowsError(try first.recover()) { XCTAssertEqual($0 as? Store.Failure, .missingKey) }
        XCTAssertEqual(try names(staging).count, 1)
        XCTAssertEqual(keys.creates, 1)
    }

    func testTamperedFilesAreRetainedAndOtherRulesCanBeSaved() throws {
        let storage = try store()
        let initial = try storage.load()
        let good = try storage.makeDraft(reserving: 1, basedOn: initial.revision)
        let bad = try storage.makeDraft(reserving: BodyFormat.chunkSize + 1, basedOn: initial.revision)
        let goodBody = try stage(Data([8]), in: good)
        let badBody = try stage(Data(repeating: 9, count: BodyFormat.chunkSize + 1), in: bad)
        let saved = try storage.commit(document([goodBody, badBody]), basedOn: initial.revision, installing: [good, bad])
        let blob = bodies.appendingPathComponent(badBody.name)
        let originalCiphertext = try Data(contentsOf: blob)
        let handle = try FileHandle(forWritingTo: blob)
        try handle.seek(toOffset: UInt64(BodyFormat.headerSize))
        try handle.write(contentsOf: [originalCiphertext[BodyFormat.headerSize] ^ 0x80])
        try handle.close()
        XCTAssertThrowsError(try storage.read(badBody) { _ in XCTFail("corrupt chunk was emitted") }) {
            XCTAssertEqual($0 as? Store.Failure, .bodyUnavailable(badBody.name))
        }
        try FileManager.default.removeItem(at: blob)
        let outside = base.appendingPathComponent("foreign")
        fixtureFile(originalCiphertext, outside)
        try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: outside)
        XCTAssertThrowsError(try storage.read(badBody) { _ in XCTFail("followed a symlink") })
        XCTAssertEqual(try storage.recover().revision, saved.revision)
        XCTAssertEqual(try names(bodies), [goodBody.name, badBody.name].sorted())
        _ = try storage.commit(document([goodBody]), basedOn: saved.revision)
        var output = Data()
        try storage.read(goodBody) { output.append($0) }
        XCTAssertEqual(output, Data([8]))
        XCTAssertEqual(try Data(contentsOf: outside), originalCiphertext)
        XCTAssertEqual(try names(bodies), [goodBody.name])
    }

    func testDigestAndFilenameAreBothBound() throws {
        let storage = try store()
        let (body, _) = try save(Data([1, 2, 3]), in: storage)
        let otherName = UUID().uuidString.lowercased()
        try FileManager.default.copyItem(at: bodies.appendingPathComponent(body.name),
                                         to: bodies.appendingPathComponent(otherName))
        let renamed = Reference(name: otherName, bytes: body.bytes, sha256: body.sha256, mode: body.mode)
        let wrongHash = Reference(name: body.name, bytes: body.bytes, sha256: String(repeating: "0", count: 64), mode: body.mode)
        fixtureFile(try document([renamed, wrongHash]), v2)
        XCTAssertThrowsError(try storage.read(renamed) { _ in XCTFail("accepted a file with a different UUID") })
        XCTAssertThrowsError(try storage.read(wrongHash) { _ in }) {
            XCTAssertEqual($0 as? Store.Failure, .bodyUnavailable(body.name))
        }
    }

    func testDeletingDirectoryShapedBlobKeepsOtherRulesUsable() throws {
        let storage = try store(limits: .init(total: 1 << 20))
        let initial = try storage.load()
        let good = try storage.makeDraft(reserving: 1, basedOn: initial.revision)
        let bad = try storage.makeDraft(reserving: 1, basedOn: initial.revision)
        let goodBody = try stage(Data([4]), in: good)
        let badBody = try stage(Data([5]), in: bad)
        let saved = try storage.commit(document([goodBody, badBody]), basedOn: initial.revision, installing: [good, bad])
        try good.cancel()
        try bad.cancel()
        let directory = bodies.appendingPathComponent(badBody.name)
        try FileManager.default.removeItem(at: directory)
        let nested = directory.appendingPathComponent("unexpected")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        fixtureFile(Data(repeating: 2, count: 1 << 19), nested.appendingPathComponent("nested-file"))

        XCTAssertThrowsError(try storage.read(badBody) { _ in XCTFail("opened a directory as a body") })
        let deletion = try storage.commit(document([goodBody]), basedOn: saved.revision)
        XCTAssertEqual(try storage.recover().revision, deletion.revision)
        XCTAssertThrowsError(try storage.makeDraft(reserving: 1 << 19, basedOn: deletion.revision)) {
            XCTAssertEqual($0 as? Store.Failure, .bodyBudget)
        }
        let another = try storage.makeDraft(reserving: 1, basedOn: deletion.revision)
        let anotherBody = try stage(Data([6]), in: another)
        _ = try storage.commit(document([goodBody, anotherBody]), basedOn: deletion.revision, installing: [another])
        try storage.read(goodBody) { XCTAssertEqual($0, Data([4])) }
        try storage.read(anotherBody) { XCTAssertEqual($0, Data([6])) }
        XCTAssertEqual(try names(nested), ["nested-file"])
    }

    func testDamagedSnapshotDoesNotSweep() throws {
        let storage = try store()
        let (body, _) = try save(Data([9]), in: storage)
        fixtureFile(Data("bad snapshot".utf8), v2)
        XCTAssertThrowsError(try storage.load()) { XCTAssertEqual($0 as? Store.Failure, .invalidSnapshot) }
        XCTAssertThrowsError(try storage.recover())
        XCTAssertEqual(try names(bodies), [body.name])
    }

    fileprivate static func holdStoreLock(in rules: URL, mode: Int32) throws -> () -> Void {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [
            "-e",
            "alarm 5; open my $file, '<', $ARGV[0] or die; flock($file, $ARGV[1]|4) or die; syswrite STDOUT, 'R'; <STDIN>;",
            rules.appendingPathComponent("store.lock").path, String(mode)
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let release = {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "The waiting test outlived its lock holder.")
        }
        do {
            guard try output.fileHandleForReading.read(upToCount: 1) == Data([82]) else { throw Injected.stopped }
        } catch {
            release()
            throw error
        }
        return release
    }

    private func withHeldStoreLock<T>(_ mode: Int32, _ operation: () throws -> T) throws -> T {
        let release = try Self.holdStoreLock(in: rules, mode: mode)
        defer { release() }
        return try operation()
    }

    func testBusyStorePreservesMetadataBodiesAndLiveDraftForRetry() throws {
        let storage = try store()
        let (original, saved) = try save(Data([1]), in: storage)
        let draft = try storage.makeDraft(reserving: 1, basedOn: saved.revision)
        let replacement = try stage(Data([2]), in: draft)
        let pending = try document([replacement])

        try withHeldStoreLock(LOCK_EX) {
            XCTAssertThrowsError(try storage.load()) { XCTAssertEqual($0 as? Store.Failure, .storageBusy) }
            XCTAssertThrowsError(try storage.read(original) { _ in XCTFail("Busy read consumed a body.") }) {
                XCTAssertEqual($0 as? Store.Failure, .storageBusy)
            }
        }

        try withHeldStoreLock(LOCK_SH) {
            XCTAssertEqual(try storage.load().revision, saved.revision)
            XCTAssertThrowsError(try storage.recover()) { XCTAssertEqual($0 as? Store.Failure, .storageBusy) }
            XCTAssertThrowsError(try storage.makeDraft(reserving: 1, basedOn: saved.revision)) {
                XCTAssertEqual($0 as? Store.Failure, .storageBusy)
            }
            XCTAssertThrowsError(try storage.commit(pending, basedOn: saved.revision, installing: [draft])) {
                XCTAssertEqual($0 as? Store.Failure, .storageBusy)
            }
            XCTAssertThrowsError(try draft.cancel()) { XCTAssertEqual($0 as? Store.Failure, .storageBusy) }
            XCTAssertEqual(try Data(contentsOf: v2), saved.data)
            XCTAssertEqual(try names(bodies), [original.name])
            XCTAssertEqual(try names(staging), [replacement.name])
            try draft.read { XCTAssertEqual($0, Data([2])) }
        }

        XCTAssertEqual(try storage.recover().revision, saved.revision)
        XCTAssertEqual(try names(staging), [replacement.name])
        let committed = try storage.commit(pending, basedOn: saved.revision, installing: [draft])
        try draft.cancel()
        XCTAssertEqual(try storage.load().revision, committed.revision)
        XCTAssertEqual(try names(bodies), [replacement.name])
        XCTAssertTrue(try names(staging).isEmpty)
        try storage.read(replacement) { XCTAssertEqual($0, Data([2])) }
    }

    func testBusyDraftReleasesEarlierCommitGuardsAndKeepsReservation() throws {
        let storage = try store()
        let snapshot = try storage.load()
        let drafts = try (0..<2).map { value in
            let draft = try storage.makeDraft(reserving: 1, basedOn: snapshot.revision)
            return (try stage(Data([UInt8(value)]), in: draft), draft)
        }.sorted { $0.0.name < $1.0.name }
        let (reference, busy) = drafts[1]
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                try busy.read { _ in
                    entered.signal()
                    XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                }
            } catch { XCTFail("Could not hold the draft guard: \(error)") }
        }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let pending = try document(drafts.map(\.0))
        XCTAssertThrowsError(try storage.commit(pending, basedOn: snapshot.revision, installing: drafts.map(\.1))) {
            XCTAssertEqual($0 as? Store.Failure, .storageBusy)
        }
        XCTAssertThrowsError(try busy.cancel()) { XCTAssertEqual($0 as? Store.Failure, .storageBusy) }
        XCTAssertEqual(try storage.load().revision, snapshot.revision)
        XCTAssertEqual(try names(staging), drafts.map { $0.0.name })
        try drafts[0].1.read { XCTAssertEqual($0.count, 1) }

        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        let committed = try storage.commit(pending, basedOn: snapshot.revision, installing: drafts.map(\.1))
        for (_, draft) in drafts { try draft.cancel() }
        XCTAssertEqual(try storage.load().revision, committed.revision)
        try storage.read(reference) { XCTAssertEqual($0.count, 1) }
    }

    @MainActor
    func testSessionBootReloadAndRemoveCanRetryAfterStoreContention() throws {
        let storage = try SavedRuleStore(supportDirectory: base, keys: keys)
        let first = SavedRule(anyAppMatch: .exact(method: "GET", url: "http://parcel.test/orders"),
                              action: .breakpoint(phases: [.request]))
        let snapshot = try storage.save([first], basedOn: storage.bodies.load())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "mitten-rule-contention-\(UUID())"))
        let capture = try withHeldStoreLock(LOCK_EX) {
            let capture = CaptureSession(defaults: defaults, savedRuleStore: storage)
            XCTAssertNil(capture.savedRuleSnapshot)
            XCTAssertEqual(capture.ruleStorageError, Store.Failure.storageBusy.localizedDescription)
            return capture
        }
        try withHeldStoreLock(LOCK_SH) {
            capture.reloadSavedRules()
            XCTAssertEqual(capture.savedRuleSnapshot?.revision, snapshot.revision)
            XCTAssertEqual(capture.savedRules.map(\.id), [first.id])
            XCTAssertEqual(capture.ruleStorageError, Store.Failure.storageBusy.localizedDescription)
        }
        capture.reloadSavedRules()
        XCTAssertNil(capture.ruleStorageError)

        let selection = capture.ruleSelection
        try withHeldStoreLock(LOCK_SH) {
            XCTAssertThrowsError(try capture.removeRule(first)) {
                XCTAssertEqual($0 as? Store.Failure, .storageBusy)
            }
            XCTAssertNil(capture.ruleStorageError)
            XCTAssertEqual(capture.savedRules.map(\.id), [first.id])
            XCTAssertEqual(capture.ruleSelection, selection)
            XCTAssertEqual(try storage.bodies.load().revision, snapshot.revision)
        }

        try withHeldStoreLock(LOCK_EX) {
            capture.reloadSavedRules()
            XCTAssertEqual(capture.savedRuleSnapshot?.revision, snapshot.revision)
            XCTAssertEqual(capture.savedRules.map(\.id), [first.id])
            XCTAssertEqual(capture.ruleStorageError, Store.Failure.storageBusy.localizedDescription)
        }
        capture.reloadSavedRules()
        XCTAssertNil(capture.ruleStorageError)
        try capture.removeRule(first)
        capture.reloadSavedRules()
        XCTAssertTrue(capture.savedRules.isEmpty)
        XCTAssertTrue(try storage.rules(in: storage.bodies.load()).isEmpty)
    }

    @MainActor
    func testBusyBodyEditCanRetryWithoutMarkingTheBodyUnavailable() async throws {
        let storage = try SavedRuleStore(supportDirectory: base, keys: keys)
        let snapshot = try storage.bodies.load()
        let body = "Parcel response"
        let data = Data(body.utf8)
        let draft = try storage.bodies.makeDraft(reserving: data.count, basedOn: snapshot.revision)
        let reference = try stage(data, in: draft, mode: .editable)
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: "http://parcel.test/orders"),
                             action: .mock(reply: .init(status: 200, headers: [Header("Content-Type", "text/plain")],
                                                       body: nil, bodyFile: reference)))
        try storage.save([rule], basedOn: snapshot, installing: [draft])
        try draft.cancel()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "mitten-rule-contention-\(UUID())"))
        let capture = CaptureSession(defaults: defaults, savedRuleStore: storage)

        do {
            let release = try Self.holdStoreLock(in: rules, mode: LOCK_EX)
            defer { release() }
            do {
                _ = try await capture.editMock(rule, appTitle: "Parcel")
                XCTFail("Editing should report contention while the writer holds the store lock.")
            } catch {
                XCTAssertEqual(error as? Store.Failure, .storageBusy)
            }
            XCTAssertNil(capture.unavailableRuleBodies[rule.id])
        }

        let editor = try await capture.editMock(rule, appTitle: "Parcel")
        XCTAssertEqual(editor.body, body)
        XCTAssertNil(capture.unavailableRuleBodies[rule.id])
    }

    func testDraftReservationSurvivesAnotherProcessAndIsReclaimedAfterExit() throws {
        let charge = BodyFormat.diskSize(2)
        let limits = Store.Limits(total: charge)
        let first = try store(limits: limits)
        let second = try store(limits: limits)
        let initial = try first.load()
        var draft: Store.Draft? = try first.makeDraft(reserving: 2, basedOn: initial.revision)
        let reference = try stage(Data([0, 255]), in: XCTUnwrap(draft))
        let ownerPath = staging.appendingPathComponent(reference.name).appendingPathComponent("owner.lock").path
        XCTAssertEqual(try second.recover().revision, initial.revision)
        XCTAssertEqual(try names(staging), [reference.name])
        XCTAssertThrowsError(try second.makeDraft(reserving: 1, basedOn: initial.revision)) {
            XCTAssertEqual($0 as? Store.Failure, .bodyBudget)
        }
        let updated = try second.commit(document([], usesKey: false, label: "another editor"), basedOn: initial.revision)
        XCTAssertEqual(try names(staging), [reference.name])
        draft = nil

        // Use a separate pid holding the same flock, then close its stdin to simulate owner exit.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "open my $file, '<', $ARGV[0] or die; flock($file, 2|4) or die; syswrite STDOUT, 'R'; <STDIN>;", ownerPath]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        XCTAssertEqual(try output.fileHandleForReading.read(upToCount: 1), Data([82]))
        XCTAssertEqual(try second.recover().revision, updated.revision)
        XCTAssertThrowsError(try second.makeDraft(reserving: 1, basedOn: updated.revision))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let reclaimed = try second.makeDraft(reserving: 2, basedOn: updated.revision)
        XCTAssertEqual(try names(staging).count, 1)
        try reclaimed.cancel()
        XCTAssertEqual(try names(staging), [])
    }

    func testDurableReadHoldsSharedStoreLockDuringConsumption() throws {
        let storage = try store()
        let (reference, _) = try save(Data([4]), in: storage)
        let lock = rules.appendingPathComponent("store.lock").path
        func tryExclusiveLock() throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = ["-e", "open my $file, '<', $ARGV[0] or exit 2; exit(flock($file, 2|4) ? 0 : 1);", lock]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        try storage.read(reference) { data in
            XCTAssertEqual(data, Data([4]))
            XCTAssertEqual(try tryExclusiveLock(), 1)
        }
        XCTAssertEqual(try tryExclusiveLock(), 0)
    }

    func testDecodeCompletionAndBudgetFailuresKeepSnapshotsUntouched() throws {
        let small = try store(limits: .init(referenced: BodyFormat.diskSize(2) - 1, metadata: 350))
        let initial = try small.load()
        let draft = try small.makeDraft(reserving: 2, basedOn: initial.revision)
        for end in [BodyDecoder.End.capped, .truncated, .exhausted] {
            XCTAssertThrowsError(try draft.stage { emit in
                try emit(Data([1, 2]))
                return (end, .editable)
            }) { XCTAssertEqual($0 as? Store.Failure, .unfinished(end)) }
        }
        XCTAssertThrowsError(try stage(Data([1, 2, 3]), in: draft)) {
            XCTAssertEqual($0 as? Store.Failure, .bodyLimit)
        }
        let ref = try stage(Data([1, 2]), in: draft)
        XCTAssertThrowsError(try small.commit(document([ref]), basedOn: initial.revision, installing: [draft])) {
            XCTAssertEqual($0 as? Store.Failure, .bodyBudget)
        }
        XCTAssertThrowsError(try small.commit(document([], label: String(repeating: "\n", count: 351)), basedOn: initial.revision)) {
            XCTAssertEqual($0 as? Store.Failure, .metadataLimit)
        }
        let space = try store(limits: .init(freeSpaceFloor: Int.max))
        XCTAssertThrowsError(try space.makeDraft(reserving: 1, basedOn: initial.revision)) {
            XCTAssertEqual($0 as? Store.Failure, .diskLow)
        }
        XCTAssertNil(try small.load().data)
        XCTAssertEqual(try names(bodies), [])
    }
}

@MainActor
final class SavedRuleStoragePublicationTests: LiveCaptureTestCase {
    private func breakpoint(_ name: String, enabled: Bool = true) -> SavedRule {
        var rule = SavedRule(anyAppMatch: .exact(method: "GET", url: "http://parcel.test/\(name)"),
                             action: .breakpoint(phases: [.request]))
        rule.enabled = enabled
        return rule
    }

    private func holdStoreLock(_ mode: Int32, for directory: URL) throws -> () -> Void {
        try SavedMockBodyStoreTests.holdStoreLock(in: directory.appendingPathComponent("Rules"), mode: mode)
    }

    func testBusyReloadDefersQueuedPublicationUntilReadable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-rule-publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SavedRuleStore(supportDirectory: directory, keys: ScratchRuleKey())
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let rule = breakpoint("queued")
        try await capture.saveRule(rule)
        XCTAssertNotNil(capture.run?.rulePublication)

        do {
            let release = try holdStoreLock(LOCK_EX, for: directory)
            defer { release() }
            capture.reloadSavedRules()
            let busy = SavedMockBodyStore.Failure.storageBusy.localizedDescription
            XCTAssertEqual(capture.ruleStorageError, busy)
            await eventually("the unsent publication to finish") { capture.run?.rulePublication == nil }
            XCTAssertEqual(capture.ruleStatus, .refused(busy))
            XCTAssertTrue(capture.activeRules.isEmpty)
        }

        capture.reloadSavedRules()
        XCTAssertNil(capture.ruleStorageError)
        let published = await engine.command()
        let command = try XCTUnwrap(published)
        XCTAssertEqual(command["type"] as? String, "setRules")
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [rule.id] }
    }

    func testBusyRecoveryKeepsFallbackMetadataOutOfLivePublication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-rule-publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SavedRuleStore(supportDirectory: directory, keys: ScratchRuleKey())
        let (capture, engine, id, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let first = parcelRule()
        let second = breakpoint("second")
        let replacement = breakpoint("replacement", enabled: false)

        try await capture.saveRule(first)
        let initial = await engine.command()
        engine.answer(try XCTUnwrap(initial), session: id)
        await eventually { capture.activeRules.map(\.id) == [first.id] }

        try await capture.saveRule(second)
        let pending = await engine.command()
        let inFlight = try XCTUnwrap(pending)
        try storage.save([replacement], basedOn: storage.bodies.load())
        do {
            let release = try holdStoreLock(LOCK_SH, for: directory)
            defer { release() }
            capture.reloadSavedRules()
            XCTAssertEqual(capture.ruleStorageError, SavedMockBodyStore.Failure.storageBusy.localizedDescription)
            XCTAssertEqual(capture.savedRules.map(\.id), [replacement.id])

            let revoke = Task { await capture.applyPolicy(.revokeDevelopmentApp(Self.parcel.app)) }
            let incoming = await engine.command()
            let policy = try XCTUnwrap(incoming)
            XCTAssertEqual(policy["type"] as? String, "setPolicy")
            engine.answer(policy, session: id)
            let outcome = await revoke.value
            XCTAssertEqual(outcome, .installed(revision: 2))
            XCTAssertTrue(capture.activeRules.isEmpty)

            engine.answer(inFlight, session: id)
            await eventually("the sent publication to settle") { capture.run?.rulePublication == nil }
            XCTAssertEqual(capture.activeRules.map(\.id), [second.id])
        }

        capture.reloadSavedRules()
        XCTAssertNil(capture.ruleStorageError)
        let published = await engine.command()
        let command = try XCTUnwrap(published)
        XCTAssertEqual(command["type"] as? String, "setRules")
        XCTAssertEqual((command["rules"] as? [[String: Any]])?.count, 0)
        engine.answer(command, session: id)
        await eventually { capture.activeRules.isEmpty && capture.ruleStatus == .confirmed }
    }
}
