import Foundation
import XCTest
@testable import Mitten

@MainActor
final class HARSessionTests: HARExportTestCase {
    func testFailedExportAndStalePanelLeaveCaptureIntact() async throws {
        let capture = CaptureSession()
        PreviewFixture.seed(capture.store)
        let snapshot = capture.store.snapshot()
        let export = HARExport(flows: HARScope.selection.snapshot(in: capture.store))
        let directory = try makeTemporaryDirectory()
        do {
            try await capture.exportHAR(export, to: directory, inWindow: capture.windowGeneration,
                                        inPresentation: capture.store.presentationID)
            XCTFail("Replaced a directory")
        } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertEqual(capture.store.snapshot().flows, snapshot.flows)
        XCTAssertEqual(capture.store.selectedID, snapshot.selectedID)
        XCTAssertFalse(capture.fileBusy)
        let url = directory.appendingPathComponent("stale.har")
        do {
            try await capture.exportHAR(export, to: url, inWindow: UUID(), inPresentation: capture.store.presentationID)
            XCTFail("Wrote a stale panel's export")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    private func capturedBody(_ id: String, bytes: Data, mime: String, encoding: String? = nil,
                              in capture: CaptureSession, spool: BodySpool, session: String) throws {
        try spool.write("\(id).response", contents: bytes)
        var response = complete(bytes, type: mime, encoding: encoding)
        response.stored = nil
        let record = StoredRecord(flowID: id, side: .response, bytes: bytes.count,
                                  diskBytes: BodyFormat.diskSize(bytes.count), complete: true,
                                  encoding: encoding, contentType: mime)
        capture.store.apply([
            .event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET",
                             url: "https://parcel.test/\(id)", started: 1)),
            .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200, response: response)),
            .event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))
        ], from: session)
    }

    func testSessionHARPreservesPanelSelectionAcrossEvictionAndTeardown() async throws {
        let folder = try makeTemporaryDirectory()
        let spool = try BodySpool(root: folder.appendingPathComponent("private/spool", isDirectory: true),
                                  id: UUID().uuidString)
        defer { spool.discardNow() }
        let capture = CaptureSession(store: FlowStore(rowLimit: 2))
        let session = UUID().uuidString
        capture.store.begin(session, bodies: spool)
        let padding = String(repeating: "x", count: 5 * BodyDecoder.step)
        let decoded = Data(("{\"padding\":\"" + padding + "\",\"token\":\"DUMMY_LIVE\"}").utf8)
        let wire = try (decoded as NSData).compressed(using: .zlib) as Data
        try capturedBody("original", bytes: wire, mime: "application/json", encoding: "deflate",
                         in: capture, spool: spool, session: session)
        try capturedBody("other", bytes: Data("{}".utf8), mime: "application/json",
                         in: capture, spool: spool, session: session)
        let generation = capture.windowGeneration
        let presentation = capture.store.presentationID
        capture.store.selectedID = "original"
        let archive = HARExport(flows: HARScope.selection.snapshot(in: capture.store))
        XCTAssertEqual(archive.flows.map(\.id), ["original"])
        capture.store.selectedID = "other"

        let started = expectation(description: "Export owns snapshots before reading")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let url = folder.appendingPathComponent("session.har")
        let writing = Task {
            try await capture.exportHAR(archive, to: url, inWindow: generation, inPresentation: presentation) {
                started.fulfill()
                guard gate.wait(timeout: .now() + 10) == .success else { throw CaptureFileError.changed }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        capture.store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: "new", method: "GET",
                                             url: "https://parcel.test/new", started: 3))], from: session)
        XCTAssertNil(capture.store.flows["original"])
        capture.closeWindow()
        XCTAssertTrue(capture.fileBusy)
        let original = spool.directory.appendingPathComponent("original.response")
        await eventually("the original body's removal", timeout: .seconds(1)) { !FileManager.default.fileExists(atPath: original.path) }
        gate.signal()
        try await writing.value
        XCTAssertFalse(capture.fileBusy)
        let data = try Data(contentsOf: url)
        let exported = try entries(data)
        XCTAssertEqual(exported.count, 1)
        let entry = try XCTUnwrap(exported.first)
        XCTAssertEqual((entry["request"] as? Object)?["url"] as? String, "https://parcel.test/original")
        let (response, content) = try responseContent(entry)
        XCTAssertEqual(response["bodySize"] as? Int, wire.count)
        XCTAssertEqual(content["size"] as? Int, decoded.count)
        XCTAssertEqual(content["compression"] as? Int, decoded.count - wire.count)
        XCTAssertEqual(content["text"] as? String, "{\"padding\":\"" + padding + "\",\"token\":\"[REDACTED]\"}")
    }

    func testSessionHARRejectsChangedPresentationAndCancelsDetachedWriter() async throws {
        let folder = try makeTemporaryDirectory()
        let spool = try BodySpool(root: folder.appendingPathComponent("private/spool", isDirectory: true),
                                  id: UUID().uuidString)
        defer { spool.discardNow() }
        let capture = CaptureSession()
        let window = capture.windowGeneration
        let old = UUID().uuidString
        let current = UUID().uuidString
        capture.store.begin(old)
        let stale = capture.store.presentationID
        capture.store.begin(current, bodies: spool)
        try capturedBody("binary", bytes: Data(repeating: 4, count: 2 << 20), mime: "application/octet-stream",
                         in: capture, spool: spool, session: current)
        let archive = HARExport(flows: HARScope.filtered.snapshot(in: capture.store), redacted: false)
        XCTAssertEqual(archive.flows.count, 1)
        let url = folder.appendingPathComponent("cancelled.har")
        let previous = Data("existing HAR".utf8)
        try previous.write(to: url)
        let spoolRoot = spool.directory.deletingLastPathComponent()
        let originalFiles = Set(try FileManager.default.contentsOfDirectory(atPath: spoolRoot.path))
        do {
            try await capture.exportHAR(archive, to: url, inWindow: window, inPresentation: stale)
            XCTFail("Replaced the file after a presentation change")
        } catch CaptureFileError.changed { }
        XCTAssertEqual(try Data(contentsOf: url), previous)

        let started = expectation(description: "Export reached the detached writer")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let presentation = capture.store.presentationID
        let writing = Task {
            try await capture.exportHAR(archive, to: url, inWindow: window, inPresentation: presentation) {
                started.fulfill()
                guard gate.wait(timeout: .now() + 10) == .success else { throw CaptureFileError.changed }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(capture.fileBusy)
        let retainedFiles = Set(try FileManager.default.contentsOfDirectory(atPath: spoolRoot.path))
        XCTAssertEqual(retainedFiles.subtracting(originalFiles).count, 1)
        writing.cancel()
        gate.signal()
        do {
            try await writing.value
            XCTFail("Cancelled export committed")
        } catch is CancellationError { }
        XCTAssertFalse(capture.fileBusy)
        XCTAssertEqual(try Data(contentsOf: url), previous)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["private", "cancelled.har"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: spoolRoot.path)), originalFiles)
        XCTAssertEqual(try spool.open("binary.response").length, 2 << 20)
    }
}
