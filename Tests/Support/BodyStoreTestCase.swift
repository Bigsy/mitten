import Foundation
import XCTest
@testable import Mitten

/// The spool fixture and helpers shared by the body store test classes. It holds no tests of its own.
@MainActor
class BodyStoreTestCase: XCTestCase {
    var fixture: SpoolFixture!
    var base: URL { fixture.base }
    var root: URL { fixture.root }
    let session = "bodies-session"

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self, mode: 0o700)
    }

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
    }

    func store(_ spool: BodySpool?, rowLimit: Int = 5_000, storedLimit: Int = 1 << 30) -> FlowStore {
        let store = FlowStore(rowLimit: rowLimit, storedLimit: storedLimit)
        store.begin(session, bodies: spool)
        return store
    }

    func response(_ id: String, stored: StoredBody? = nil) -> EventFrame {
        .event(FlowEvent(sessionID: session, type: .response, flowID: id, method: "GET", url: "http://localhost/\(id)",
                         started: 1000, ended: 1001, status: 200,
                         response: MessageSnapshot(body: .init(kind: .binary, byteCount: 150), stored: stored)))
    }

    func stored(_ records: [StoredRecord]) -> EventFrame {
        .event(FlowEvent(sessionID: session, type: .stored, bodies: records))
    }

    func record(_ id: String, bytes: Int = 150) -> StoredRecord {
        StoredRecord(flowID: id, side: .response, bytes: bytes, complete: true)
    }

    /// Deterministic plaintext, the same as the engine cross-check's script makes.
    func pattern(_ size: Int) -> Data {
        Data((0..<size).map { UInt8(($0 * 7 + size) % 251) })
    }

    func flip(_ name: String, at offset: Int, in spool: BodySpool) throws {
        let url = spool.directory.appendingPathComponent(name)
        var data = try Data(contentsOf: url)
        data[offset] ^= 0x01
        try data.write(to: url)
    }

    func failure(_ body: () throws -> Any) -> BodyReader.Failure? {
        do {
            _ = try body()
            return nil
        } catch let failure as BodyReader.Failure {
            return failure
        } catch {
            XCTFail("Unexpected error \(error)")
            return nil
        }
    }
}
