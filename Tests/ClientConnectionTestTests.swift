import Foundation
import XCTest
import os
@testable import Mitten

@MainActor
final class ClientConnectionTestTests: XCTestCase {
    private let origin = ClientSetup.Origin("https://localhost:18443")!
    private let certificate = CaptureCertificate(der: Data([4, 5, 6]), publicURL: URL(fileURLWithPath: "/unused"))

    private func listener(approved: Bool = true) throws -> CaptureSession {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let id = capture.startForTesting(.proxyListener(port: 19234), socket: try EventSocket())
        capture.run?.certificate = certificate
        capture.run?.policy?.development = true
        capture.run?.policy?.httpsDomains = approved ? [origin.host] : []
        capture.developmentCATrusted = approved
        capture.receiveForTesting([.init(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 19234)])
        return capture
    }

    func testScopeRequiresConfirmedLiveListenerAndMatchingInspectionState() throws {
        let capture = try listener()
        defer { capture.stop() }
        func scope() -> ClientConnectionTest.Scope? { ClientConnectionTest.scope(in: capture, origin: origin) }
        let original = try XCTUnwrap(scope())
        XCTAssertEqual(original.port, 19234)
        XCTAssertTrue(original.inspected)
        XCTAssertNil(ClientConnectionTest.scope(in: capture, origin: try XCTUnwrap(ClientSetup.Origin("https://127.0.0.1"))))
        capture.currentPolicy?.paused = true
        XCTAssertNil(scope())
        capture.currentPolicy?.paused = false
        capture.listenerCommandInFlight = true
        XCTAssertNil(scope())
        capture.listenerCommandInFlight = false
        capture.listenerState = .starting
        XCTAssertNil(scope())
        capture.listenerState = .live
        capture.inspectionChangePending = true
        XCTAssertNil(scope())
        capture.inspectionChangePending = false
        capture.developmentCATrusted = false
        XCTAssertNil(scope())
        capture.currentPolicy?.httpsDomains = []
        XCTAssertFalse(try XCTUnwrap(scope()).inspected)
        capture.stop()
        XCTAssertNil(scope())
    }

    func testNoSendWithoutCurrentReviewAndPresentation() throws {
        let capture = try listener()
        defer { capture.stop() }
        let test = ClientConnectionTest { _, _, _, _, _, _ in
            XCTFail("Unapproved launch")
            return .init(connection: "failed", exitCode: nil)
        }
        let original = try XCTUnwrap(ClientConnectionTest.scope(in: capture, origin: origin))
        test.send(in: capture, scope: original)
        XCTAssertFalse(test.running)
        test.review(original)
        test.send(in: capture, scope: original, whilePresented: { false })
        XCTAssertFalse(test.reviewing || test.running)
        test.review(original)
        let prior = capture.listener
        capture.listener = nil
        capture.listener = prior
        XCTAssertNotEqual(original, ClientConnectionTest.scope(in: capture, origin: origin))
        test.send(in: capture, scope: original)
        XCTAssertFalse(test.reviewing || test.running)
        XCTAssertNil(capture.store.connectionTest)
        XCTAssertNil(test.result)
    }

