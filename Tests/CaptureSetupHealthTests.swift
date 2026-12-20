import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureSetupHealthTests: XCTestCase {
    func testEngineCheckOnlyClaimsLocalAvailability() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = root.appending(path: "mitmdump")
        XCTAssertEqual(CaptureSetupHealth.engine(executable: engine, bundled: engine).ready, false)
        XCTAssertTrue(CaptureSetupHealth.engine(executable: engine, bundled: engine).needsInstallationHelp)
        let missingReplacement = root.appending(path: "replacement/mitmdump")
        let replacementStatus = CaptureSetupHealth.engine(executable: missingReplacement, bundled: engine)
        XCTAssertEqual(replacementStatus.ready, false)
        XCTAssertFalse(replacementStatus.needsInstallationHelp)
        XCTAssertFalse(CaptureSetupHealth.engine(executable: nil, bundled: engine).needsInstallationHelp)
        try Data().write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
        let status = CaptureSetupHealth.engine(executable: engine, bundled: engine)
        XCTAssertEqual(status.ready, true)
        XCTAssertTrue(status.detail.contains("validation runs when capture starts"))
        XCTAssertEqual(CaptureSetupHealth.engine(executable: nil, bundled: engine).ready, false)
    }

    func testCertificateDirectoryReadDistinguishesMissingFromUnsafe() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(try CaptureRuntime.existingConfdir(in: root))
        let support = root.appending(path: "Mitten")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertNil(try CaptureRuntime.existingConfdir(in: root))
        let directory = support.appending(path: "Capture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(try CaptureRuntime.existingConfdir(in: root)?.lastPathComponent, "Capture")
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: root.appending(path: "missing"))
        XCTAssertThrowsError(try CaptureRuntime.existingConfdir(in: root))
    }

    func testRoutingDistinguishesIdleLiveAndProxyFailure() {
        let idle = CaptureSetupHealth.routing(phase: .idle, mode: .allApps, startup: nil, issue: nil)
        XCTAssertNil(idle.ready)
        XCTAssertTrue(idle.detail.contains("Start All Apps"))
        let waiting = CaptureSetupHealth.routing(phase: .starting, mode: .allApps,
                                                 startup: .proxyPending, issue: nil)
        XCTAssertNil(waiting.ready)
        XCTAssertTrue(waiting.detail.contains("proxy approval"))
        let live = CaptureSetupHealth.routing(phase: .live, mode: .allApps, startup: nil, issue: nil)
        XCTAssertEqual(live.ready, true)
        let failure = CaptureIssue(message: "Failure", action: .retry, setupFailure: .proxyConfiguration)
        let failed = CaptureSetupHealth.routing(phase: .idle, mode: .allApps, startup: nil, issue: failure)
        XCTAssertEqual(failed.ready, false)
        XCTAssertTrue(failed.detail.contains("Network Extension settings"))
        let listener = CaptureSetupHealth.routing(phase: .live, mode: .proxyListener,
                                                  startup: nil, issue: nil)
        XCTAssertNil(listener.ready)
        XCTAssertTrue(listener.detail.contains("each client"))
    }

    func testListenerNeverClaimsReadyBeforeConfirmedPort() {
        XCTAssertNil(CaptureSetupHealth.listener(phase: .idle, state: .off, port: nil, issue: nil).ready)
        XCTAssertNil(CaptureSetupHealth.listener(phase: .starting, state: .starting, port: nil, issue: nil).ready)
        XCTAssertNil(CaptureSetupHealth.listener(phase: .live, state: .live, port: nil, issue: nil).ready)
        let active = CaptureSetupHealth.listener(phase: .live, state: .live, port: 9191, issue: nil)
        XCTAssertEqual(active.ready, true)
        XCTAssertTrue(active.detail.contains("127.0.0.1:9191"))
        let open = CaptureSetupHealth.listener(phase: .live, state: .live, port: 9191, issue: nil, passwordFree: true)
        XCTAssertTrue(open.detail.contains("without a password"))
        let issue = CaptureSession.listenerProblem("addressInUse")
        let failed = CaptureSetupHealth.listener(phase: .idle, state: .off, port: nil,
                                                  issue: nil, captureIssue: issue)
        XCTAssertEqual(failed.ready, false)
        XCTAssertTrue(failed.detail.contains("Choose another port"))
        let stopFailed = CaptureSetupHealth.listener(phase: .live, state: .live, port: 9191,
                                                     issue: "The proxy listener is still active. Stop capture to close it.")
        XCTAssertEqual(stopFailed.ready, false)
        XCTAssertTrue(stopFailed.detail.contains("127.0.0.1:9191"))
        XCTAssertTrue(stopFailed.detail.contains("Stop capture"))
    }

    func testBadgeIgnoresExtensionForStandaloneListenerAndSurfacesEngineFailure() {
        let ok = CaptureSetupHealth.Status(detail: "ready", ready: true)
        let neutral = CaptureSetupHealth.Status(detail: "off", ready: nil)
        let badge = CaptureSetupHealth.badge(mode: .proxyListener, engine: ok, extensionReady: false,
                                             certificate: true, routing: neutral, listener: ok)
        XCTAssertFalse(badge.attention)
        XCTAssertTrue(badge.ready)
        let native = CaptureSetupHealth.badge(mode: .allApps, engine: ok, extensionReady: false,
                                              certificate: true, routing: neutral, listener: neutral)
        XCTAssertTrue(native.attention)
        let failure = CaptureIssue.engineProblem(nil, bundled: "Engine missing.", replacement: "Replacement missing.")
        XCTAssertEqual(CaptureSetupHealth.engineFailure(failure)?.ready, false)
        XCTAssertFalse(CaptureSetupHealth.engineFailure(failure)?.needsInstallationHelp == true)
        let extensionTimeout = CaptureIssue(message: "The capture engine timed out waiting for the extension.", action: .retry)
        XCTAssertNil(CaptureSetupHealth.engineFailure(extensionTimeout))
        let replacement = CaptureIssue.engineProblem(URL(fileURLWithPath: "/tmp/replacement/mitmdump"),
            bundled: "Engine missing.", replacement: "Replacement missing.")
        XCTAssertTrue(CaptureSetupHealth.engineFailure(replacement)?.detail.contains("MITTEN_MITMDUMP") == true)
        XCTAssertFalse(CaptureSetupHealth.engineFailure(replacement)?.needsInstallationHelp == true)
    }

    func testListenerStopClearsStaleFailureBeforeNextRun() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let session = capture.startForTesting(socket: try EventSocket())
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready)])
        XCTAssertEqual(capture.phase, .live)
        capture.listenerState = .live
        capture.listener = .init(port: 9191, access: .passwordFree)
        capture.listenerIssue = "The proxy listener is still active. Stop capture to close it."
        capture.stop()
        XCTAssertNil(capture.listenerIssue)
        XCTAssertNil(capture.listenerPort)
        XCTAssertEqual(capture.listenerState, .off)
        _ = capture.startForTesting(socket: try EventSocket())
        XCTAssertNil(capture.listenerIssue)
        XCTAssertNil(CaptureSetupHealth.listener(phase: capture.phase, state: capture.listenerState,
            port: capture.listenerPort, issue: capture.listenerIssue).ready)
        capture.stop()
    }
}
