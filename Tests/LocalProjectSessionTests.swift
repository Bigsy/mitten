import AppKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class LocalProjectSessionTests: XCTestCase {
    private let fixture = URL(fileURLWithPath: "/tmp/Parcel.mitten")
    private let session = "control-session"

    func testLocalProjectPublishesPrivateConfigurationAndKeepsNativeOff() async throws {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let request = try LocalProjectRequest(name: " Alpha ", http: "31015", https: "", upstreamCA: nil)
        XCTAssertTrue(capture.startLocalProject(request))
        defer { capture.stop() }
        XCTAssertEqual(capture.phase, .starting)
        XCTAssertFalse(capture.canRequestCapture)
        XCTAssertFalse(capture.startLocalProject(request))
        XCTAssertNil(capture.localProjectDetails)
        await eventually("the project to start", timeout: .seconds(25)) { capture.phase != .starting }
        XCTAssertEqual(capture.phase, .live, capture.issue?.message ?? "")
        let details = try XCTUnwrap(capture.localProjectDetails)
        XCTAssertEqual(details.name, "Alpha")
        XCTAssertEqual(details.origins, ["http://127.0.0.1:31015"])
        XCTAssertNil(capture.currentPolicy)
        XCTAssertTrue(capture.captureOff)
        let fs = FileManager.default
        let metadata = try fs.attributesOfItem(atPath: details.file.path)
        XCTAssertEqual(metadata[.posixPermissions] as? Int, 0o600)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: details.file)) as? [String: Any])
        XCTAssertEqual(values["proxyPort"] as? UInt16, details.port)
        XCTAssertEqual((values["password"] as? String)?.count, 64)
        async let opening: Void = capture.stopLocalProjectForQuit()
        async let secondStop: Void = capture.stopLocalProjectForQuit()
        _ = await (opening, secondStop)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.localProjectDetails)
        XCTAssertFalse(fs.fileExists(atPath: details.file.deletingLastPathComponent().path))
        XCTAssertTrue(defaults.bool(forKey: CaptureSession.captureOffKey))
    }

    func testProjectInputsRejectMissingTLSCAAndNonCanonicalPorts() throws {
        XCTAssertThrowsError(try LocalProjectRequest(name: "Alpha", http: "", https: "8443", upstreamCA: nil))
        XCTAssertThrowsError(try LocalProjectRequest(name: "Alpha", http: "+8080", https: "", upstreamCA: nil))
        XCTAssertThrowsError(try LocalProjectRequest(name: "Alpha", http: "65536", https: "", upstreamCA: nil))
        XCTAssertThrowsError(try LocalProjectRequest(name: "", http: "8080", https: "", upstreamCA: nil))
    }

    func testComposeProjectPublishesOnlyItsNamedOriginAndContainerHostAlias() throws {
        let id = String(repeating: "a", count: 64)
        let request = try LocalProjectRequest(name: "Parcel / worker", http: "8080", https: "8443",
                                              upstreamCA: fixture, networkID: id, origin: "orders-v2")
        XCTAssertEqual(request.proxyHost, "host.docker.internal")
        XCTAssertEqual(request.origins, ["http://orders-v2:8080", "https://orders-v2:8443"])
        for host in ["ORDERS", "orders.", "127.0.0.1", "1000", "alice@orders", "orders:8080"] {
            XCTAssertThrowsError(try LocalProjectRequest(name: "Parcel", http: "8080", https: "", upstreamCA: nil,
                                                         networkID: id, origin: host), host)
        }
        XCTAssertThrowsError(try LocalProjectRequest(name: "Parcel", http: "8080", https: "", upstreamCA: nil,
                                                     networkID: String(id.prefix(12)), origin: "orders"))
    }

    func testOrbStackCleanupReconcilesLateCreateAndPreservesAmbiguity() {
        var observations: [String?] = [nil, "verified-id", nil]
        var removed: [String] = []
        XCTAssertTrue(OrbStackRelay.reconcileOwned(known: false, lookup: { observations.removeFirst() },
                                                  remove: { removed.append($0) }, pause: {}))
        XCTAssertEqual(removed, ["verified-id"])
        XCTAssertTrue(OrbStackRelay.reconcileOwned(known: true, lookup: { nil }, remove: { _ in XCTFail() }, pause: {}))
        XCTAssertFalse(OrbStackRelay.reconcileOwned(known: false, lookup: { nil }, remove: { _ in XCTFail() }, pause: {}))
    }

    func testOrbStackCreateRejectsDefiniteAnswersAndKeepsLostOnesAmbiguous() throws {
        let id = String(repeating: "a", count: 64)
        func created(_ status: Int32, _ output: String) throws -> String {
            try OrbStackRelay.createdID(status: status, output: Data(output.utf8))
        }
        XCTAssertEqual(try created(0, #"{"Id":"\#(id)"}"# + "\n201"), id)
        // The daemon answered without creating it, or curl never connected: the receipt can go.
        for (status, output, message) in [(Int32(0), "{\"message\":\"failed\"}\n500", "HTTP 500"), (0, "{}\n404", "refused"),
                                          (7, "\n000", "Could not connect")] {
            XCTAssertThrowsError(try created(status, output), output) {
                XCTAssertTrue(($0 as? OrbStackRelay.CreateRejected)?.issue.localizedDescription.contains(message) == true, output)
            }
        }
        // A timeout, a dropped answer or a 201 without an ID may still leave a container to find by name.
        for (status, output) in [(Int32(28), "\n000"), (52, ""), (0, "{}\n201"), (0, "{}\n000")] {
            XCTAssertThrowsError(try created(status, output), output) { XCTAssertFalse($0 is OrbStackRelay.CreateRejected, output) }
        }
    }

    func testOrbStackReceiptRecoversConfirmedIDAndKeepsAnInterruptedWriteAmbiguous() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let id = String(repeating: "a", count: 64)
        for complete in [true, false] {
            let owner = "mitten-orb-" + String(repeating: complete ? "1" : "2", count: 32)
            let file = directory.appending(path: owner)
            do {
                let lock = try XCTUnwrap(OrbStackReceiptLock(url: file, creating: true))
                try OrbStackRelay.Receipt(owner: owner, id: nil).storeOwner(in: lock)
                if complete {
                    try OrbStackRelay.Receipt.appendConfirmedID(id, to: lock)
                } else {
                    try lock.handle.write(contentsOf: Data("\n\(id.prefix(8))".utf8))
                }
                XCTAssertNil(OrbStackReceiptLock(url: file))
            }
            let recoveredLock = try XCTUnwrap(OrbStackReceiptLock(url: file))
            let recovered = try XCTUnwrap(OrbStackRelay.Receipt.load(from: recoveredLock))
            XCTAssertEqual(recovered.owner, owner)
            XCTAssertEqual(recovered.id, complete ? id : nil)
            XCTAssertEqual(OrbStackRelay.reconcileOwned(known: recovered.id != nil, lookup: { nil },
                                                        remove: { _ in XCTFail() }, pause: {}), complete)
        }
    }

    func testOrbStackRetriesSkipActiveReceiptsAndRotateUnconfirmedRecords() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let urls = (0..<7).map { directory.appending(path: "mitten-orb-" + String(repeating: String($0), count: 32)) }
        for (index, url) in urls.enumerated() {
            try LocalProjectFiles.writePrivate(Data(), to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: url.path)
        }
        let active = try XCTUnwrap(OrbStackReceiptLock(url: urls[0]))
        let preparing = try XCTUnwrap(OrbStackReceiptLock(url: urls[1]))
        XCTAssertNil(OrbStackReceiptLock(url: urls[0]))
        XCTAssertNil(OrbStackReceiptLock(url: urls[1]))
        var retried: [String] = []
        withExtendedLifetime((active, preparing)) {
            OrbStackRelay.retryAbandonedReceipts(in: directory) { lock in retried.append(lock.url.lastPathComponent); return true }
            XCTAssertEqual(retried, urls[2...5].map(\.lastPathComponent))
            retried.removeAll()
            OrbStackRelay.retryAbandonedReceipts(in: directory) { lock in retried.append(lock.url.lastPathComponent); return true }
            XCTAssertEqual(retried.first, urls[6].lastPathComponent)
            XCTAssertFalse(retried.contains(urls[0].lastPathComponent))
            XCTAssertFalse(retried.contains(urls[1].lastPathComponent))
        }
    }

    func testDeferredDocumentInvalidatesProjectSetupWithoutConsumingTheFile() {
        let capture = CaptureSession(savedRuleStore: nil)
        let launch = MittenLaunch()
        launch.windowAppeared(capture)
        let window = capture.windowGeneration
        XCTAssertTrue(launch.acceptsProjectSetup(in: window, capture: capture))
        launch.receive(fixture)
        XCTAssertFalse(launch.acceptsProjectSetup(in: window, capture: capture))
        XCTAssertEqual(launch.document?.url, fixture)
        XCTAssertEqual(launch.takeDocument()?.url, fixture)
        XCTAssertTrue(launch.acceptsProjectSetup(in: window, capture: capture))
        capture.closeWindow()
        XCTAssertFalse(launch.acceptsProjectSetup(in: window, capture: capture))
    }

    func testCanceledPreparationDiscardsFilesReturnedDuringQuitAndWindowClose() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let request = try LocalProjectRequest(name: "Alpha", http: "31015", https: "", upstreamCA: nil)
        let files = try LocalProjectFiles.prepare(request, engine: capture.executable, audit: false)
        let preparing = expectation(description: "Private files prepared before Stop")
        let allowReturn = DispatchSemaphore(value: 0)
        XCTAssertTrue(capture.startLocalProject(request) { _, _, _ in
            preparing.fulfill()
            _ = allowReturn.wait(timeout: .now() + 5)
            return files
        })
        await fulfillment(of: [preparing], timeout: 3)
        capture.closeWindow()
        XCTAssertEqual(capture.phase, .stopping)
        XCTAssertFalse(capture.canRequestCapture)
        let quitting = Task { await capture.stopLocalProjectForQuit() }
        await Task.yield()
        allowReturn.signal()
        await quitting.value
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.localProjectDetails)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
    }

    func testProjectAuditNeverClaimsSettlementAfterMissingBatch() {
        var written: [Data] = []
        var fail = false
        let audit = LocalProjectAudit(markerPrefix: "project-trace") { data in
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
            written.append(data)
        }
        XCTAssertTrue(audit.record([.invalid], end: nil, droppedPreviews: 0))
        fail = true
        XCTAssertFalse(audit.record([.event(FlowEvent(sessionID: "project", type: .ready))], end: nil, droppedPreviews: 0))
        fail = false
        XCTAssertFalse(audit.record([], end: nil, droppedPreviews: 0, settled: true))
        XCTAssertEqual(written.count, 1)
    }

    func testProjectReadinessRejectsTerminalStateAlreadyObservedBehindQueuedDelivery() async throws {
        try await rejectQueuedProjectReadiness(overflow: false)
        try await rejectQueuedProjectReadiness(overflow: true)
    }

    private func rejectQueuedProjectReadiness(overflow: Bool) async throws {
        let (capture, socket, engine, files, id) = try await projectRun()
        defer { capture.stop() }
        let previous = capture.store.presentationID
        let rows = capture.store.order
        engine.send(projectReady(id))
        spin("the socket's batch", timeout: .seconds(2)) { socket.hasPendingDeliveryForTesting }
        if overflow {
            engine.send(contentsOf: Array(repeating: request("overflow", session, started: 1),
                                          count: EventSocket.batchFrameLimit + 1))
        } else {
            engine.close()
        }
        spin("readiness to be refused", timeout: .seconds(2)) { !socket.claimProjectReadiness() }
        XCTAssertFalse(socket.claimProjectReadiness())
        await eventually { capture.phase == .idle }
        XCTAssertNil(capture.localProjectDetails)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.clientFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        XCTAssertEqual(capture.store.presentationID, previous)
        XCTAssertEqual(capture.store.order, rows)
    }

    private func projectRun() async throws -> (CaptureSession, EventSocket, FakeEngine, LocalProjectFiles, String) {
        let capture = CaptureSession(savedRuleStore: nil)
        PreviewFixture.seed(capture.store)
        let local = try LocalProjectRequest(name: "Alpha", http: "31015", https: "", upstreamCA: nil)
        let files = try LocalProjectFiles.prepare(local, engine: capture.executable, audit: false)
        let socket = try EventSocket()
        let id = capture.startForTesting(.localProject(local, files: files), socket: socket)
        let engine = try FakeEngine(path: socket.path)
        await eventually { socket.claimProjectReadiness() }
        return (capture, socket, engine, files, id)
    }

    private func projectReady(_ id: String) -> String {
        WireLine.ready(id, #","mode":"localProject","listenerPort":40222"#)
    }

    func testProjectReadinessFailureLeavesTheOldPresentationAndNoClientFile() async throws {
        for failure in ["eof", "overflow", "native-ready", "missing-port", "staging-conflict"] {
            let (capture, _, engine, files, id) = try await projectRun()
            let previous = capture.store.presentationID
            let rows = capture.store.order
            var ready = FlowEvent(sessionID: id, type: .ready)
            ready.mode = failure == "native-ready" ? nil : "localProject"
            ready.listenerPort = failure == "missing-port" ? nil : 40222
            if failure == "staging-conflict" {
                try Data().write(to: files.directory.appending(path: "client.pending"))
            }
            let end: EventSocket.End? = failure == "eof" ? .eof : failure == "overflow" ? .overflow : nil
            capture.receiveForTesting([ready], end: end)
            await eventually { capture.phase == .idle }
            XCTAssertNil(capture.localProjectDetails, failure)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.clientFile.path), failure)
            XCTAssertEqual(capture.store.presentationID, previous, failure)
            XCTAssertEqual(capture.store.order, rows, failure)
            withExtendedLifetime(engine) {}
        }
    }

    func testProjectReadyKeepsOnlyPostCommitTraffic() async throws {
        let (capture, _, engine, files, id) = try await projectRun()
        defer { capture.stop() }
        engine.send(request("early", id, started: 1), projectReady(id), request("admitted", id, started: 2))
        await eventually { capture.phase == .live && capture.store.retainedCount == 1 }
        XCTAssertNotNil(capture.localProjectDetails)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.clientFile.path))
        XCTAssertEqual(capture.store.order, ["admitted"])
        capture.stop()
        await eventually { capture.phase == .idle }
        XCTAssertEqual(capture.store.order, ["admitted"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
    }

    func testProjectStopBeforeReadinessDeliveryLeavesPreviousRows() async throws {
        let (capture, socket, engine, files, id) = try await projectRun()
        let previous = capture.store.presentationID
        let rows = capture.store.order
        engine.send(projectReady(id))
        spin("the socket's batch", timeout: .seconds(2)) { socket.hasPendingDeliveryForTesting }
        capture.stop()
        await eventually { capture.phase == .idle }
        XCTAssertNil(capture.localProjectDetails)
        XCTAssertEqual(capture.store.presentationID, previous)
        XCTAssertEqual(capture.store.order, rows)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
    }

    func testProjectStagedButUnpublishedConfigurationIsRemovedOnStopOrTransportLoss() async throws {
        for transportLoss in [false, true] {
            let (capture, socket, engine, files, id) = try await projectRun()
            let previous = capture.store.presentationID
            let rows = capture.store.order
            let staged = files.directory.appending(path: "client.pending")
            var stagedWithoutPublication = false
            capture.afterProjectClientStagingForTesting = { [weak capture] in
                stagedWithoutPublication = FileManager.default.fileExists(atPath: staged.path)
                    && !FileManager.default.fileExists(atPath: files.clientFile.path)
                if transportLoss {
                    engine.close()
                    self.spin("readiness to be refused", timeout: .seconds(2)) { !socket.claimProjectReadiness() }
                    XCTAssertFalse(socket.claimProjectReadiness())
                } else { capture?.stop() }
            }
            engine.send(projectReady(id))
            await eventually { capture.phase == .idle }
            XCTAssertTrue(stagedWithoutPublication)
            XCTAssertNil(capture.localProjectDetails)
            XCTAssertEqual(capture.store.presentationID, previous)
            XCTAssertEqual(capture.store.order, rows)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
            capture.afterProjectClientStagingForTesting = nil
        }
    }

    func testRepeatedSaturationCountsOnlyThePreviewActuallyEvicted() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        socket.start { _, _ in }
        let engine = try FakeEngine(path: socket.path)
        await eventually { socket.claimProjectReadiness() }
        engine.send(ready(session))
        spin("the socket's batch", timeout: .seconds(2)) { socket.hasPendingDeliveryForTesting }
        let preview = #"{"v":1,"type":"preview","sessionID":"\#(session)","flowID":"body","response":{"body":{"kind":"text","text":"one preview"}}}"#
        engine.send(contentsOf: [preview] + Array(repeating: request("required", session, started: 1),
                                                  count: EventSocket.batchFrameLimit + 1))
        spin("readiness to be refused", timeout: .seconds(2)) { !socket.claimProjectReadiness() }
        XCTAssertFalse(socket.claimProjectReadiness())
        XCTAssertEqual(socket.projectDroppedPreviews, 1)
        var settled = Data()
        let audit = LocalProjectAudit(markerPrefix: "project-trace") { settled.append($0) }
        XCTAssertTrue(audit.record([], end: nil, droppedPreviews: socket.projectDroppedPreviews, settled: true))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: settled) as? [String: Any])?["droppedPreviews"] as? Int, 1)
    }
}
