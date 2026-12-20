import Foundation
import XCTest
@testable import Mitten

final class CLIDoctorTests: XCTestCase {
    private func scope(mode: String = "allApps", state: String = "live", control: Bool? = nil,
                       approval: Bool? = nil, tls: String? = nil, marked: Bool = false,
                       field: String? = nil) -> CLIStatus {
        CLIStatus(host: mode == "parcel" ? "api.parcel.test" : marked ? "127.0.0.1" : "api.example.test",
                  state: state, session: "share-1", mode: mode, field: field, expiresIn: 240,
                  tlsFailure: tls, hostInspectionActive: approval,
                  runOrigin: marked ? "https://127.0.0.1:7443" : nil, captureControl: control)
    }

    private func row(state: String = "decoded", method: String = "POST", status: Int? = 422,
                     app: String? = "PRIVATE APP", replayOf: String? = nil,
                     mocked: Bool = false, mapped: Bool = false, streamed: Bool = false) -> CLIRow {
        CLIRow(id: "row-1", method: method, state: state, status: status,
               milliseconds: nil, app: app, mocked: mocked, mapped: mapped, streamed: streamed,
               sequence: 1, replayOf: replayOf)
    }

    private func codes(_ reply: CLIReply, id: String? = nil) throws -> [CLIDoctor.Code] {
        try CLIDoctor.validate(reply, id: id)
        return CLIDoctor.explain(reply).diagnostics.map(\.code)
    }