    func testDelayedExchangeKeepsExistingCLIGrantSeparateAndMarksRuleEffects() async throws {
        let capture = try listener()
        defer { capture.stop() }
        try CLIInspector.startClientSetup(capture: capture, origin: origin, runtime: .curl)
        let grant = try XCTUnwrap(capture.cliAccess)
        let session = try XCTUnwrap(capture.run?.id)
        let pem = certificate.pem
        let test = ClientConnectionTest { origin, listener, certificate, probe, marker, authorized in
            XCTAssertEqual(origin.url, "https://localhost:18443")
            XCTAssertNotEqual(probe, marker)
            XCTAssertEqual(listener.port, 19234)
            XCTAssertEqual(certificate, pem)
            XCTAssertTrue(authorized())
            return .init(connection: "connected", exitCode: 0)
        }
        for status in [422, 201] {
            let scope = try XCTUnwrap(ClientConnectionTest.scope(in: capture, origin: origin))
            test.review(scope)
            XCTAssertFalse(test.running)
            XCTAssertTrue(test.reviewing)
            test.send(in: capture, scope: scope)
            let marker = try XCTUnwrap(test.observation?.marker)
            let probe = try XCTUnwrap(test.activeProbeID)
            test.send(in: capture, scope: scope)
            XCTAssertEqual(test.activeProbeID, probe)
            func exchange(_ tag: String) -> [FlowEvent] {
                let id = UUID().uuidString
                return [
                    .init(sessionID: session, type: .request, flowID: id, method: "GET", url: origin.url + "/",
                          source: "proxyListener", clientRunMarker: tag, destination: "localhost:18443"),
                    .init(sessionID: session, type: .request, flowID: id, request: .init(body: .init(kind: .empty))),
                    .init(sessionID: session, type: .response, flowID: id, method: "GET", url: origin.url + "/",
                          status: status, mappedOrigin: status == 201 ? "https://private.test" : nil,
                          mocked: status == 422, source: "proxyListener", clientRunMarker: tag, destination: "localhost:18443")
                ]
            }
            capture.receiveForTesting(exchange(UUID().uuidString))
            try await Task.sleep(for: .milliseconds(75))
            XCTAssertTrue(test.running)
            capture.receiveForTesting(exchange(marker))
            await eventually { test.result != nil }
            let result = try XCTUnwrap(test.result)
            XCTAssertEqual(result.probeID, probe)
            XCTAssertTrue(result.decoded)
            XCTAssertTrue(result.title.contains(String(status)))
            XCTAssertTrue(result.detail.contains(status == 422 ? "mock" : "Map Remote"))
            XCTAssertFalse(result.detail.contains("private"))
            XCTAssertNil(capture.store.connectionTest)
            XCTAssertTrue(capture.cliAccess === grant)
            XCTAssertEqual(grant.recordedRowCountForTesting, 0)
        }
    }

    func testCancellationDismissalReplacementAndStopPreventLatePublication() async throws {
        let capture = try listener(approved: false)
        defer { capture.stop() }
        var presented = true
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let test = ClientConnectionTest { _, _, pem, _, _, authorized in
            XCTAssertNil(pem)
            calls.withLock { $0 += 1 }
            while !Task.isCancelled && authorized() { try? await Task.sleep(for: .milliseconds(10)) }
            return .init(connection: "failed", exitCode: 7)
        }
        for (index, action) in ["cancel", "dismiss", "replace", "stop"].enumerated() {
            presented = true
            let scope = try XCTUnwrap(ClientConnectionTest.scope(in: capture, origin: origin))
            test.review(scope)
            test.send(in: capture, scope: scope, whilePresented: { presented })
            await eventually { calls.withLock { $0 } == index + 1 }
            let probe = try XCTUnwrap(test.activeProbeID)
            switch action {
            case "cancel": test.cancelSend()
            case "dismiss": presented = false
            case "replace": capture.listener = .init(port: scope.port, access: .passwordFree)
            default: capture.stop()
            }
            await eventually { !test.running }
            XCTAssertNil(capture.store.connectionTest)
            if action == "cancel" {
                XCTAssertEqual(test.result?.probeID, probe)
                XCTAssertTrue(test.result?.title.contains("cancelled") == true)
            } else { XCTAssertNil(test.result) }
        }
    }

    func testResultsDistinguishProxyTLSAndEvidenceFailures() {
        for (connection, exit, state, expected) in [
            ("unobserved", 7, "unobserved", "No connection"), ("proxyAuthentication", 56, "unobserved", "407"),
            ("connected", 0, "opaque", "TLS tunnel only"), ("connected", 60, "opaque", "certificate"),
            ("connected", 0, "unobserved", "No exchange"), ("connected", 0, "ambiguous", "Multiple exchanges"),
            ("connected", 0, "incomplete", "Incomplete"), ("connected", 28, "pending", "timed out"),
            ("connected", 0, "failed", "Exchange failed"), ("connected", 63, "unobserved", "limit")
        ] {
            let result = ClientConnectionTest.Result(probeID: UUID(), transport: .init(connection: connection, exitCode: exit),
                                                     evidence: .init(id: UUID().uuidString, state: state))
            XCTAssertFalse(result.decoded)
            XCTAssertTrue(result.title.contains(expected), result.title)
            XCTAssertFalse(result.detail.isEmpty)
        }
    }
}
