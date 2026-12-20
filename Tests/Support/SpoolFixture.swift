import CryptoKit
import Foundation
import XCTest
@testable import Mitten

/// A private spool root for one test. Spools made here are discarded, and the root removed, when the
/// test ends. Nothing sweeps a private root, unlike the shared one every CaptureSession sweeps as it starts.
struct SpoolFixture {
    let base: URL
    private unowned let test: XCTestCase

    var root: URL { base.appendingPathComponent("com.hedworth.Mitten/Bodies", isDirectory: true) }

    init(_ test: XCTestCase, mode: Int? = nil) throws {
        self.test = test
        base = try test.makeTemporaryDirectory(mode: mode)
    }

    func spool(key: SymmetricKey = SymmetricKey(size: .bits256), lockRefresh: TimeInterval = BodySpoolPolicy.lockRefresh) throws -> BodySpool {
        let spool = try BodySpool(root: root, id: UUID().uuidString, key: key, lockRefresh: lockRefresh)
        test.addTeardownBlock { spool.discardNow() }
        return spool
    }

    /// A plain file in the spool's directory, as a stray or damaged body.
    func write(_ name: String, bytes: Int, in spool: BodySpool) {
        let url = spool.directory.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 7, count: bytes),
                                                     attributes: [.posixPermissions: 0o600]))
    }

    func exists(_ name: String, in spool: BodySpool) -> Bool {
        spool.settle()
        return FileManager.default.fileExists(atPath: spool.directory.appendingPathComponent(name).path)
    }
}

extension BodySpool {
    /// Stores `wire` encrypted, as the engine stores a body, and returns its record.
    @discardableResult
    func keep(_ wire: Data, _ flowID: String, side: StoredRecord.Side = .response, complete: Bool = true,
              reason: StoredBody.Reason? = nil, encoding: String? = nil,
              file: StaticString = #filePath, line: UInt = #line) throws -> StoredRecord {
        let record = StoredRecord(flowID: flowID, side: side, bytes: wire.count, complete: complete, reason: reason, encoding: encoding)
        XCTAssertEqual(try write(record.name, contents: wire), record.diskBytes, file: file, line: line)
        return record
    }
}