    func testStatusMatrixSeparatesControlSharingOfflineProjectAndMarkedAccess() throws {
        for control in [nil, true] as [Bool?] {
            for state in ["live", "paused"] {
                let advice = try codes(CLIReply(scope: scope(state: state, control: control)))
                XCTAssertEqual(advice, [control == true ? .captureControl : .readOnly,
                                        state == "live" ? .live : .paused, .hostApprovalUnknown])
            }
        }
        let states: [(String, CLIDoctor.Code)] = [("ready", .ready), ("starting", .starting),
            ("stopping", .stopping), ("stopped", .stopped), ("failed", .captureFailed)]
        for (state, code) in states {
            XCTAssertEqual(try codes(CLIReply(scope: scope(state: state, control: true))), [.captureControl, code])
        }
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "parcel", state: "offline"))), [.readOnly, .offlineParcel])
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "project"))), [.readOnly, .live, .loopbackChecks])
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "project", marked: true))),
                       [.readOnly, .live, .loopbackChecks, .markedRuns])
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "project", state: "paused"))), [.readOnly, .paused, .loopbackChecks])
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "project", state: "paused", marked: true))),
                       [.readOnly, .paused, .loopbackChecks, .markedRuns])
        XCTAssertEqual(try codes(CLIReply(scope: scope(mode: "project", state: "paused"), rows: [row()]), id: "row-1").last, .decoded)
    }

    func testListenerDoctorUsesOnlySharedStatusAndKeepsTheExistingCodes() throws {
        for approval in [nil, false, true] as [Bool?] {
            var actions: [String] = []
            let result = invoke(["doctor", "--json"]) { request, _, _ in
                actions.append(request.action)
                return CLIReply(scope: self.scope(mode: "proxyListener", approval: approval))
            }
            XCTAssertEqual(actions, ["status"])
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let advice = try XCTUnwrap(output["diagnostics"] as? [[String: String]])
            let code = approval.map { $0 ? "hostApproved" : "hostNotApproved" } ?? "hostApprovalUnknown"
            XCTAssertEqual(advice.compactMap { $0["code"] }, ["readOnly", "live", code])
            XCTAssertTrue(advice.contains { $0["guidance"]?.contains("bypass") == true })
            XCTAssertTrue(advice.contains { $0["guidance"]?.contains(approval == true ? "SNI" : "App approvals do not apply") == true })
            XCTAssertTrue(advice.allSatisfy { ($0["guidance"]?.count ?? 257) <= 256 })
        }
        for (state, expected) in [("paused", "Resume"), ("failed", "port availability"), ("stopped", "Remove")] {
            let reply = CLIReply(scope: scope(mode: "proxyListener", state: state, control: true))
            try CLIDoctor.validate(reply, id: nil)
            XCTAssertTrue(CLIDoctor.explain(reply).diagnostics.contains { $0.guidance.contains(expected) })
        }
    }

    func testHostApprovalAndHistoricalTLSSignalsHaveOnlyFixedQualifiedGuidance() throws {
        for (approval, code) in [(true, CLIDoctor.Code.hostApproved), (false, .hostNotApproved)] {
            for (tls, signal) in [("clientTLS", CLIDoctor.Code.historicalClientTLS), ("serverTLS", .historicalUpstreamTLS)] {
                let reply = CLIReply(scope: scope(approval: approval, tls: tls), rows: [row()])
                XCTAssertEqual(try codes(reply, id: "row-1"), [.readOnly, .live, code, signal, .decoded])
                XCTAssertTrue(signal.guidance.contains("does not identify this row"))
                XCTAssertTrue(signal.guidance.contains("current failure or cause"))
                XCTAssertTrue(code.guidance.contains(approval ? "not established" : "unknown"))
            }
        }
    }

    func testFlowStatesDoNotConfuseHTTPRejectionWithTunnelClosure() throws {
        let states: [(String, String, Int?, CLIDoctor.Code)] = [
            ("pending", "POST", nil, .pending), ("decoded", "POST", 422, .decoded),
            ("failed", "POST", nil, .failed), ("opaque", "TLS", nil, .opaque),
            ("opaqueClosed", "TLS", nil, .opaqueClosed), ("opaqueError", "TLS", nil, .opaqueError)
        ]
        for (state, method, status, code) in states {
            let reply = CLIReply(scope: scope(), rows: [row(state: state, method: method, status: status)])
            XCTAssertEqual(try codes(reply, id: "row-1").last, code)
        }
        XCTAssertTrue(CLIDoctor.Code.opaqueClosed.guidance.contains("does not establish a failed request"))
        XCTAssertTrue(CLIDoctor.Code.decoded.guidance.contains("does not imply success"))
        XCTAssertTrue(CLIDoctor.Code.loopbackChecks.guidance.contains("HTTP/1.1"))
        XCTAssertTrue(CLIDoctor.Code.markedRuns.guidance.contains("X-Mitten-Run"))
    }

    func testParserMakesExactlyOneOldStatusOrShowRequestAndNeverPolls() throws {
        let arguments = [["doctor"], ["doctor", "--json"], ["--grant", "/tmp/supplied", "doctor", "row-1", "--json"]]
        for args in arguments {
            var calls: [CLIRequest] = []
            var grantReads = 0
            let id = args.contains("row-1") ? "row-1" : nil
            let result = invoke(args, readGrant: { _ in grantReads += 1; return "private-token" }) { request, token, budget in
                calls.append(request)
                XCTAssertEqual(token, "private-token")
                XCTAssertNil(budget)
                return CLIReply(scope: self.scope(), rows: id == nil ? [] : [self.row()])
            }
            XCTAssertEqual(result.code, 0, result.stderr)
            XCTAssertTrue(result.stderr.isEmpty)
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(grantReads, 1)
            let expected = CLIRequest(action: id == nil ? "status" : "show", ids: id.map { [$0] } ?? [])
            XCTAssertEqual(try object(calls[0]) as NSDictionary, try object(expected) as NSDictionary)
            XCTAssertEqual(result.stdout.filter { $0 == 10 }.count, 1)
        }
    }

    func testAmbiguous422UsesFlagsRatherThanAttributingStatusToOriginalService() throws {
        let fixtures: [(Bool, Bool, String)] = [
            (false, false, CLIDoctor.Code.decoded.guidance),
            (true, false, "Check HTTP status; a decoded reply does not imply success. Mock flag set. Original service response unproven; error field unavailable even if enabled."),
            (false, true, "Check HTTP status; a decoded reply does not imply success. Map flag set. Original service response unproven; error field unavailable even if enabled.")
        ]
        for (mocked, mapped, expected) in fixtures {
            for field in [nil, "error"] as [String?] {
                let reply = CLIReply(scope: scope(field: field), rows: [row(mocked: mocked, mapped: mapped)])
                try CLIDoctor.validate(reply, id: "row-1")
                let output = CLIDoctor.explain(reply)
                XCTAssertEqual(output.diagnostics.map(\.code), [.readOnly, .live, .hostApprovalUnknown, .decoded])
                XCTAssertEqual(output.diagnostics.last?.guidance, expected)
            }
        }
    }

    func testAllFlagCombinationsPreserveStateCodesCountsAndBoundedLocalGuidance() throws {
        for (state, status) in [("decoded", 422 as Int?), ("decoded", 201), ("pending", nil),
                                ("failed", nil), ("failed", 422)] {
            let code = try XCTUnwrap(CLIDoctor.Code(rawValue: state))
            var variants = Set<String>()
            for bits in 0..<8 {
                let mocked = bits & 1 != 0, mapped = bits & 2 != 0, streamed = bits & 4 != 0
                let reply = CLIReply(scope: scope(field: "error"), rows: [row(state: state, status: status,
                    app: "DO-NOT-PRINT\u{1b}[2J", mocked: mocked, mapped: mapped, streamed: streamed)])
                var requests: [CLIRequest] = []
                let result = invoke(["doctor", "row-1", "--json"]) { request, _, _ in
                    requests.append(request)
                    return reply
                }
                XCTAssertEqual(result.code, 0, result.stderr)
                XCTAssertEqual(requests.count, 1)
                XCTAssertEqual(requests.first?.action, "show")
                XCTAssertEqual(requests.first?.ids, ["row-1"])
                let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
                XCTAssertEqual(Set(output.keys), ["version", "scope", "rows", "truncated", "diagnostics"])
                let diagnostics = try XCTUnwrap(output["diagnostics"] as? [[String: Any]])
                XCTAssertEqual(diagnostics.compactMap { $0["code"] as? String },
                               ["readOnly", "live", "hostApprovalUnknown", state])
                for diagnostic in diagnostics {
                    XCTAssertEqual(Set(diagnostic.keys), ["code", "guidance"])
                    let guidance = try XCTUnwrap(diagnostic["guidance"] as? String)
                    XCTAssertLessThanOrEqual(guidance.utf8.count, 256)
                    XCTAssertTrue(guidance.unicodeScalars.allSatisfy { (32...126).contains($0.value) })
                    XCTAssertFalse(guidance.contains("DO-NOT-PRINT"))
                    XCTAssertFalse(guidance.contains("api.example.test"))
                    XCTAssertFalse(guidance.contains("row-1"))
                }
                let guidance = try XCTUnwrap(diagnostics.last?["guidance"] as? String)
                variants.insert(guidance)
                if bits == 0 { XCTAssertEqual(guidance, code.guidance) }
                XCTAssertEqual(guidance.contains("error field unavailable even if enabled"), mocked || mapped)
                XCTAssertEqual(guidance.contains("Original service response unproven"), mocked || mapped)
                XCTAssertEqual(guidance.contains("Streamed uploads may bypass mocks and request holds"), streamed)
                XCTAssertEqual(guidance.contains("maps and response holds may still apply"), streamed)
                if state == "pending" { XCTAssertTrue(guidance.contains("without resending")) }
                if state == "failed" { XCTAssertTrue(guidance.contains("unknown")) }
                let projected = try XCTUnwrap((output["rows"] as? [[String: Any]])?.first)
                XCTAssertEqual(projected["mocked"] as? Bool, mocked)
                XCTAssertEqual(projected["mapped"] as? Bool, mapped)
                XCTAssertEqual(projected["streamed"] as? Bool, streamed)
                // Status, labels and optional field consent cannot generate advice.
                let other = CLIReply(scope: scope(), rows: [row(state: state,
                    status: state == "pending" ? nil : 503, app: "OTHER APP",
                    mocked: mocked, mapped: mapped, streamed: streamed)])
                try CLIDoctor.validate(other, id: "row-1")
                XCTAssertEqual(CLIDoctor.explain(other).diagnostics.last?.guidance, guidance)
            }
            XCTAssertEqual(variants.count, 8)
        }
    }

    func testOpaqueStatesKeepOriginalGuidanceAndRejectEveryFlagCombination() throws {
        for state in ["opaque", "opaqueClosed", "opaqueError"] {
            let code = try XCTUnwrap(CLIDoctor.Code(rawValue: state))
            for bits in 0..<8 {
                let reply = CLIReply(scope: scope(), rows: [row(state: state, method: "TLS", status: nil,
                    mocked: bits & 1 != 0, mapped: bits & 2 != 0, streamed: bits & 4 != 0)])
                if bits == 0 {
                    try CLIDoctor.validate(reply, id: "row-1")
                    XCTAssertEqual(CLIDoctor.explain(reply).diagnostics.last?.guidance, code.guidance)
                } else {
                    XCTAssertThrowsError(try CLIDoctor.validate(reply, id: "row-1"))
                    let result = invoke(["doctor", "row-1"]) { _, _, _ in reply }
                    XCTAssertEqual(result.code, 7)
                    XCTAssertTrue(result.stdout.isEmpty)
                }
            }
        }
    }

    func testInvalidDoctorSyntaxFailsBeforeAnyCredentialRead() {
        let invalid = [["doctor", "one", "two"], ["doctor", "../private"], ["doctor", "--jsonl"],
            ["doctor", "--timeout", "1s"], ["doctor", "--field", "error"], ["doctor", "--run", "id"],
            ["doctor", "--status", "4xx"], ["doctor", "--method", "GET"], ["doctor", "--state", "opaque"],
            ["doctor", "--limit", "1"], ["doctor", "--json", "--json"], ["flows", "doctor", "row-1"],
            ["doctor", "--grant"], ["doctor", "--unknown"]]
        for arguments in invalid {
            let result = invoke(arguments, readGrant: { _ in XCTFail("No grant read expected"); return "" }) { _, _, _ in
                XCTFail("No request expected"); return CLIReply()
            }
            XCTAssertEqual(result.code, 2, arguments.joined(separator: " "))
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testDoctorDropsAppLabelsAndOtherReplayAliasesWhileOrdinaryOutputStaysUnchanged() throws {
        let reply = CLIReply(scope: scope(mode: "parcel", state: "offline"),
                             rows: [row(app: "DO-NOT-PRINT\u{1b}[2J", replayOf: "other-row")])
        let ordinary = invoke(["flows", "show", "row-1"]) { _, _, _ in reply }
        XCTAssertEqual(ordinary.code, 0)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: ordinary.stdout) as? NSDictionary,
                       try object(reply) as NSDictionary)
        let result = invoke(["doctor", "row-1"]) { _, _, _ in reply }
        XCTAssertEqual(result.code, 0, result.stderr)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        XCTAssertEqual(Set(output.keys), ["version", "scope", "rows", "truncated", "diagnostics"])
        let rows = try XCTUnwrap(output["rows"] as? [[String: Any]])
        XCTAssertNil(rows.first?["app"])
        XCTAssertNil(rows.first?["replayOf"])
        XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("DO-NOT-PRINT"))
        XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("other-row"))
        XCTAssertEqual(rows.first?["id"] as? String, "row-1")
    }

    func testWireKeysAreStrictAtEveryLevelAndRejectNullsAndDuplicates() throws {
        let valid = try object(CLIReply(scope: scope(), rows: [row()]))
        try CLIDoctor.validateWireReply(JSONSerialization.data(withJSONObject: valid))
        var variants: [[String: Any]] = []
        for key in ["advice", "diagnostics", "cursor", "value", "run", "operation", "offer", "unknown"] {
            var value = valid; value[key] = "DO-NOT-PRINT"; variants.append(value)
        }
        for key in ["rows", "truncated", "version"] {
            var missing = valid; missing.removeValue(forKey: key); variants.append(missing)
            var null = valid; null[key] = NSNull(); variants.append(null)
        }
        var nullScope = valid; nullScope["scope"] = NSNull(); variants.append(nullScope)
        for field in ["field", "hostInspectionActive", "tlsFailure", "runOrigin", "captureControl", "advice"] {
            var value = valid
            var scope = try XCTUnwrap(value["scope"] as? [String: Any]); scope[field] = NSNull()
            value["scope"] = scope; variants.append(value)
        }
        for field in ["id", "app", "replayOf", "status", "milliseconds", "advice"] {
            var value = valid
            var rows = try XCTUnwrap(value["rows"] as? [[String: Any]]); rows[0][field] = NSNull()
            value["rows"] = rows; variants.append(value)
        }
        for (index, value) in variants.enumerated() {
            XCTAssertThrowsError(try CLIDoctor.validateWireReply(JSONSerialization.data(withJSONObject: value)), "variant \(index)")
        }
        let wire = String(decoding: try JSONEncoder().encode(CLIReply(scope: scope(), rows: [row()])), as: UTF8.self)
        for duplicate in [wire.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1"),
                          wire.replacingOccurrences(of: "\"state\":\"live\"", with: "\"state\":\"live\",\"\\u0073tate\":\"paused\""),
                          wire.replacingOccurrences(of: "\"id\":\"row-1\"", with: "\"id\":\"row-1\",\"id\":\"row-1\"")] {
            XCTAssertNotEqual(duplicate, wire)
            XCTAssertThrowsError(try CLIDoctor.validateWireReply(Data(duplicate.utf8)))
        }
        for malformed in ["[]", "{", wire + " trailing"] {
            XCTAssertThrowsError(try CLIDoctor.validateWireReply(Data(malformed.utf8)))
        }
    }

    func testIncompatibleRepliesNeverProduceGuidance() {
        let valid = CLIReply(scope: scope(), rows: [row()])
        var invalid: [CLIReply] = [CLIReply(), CLIReply(version: 2, scope: scope()),
            CLIReply(scope: scope(), rows: [row(), row()]), CLIReply(scope: scope(), cursor: 1),
            CLIReply(scope: scope(), value: "DO-NOT-PRINT"), CLIReply(scope: scope(), truncated: true),
            CLIReply(error: "denied", scope: scope()), CLIReply(scope: scope(mode: "savedCapture", state: "offline")),
            CLIReply(scope: scope(state: "ready")), CLIReply(scope: scope(control: false)),
            CLIReply(scope: scope(mode: "parcel", state: "live")),
            CLIReply(scope: scope(mode: "parcel", state: "offline", approval: false)),
            CLIReply(scope: scope(mode: "project", approval: true)),
            CLIReply(scope: scope(mode: "project", state: "stopped")),
            CLIReply(scope: scope(state: "stopped", control: true, approval: false)),
            CLIReply(scope: scope(state: "ready", control: true, tls: "clientTLS")),
            CLIReply(scope: scope(tls: "DO-NOT-PRINT")),
            CLIReply(scope: scope(mode: "project", marked: true), rows: [row()])]
        var run = valid; run.run = CLIRunSummary(id: "run-1", state: "empty"); invalid.append(run)
        var operation = valid
        operation.operation = CLICaptureOperation(id: "op-1", action: "captureStart", state: "succeeded"); invalid.append(operation)
        let receipt = CLIOfferReceipt(id: UUID().uuidString, state: "offered")
        invalid.append(CLIReply(scope: scope(), offer: receipt))
        invalid.append(CLIReply(error: "denied", offer: receipt))
        let rows: [CLIRow] = [row(state: "unknown"), row(state: "removed"), row(state: "pending"),
            row(method: "TLS"), row(status: nil), row(state: "opaqueClosed", method: "POST", status: nil),
            row(state: "opaque", method: "TLS", status: 200), row(replayOf: "other-row")]
        invalid += rows.map { CLIReply(scope: scope(), rows: [$0]) }
        var negative = row(); negative.sequence = 0; invalid.append(CLIReply(scope: scope(), rows: [negative]))
        // Both status and show reject unexpected evidence or incompatible scope.
        for reply in invalid {
            for arguments in [["doctor"], ["doctor", "row-1"]] {
                let result = invoke(arguments) { _, _, _ in reply }
                XCTAssertEqual(result.code, 7)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertFalse(result.stderr.contains("DO-NOT-PRINT"))
            }
        }
        let foreign = invoke(["doctor", "foreign-row"]) { _, _, _ in valid }
        XCTAssertEqual(foreign.code, 7)
        XCTAssertTrue(foreign.stdout.isEmpty)
    }

    func testGrantAndServiceFailuresRemainUsefulAndNeverEchoPrivateErrors() {
        let missing = invoke(["doctor"], environment: nil) { _, _, _ in XCTFail(); return CLIReply() }
        XCTAssertEqual(missing.code, 3)
        XCTAssertTrue(missing.stderr.contains("CLI Access"))
        let unreadable = invoke(["doctor"], readGrant: { _ in throw PrivateError.secret }) { _, _, _ in XCTFail(); return CLIReply() }
        XCTAssertEqual(unreadable.code, 3)
        XCTAssertTrue(unreadable.stderr.contains("fresh grant path"))
        let unavailable = invoke(["doctor"]) { _, _, _ in throw PrivateError.secret }
        XCTAssertEqual(unavailable.code, 4)
        XCTAssertTrue(unavailable.stderr.contains("issuing app is running"))
        let failures: [(String, Int32)] = [("denied", 5), ("expired", 5), ("staleSession", 6),
            ("notFound", 8), ("unsupportedVersion", 7), ("DO-NOT-PRINT\u{1b}", 7),
            ("cursorLost", 7), ("staleRun", 7), ("runBusy", 7), ("invalidRequest", 7)]
        for (error, code) in failures {
            let result = invoke(["doctor", "row-1"]) { _, _, _ in CLIReply(error: error) }
            XCTAssertEqual(result.code, code)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.contains("DO-NOT-PRINT"))
        }
        let statusNotFound = invoke(["doctor"]) { _, _, _ in CLIReply(error: "notFound") }
        XCTAssertEqual(statusNotFound.code, 7)
        XCTAssertTrue(statusNotFound.stdout.isEmpty)
        let statusDenied = invoke(["doctor"]) { _, _, _ in CLIReply(error: "denied") }
        XCTAssertEqual(statusDenied.code, 5)
        XCTAssertFalse(statusDenied.stderr.contains("flow ID"))
        var calls = 0
        let showDenied = invoke(["doctor", "row-1"]) { _, _, _ in calls += 1; return CLIReply(error: "denied") }
        XCTAssertEqual(showDenied.code, 5)
        XCTAssertTrue(showDenied.stderr.contains("grant type or capture state"))
        XCTAssertTrue(showDenied.stderr.contains("without an ID"))
        XCTAssertEqual(calls, 1)
        for result in [missing, unreadable, unavailable] { XCTAssertTrue(result.stdout.isEmpty) }
    }

    func testAdviceIsBoundedAndExampleMatchesGeneratedOutput() throws {
        XCTAssertTrue(CLIDoctor.Code.allCases.allSatisfy { $0.guidance.utf8.count <= 256 })
        let reply = CLIReply(scope: scope(approval: false, tls: "clientTLS"),
                             rows: [row(state: "opaque", method: "TLS", status: nil)])
        let result = invoke(["doctor", "row-1", "--json"]) { _, _, _ in reply }
        XCTAssertEqual(result.code, 0, result.stderr)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let diagnostics = try XCTUnwrap(object["diagnostics"] as? [[String: Any]])
        XCTAssertLessThanOrEqual(diagnostics.count, 6)
        XCTAssertEqual(diagnostics.count, Set(diagnostics.compactMap { $0["code"] as? String }).count)
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/doctor.json")
        let example = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
        XCTAssertEqual(object as NSDictionary, example)
        let schemaURL = path.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("cli-output-v1.schema.json")
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as? [String: Any])
        let definitions = try XCTUnwrap(schema["$defs"] as? [String: Any])
        let diagnostic = try XCTUnwrap(definitions["diagnostic"] as? [String: Any])
        let properties = try XCTUnwrap(diagnostic["properties"] as? [String: Any])
        let code = try XCTUnwrap(properties["code"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(code["enum"] as? [String])), Set(CLIDoctor.Code.allCases.map(\.rawValue)))
    }

    private enum PrivateError: Error { case secret }
    private struct Result { let code: Int32; let stdout: Data; let stderr: String }
    private func object(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }
    private func invoke(_ arguments: [String], environment: String? = "/tmp/supplied.grant",
                        readGrant: (String) throws -> String = { _ in "private-token" },
                        call: (CLIRequest, String, Duration?) throws -> CLIReply) -> Result {
        var stdout = Data()
        var stderr = ""
        let code = CLIClient.run(arguments, grantFromEnvironment: environment, readGrant: readGrant, call: call,
                                 write: { stdout.append($0) }, diagnose: { stderr += $0 },
                                 sleep: { _ in XCTFail("Doctor must not poll") })
        return Result(code: code, stdout: stdout, stderr: stderr)
    }
}

