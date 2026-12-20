import Foundation
import XCTest
@testable import Mitten

@MainActor
final class BodyStoreEventTests: BodyStoreTestCase {
    func testStoredEventsAreValidatedStrictly() throws {
        func decodes(_ json: String) -> Bool {
            var reader = FrameReader()
            guard case .event? = reader.feed(Data((json + "\n").utf8)).first else { return false }
            return true
        }
        let prefix = #"{"v":1,"type":"stored","sessionID":"s","bodies":["#
        XCTAssertTrue(decodes(prefix + #"{"flowID":"0b9f3a5e-2c51-4c5e-9d0a-5a1f7f3e8c11","side":"response","bytes":10,"diskBytes":67,"complete":true,"encoding":"gzip"}]}"#))
        XCTAssertTrue(decodes(prefix + #"{"flowID":"a","side":"request","bytes":0,"diskBytes":0,"complete":false,"reason":"diskLow"}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"../x","side":"response","bytes":1,"diskBytes":58,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"trailer","bytes":1,"diskBytes":58,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":1,"diskBytes":58,"complete":true,"reason":"bodyLimit"}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":0,"diskBytes":0,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":1,"diskBytes":58,"complete":false,"reason":"mystery"}]}"#))
        // The file's size must be the format's, and within the per-body cap; slice 1 records lack it.
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":1,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":1,"diskBytes":1,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":1,"diskBytes":59,"complete":true}]}"#))
        XCTAssertFalse(decodes(prefix + #"{"flowID":"a","side":"response","bytes":-1,"diskBytes":0,"complete":false,"reason":"diskLow"}]}"#))
        let cap = BodySpoolPolicy.current.bodyLimit
        XCTAssertFalse(decodes(prefix + "{\"flowID\":\"a\",\"side\":\"response\",\"bytes\":\(cap),\"diskBytes\":\(BodyFormat.diskSize(cap)),\"complete\":false,\"reason\":\"bodyLimit\"}]}"))
        let kept = BodyFormat.plaintextLimit(cap)
        XCTAssertTrue(decodes(prefix + "{\"flowID\":\"a\",\"side\":\"response\",\"bytes\":\(kept),\"diskBytes\":\(BodyFormat.diskSize(kept)),\"complete\":false,\"reason\":\"bodyLimit\"}]}"))
        // Review P2.1: out-of-range numbers are invalid, never an arithmetic trap.
        for huge in [Int.max, Int.max - 1, Int.max / 2 + 1, Int.max - 65_536] {
            XCTAssertFalse(decodes(prefix + "{\"flowID\":\"a\",\"side\":\"response\",\"bytes\":\(huge),\"diskBytes\":0,\"complete\":true}]}"))
            XCTAssertFalse(decodes(prefix + "{\"flowID\":\"a\",\"side\":\"response\",\"bytes\":1,\"diskBytes\":\(huge),\"complete\":true}]}"))
        }
        XCTAssertEqual(BodyFormat.diskSize(Int.max), Int.max)
        XCTAssertFalse(decodes(#"{"v":1,"type":"stored","sessionID":"s","bodies":[]}"#))
        let many = Array(repeating: #"{"flowID":"a","side":"response","bytes":1,"diskBytes":58,"complete":true}"#, count: 65).joined(separator: ",")
        XCTAssertFalse(decodes(prefix + many + "]}"))
        XCTAssertTrue(decodes(#"{"v":1,"type":"ready","sessionID":"s","spool":1}"#))
    }

    func testStoredRecordMergesInEitherOrderAndFlowEventsCannotClaimOne() throws {
        let spool = try fixture.spool()
        let store = store(spool)
        store.apply([response("early")], from: session)
        store.apply([stored([record("early")])], from: session)
        store.apply([response("early")], from: session)
        XCTAssertEqual(store.flows["early"]?.response.stored, StoredBody(bytes: 150, complete: true))
        // A response event that carries its own stored reference is not believed.
        store.apply([response("forged", stored: StoredBody(bytes: 99, complete: true))], from: session)
        XCTAssertNil(store.flows["forged"]?.response.stored)
        // The session limit counts files on disk, including the encryption overhead.
        XCTAssertEqual(store.storedBytes, BodyFormat.diskSize(150))
        // A record for a row already evicted deletes its file.
        fixture.write("gone.response", bytes: 4, in: spool)
        store.apply([stored([record("gone", bytes: 4)])], from: session)
        XCTAssertFalse(fixture.exists("gone.response", in: spool))
        XCTAssertEqual(store.storedBytes, BodyFormat.diskSize(150))
    }

    func testStoredWithoutTheCapabilityIsMalformed() {
        let store = store(nil)
        store.apply([response("a"), stored([record("a")])], from: session)
        XCTAssertEqual(store.malformed, 1)
        XCTAssertNil(store.flows["a"]?.response.stored)
        XCTAssertEqual(store.completeBodies, .none)
    }

    func testSessionLimitReleasesOldestUnselectedBodiesFirst() throws {
        let spool = try fixture.spool()
        let store = store(spool, storedLimit: 2 * BodyFormat.diskSize(150))
        for id in ["a", "b", "c"] { fixture.write("\(id).response", bytes: 150, in: spool) }
        store.apply([response("a"), response("b"), stored([record("a"), record("b")])], from: session)
        store.selectedID = "b"
        try store.applyNote("Retain this annotation after body release", to: XCTUnwrap(store.noteTarget(for: "b")))
        store.selectedID = "a"
        store.apply([response("c"), stored([record("c")])], from: session)
        XCTAssertEqual(store.storedBytes, 2 * BodyFormat.diskSize(150))
        XCTAssertEqual(store.flows["b"]?.response.stored?.released, true)
        XCTAssertNil(store.flows["a"]?.response.stored?.released)
        XCTAssertFalse(fixture.exists("b.response", in: spool))
        XCTAssertTrue(fixture.exists("a.response", in: spool))
        XCTAssertTrue(fixture.exists("c.response", in: spool))
        XCTAssertEqual(store.releasedBodies, 1)
        XCTAssertEqual(store.storedIDs, ["a", "c"])
        XCTAssertEqual(store.flows["b"]?.note, "Retain this annotation after body release")
        // The preview stays; only the complete body went.
        XCTAssertEqual(store.flows["b"]?.response.body?.kind, .binary)
        XCTAssertEqual(store.flows["b"]?.response.stored?.label(), "Complete body released to stay within \(StoredBody.size(BodySpoolPolicy.current.sessionLimit))")
    }

    func testEvictionDeletesTheRowsBodies() throws {
        let spool = try fixture.spool()
        let store = store(spool, rowLimit: 2)
        for id in ["a", "b", "c"] {
            fixture.write("\(id).response", bytes: 150, in: spool)
            store.apply([response(id), stored([record(id)])], from: session)
        }
        XCTAssertEqual(store.order, ["b", "c"])
        XCTAssertEqual(store.storedBytes, 2 * BodyFormat.diskSize(150))
        XCTAssertEqual(store.storedIDs, ["b", "c"])
        XCTAssertFalse(fixture.exists("a.response", in: spool))
        XCTAssertTrue(fixture.exists("b.response", in: spool))
    }

    func testLateUploadCompletionDoesNotRecreateAnEvictedRowOrRetainItsFile() throws {
        let spool = try fixture.spool()
        let store = store(spool, rowLimit: 2)
        for (index, id) in ["a", "b", "c"].enumerated() {
            store.apply([.event(.init(sessionID: session, type: .request, flowID: id, method: "POST",
                                      url: "https://\(id).test/upload", started: Double(index),
                                      request: .init(headers: [])))], from: session)
        }
        store.selectedID = "b"
        XCTAssertEqual(store.order, ["b", "c"])
        XCTAssertEqual(store.evicted, 1)
        let domains = store.domainEntries
        let completion = BodyPreview(kind: .text, text: "done")
        let lateRecord = try spool.keep(Data("done".utf8), "a", side: .request)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "a",
                                  request: .init(body: completion), requestStreamed: true)),
                     stored([lateRecord]),
                     .event(.init(sessionID: session, type: .request, flowID: "b",
                                  request: .init(body: completion), requestStreamed: true))], from: session)

        XCTAssertEqual(store.order, ["b", "c"])
        XCTAssertEqual(store.evicted, 1)
        XCTAssertEqual(store.selectedID, "b")
        XCTAssertEqual(store.domainEntries, domains)
        XCTAssertNil(store.flows["a"])
        XCTAssertEqual(store.flows["b"]?.request.body, completion)
        XCTAssertEqual(store.flows["b"]?.requestStreamed, true)
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertFalse(fixture.exists("a.request", in: spool))
    }

    func testSettlingAfterStopDeletesBodiesWithoutRecords() throws {
        let spool = try fixture.spool()
        let store = store(spool)
        fixture.write("kept.response", bytes: 150, in: spool)
        fixture.write("partial.response", bytes: 80, in: spool)
        store.apply([response("kept"), stored([record("kept")]), response("partial")], from: session)
        store.settleBodies(session)
        XCTAssertTrue(fixture.exists("partial.response", in: spool), "Live capture must not settle")
        store.end()
        store.settleBodies("another-session")
        XCTAssertTrue(fixture.exists("partial.response", in: spool))
        store.settleBodies(session)
        XCTAssertFalse(fixture.exists("partial.response", in: spool))
        XCTAssertTrue(fixture.exists("kept.response", in: spool))
        XCTAssertEqual(store.flows["kept"]?.response.stored?.complete, true)
    }

    func testSnapshotsOmitStoredBodiesAndResetDeletesThem() throws {
        let spool = try fixture.spool()
        let store = store(spool)
        fixture.write("a.response", bytes: 150, in: spool)
        store.apply([response("a"), stored([record("a")])], from: session)
        let file = store.snapshot()
        XCTAssertNil(file.flows.first?.response.stored)
        var restoredFile = file
        restoredFile.flows[0].response.stored = StoredBody(bytes: 150, complete: true)
        let restored = FlowStore()
        try restored.restore(restoredFile, name: "saved.mitten")
        XCTAssertNil(restored.flows["a"]?.response.stored)
        store.reset()
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertNil(store.bodies)
    }

    func testQuitDeletesThePresentationsBodies() throws {
        let capture = CaptureSession()
        let spool = try fixture.spool()
        capture.store.begin(session, bodies: spool)
        fixture.write("a.response", bytes: 3, in: spool)
        capture.quit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
    }

    func testTheTerminationNotificationQuits() throws {
        let name = Notification.Name("BodyStoreTests.terminate.\(UUID().uuidString)")
        let capture = CaptureSession(terminating: name)
        let spool = try fixture.spool()
        capture.store.begin(session, bodies: spool)
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
    }

    func testClosingTheWindowWithNoEngineDeletesTheBodies() throws {
        let capture = CaptureSession(terminating: Notification.Name("BodyStoreTests.unused.\(UUID().uuidString)"))
        let spool = try fixture.spool()
        capture.store.begin(session, bodies: spool)
        fixture.write("a.response", bytes: 3, in: spool)
        capture.closeWindow()
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
        XCTAssertNil(capture.store.bodies)
    }

    func testTheStoreAdoptsTheSpoolOnlyForTheAnnouncedProtocol() throws {
        let offered = try fixture.spool()
        let ready = FlowEvent(sessionID: session, type: .ready, spool: BodySpool.protocolVersion)
        XCTAssertTrue(CaptureSession.adoptSpool(ready: ready, offered: offered) === offered)
        for announced in [nil, BodySpool.protocolVersion + 1] {
            let other = try fixture.spool()
            XCTAssertNil(CaptureSession.adoptSpool(ready: FlowEvent(sessionID: session, type: .ready, spool: announced), offered: other))
            other.settle()
            XCTAssertFalse(FileManager.default.fileExists(atPath: other.directory.path))
        }
    }

    func testTheEngineNeverInheritsAShellsSpool() throws {
        var environment = ["MITTEN_BODY_SPOOL": "/tmp/somewhere-else", "MITTEN_BODY_LIMITS": "body=1", "PATH": "/usr/bin"]
        CaptureSession.passSpool(nil, in: &environment)
        XCTAssertEqual(environment, ["PATH": "/usr/bin"])
        let spool = try fixture.spool()
        CaptureSession.passSpool(spool, in: &environment)
        XCTAssertEqual(environment["MITTEN_BODY_SPOOL"], spool.path)
        XCTAssertEqual(environment["MITTEN_BODY_LIMITS"], BodySpoolPolicy.current.engineLimits)
    }

    func testDiscardDeletesTheLockFirstAndEveryBody() throws {
        let spool = try fixture.spool()
        for index in 0..<200 { fixture.write("flow-\(index).response", bytes: 1, in: spool) }
        spool.discardNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.path))
    }

    func testEncodingsAreCodingListsOnly() {
        for valid in ["gzip", "gzip, br", "x-gzip,deflate", "unrecognized"] {
            XCTAssertTrue(StoredRecord.isCodingList(valid), valid)
        }
        for invalid in ["", "GZIP", "gzip,", ",gzip", "gzip;q=1", "gzip\u{202E}", String(repeating: "a", count: 129)] {
            XCTAssertFalse(StoredRecord.isCodingList(invalid), invalid)
        }
        XCTAssertEqual(StoredBody(bytes: 10, complete: true, encoding: "unrecognized").label(),
                       "Complete body kept · \(StoredBody.size(10)) · unrecognized encoding")
        var reader = FrameReader()
        let event = #"{"v":1,"type":"stored","sessionID":"s","bodies":[{"flowID":"a","side":"response","bytes":1,"diskBytes":58,"complete":true,"encoding":"GZIP"}]}"#
        guard case .invalid? = reader.feed(Data((event + "\n").utf8)).first else { return XCTFail("Accepted an unnormalized encoding") }
    }
}
