import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLIExplainIntegrationTests: LiveCaptureTestCase {
    private let host = "api.parcel.test"
    private let secret = "EXPLAIN-INTEGRATION-PRIVATE"

    private func issue(in capture: CaptureSession, optedIn: Bool) throws -> CLIInspector {
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        XCTAssertTrue(request.offersRuleExplanation(in: capture, markedRuns: false))
        var consent = CLIAccessSheet.ReadOnlyConsent()
        XCTAssertFalse(consent.allowsRuleExplanation)
        consent.allowsRuleExplanation = optedIn
        try request.shareReadOnly(in: capture, host: host, allowsError: !optedIn,
                                  markedRuns: false, consent: consent)
        let access = try XCTUnwrap(capture.cliAccess)
        XCTAssertEqual(access.allowsRuleExplanation, optedIn)
        XCTAssertFalse(access.controlsCapture)
        return access
    }

    private func request(_ session: String, _ source: String, host: String = "api.parcel.test") -> FlowEvent {
        .init(sessionID: session, type: .request, flowID: source, method: "POST",
              url: "https://\(host)/\(secret)?token=\(secret)", started: 10,
              request: .init(headers: [Header("Authorization", secret)]),
              origin: .init(pid: 42, path: "/\(secret)/Example Client.app/Contents/MacOS/Example Client"))
    }

    private func decision(_ id: UUID, phase: PausePhase, outcome: RuleDecision.Outcome,
                          action: RuleDecision.Action = .breakpoint) -> RuleDecision {
        .init(id: id, scope: .anyApp, match: .exactURL, action: action, phase: phase, outcome: outcome)
    }

    private func held(_ session: String, _ source: String, _ rule: RuleDecision) -> FlowEvent {
        .init(sessionID: session, type: .paused, flowID: source, ruleDecision: .init(rule),
              phase: rule.phase, expires: 10_000,
              hold: .init(method: "POST", url: "https://\(host)/\(secret)",
                          headers: [Header("Private", secret)], body: secret))
    }

    private func send(_ events: [FlowEvent], through engine: FakeEngine) throws {
        XCTAssertTrue(events.allSatisfy(\.isValid), "Synthetic events must satisfy the real wire admission rules")
        engine.send(contentsOf: try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) })
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func noEngineCommands(_ engine: FakeEngine, file: StaticString = #filePath, line: UInt = #line) {
        var byte: UInt8 = 0
        let count = recv(engine.fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        let error = errno
        XCTAssertEqual(count, -1, "Read-only commands must not write to the engine", file: file, line: line)
        XCTAssertTrue(error == EAGAIN || error == EWOULDBLOCK, file: file, line: line)
    }

    func testExecutableExplanationUsesUIConsentAndProcessedTwoPhaseEvidence() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let run = try XCTUnwrap(capture.run)
        let control = try XCTUnwrap(run.control)
        noEngineCommands(engine)
        let oldSource = UUID().uuidString
        let source = UUID().uuidString, mockedSource = UUID().uuidString, foreignSource = UUID().uuidString
        let requestRule = UUID(), responseRule = UUID(), mockRule = UUID()
        let foreignHost = "unshared.parcel.test"
        let privateValues = [secret, source, mockedSource, foreignSource, oldSource, session,
                             requestRule.uuidString, responseRule.uuidString, mockRule.uuidString, foreignHost]
        let diagnosticDirectory = try makeTemporaryDirectory(mode: 0o700)
        func checkedInvocation(_ arguments: [String], grant: String) async throws -> (exit: Int32, stdout: Data) {
            let diagnostic = diagnosticDirectory.appending(path: UUID().uuidString)
            let invoke = try cliInvocation(grant: grant, diagnostics: diagnostic)
            let result = try await invoke(arguments)
            let stderr = try Data(contentsOf: diagnostic)
            let text = String(decoding: result.stdout + stderr, as: UTF8.self)
            for value in privateValues { XCTAssertFalse(text.contains(value), "Private evidence escaped") }
            if result.exit == 0 { XCTAssertTrue(stderr.isEmpty) }
            return result
        }

        let legacy = try issue(in: capture, optedIn: false)
        try send([request(session, oldSource)], through: engine)
        await eventually("unopted request processed") { capture.store.flows[oldSource] != nil }
        let oldCLI = { (arguments: [String]) in try await checkedInvocation(arguments, grant: legacy.grantPath) }
        let oldList = try await oldCLI(["flows", "list", "--json"])
        XCTAssertEqual(oldList.exit, 0)
        let oldAlias = try XCTUnwrap(JSONDecoder().decode(CLIReply.self, from: oldList.stdout).rows.first?.id)
        for id in [oldAlias, UUID().uuidString] {
            let denied = try await oldCLI(["flows", "explain", id])
            XCTAssertEqual(denied.exit, 5)
            XCTAssertTrue(denied.stdout.isEmpty)
        }
        legacy.revoke()

        let access = try issue(in: capture, optedIn: true)
        XCTAssertFalse(access.allowsError, "Recorded evidence consent does not grant the error field")
        let invoke = { (arguments: [String]) in try await checkedInvocation(arguments, grant: access.grantPath) }
        let body = BodyPreview(kind: .text, text: secret, mime: "application/json",
                               byteCount: secret.utf8.count, replayUTF8: true)
        try send([
            request(session, source), request(session, mockedSource),
            .init(sessionID: session, type: .response, flowID: mockedSource, ended: 10.1, status: 422,
                  statusReason: secret, response: .init(body: body), mocked: true,
                  ruleDecision: .init(decision(mockRule, phase: .request, outcome: .prepared, action: .mock))),
            request(session, foreignSource, host: foreignHost)
        ], through: engine)
        await eventually("fresh grant rows processed") {
            capture.store.flows[mockedSource]?.status == 422 && capture.store.flows[foreignSource] != nil
        }
        // Exactly one initial list on the fresh grant: pre-share and other-host rows stay excluded.
        let listed = try await invoke(["flows", "list", "--json"])
        XCTAssertEqual(listed.exit, 0)
        let list = try JSONDecoder().decode(CLIReply.self, from: listed.stdout)
        XCTAssertEqual(list.scope?.host, host)
        XCTAssertEqual(list.rows.count, 2)
        XCTAssertNil(list.explanation)
        let alias = try XCTUnwrap(list.rows.first(where: { $0.state == "pending" })?.id)
        let mockAlias = try XCTUnwrap(list.rows.first(where: \.mocked)?.id)
        capture.store.selectedID = source
        capture.store.setFilter("status:5xx")
        let selection = capture.store.selectedID
        let selectionRevision = capture.store.selectionRevision
        let navigation = capture.store.explicitNavigationRevision
        let filter = capture.store.filterApplication.id

        func explain() async throws -> CLIReply {
            let result = try await invoke(["flows", "explain", alias, "--json"])
            XCTAssertEqual(result.exit, 0)
            XCTAssertEqual(result.stdout.split(separator: 10).count, 1)
            let raw = try object(result.stdout)
            XCTAssertEqual(Set(raw.keys), ["version", "scope", "rows", "truncated", "explanation"])
            let reply = try JSONDecoder().decode(CLIReply.self, from: result.stdout)
            XCTAssertEqual(reply.rows.map(\.id), [alias])
            XCTAssertNil(reply.rows.first?.app)
            XCTAssertNil(reply.rows.first?.replayOf)
            XCTAssertNil(reply.scope?.captureControl)
            XCTAssertNil(reply.scope?.field)
            XCTAssertFalse(reply.truncated)
            return reply
        }

        let quiet = try await explain()
        XCTAssertEqual(quiet.explanation, .init(decisions: [], holdQueue: .init(state: .observed, phases: [])))
        try send([held(session, source, decision(requestRule, phase: .request, outcome: .held))], through: engine)
        await eventually("request hold processed") { control.breakpointHolds.contains { $0.id.flow == source && $0.id.phase == .request } }
        let requestHeld = try await explain()
        XCTAssertEqual(requestHeld.explanation?.decisions, [.init(phase: .request, action: .breakpoint, outcome: .held)])
        XCTAssertEqual(requestHeld.explanation?.holdQueue, .init(state: .observed, phases: [.request]))

        try send([
            .init(sessionID: session, type: .released, flowID: source, reason: "continued",
                  ruleDecision: .init(decision(requestRule, phase: .request, outcome: .continued)), phase: .request),
            held(session, source, decision(responseRule, phase: .response, outcome: .held)),
            held(session, foreignSource, decision(UUID(), phase: .request, outcome: .held))
        ], through: engine)
        await eventually("continued request and response hold processed") {
            capture.store.flows[source]?.ruleDecisions?.request?.outcome == .continued &&
                control.breakpointHolds.contains { $0.id.flow == source && $0.id.phase == .response } &&
                control.breakpointHolds.contains { $0.id.flow == foreignSource }
        }
        let responseHeld = try await explain()
        XCTAssertEqual(responseHeld.explanation?.decisions, [
            .init(phase: .request, action: .breakpoint, outcome: .continued),
            .init(phase: .response, action: .breakpoint, outcome: .held)])
        XCTAssertEqual(responseHeld.explanation?.holdQueue, .init(state: .observed, phases: [.response]))

        try send([.init(sessionID: session, type: .released, flowID: source, reason: "revoked",
                        ruleDecision: .init(decision(responseRule, phase: .response, outcome: .revoked)), phase: .response)], through: engine)
        await eventually("released response processed") { capture.store.flows[source]?.ruleDecisions?.response?.outcome == .revoked }
        let released = try await explain()
        XCTAssertEqual(released.explanation?.decisions.map(\.outcome), [.continued, .revoked])
        XCTAssertEqual(released.explanation?.holdQueue, .init(state: .observed, phases: []))
        XCTAssertTrue(control.breakpointHolds.contains { $0.id.flow == foreignSource }, "Unrelated queue remains private")

        for id in [oldAlias, source, UUID().uuidString] {
            let missing = try await invoke(["flows", "explain", id])
            XCTAssertEqual(missing.exit, 8)
            XCTAssertTrue(missing.stdout.isEmpty)
        }
        let deniedControl = try await invoke(["capture", "pause"])
        XCTAssertEqual(deniedControl.exit, 5)
        XCTAssertTrue(deniedControl.stdout.isEmpty)
        for arguments in [["status"], ["doctor", alias], ["flows", "show", alias],
                          ["flows", "list", "--flag", "mocked", "--method", "POST", "--status", "4xx"]] {
            let result = try await invoke(arguments)
            XCTAssertEqual(result.exit, 0)
            let raw = try object(result.stdout)
            XCTAssertNil(raw["explanation"])
            let expectedKeys = Set(["version", "scope", "rows", "truncated"])
                .union(arguments.first == "doctor" ? ["diagnostics"] : [])
                .union(arguments.contains("--flag") ? ["cursor"] : [])
            XCTAssertEqual(Set(raw.keys), expectedKeys)
            let scope = try XCTUnwrap(raw["scope"] as? [String: Any])
            XCTAssertEqual(Set(scope.keys), ["host", "state", "session", "mode", "expiresIn", "hostInspectionActive"])
            let rows = try XCTUnwrap(raw["rows"] as? [[String: Any]])
            if arguments == ["status"] {
                XCTAssertTrue(rows.isEmpty)
            } else {
                XCTAssertEqual(rows.count, 1)
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row["id"] as? String, arguments.contains("--flag") ? mockAlias : alias)
                XCTAssertEqual(row["state"] as? String, arguments.contains("--flag") ? "decoded" : "pending")
                XCTAssertEqual(row["method"] as? String, "POST")
                XCTAssertEqual(row["mocked"] as? Bool, arguments.contains("--flag"))
                XCTAssertEqual(row["mapped"] as? Bool, false)
                XCTAssertEqual(row["streamed"] as? Bool, false)
            }
            if arguments.first == "doctor" {
                let diagnostics = try XCTUnwrap(raw["diagnostics"] as? [[String: Any]])
                let codes = diagnostics.compactMap { $0["code"] as? String }
                XCTAssertTrue(codes.contains("readOnly"))
                XCTAssertTrue(codes.contains("pending"))
                XCTAssertTrue(diagnostics.allSatisfy { Set($0.keys) == ["code", "guidance"] })
            }
            if arguments.contains("--flag") {
                XCTAssertEqual(try JSONDecoder().decode(CLIReply.self, from: result.stdout).rows.map(\.id), [mockAlias])
            }
        }
        XCTAssertTrue(capture.run === run)
        XCTAssertTrue(run.control === control)
        XCTAssertTrue(capture.cliAccess === access)
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(capture.store.selectedID, selection)
        XCTAssertEqual(capture.store.selectionRevision, selectionRevision)
        XCTAssertEqual(capture.store.explicitNavigationRevision, navigation)
        XCTAssertEqual(capture.store.filterApplication.id, filter)
        XCTAssertEqual(capture.store.filter, "status:5xx")
        noEngineCommands(engine)
    }
}
