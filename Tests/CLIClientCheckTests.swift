import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLIClientCheckTests: XCTestCase {
    private let origin = ClientSetup.Origin("https://api.example.test:8443")!
    private let runID = "881EC78F-F3E8-453B-9537-67F0CFB2CD69"
    private var begin: CLIRequest {
        CLIRequest(action: "clientSetupObserve", runID: runID, setupOrigin: origin.url, setupRuntime: "node")
    }
    private var check: CLIRequest { CLIRequest(action: "clientCheck", runID: runID) }

    private func issue(_ capture: CaptureSession, enabled: Bool = true) throws -> CLIInspector {
        if capture.run == nil {
            let session = capture.startForTesting(.proxyListener(port: 9191), socket: try EventSocket())
            capture.run?.certificate = CaptureCertificate(der: Data([1, 2, 3]), publicURL: URL(fileURLWithPath: "/PRIVATE"))
            capture.run?.policy?.development = true
            capture.run?.policy?.httpsDomains = [origin.host]
            capture.developmentCATrusted = true
            capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9191)])
        }
        try CLIInspector.startClientSetup(capture: capture, origin: origin, runtime: .node, allowsClientChecks: enabled)
        return try XCTUnwrap(capture.cliAccess)
    }

    private func event(_ type: FlowEvent.Kind, session: String, id: String, marker: String?) -> FlowEvent {
        FlowEvent(sessionID: session, type: type, flowID: id, method: "POST", url: origin.url + "/PRIVATE?secret=1",
                  status: type == .response ? 422 : nil, source: "proxyListener", clientRunMarker: marker,
                  destination: "api.example.test:8443")
    }

    func testOptInRealCLIReadsOnlyLatestMarkedExchangeAndDeniesOrdinaryAccess() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let plain = try issue(capture, enabled: false)
        let arguments = ["client", "check", "--run", runID, "--json"]
        let denied = try await cliInvocation(grant: plain.grantPath)(arguments)
        XCTAssertEqual(denied.exit, 5)
        XCTAssertTrue(denied.stdout.isEmpty)
        XCTAssertEqual(plain.replySetup(begin).error, "denied")
        plain.revoke()

        let access = try issue(capture)
        let session = try XCTUnwrap(capture.run?.id)
        let invoke = try cliInvocation(grant: access.grantPath)
        let token = try CLITransport.readGrant(access.grantPath)
        let observe = begin
        let registration = try await Task.detached { try CLITransport.callSetup(observe, grant: token) }.value
        let marker = try XCTUnwrap(registration.clientMarker)
        XCTAssertNotEqual(marker, runID)
        XCTAssertEqual(access.replySetup(begin).error, "denied")
        XCTAssertEqual(access.reply(.init(action: "list")).error, "denied")
        XCTAssertEqual(access.reply(.init(action: "captureStop")).error, "denied")
        XCTAssertEqual(access.replySetup(.init(action: "clientCheck", runID: UUID().uuidString)).error, "denied")
        var wrong = begin
        wrong.runID = UUID().uuidString
        wrong.setupOrigin = "https://api.example.test"
        XCTAssertEqual(access.replySetup(wrong).error, "denied")
        wrong.setupOrigin = origin.url
        wrong.setupRuntime = "curl"
        XCTAssertEqual(access.replySetup(wrong).error, "denied")

        capture.receiveForTesting([event(.request, session: session, id: "other", marker: nil),
                                   event(.response, session: session, id: "other", marker: nil)])
        XCTAssertEqual(access.replySetup(check).clientCheck?.state, "unobserved")
        capture.receiveForTesting([event(.request, session: session, id: "PRIVATE-ROW", marker: marker)])
        XCTAssertEqual(access.replySetup(check).clientCheck?.state, "pending")
        let body = FlowEvent(sessionID: session, type: .request, flowID: "PRIVATE-ROW",
                             request: .init(body: .init(kind: .text, text: "PRIVATE-BODY")))
        capture.receiveForTesting([body, event(.response, session: session, id: "PRIVATE-ROW", marker: marker)])
        let result = try await invoke(arguments)
        XCTAssertEqual(result.exit, 0)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let evidence = try XCTUnwrap(record["clientCheck"] as? [String: Any])
        XCTAssertEqual(evidence["id"] as? String, runID)
        XCTAssertEqual(evidence["state"] as? String, "decoded")
        XCTAssertEqual(evidence["status"] as? Int, 422)
        XCTAssertEqual(evidence["origin"] as? String, origin.url)
        XCTAssertEqual(evidence["runtime"] as? String, "node")
        for value in ["PRIVATE", marker, "port", "SHA256", "clientSetup", "secret"] {
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains(value))
        }
        XCTAssertEqual(access.recordedRowCountForTesting, 0)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(capture.store.flows["PRIVATE-ROW"]),
                              as: UTF8.self).contains(marker))
        capture.receiveForTesting([event(.request, session: session, id: "second", marker: marker)])
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "ambiguous"))

        var second = begin
        second.runID = UUID().uuidString
        let next = try XCTUnwrap(access.replySetup(second).clientMarker)
        XCTAssertNotEqual(next, marker)
        XCTAssertEqual(access.replySetup(check).error, "denied")
        XCTAssertEqual(access.replySetup(begin).error, "denied")
        capture.receiveForTesting([event(.response, session: session, id: "second", marker: marker)])
        var current = check
        current.runID = second.runID
        XCTAssertEqual(access.replySetup(current).clientCheck?.state, "unobserved")
        access.revoke()
        XCTAssertEqual(access.replySetup(current).error, "staleSession")
        XCTAssertEqual(capture.phase, .live)
    }

    func testEarlyResponseWaitsForStreamingEvidenceAndLossSuppressesStatus() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let access = try issue(capture)
        let session = try XCTUnwrap(capture.run?.id)
        let marker = try XCTUnwrap(access.replySetup(begin).clientMarker)
        var response = event(.response, session: session, id: "one", marker: marker)
        response.status = 201
        response.mappedOrigin = "https://PRIVATE.test"
        capture.receiveForTesting([event(.request, session: session, id: "one", marker: marker), response])
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "pending"))
        capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "one",
                                         request: .init(body: .init(kind: .unavailable)), requestStreamed: true)])
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "decoded", status: 201,
                                                                   mocked: false, mapped: true, streamed: true))
        access.noteInputLoss()
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "incomplete"))
        capture.receiveForTesting([response])
        XCTAssertEqual(access.replySetup(check).clientCheck?.state, "incomplete")
    }

    func testBufferedCompletionAfterEarlyMockResponseAndChangedTerminalMarker() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let access = try issue(capture)
        let session = try XCTUnwrap(capture.run?.id)
        let marker = try XCTUnwrap(access.replySetup(begin).clientMarker)
        var response = event(.response, session: session, id: "mock", marker: marker)
        response.mocked = true
        capture.receiveForTesting([event(.request, session: session, id: "mock", marker: marker), response])
        XCTAssertEqual(access.replySetup(check).clientCheck?.state, "pending")
        capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "mock",
                                         request: .init(body: .init(kind: .empty)))])
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "decoded", status: 422,
                                                                   mocked: true, mapped: false, streamed: false))
        response.clientRunMarker = UUID().uuidString
        capture.receiveForTesting([response])
        XCTAssertEqual(access.replySetup(check).clientCheck, .init(id: runID, state: "incomplete"))
    }

    func testIncompleteOpaqueAndFailedObservationsNeverReportAnHTTPResult() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let access = try issue(capture)
        let session = try XCTUnwrap(capture.run?.id)
        for scenario in ["wrongPort", "wrongOrigin", "wrongSource", "missingHead", "eviction", "failed", "opaque"] {
            var start = begin
            start.runID = UUID().uuidString
            var query = check
            query.runID = start.runID
            let marker = try XCTUnwrap(access.replySetup(start).clientMarker)
            var request = event(.request, session: session, id: scenario, marker: marker)
            switch scenario {
            case "wrongPort": request.destination = "api.example.test:443"
            case "wrongOrigin": request.url = "https://other.test:8443/path"
            case "wrongSource": request.source = nil
            case "missingHead": request = event(.response, session: session, id: scenario, marker: marker)
            case "opaque":
                request = FlowEvent(sessionID: session, type: .tunnel, flowID: scenario, source: "proxyListener",
                                    clientRunMarker: marker, destination: "api.example.test:8443",
                                    state: "open", protocol: "tls", key: origin.host, port: 8443)
            default: break
            }
            capture.receiveForTesting([request])
            if scenario == "eviction" { access.remove(scenario) }
            if scenario == "failed" {
                capture.receiveForTesting([event(.error, session: session, id: scenario, marker: marker)])
            }
            let state = ["opaque", "failed"].contains(scenario) ? scenario : "incomplete"
            XCTAssertEqual(access.replySetup(query).clientCheck, .init(id: try XCTUnwrap(start.runID), state: state))
        }
    }

    func testCheckExampleAndStrictArgumentParsing() throws {
        let args = ["client", "check", "--run", runID]
        for invalid in [Array(args.prefix(2)), args + ["--observe"], args + ["--setup"], args + ["--flow", "alias"],
                        args + ["--", "node", "test.js"], ["client", "check", "--run", "bad"], ["status", "--observe"]] {
            let exit = CLIClient.run(invalid, grantFromEnvironment: "/private", readGrant: { _ in
                XCTFail("Invalid command read grant")
                return ""
            }, write: { _ in XCTFail("Unexpected output") }, diagnose: { _ in })
            XCTAssertEqual(exit, 2)
        }
        let scope = CLIStatus(host: origin.host, state: "live", session: "D4CF531B-9557-46E6-9803-FB06528F10E6",
                              mode: "proxyListener", field: nil, expiresIn: 225, tlsFailure: nil, hostInspectionActive: true)
        let setup = CLISetupReceipt(origin: origin.url, runtime: "node", port: 9191, requiresPassword: true,
                                     publicCASHA256: String(repeating: "A", count: 64))
        let value = CLIClientCheck(id: runID, state: "decoded", status: 422, mocked: false, mapped: false, streamed: false)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/client-check.json")
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: example)) as? NSDictionary
        var output = Data()
        let exit = CLIClient.run(args, grantFromEnvironment: "/private", readGrant: { _ in "grant" },
                                 call: { _, _, _ in XCTFail("Ordinary request"); return CLIReply() },
                                 callSetup: { request, _ in
            XCTAssertEqual(request.action, "clientCheck")
            XCTAssertEqual(request.runID, self.runID)
            return CLISetupReply(scope: scope, clientSetup: setup, clientCheck: value)
        }, write: { output.append($0) }, diagnose: { XCTFail($0) })
        XCTAssertEqual(exit, 0)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: output) as? NSDictionary, expected)
    }
}
