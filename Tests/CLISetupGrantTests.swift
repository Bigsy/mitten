import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLISetupGrantTests: XCTestCase {
    private let origin = ClientSetup.Origin("https://api.parcel.test:8443")!
    private var request: CLIRequest {
        CLIRequest(action: "clientSetupPlan", setupOrigin: origin.url, setupRuntime: "node")
    }

    private func listener(password: Bool = true, socket: EventSocket? = nil) throws -> CaptureSession {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let id = capture.startForTesting(.proxyListener(port: 19234), socket: try socket ?? EventSocket())
        let run = try XCTUnwrap(capture.run)
        if !password { run.listener = .init(port: 19234, access: .passwordFree) }
        run.certificate = CaptureCertificate(der: Data([1, 2, 3]), publicURL: URL(fileURLWithPath: "/PRIVATE-CA"))
        run.policy?.development = true
        run.policy?.httpsDomains = [origin.host]
        capture.developmentCATrusted = true
        if socket == nil {
            capture.receiveForTesting([FlowEvent(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 19234)])
        }
        return capture
    }

    private func issue(_ capture: CaptureSession, lifetime: Duration = .seconds(300)) throws -> CLIInspector {
        try CLIInspector.startClientSetup(capture: capture, origin: origin, runtime: .node, lifetime: lifetime)
        return try XCTUnwrap(capture.cliAccess)
    }

    private func assertRemoved(_ grant: CLIInspector, _ capture: CaptureSession,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(capture.cliAccess, file: file, line: line)
        let directory = URL(fileURLWithPath: grant.grantPath).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), file: file, line: line)
    }

    func testSetupIsSeparateAndNeverRecordsTraffic() throws {
        for password in [false, true] {
            let capture = try listener(password: password)
            defer { capture.stop() }
            let id = try XCTUnwrap(capture.run?.id)
            let grant = try issue(capture)
            XCTAssertFalse(grant.allowsError || grant.allowsRuleExplanation || grant.controlsCapture)
            XCTAssertNil(grant.runOrigin)
            XCTAssertEqual(grant.clientSetupOrigin, origin)
            XCTAssertEqual(grant.clientSetupRuntime, .node)
            XCTAssertThrowsError(try issue(capture))
            XCTAssertThrowsError(try CLIInspector.start(capture: capture, host: origin.host, allowsError: true))
            capture.receiveForTesting([
                FlowEvent(sessionID: id, type: .request, flowID: "private", method: "GET", url: origin.url + "/PRIVATE"),
                FlowEvent(sessionID: id, type: .response, flowID: "private", status: 422)
            ])
            grant.noteTLSFailure("clientTLS", host: origin.host)
            XCTAssertNotNil(capture.store.flows["private"])
            XCTAssertEqual(grant.recordedRowCountForTesting, 0)
            XCTAssertEqual(grant.reply(.init(action: "list")).error, "denied")
            let reply = grant.replySetup(request)
            XCTAssertNil(reply.scope?.tlsFailure)
            XCTAssertEqual(reply.clientSetup?.requiresPassword, password)
            XCTAssertEqual(reply.clientSetup?.publicCASHA256, capture.run?.certificate?.fingerprint)
            XCTAssertEqual(reply.clientSetup?.port, 19234)
            XCTAssertNoThrow(try CLISetupWire.validate(reply, for: request))
            let alias = reply.scope?.session
            grant.revoke()
            assertRemoved(grant, capture)
            XCTAssertEqual(capture.phase, .live)
            XCTAssertEqual(capture.run?.id, id)
            let replacement = try issue(capture)
            XCTAssertNotEqual(replacement.replySetup(request).scope?.session, alias)
            XCTAssertEqual(grant.replySetup(request).error, "staleSession")
            XCTAssertTrue(capture.cliAccess === replacement)
        }
    }

    func testCannotIssueWithoutLiveStandaloneExactApprovalAndTrust() throws {
        let capture = try listener()
        defer { capture.stop() }
        for lifetime in [Duration.zero, .milliseconds(-1), .milliseconds(300001)] {
            XCTAssertThrowsError(try issue(capture, lifetime: lifetime))
        }
        for url in ["https://127.0.0.1", "https://[::1]", "https://other.parcel.test"] {
            let other = try XCTUnwrap(ClientSetup.Origin(url))
            XCTAssertThrowsError(try CLIInspector.startClientSetup(capture: capture, origin: other, runtime: .curl))
        }
        capture.mode = .allApps
        XCTAssertThrowsError(try issue(capture))
        capture.mode = .proxyListener
        capture.currentPolicy?.paused = true
        XCTAssertThrowsError(try issue(capture))
        capture.currentPolicy?.paused = false
        capture.developmentCATrusted = false
        XCTAssertThrowsError(try issue(capture))
        capture.developmentCATrusted = true
        capture.currentPolicy?.httpsDomains = []
        XCTAssertThrowsError(try issue(capture))
        capture.currentPolicy?.httpsDomains = [origin.host]
        capture.run?.certificate = nil
        XCTAssertThrowsError(try issue(capture))
        XCTAssertNil(capture.cliAccess)
    }

    func testChangedListenerTrustOrApprovalEndsAccessAndCannotRevive() throws {
        let changes: [(CaptureSession) -> Void] = [
            { $0.currentPolicy?.httpsDomains = [] },
            { $0.developmentCATrusted = false },
            { $0.currentPolicy?.paused = true },
            { $0.listenerState = .failed },
            { $0.listener = .init(port: 19234, access: .passwordFree) },
            { $0.run?.certificate = CaptureCertificate(der: Data([4]), publicURL: URL(fileURLWithPath: "/changed")) }
        ]
        for change in changes {
            let capture = try listener()
            defer { capture.stop() }
            let grant = try issue(capture)
            change(capture)
            XCTAssertEqual(grant.replySetup(request).error, "staleSession")
            assertRemoved(grant, capture)
            XCTAssertEqual(capture.phase, .live)
        }
    }

    func testPolicyWithdrawalClosesGrantBeforeEngineAcknowledgesIt() async throws {
        for intent in [CaptureSession.PolicyIntent.pause(true), .setHTTPSInspection(.domain(origin.host), false),
                       .suspendDevelopmentHTTPS] {
            let socket = try EventSocket()
            let capture = try listener(socket: socket)
            let engine = try FakeEngine(path: socket.path)
            defer { capture.stop(); engine.close() }
            let session = try XCTUnwrap(capture.run?.id)
            engine.send(WireLine.ready(session, #","mode":"proxyListener","listenerPort":19234"#))
            await eventually("Standalone listener ready") { capture.phase == .live }
            let grant = try issue(capture)
            let update = Task { await capture.applyPolicy(intent) }
            let incoming = await engine.command()
            let command = try XCTUnwrap(incoming)
            XCTAssertEqual(command["type"] as? String, "setPolicy")
            assertRemoved(grant, capture)
            engine.answer(command, session: session)
            let answer = await update.value
            XCTAssertEqual(answer, .installed(revision: 2))
            XCTAssertEqual(capture.phase, .live)
            XCTAssertNil(capture.cliAccess)
        }
    }

    func testActiveAndIdleDeadlinesAndWindowStopPreserveOwnership() async throws {
        let capture = try listener()
        defer { capture.stop() }
        let short = try issue(capture, lifetime: .milliseconds(15))
        // Keep the main actor occupied so the expiry timer cannot run first.
        let end = ContinuousClock.now + .milliseconds(20)
        while ContinuousClock.now < end {}
        XCTAssertEqual(short.replySetup(request).error, "expired")
        assertRemoved(short, capture)
        let idle = try issue(capture, lifetime: .milliseconds(100))
        await eventually("Idle setup grant unlinked") { capture.cliAccess == nil }
        assertRemoved(idle, capture)
        XCTAssertEqual(capture.phase, .live)
        let final = try issue(capture)
        capture.closeWindow()
        assertRemoved(final, capture)
    }

    func testRevocationStopsTheLocalTestAndPreservesTheStandaloneListener() async throws {
        let capture = try listener(password: false)
        defer { capture.stop() }
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let certificate = try CaptureCertificate.prepare(in: directory, engine: CaptureRuntime.embeddedEngine())
        capture.run?.certificate = certificate
        let session = try XCTUnwrap(capture.run?.id)
        let access = try issue(capture)
        let path = access.grantPath
        let request = self.request
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: origin.url, version: nil))
        let node = directory.appending(path: "node")
        let script = directory.appending(path: "foreground.mjs")
        let started = directory.appending(path: "started")
        try Data().write(to: script)
        try "#!/bin/sh\nprintf started > \"$3\"\nexec /bin/sleep 30\n".write(to: node, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        let run = try XCTUnwrap(CLIClientRun(plan: plan, ca: certificate.publicURL.path, timeout: 10,
                                             command: ["node", script.path, started.path]))
        let child = Task.detached {
            let grant = try CLITransport.readGrant(path)
            let setup = try CLITransport.callSetup(request, grant: grant)
            return try run.execute(scope: XCTUnwrap(setup.scope), receipt: XCTUnwrap(setup.clientSetup),
                                   request: request, grant: grant, grantPath: path,
                                   environment: ["PATH": directory.path], ask: { prompt in
                XCTAssertTrue(prompt.contains("Type RUN"))
                return "RUN"
            })
        }
        await eventually("Approved child launched") { FileManager.default.fileExists(atPath: started.path) }
        access.revoke()
        assertRemoved(access, capture)
        let report = try await child.value
        XCTAssertEqual(report.clientRun.state, "accessLost")
        XCTAssertEqual(report.clientRun.connection, "unobserved")
        XCTAssertTrue(report.clientRun.cleanedUp)
        XCTAssertFalse(report.completed)
        XCTAssertEqual(report.scope.expiresIn, 0)
        XCTAssertEqual(access.recordedRowCountForTesting, 0)
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(capture.listenerState, .live)
        XCTAssertEqual(capture.run?.id, session)
    }

    func testBundledCommandScopesAndLegacyDenialsOverRealTransport() async throws {
        let capture = try listener()
        defer { capture.stop() }
        let access = try issue(capture)
        guard case .password(let password) = capture.listener?.access else { return XCTFail("Expected protected listener") }
        let diagnostics = try makeTemporaryDirectory(mode: 0o700).appending(path: "stderr")
        let invoke = try cliInvocation(grant: access.grantPath, diagnostics: diagnostics)
        func checkRedaction(_ stdout: Data) throws {
            let output = String(decoding: stdout, as: UTF8.self) + (try String(contentsOf: diagnostics, encoding: .utf8))
            let encoded = Data("mitten:\(password)".utf8).base64EncodedString()
            for forbidden in [password, encoded, "PRIVATE-CA", access.grantPath, "BEGIN CERTIFICATE"] {
                XCTAssertFalse(output.contains(forbidden))
            }
        }
        func args(_ runtime: String, _ url: String) -> [String] {
            ["client", "plan", "--setup", "--runtime", runtime, "--origin", url, "--json"]
        }
        let valid = args("node", origin.url)
        for command in [args("curl", origin.url), args("node", "https://api.parcel.test"),
                        args("node", "https://other.parcel.test:8443"), ["status"], ["doctor"],
                        ["client", "plan", "--runtime", "node", "--origin", origin.url],
                        ["flows", "list"], ["flows", "body", "alias", "--field", "error"],
                        ["flows", "watch", "--timeout", "1s"], ["flows", "offer", UUID().uuidString],
                        ["capture", "stop"], ["runs", "begin", "--timeout", "1s"], ["saved", "status"]] {
            let result = try await invoke(command)
            XCTAssertEqual(result.exit, 5, "\(command)")
            XCTAssertTrue(result.stdout.isEmpty)
            try checkRedaction(result.stdout)
            XCTAssertTrue(capture.cliAccess === access)
            XCTAssertEqual(capture.phase, .live)
        }
        let result = try await invoke(valid)
        XCTAssertEqual(result.exit, 0)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let receipt = try XCTUnwrap(object["clientSetup"] as? [String: Any])
        XCTAssertEqual(receipt["origin"] as? String, origin.url)
        XCTAssertEqual(receipt["port"] as? Int, 19234)
        XCTAssertEqual(receipt["runtime"] as? String, "node")
        XCTAssertEqual(receipt["requiresPassword"] as? Bool, true)
        XCTAssertEqual(receipt["publicCASHA256"] as? String, capture.run?.certificate?.fingerprint)
        try checkRedaction(result.stdout)
        access.revoke()
        let revoked = try await invoke(valid)
        XCTAssertEqual(revoked.exit, 3)
        XCTAssertTrue(revoked.stdout.isEmpty)

        try CLIInspector.start(capture: capture, host: origin.host, allowsError: true)
        let ordinary = try XCTUnwrap(capture.cliAccess)
        let denied = try await cliInvocation(grant: ordinary.grantPath)(valid)
        XCTAssertEqual(denied.exit, 5)
        XCTAssertTrue(denied.stdout.isEmpty)
        XCTAssertTrue(capture.cliAccess === ordinary)
        XCTAssertEqual(ordinary.reply(request).error, "denied")
        XCTAssertEqual(ordinary.replySetup(request).error, "denied")
        XCTAssertNotNil(ordinary.reply(.init(action: "status")).scope)
    }
}
