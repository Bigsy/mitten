import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class BodyStoreEncryptionTests: BodyStoreTestCase {
    func testBodiesRoundTripAtEveryChunkBoundary() throws {
        let spool = try fixture.spool()
        let chunk = BodyFormat.chunkSize
        for size in [1, chunk - 1, chunk, chunk + 1, 2 * chunk, 3 * chunk, 3 * chunk + 5] {
            let name = "size-\(size).response"
            let written = try spool.write(name, contents: pattern(size))
            XCTAssertEqual(written, BodyFormat.diskSize(size), "\(size)")
            let attributes = try FileManager.default.attributesOfItem(atPath: spool.directory.appendingPathComponent(name).path)
            XCTAssertEqual(attributes[.size] as? Int, written)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            let reader = try spool.open(name)
            XCTAssertEqual(reader.length, size)
            XCTAssertEqual(try reader.readAll(), pattern(size), "\(size)")
        }
        XCTAssertEqual(BodyFormat.headerSize, 41)
        XCTAssertEqual(BodyFormat.diskSize(0), 0)
        // The cap counts the file: the most plaintext that fits, and never a byte more.
        for limit in [58, 1000, chunk + 57, chunk + 58, 64 << 20] {
            let kept = BodyFormat.plaintextLimit(limit)
            XCTAssertLessThanOrEqual(BodyFormat.diskSize(kept), limit, "\(limit)")
            XCTAssertGreaterThan(BodyFormat.diskSize(kept + 1), limit, "\(limit)")
        }
    }

    func testAFileAtRestHoldsNoCleartextAndNeedsItsKey() throws {
        let spool = try fixture.spool()
        let marker = Data("mitten-marker-\(UUID().uuidString)".utf8)
        try spool.write("secret.response", contents: marker)
        let raw = try Data(contentsOf: spool.directory.appendingPathComponent("secret.response"))
        XCTAssertNil(raw.range(of: marker))
        XCTAssertEqual(raw.prefix(5), Data("MTNB".utf8) + Data([1]))
        // The same file under another presentation's key does not open.
        let other = try fixture.spool()
        try FileManager.default.copyItem(at: spool.directory.appendingPathComponent("secret.response"),
                                         to: other.directory.appendingPathComponent("secret.response"))
        XCTAssertEqual(failure { try other.open("secret.response") }, .corrupt)
        XCTAssertEqual(try spool.open("secret.response").readAll(), marker)
    }

    func testAFlippedByteInTheHeaderCiphertextOrTagIsRejected() throws {
        let spool = try fixture.spool()
        let size = 2 * BodyFormat.chunkSize + 100
        let header = BodyFormat.headerSize
        let sealed = BodyFormat.sealedChunk
        // Magic, version, chunk size and salt; then chunk 0's ciphertext and tag, and the final chunk's.
        let offsets = [0, 4, 6, 20, 40, header, header + sealed - 1, header + 2 * sealed + 5, BodyFormat.diskSize(size) - 1]
        for offset in offsets {
            let name = "flip-\(offset).response"
            try spool.write(name, contents: pattern(size))
            try flip(name, at: offset, in: spool)
            XCTAssertEqual(failure { try spool.open(name).readAll() }, .corrupt, "offset \(offset)")
        }
    }

    func testTruncationIsRejectedAtAChunkBoundaryAndMidChunk() throws {
        let spool = try fixture.spool()
        let size = 3 * BodyFormat.chunkSize
        for (cut, expected) in [(BodyFormat.headerSize + 2 * BodyFormat.sealedChunk, BodyReader.Failure.truncated),
                                (BodyFormat.headerSize + BodyFormat.sealedChunk, .truncated),
                                (BodyFormat.headerSize, .truncated),
                                (BodyFormat.headerSize + 2 * BodyFormat.sealedChunk + 100, .corrupt),
                                (BodyFormat.headerSize + 10, .corrupt),
                                (20, .corrupt)] {
            let name = "cut-\(cut).response"
            try spool.write(name, contents: pattern(size))
            XCTAssertEqual(truncate(spool.directory.appendingPathComponent(name).path, off_t(cut)), 0)
            // Opening verifies the final chunk, so truncation shows before any read.
            XCTAssertEqual(failure { try spool.open(name) }, expected, "cut at \(cut)")
        }
    }

    func testSwappedChunksAndSwappedFilesAreRejected() throws {
        let spool = try fixture.spool()
        let size = 3 * BodyFormat.chunkSize + 10
        try spool.write("order.response", contents: pattern(size))
        let url = spool.directory.appendingPathComponent("order.response")
        var data = try Data(contentsOf: url)
        let first = BodyFormat.headerSize
        let second = first + BodyFormat.sealedChunk
        let a = data.subdata(in: first..<second)
        let b = data.subdata(in: second..<(second + BodyFormat.sealedChunk))
        data.replaceSubrange(first..<second, with: b)
        data.replaceSubrange(second..<(second + BodyFormat.sealedChunk), with: a)
        try data.write(to: url)
        XCTAssertEqual(failure { try spool.open("order.response").chunk(0) }, .corrupt)
        XCTAssertEqual(failure { try spool.open("order.response").chunk(1) }, .corrupt)
        // A file renamed to another body of the same presentation: the name is in its key.
        try spool.write("a.response", contents: pattern(100))
        try spool.write("b.response", contents: pattern(200))
        let directory = spool.directory
        try FileManager.default.moveItem(at: directory.appendingPathComponent("a.response"), to: directory.appendingPathComponent("swap"))
        try FileManager.default.moveItem(at: directory.appendingPathComponent("b.response"), to: directory.appendingPathComponent("a.response"))
        try FileManager.default.moveItem(at: directory.appendingPathComponent("swap"), to: directory.appendingPathComponent("b.response"))
        XCTAssertEqual(failure { try spool.open("a.response") }, .corrupt)
        XCTAssertEqual(failure { try spool.open("b.response") }, .corrupt)
        try spool.write("a.request", contents: pattern(100))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("a.response"))
        try FileManager.default.moveItem(at: directory.appendingPathComponent("a.request"), to: directory.appendingPathComponent("a.response"))
        XCTAssertEqual(failure { try spool.open("a.response") }, .corrupt)
    }

    func testAMiddleChunkReadsWithoutTheOthers() throws {
        let spool = try fixture.spool()
        let size = 3 * BodyFormat.chunkSize + 10
        try spool.write("ranged.response", contents: pattern(size))
        // Damage chunk 0: chunk 1 and ranges within it still read, and the whole body does not.
        try flip("ranged.response", at: BodyFormat.headerSize + 3, in: spool)
        let reader = try spool.open("ranged.response")
        let chunk = BodyFormat.chunkSize
        XCTAssertEqual(try reader.chunk(1), pattern(size).subdata(in: chunk..<(2 * chunk)))
        XCTAssertEqual(try reader.read((chunk + 10)..<(2 * chunk + 20)), pattern(size).subdata(in: (chunk + 10)..<(2 * chunk + 20)))
        XCTAssertEqual(try reader.read((size - 5)..<(size + 100)), pattern(size).suffix(5))
        XCTAssertEqual(failure { try reader.read(0..<10) }, .corrupt)
        XCTAssertEqual(failure { try reader.readAll() }, .corrupt)
    }

    func testAnEmptyBodyHasNoFileAndAKeptPrefixVerifies() throws {
        let spool = try fixture.spool()
        XCTAssertEqual(try spool.write("empty.response", contents: Data()), 0)
        XCTAssertFalse(fixture.exists("empty.response", in: spool))
        XCTAssertThrowsError(try spool.open("empty.response"))
        // A prefix kept under the cap is sealed where it stopped: it verifies, and its record says incomplete.
        let kept = BodyFormat.plaintextLimit(3 * BodyFormat.sealedChunk)
        try spool.write("capped.response", contents: pattern(kept))
        let record = StoredRecord(flowID: "capped", side: .response, bytes: kept, complete: false, reason: .bodyLimit)
        XCTAssertTrue(record.isValid)
        XCTAssertEqual(try spool.open(record.name).readAll().count, record.bytes)
        XCTAssertTrue(record.body.label().hasPrefix("First \(StoredBody.size(kept)) kept"))
    }

    func testTheEnginesWriterProducesFilesTheAppReads() throws {
        let engine = CaptureRuntime.embeddedEngine()
        guard let addon = Bundle(for: BodySpool.self).url(forResource: "mitten_events", withExtension: "py"),
              FileManager.default.isExecutableFile(atPath: engine.path) else {
            return XCTFail("The bundled engine and addon are needed")
        }
        let spool = try fixture.spool()
        let sizes = [1, 65_535, 65_536, 65_537, 131_072, 200_000]
        let output = base.appendingPathComponent("records.json")
        let script = base.appendingPathComponent("writer.py")
        try """
        import json, os, runpy, threading, time
        module = runpy.run_path(\(String(reflecting: addon.path)))

        def main():
            try:
                # The key arrives on standard input, from BodySpool.handOffKey, as at launch.
                key = module["read_spool_key"]()
                limits = {"body": 64 << 20, "ceiling": 1 << 30, "floor": 0, "queue": 32 << 20}
                spool = module["Spool"](\(String(reflecting: spool.path)), limits, lambda: None, key)
                sizes = \(sizes)
                for index, size in enumerate(sizes + [100000]):
                    data = bytes((j * 7 + size) % 251 for j in range(size))
                    flow = ("00000000-0000-4000-8000-%012x" % index, "response")
                    for start in range(0, size, 50000):
                        spool.data(flow, data[start:start + 50000])
                    spool.finish(flow, "interrupted" if index == len(sizes) else None)
                records = []
                deadline = time.monotonic() + 20
                while len(records) < len(sizes) + 1 and time.monotonic() < deadline:
                    records += spool.take(64)
                    time.sleep(0.01)
                spool.close()
                with open(\(String(reflecting: output.path)), "w") as target:
                    json.dump(records, target)
            finally:
                os._exit(0)

        threading.Thread(target=main).start()
        """.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = engine
        process.arguments = ["-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                             "--set", "confdir=\(base.appendingPathComponent("conf").path)", "-s", script.path]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = expectation(description: "engine exited")
        process.terminationHandler = { _ in exited.fulfill() }
        try process.run()
        XCTAssertTrue(spool.handOffKey(to: input.fileHandleForWriting))
        wait(for: [exited], timeout: 60)
        let records = try JSONDecoder().decode([StoredRecord].self, from: Data(contentsOf: output))
        XCTAssertEqual(records.count, sizes.count + 1)
        for record in records {
            XCTAssertTrue(record.isValid, "\(record)")
            let index = Int(record.flowID.suffix(12), radix: 16)!
            let size = index < sizes.count ? sizes[index] : 100_000
            XCTAssertEqual(record.complete, index < sizes.count)
            let reader = try spool.open(record.name)
            XCTAssertEqual(reader.length, record.bytes)
            XCTAssertEqual(try reader.readAll(), pattern(size).prefix(record.bytes), record.name)
        }
    }

    func testTheKeyReachesTheEngineOnlyOnStandardInput() throws {
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        let spool = try fixture.spool(key: key)
        var environment = ["PATH": "/usr/bin"]
        CaptureSession.passSpool(spool, in: &environment)
        let forms = [bytes.map { String(format: "%02x", $0) }.joined(), bytes.map { String(format: "%02X", $0) }.joined(),
                     bytes.base64EncodedString(),
                     bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"),
                     String(decoding: bytes, as: UTF8.self), String(data: bytes, encoding: .isoLatin1) ?? ""]
        for (name, value) in environment {
            for form in forms { XCTAssertFalse((name + value).contains(form)) }
        }
        // Exactly the 32 bytes, then end of file.
        let pipe = Pipe()
        XCTAssertTrue(spool.handOffKey(to: pipe.fileHandleForWriting))
        XCTAssertEqual(try pipe.fileHandleForReading.readToEnd(), bytes)
        // A reader that has gone costs a failed write, not a SIGPIPE.
        let closed = Pipe()
        try closed.fileHandleForReading.close()
        XCTAssertFalse(spool.handOffKey(to: closed.fileHandleForWriting))
        // An ended presentation has no key to give, nor bodies to open or write.
        try spool.write("kept.response", contents: Data("x".utf8))
        spool.discardNow()
        let after = Pipe()
        XCTAssertFalse(spool.handOffKey(to: after.fileHandleForWriting))
        XCTAssertEqual(try after.fileHandleForReading.readToEnd() ?? Data(), Data())
        XCTAssertThrowsError(try spool.write("late.response", contents: Data("x".utf8)))
    }

    func testTheLockAndDirectoryStayFreshDuringALongPresentation() throws {
        let spool = try fixture.spool(lockRefresh: 0.05)
        let old = Date(timeIntervalSinceNow: -5 * 24 * 3600)
        let lock = spool.directory.appendingPathComponent(BodySpool.lockName)
        for url in [lock, spool.directory] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        func fresh(_ url: URL) -> Bool {
            let date = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            return (date ?? old).timeIntervalSinceNow > -60
        }
        spin("a fresh lock and directory", timeout: .seconds(5)) { fresh(lock) && fresh(spool.directory) }
        var info = stat()
        XCTAssertEqual(stat(lock.path, &info), 0)
        XCTAssertGreaterThan(Double(info.st_atimespec.tv_sec), Date().timeIntervalSince1970 - 60)
    }

    func testASpoolDiscardedByTheEngineLeavesNoStoredReferences() throws {
        let spool = try fixture.spool()
        let store = store(spool)
        store.apply([response("a"), stored([record("a")])], from: session)
        XCTAssertEqual(store.storedIDs, ["a"])
        store.apply([.event(FlowEvent(sessionID: session, type: .diagnostic, category: "spoolDiscarded"))], from: session)
        XCTAssertNil(store.flows["a"]?.response.stored)
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertEqual(store.storedIDs, [])
        XCTAssertEqual(store.completeBodies, .unavailable)
        XCTAssertEqual(store.diagnostics["spoolDiscarded"], 1)
    }

    func testNoStoredRecordIsBelievedAfterTheSpoolIsDiscarded() throws {
        // Review P2.3: a record arriving after the diagnostic, even in the same batch, restores nothing.
        let spool = try fixture.spool()
        let store = store(spool)
        let notKept = StoredRecord(flowID: "b", side: .response, bytes: 0, complete: false, reason: .diskLow)
        store.apply([response("a"), response("b"), stored([notKept])], from: session)
        store.apply([.event(FlowEvent(sessionID: session, type: .diagnostic, category: "spoolDiscarded")),
                     stored([record("a")])], from: session)
        XCTAssertNil(store.flows["a"]?.response.stored)
        XCTAssertNil(store.flows["b"]?.response.stored)
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertEqual(store.malformed, 0)
        let preview = try XCTUnwrap(store.flows["a"]?.response.body)
        XCTAssertEqual(store.completeBodies.note(for: store.flows["a"]?.response.stored, body: preview),
                       "Complete bodies are unavailable for this capture")
    }

    func testTheAppNeverWritesABodyItsReaderWouldRefuse() throws {
        let spool = try fixture.spool()
        let cap = BodySpoolPolicy.current.bodyLimit
        XCTAssertThrowsError(try spool.write("big.response", contents: Data(count: BodyFormat.plaintextLimit(cap) + 1)))
        XCTAssertFalse(fixture.exists("big.response", in: spool))
    }
}