@MainActor
final class CLIDoctorCommandTests: LiveCaptureTestCase {
    func testRealCommandUsesOnlyShowForEveryFlagCombinationWithErrorFieldEnabled() async throws {
        var requests: [CLIRequest] = []
        let scope = CLIStatus(host: "api.example.test", state: "live", session: "share-1", mode: "allApps",
                              field: "error", expiresIn: 240, tlsFailure: nil)
        let transport = try CLITransport { request in
            requests.append(request)
            guard request.action == "show", request.ids.count == 1,
                  let id = request.ids.first, let bits = Int(id), (0..<8).contains(bits) else {
                return CLIReply(error: "invalidRequest")
            }
            return CLIReply(scope: scope, rows: [CLIRow(id: id, method: "POST", state: "decoded", status: 422,
                milliseconds: nil, app: "DO-NOT-PRINT\u{1b}[2J", mocked: bits & 1 != 0,
                mapped: bits & 2 != 0, streamed: bits & 4 != 0, sequence: 1)])
        }
        defer { transport.stop() }
        let invoke = try cliInvocation(grant: transport.grantPath) // Empty subprocess environment.
        var variants = Set<String>()
        for bits in 0..<8 {
            let result = try await invoke(["doctor", String(bits), "--json"])
            XCTAssertEqual(result.exit, 0)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let diagnostics = try XCTUnwrap(output["diagnostics"] as? [[String: Any]])
            XCTAssertEqual(diagnostics.compactMap { $0["code"] as? String },
                           ["readOnly", "live", "hostApprovalUnknown", "decoded"])
            let guidance = try XCTUnwrap(diagnostics.last?["guidance"] as? String)
            variants.insert(guidance)
            XCTAssertEqual(guidance.contains("error field unavailable even if enabled"), bits & 3 != 0)
            XCTAssertEqual(guidance.contains("Streamed uploads"), bits & 4 != 0)
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("DO-NOT-PRINT"))
        }
        XCTAssertEqual(variants.count, 8)
        XCTAssertEqual(requests.map(\.action), Array(repeating: "show", count: 8))
        XCTAssertEqual(requests.map(\.ids), (0..<8).map { [String($0)] })
    }

    func testRealCommandUsesExistingAuthenticatedReadsAndOmitsLabelsAndReplayIDs() async throws {
        var requests: [CLIRequest] = []
        let scope = CLIStatus(host: "api.parcel.test", state: "offline", session: "share-1", mode: "parcel",
                              field: nil, expiresIn: 240, tlsFailure: nil)
        let row = CLIRow(id: "row-1", method: "POST", state: "decoded", status: 422, milliseconds: 12,
                         app: "DO-NOT-PRINT", mocked: false, mapped: false, streamed: false,
                         sequence: 1, replayOf: "other-row")
        let transport = try CLITransport { request in
            requests.append(request)
            switch request.action {
            case "status": return CLIReply(scope: scope)
            case "show" where request.ids == [row.id]: return CLIReply(scope: scope, rows: [row])
            case "show" where request.ids == ["unsafe-row"]: return CLIReply(scope: scope, value: "DO-NOT-PRINT")
            default: return CLIReply(error: "invalidRequest")
            }
        }
        defer { transport.stop() }
        let invoke = try cliInvocation(grant: transport.grantPath)
        for arguments in [["doctor"], ["doctor", "row-1", "--json"]] {
            let result = try await invoke(arguments)
            XCTAssertEqual(result.exit, 0)
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            XCTAssertNotNil(value["diagnostics"])
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("DO-NOT-PRINT"))
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("other-row"))
            XCTAssertEqual(result.stdout.filter { $0 == 10 }.count, 1)
        }
        XCTAssertEqual(requests.map(\.action), ["status", "show"])
        XCTAssertEqual(requests.map(\.ids), [[], ["row-1"]])
        let normal = try await invoke(["flows", "show", "row-1"])
        XCTAssertEqual(normal.exit, 0)
        let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CLIReply(scope: scope, rows: [row]))) as? NSDictionary
        XCTAssertEqual(try JSONSerialization.jsonObject(with: normal.stdout) as? NSDictionary, expected)
        let unexpected = try await invoke(["doctor", "unsafe-row"])
        XCTAssertEqual(unexpected.exit, 7)
        XCTAssertTrue(unexpected.stdout.isEmpty)
        transport.stop()
        let revoked = try await invoke(["doctor"])
        XCTAssertEqual(revoked.exit, 3)
        XCTAssertTrue(revoked.stdout.isEmpty)
    }

    func testRealServiceAcceptsPausedOrdinaryAndMarkedProjectsAndAlternateParcelHost() async throws {
        let parcel = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try parcel.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: parcel, host: "other.example", allowsError: false)
        let parcelGrant = try XCTUnwrap(parcel.cliAccess?.grantPath)
        let parcelResult = try await cliInvocation(grant: parcelGrant)(["doctor"])
        XCTAssertEqual(parcelResult.exit, 0)
        let parcelOutput = try XCTUnwrap(JSONSerialization.jsonObject(with: parcelResult.stdout) as? [String: Any])
        XCTAssertEqual((parcelOutput["scope"] as? [String: Any])?["host"] as? String, "other.example")
        XCTAssertTrue((parcelOutput["rows"] as? [Any])?.isEmpty == true)
        parcel.quit()

        // Prepare HTTP-only scratch files; the fake peer declares HTTPS readiness.
        // No CA is loaded/generated, and no listener or traffic engine is launched.
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let http = try LocalProjectRequest(name: "Doctor fixture", http: "31443", https: "", upstreamCA: nil)
        let placeholder = try makeTemporaryDirectory(mode: 0o700).appending(path: "unused-ca")
        let https = try LocalProjectRequest(name: "Doctor fixture", http: "", https: "31443", upstreamCA: placeholder)
        let files = try LocalProjectFiles.prepare(http, engine: CaptureRuntime.embeddedEngine(), audit: false)
        let socket = try EventSocket()
        let session = capture.startForTesting(.localProject(https, files: files), socket: socket)
        let engine = try FakeEngine(path: socket.path)
        addTeardownBlock { @MainActor in
            if let run = capture.run { await capture.waitForStop(run) }
            engine.close()
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        }
        engine.send(WireLine.ready(session, #","mode":"localProject","listenerPort":40222"#))
        await eventually("synthetic project readiness") { capture.phase == .live }
        try CLIInspector.start(capture: capture, host: "127.0.0.1", allowsError: false)
        capture.receiveForTesting([
            FlowEvent(sessionID: session, type: .request, flowID: "request", method: "POST", url: "https://127.0.0.1:31443/"),
            FlowEvent(sessionID: session, type: .response, flowID: "request", status: 422)
        ])
        let ordinary = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(ordinary.reply(CLIRequest(action: "list")).rows.first?.id)
        // Inject a confirmed paused policy at the service boundary. No engine
        // policy mutation or routing change is performed by this test.
        capture.currentPolicy = .empty()
        capture.currentPolicy?.paused = true
        XCTAssertEqual(ordinary.reply(CLIRequest(action: "status")).scope?.state, "paused")
        for arguments in [["doctor"], ["doctor", alias]] {
            let result = try await cliInvocation(grant: ordinary.grantPath)(arguments)
            XCTAssertEqual(result.exit, 0)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
            let codes = (output["diagnostics"] as? [[String: Any]])?.compactMap { $0["code"] as? String }
            XCTAssertTrue(codes?.contains("paused") == true)
            XCTAssertTrue(codes?.contains("loopbackChecks") == true)
        }
        ordinary.revoke()
        try CLIInspector.startMarkedRuns(capture: capture)
        let markedGrant = try XCTUnwrap(capture.cliAccess?.grantPath)
        let marked = try await cliInvocation(grant: markedGrant)(["doctor"])
        XCTAssertEqual(marked.exit, 0)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: marked.stdout) as? [String: Any])
        let codes = (output["diagnostics"] as? [[String: Any]])?.compactMap { $0["code"] as? String }
        XCTAssertTrue(codes?.contains("paused") == true)
        XCTAssertTrue(codes?.contains("markedRuns") == true)
        let denied = try await cliInvocation(grant: markedGrant)(["doctor", alias])
        XCTAssertEqual(denied.exit, 5)
        XCTAssertTrue(denied.stdout.isEmpty)
    }
}
