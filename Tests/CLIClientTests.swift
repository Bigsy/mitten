import Darwin
import Synchronization
import XCTest
@testable import Mitten

final class CLIClientTests: XCTestCase {
    private let runID = "D2C5B42D-9DF6-4DA1-93F4-9387E70C4E74"
    private let marker = "E773C4EF-EEA3-4EEA-98FF-CBCE22271860"

    private func explanationRow(id: String? = nil, method: String = "POST", state: String = "pending",
                                status: Int? = nil, milliseconds: Double? = nil, app: String? = nil,
                                mocked: Bool = false) -> CLIRow {
        CLIRow(id: id ?? runID, method: method, state: state, status: status, milliseconds: milliseconds,
               app: app, mocked: mocked, mapped: false, streamed: false, sequence: 1)
    }

    private func explanationReply() -> CLIReply {
        CLIReply(scope: waitScope(), rows: [explanationRow()],
                 explanation: .init(decisions: [.init(phase: .request, action: .breakpoint, outcome: .held)],
                                    holdQueue: .init(state: .observed, phases: [.request])))
    }

    func testExplainGrammarAndOneReadPreserveExactAlias() throws {
        for alias in [runID, runID.lowercased()] {
            for suffix in [[], ["--json"]] {
                var calls = 0
                var reply = explanationReply()
                reply.rows = [explanationRow(id: alias)]
                let result = invoke(["flows", "explain", alias] + suffix, call: { request, grant in
                    calls += 1
                    XCTAssertEqual(grant, "fixture-token")
                    XCTAssertEqual(request.action, "flowExplain")
                    XCTAssertEqual(request.ids, [alias])
                    XCTAssertEqual(request.limit, 20)
                    XCTAssertNil(request.status)
                    XCTAssertNil(request.method)
                    XCTAssertNil(request.state)
                    XCTAssertNil(request.flag)
                    XCTAssertNil(request.cursor)
                    XCTAssertNil(request.field)
                    XCTAssertNil(request.runID)
                    XCTAssertNil(request.timeoutSeconds)
                    XCTAssertNil(request.operationID)
                    return reply
                })
                XCTAssertEqual(calls, 1)
                XCTAssertEqual(result.code, 0)
                XCTAssertTrue(result.stderr.isEmpty)
                XCTAssertEqual(try result.records().count, 1)
                XCTAssertEqual(try result.records().first?.rows.first?.id, alias)
                XCTAssertEqual(try result.records().first?.explanation, reply.explanation)
            }
        }
        let malformed = [["flows", "explain"], ["flows", "flowExplain", runID],
                         ["flows", "explain", "alias"], ["flows", "explain", runID + " "],
                         ["flows", "explain", String(runID.dropLast())], ["flows", "explain", runID, runID]]
        let options = [["--run", runID], ["--status", "4xx"], ["--method", "POST"], ["--state", "pending"],
                       ["--flag", "mocked"], ["--limit", "1"], ["--field", "error"], ["--timeout", "1s"],
                       ["--from", "now"], ["--jsonl"], ["--json", "--json"], ["--grant", "a", "--grant", "b"]]
        for arguments in malformed + options.map({ ["flows", "explain", runID] + $0 }) {
            let result = invoke(arguments, readGrant: { _ in XCTFail("Invalid grammar read a grant"); return "" })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testExplainErrorsAndTransportFailuresAreOneReadWithFixedDiagnostics() {
        for (error, code) in [("invalidRequest", 7), ("unsupportedVersion", 7), ("denied", 5), ("expired", 5),
                              ("staleSession", 6), ("notFound", 8), ("cursorLost", 7), ("staleRun", 7),
                              ("captureBusy", 7), ("PRIVATE-ERROR", 7)] {
            var calls = 0
            let result = invoke(["flows", "explain", runID], call: { _, _ in
                calls += 1
                return CLIReply(error: error)
            })
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(result.code, Int32(code), error)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.contains("PRIVATE-ERROR"))
            if code == 7 { XCTAssertEqual(result.stderr, "mitten: The running app returned an incompatible CLI response.\n") }
        }
        for failure: any Error in [CLITransport.Failure.invalidMessage, CLIExplain.InvalidReply(), POSIXError(.ECONNRESET)] {
            var calls = 0
            let result = invoke(["flows", "explain", runID], call: { _, _ in calls += 1; throw failure })
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(result.code, failure is POSIXError ? 4 : 7)
            XCTAssertTrue(result.stdout.isEmpty)
        }
        XCTAssertEqual(invoke(["flows", "explain", runID], environment: nil).code, 3)
        XCTAssertEqual(invoke(["flows", "explain", runID], readGrant: { _ in throw POSIXError(.EACCES) }).code, 3)
    }

    func testExplainRejectsContradictorySemanticRepliesBeforeErrorsOrOutput() throws {
        let valid = explanationReply()
        var variants: [CLIReply] = []
        func variant(_ edit: (inout CLIReply) -> Void) { var reply = valid; edit(&reply); variants.append(reply) }
        variant { $0.explanation = nil }
        variant { $0.version = 2 }
        variant { $0.rows = [] }
        variant { $0.rows.append($0.rows[0]) }
        variant { $0.rows = [self.explanationRow(id: self.runID.lowercased())] }
        variant { $0.rows[0].sequence = 0 }
        variant { $0.rows = [self.explanationRow(app: "PRIVATE-APP")] }
        variant { $0.rows[0].replayOf = self.marker }
        variant { $0.rows = [self.explanationRow(milliseconds: .infinity)] }
        variant { $0.rows = [self.explanationRow(milliseconds: -1)] }
        variant { $0.rows = [self.explanationRow(status: 200)] }
        variant { $0.rows = [self.explanationRow(method: "PRIVATE-METHOD")] }
        variant { $0.rows[0].state = "removed" }
        variant { $0.cursor = 0 }
        variant { $0.value = "PRIVATE-BODY" }
        variant { $0.truncated = true }
        variant { $0.run = .init(id: self.runID, state: "empty", matched: 0, pending: 0, reasons: []) }
        variant { $0.operation = .init(id: self.runID, action: "captureStart", state: "succeeded") }
        variant { $0.offer = .init(id: self.runID, state: "offered") }
        variant { $0.error = "denied" }
        for reply in variants {
            let result = invoke(["flows", "explain", runID], call: { _, _ in reply })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertEqual(result.stderr, "mitten: The running app returned an incompatible CLI response.\n")
        }
        for scope in [CLIStatus(host: "API.example.test", state: "live", session: "share", mode: "allApps", field: nil, expiresIn: 20, tlsFailure: nil),
                      CLIStatus(host: "api.example.test", state: "offline", session: "share", mode: "parcel", field: nil, expiresIn: 20, tlsFailure: nil),
                      CLIStatus(host: "api.example.test", state: "live", session: "share", mode: "project", field: nil, expiresIn: 20, tlsFailure: nil),
                      CLIStatus(host: "api.example.test", state: "live", session: "share", mode: "allApps", field: nil, expiresIn: 20, tlsFailure: nil, captureControl: false),
                      CLIStatus(host: "api.example.test", state: "live", session: "share", mode: "allApps", field: nil, expiresIn: 301, tlsFailure: nil)] {
            var reply = valid; reply.scope = scope
            XCTAssertThrowsError(try CLIExplain.validate(reply, id: runID))
        }
        for error in ["denied", "expired", "staleSession", "notFound", "invalidRequest", "unsupportedVersion"] {
            var reply = CLIReply(error: error); reply.value = "PRIVATE-ERROR-BODY"
            XCTAssertThrowsError(try CLIExplain.validate(reply, id: runID))
        }
    }

    func testExplainFiniteDecisionTableQueueShapesAndTLSLimits() throws {
        for phase in CLIExplanation.Phase.allCases {
            for action in CLIExplanation.Action.allCases {
                for outcome in CLIExplanation.Outcome.allCases {
                    let allowed = switch action {
                    case .mock: phase == .request && ["prepared", "unavailable"].contains(outcome.rawValue)
                    case .mapRemote: phase == .request && ["routed", "rejected", "failed"].contains(outcome.rawValue)
                    case .rewrite: ["rewritten", "skipped"].contains(outcome.rawValue)
                    case .breakpoint:
                        ["held", "continued", "aborted", "timedOut", "revoked", "clientClosed", "stopped", "stoppedAborted"].contains(outcome.rawValue)
                    }
                    var reply = explanationReply()
                    reply.explanation = .init(decisions: [.init(phase: phase, action: action, outcome: outcome)],
                                              holdQueue: .init(state: .unavailable, phases: nil))
                    XCTAssertEqual((try? CLIExplain.validate(reply, id: runID)) != nil, allowed,
                                   "\(phase) \(action) \(outcome)")
                }
            }
        }
        let request = CLIExplanation.Decision(phase: .request, action: .breakpoint, outcome: .held)
        let response = CLIExplanation.Decision(phase: .response, action: .breakpoint, outcome: .aborted)
        for decisions in [[], [request], [response], [request, response], [response, request], [request, request], [request, response, response]] {
            for queue in [CLIExplanation.HoldQueue(state: .unavailable, phases: nil),
                          .init(state: .unavailable, phases: []), .init(state: .observed, phases: nil),
                          .init(state: .observed, phases: []), .init(state: .observed, phases: [.request]),
                          .init(state: .observed, phases: [.response]), .init(state: .observed, phases: [.request, .response]),
                          .init(state: .observed, phases: [.response, .request]), .init(state: .observed, phases: [.request, .request])] {
                var reply = explanationReply()
                reply.explanation = .init(decisions: decisions, holdQueue: queue)
                let ordered = decisions == [] || decisions == [request] || decisions == [response] || decisions == [request, response]
                let validQueue = queue.state == .unavailable ? queue.phases == nil
                    : [[], [.request], [.response], [.request, .response]].contains(queue.phases ?? [.request, .request])
                XCTAssertEqual((try? CLIExplain.validate(reply, id: runID)) != nil, ordered && validQueue)
            }
        }
        for state in ["opaque", "opaqueClosed", "opaqueError"] {
            var reply = explanationReply()
            reply.rows = [explanationRow(method: "TLS", state: state)]
            XCTAssertThrowsError(try CLIExplain.validate(reply, id: runID))
            reply.explanation = .init(decisions: [], holdQueue: .init(state: .unavailable, phases: nil))
            XCTAssertNoThrow(try CLIExplain.validate(reply, id: runID))
            reply.rows = [explanationRow(method: "TLS", state: state, mocked: true)]
            XCTAssertThrowsError(try CLIExplain.validate(reply, id: runID))
        }
    }

    func testUnsolicitedExplanationIsRejectedOnEveryOtherRoute() {
        let commands = [["status"], ["doctor"], ["doctor", runID], ["capture", "status"],
                        ["capture", "start"], ["capture", "pause"], ["capture", "resume"], ["capture", "stop"],
                        ["flows", "list"], ["flows", "list", "--method", "POST"], ["flows", "list", "--flag", "mocked"],
                        ["flows", "show", runID], ["flows", "offer", runID], ["flows", "wait", runID, "--timeout", "1s"],
                        ["flows", "body", runID, "--field", "error"], ["flows", "diff", runID, marker],
                        ["flows", "watch", "--timeout", "1s"], ["flows", "watch", "--flag", "mapped", "--timeout", "1s"],
                        ["runs", "begin", "--timeout", "1s"], ["runs", "end", runID], ["runs", "cancel", runID],
                        ["flows", "list", "--run", runID]]
        for arguments in commands {
            for error in [nil, "denied"] as [String?] {
                var calls = 0
                let result = invoke(arguments, call: { _, _ in
                    calls += 1
                    return CLIReply(error: error, explanation: self.explanationReply().explanation)
                })
                XCTAssertEqual(calls, 1, "\(arguments)")
                XCTAssertEqual(result.code, 7, "\(arguments)")
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertFalse(result.stderr.contains("held"))
            }
        }
    }

    func testDocumentedJSONExamplesMatchSuccessfulStdout() throws {
        let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/cli-examples")
        func example(_ name: String) throws -> CLIReply {
            try JSONDecoder().decode(CLIReply.self, from: Data(contentsOf:
                examples.appendingPathComponent(name + ".json")))
        }
        func assertOutput(_ result: Result, _ replies: [CLIReply], file: StaticString = #filePath,
                          line: UInt = #line) throws {
            XCTAssertEqual(result.code, 0, file: file, line: line)
            XCTAssertTrue(result.stderr.isEmpty, file: file, line: line)
            let records = result.stdout.split(separator: 0x0a)
            XCTAssertEqual(records.count, replies.count, file: file, line: line)
            for (record, reply) in zip(records, replies) {
                let actual = try JSONSerialization.jsonObject(with: Data(record)) as? NSDictionary
                let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? NSDictionary
                XCTAssertEqual(actual, expected, file: file, line: line)
            }
        }
        let ready = try example("run-ready")
        let run = try XCTUnwrap(ready.run?.id)
        let cases: [(String, [String])] = [
            ("status", ["status", "--json"]),
            ("rows", ["flows", "list", "--json"]),
            ("body", ["flows", "body", "row-1", "--field", "error", "--json"]),
            ("run-ready", ["runs", "begin", "--timeout", "45s", "--json"]),
            ("run-partial", ["flows", "list", "--run", run, "--json"])
        ]
        for (name, arguments) in cases {
            let reply = try example(name)
            try assertOutput(invoke(arguments, call: { _, _ in reply }), [reply])
        }
        var control = try example("control")
        let controlled = invoke(["capture", "pause", "--json"], call: { request, _ in
            control.operation = CLICaptureOperation(id: request.operationID ?? "", action: "capturePause",
                                                    state: "succeeded")
            return control
        })
        try assertOutput(controlled, [control])

        let initial = try example("watch-ready")
        let changes = try example("watch-changes")
        var calls = 0
        let watched = invoke(["flows", "watch", "--from", "now", "--timeout", "1s", "--jsonl"],
                             call: { _, _ in
            calls += 1
            if calls == 1 { return initial }
            if calls == 2 { return changes }
            return CLIReply(scope: changes.scope, cursor: changes.cursor)
        })
        try assertOutput(watched, [initial, changes])
    }

    func testHelpAndInvalidArgumentsDoNotReadAGrant() {
        let help = invoke(["--help"], environment: nil)
        XCTAssertEqual(help.code, 0)
        let usage = String(decoding: help.stdout, as: UTF8.self)
        for entry in ["capture status", "capture start|pause|resume|stop", "flows watch", "runs begin",
                      "flows wait ID --timeout 1..60s [--json]",
                      "flows list [--status STATUS] [--method METHOD] [--state STATE]",
                      "flows watch [--status STATUS] [--method METHOD]",
                      "runs end", "runs cancel", "flows list --run", "X-Mitten-Run"] {
            XCTAssertTrue(usage.contains(entry), entry)
        }
        XCTAssertTrue(help.stderr.isEmpty)

        let invalid = [
            [String](),
            ["status", "--jsonl"],
            ["status", "--json", "--json"],
            ["status", "--grant", "--json"],
            ["flows", "status"],
            ["flows", "list", "--status", "622"],
            ["flows", "list", "--limit", "101"],
            ["flows", "show", "unexpected/identifier"],
            ["flows", "show", "flow-1", "--timeout", "1s"],
            ["flows", "wait", "flow-1"], ["flows", "wait", "--timeout", "1s"],
            ["flows", "wait", "flow-1", "flow-2", "--timeout", "1s"],
            ["flows", "wait", "unexpected/identifier", "--timeout", "1s"],
            ["flows", "wait", "flow-1", "--timeout", "0s"], ["flows", "wait", "flow-1", "--timeout", "61s"],
            ["flows", "wait", "flow-1", "--timeout", "1.5s"], ["flows", "wait", "flow-1", "--timeout", "2ss"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--timeout", "2s"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--jsonl"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--from", "now"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--status", "4xx"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--limit", "1"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--field", "error"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--run", runID],
            ["flows", "body", "flow", "--field", "password"],
            ["flows", "diff", "flow"],
            ["flows", "watch", "--timeout", "0"],
            ["flows", "watch", "--timeout", "61s"],
            ["flows", "watch", "--timeout", "2", "--json"],
            ["flows", "watch", "--timeout", "2", "--from", "past"],
            ["flows", "watch", "--timeout", "2", "--limit", "5"],
            ["flows", "replay", "flow"],
            ["runs"], ["runs", "list", runID],
            ["runs", "begin"], ["runs", "begin", "--timeout", "0s"], ["runs", "begin", "--timeout", "61s"],
            ["runs", "begin", "--timeout", "1.5s"], ["runs", "begin", "--timeout", "45ss"],
            ["runs", "begin", "--timeout", "45s", "--timeout", "1s"],
            ["runs", "begin", "--timeout", "45s", "--run", runID],
            ["runs", "begin", runID, "--timeout", "45s"], ["runs", "end"], ["runs", "end", runID, runID],
            ["runs", "end", "not-a-uuid"], ["runs", "end", runID + " "],
            ["runs", "end", runID, "--timeout", "1s"], ["runs", "cancel", runID, "--jsonl"],
            ["flows", "list", "--run"], ["flows", "list", "--run", "invalid"],
            ["flows", "list", runID, "--run", runID],
            ["flows", "list", "--run", runID, "--run", runID],
            ["flows", "list", "--run", runID, "--limit", "1"], ["flows", "list", "--run", runID, "--status", "4xx"],
            ["flows", "show", "flow-1", "--run", runID], ["flows", "runList", "--run", runID],
            ["flows", "runBegin", "--timeout", "1s"], ["status", "--run", runID]
        ]
        for arguments in invalid {
            let result = invoke(arguments, readGrant: { _ in
                XCTFail("Invalid arguments must be rejected before reading a grant")
                return "fixture-token"
            })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty, "\(arguments)")
            XCTAssertEqual(result.stderr, "mitten: Invalid arguments. See mitten --help.\n")
        }
    }

    func testOfferAcknowledgesOneSubmissionAndMatchesDocumentedShape() throws {
        let alias = UUID().uuidString
        var calls = 0
        let result = invoke(["flows", "offer", alias, "--json"], call: { request, _ in
            calls += 1
            XCTAssertEqual(request.action, "offer")
            XCTAssertEqual(request.ids, [alias])
            XCTAssertNotNil(request.operationID.flatMap(UUID.init(uuidString:)))
            return CLIReply(scope: self.waitScope(), offer: .init(id: request.operationID!, state: "offered"))
        })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.stderr.isEmpty)
        let reply = try XCTUnwrap(result.records().first)
        XCTAssertEqual(reply.offer?.state, "offered")
        XCTAssertTrue(reply.rows.isEmpty)
        let exampleURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/flows-offer.json")
        var documented = try JSONDecoder().decode(CLIReply.self, from: Data(contentsOf: exampleURL))
        let documentedResult = invoke(["flows", "offer", alias], call: { request, _ in
            documented.offer = .init(id: request.operationID!, state: "offered")
            return documented
        })
        XCTAssertEqual(documentedResult.code, 0)
        XCTAssertEqual(try documentedResult.records().first?.offer, documented.offer)
    }

    func testConflictingOfferReceiptsCannotBeTreatedAsDefiniteFailures() {
        let alias = UUID().uuidString
        for error in ["invalidRequest", "unsupportedVersion", "denied", "notFound"] {
            for arguments in [["flows", "offer", alias], ["status"], ["doctor"]] {
                var calls = 0
                let result = invoke(arguments, call: { request, _ in
                    calls += 1
                    return CLIReply(error: error, offer: .init(id: request.operationID ?? alias, state: "offered"))
                })
                XCTAssertEqual(calls, 1)
                XCTAssertEqual(result.code, 7)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertEqual(result.stderr.contains("outcome is unknown"), arguments.first == "flows")
                XCTAssertFalse(result.stderr.contains("does not support"))
            }
        }
        let legacy = invoke(["flows", "offer", alias], call: { _, _ in CLIReply(error: "invalidRequest") })
        XCTAssertEqual(legacy.code, 7)
        XCTAssertTrue(legacy.stderr.contains("does not support flows offer"))
        XCTAssertFalse(legacy.stderr.contains("outcome is unknown"))
        let unsupported = invoke(["flows", "offer", alias], call: { _, _ in CLIReply(error: "unsupportedVersion") })
        XCTAssertEqual(unsupported.code, 7)
        XCTAssertTrue(unsupported.stdout.isEmpty)
        XCTAssertTrue(unsupported.stderr.contains("protocol version"))
        XCTAssertFalse(unsupported.stderr.contains("outcome is unknown"))
        let mixed = invoke(["flows", "offer", alias], call: { _, _ in
            CLIReply(error: "unsupportedVersion", scope: self.waitScope())
        })
        XCTAssertEqual(mixed.code, 7)
        XCTAssertTrue(mixed.stdout.isEmpty)
        XCTAssertTrue(mixed.stderr.contains("outcome is unknown"))
    }

    func testOfferFailsClosedOnLegacyMalformedAndLostRepliesWithoutResubmission() throws {
        let alias = UUID().uuidString
        for reply in [CLIReply(error: "invalidRequest"), CLIReply(scope: waitScope()),
                      CLIReply(scope: waitScope(), offer: .init(id: UUID().uuidString, state: "offered"))] {
            let result = invoke(["flows", "offer", alias], call: { _, _ in reply })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
        }
        var calls = 0
        let lost = invoke(["flows", "offer", alias], call: { _, _ in
            calls += 1
            throw FixtureError.failed("disconnected")
        })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(lost.code, 4)
        XCTAssertTrue(lost.stdout.isEmpty)
        XCTAssertTrue(lost.stderr.contains("outcome is unknown"))
        for variant in 0..<6 {
            let result = invoke(["flows", "offer", alias], call: { request, _ in
                var reply = CLIReply(scope: self.waitScope(), offer: .init(id: request.operationID!, state: "offered"))
                switch variant {
                case 0: reply.rows = [self.waitRow("decoded")]
                case 1: reply.cursor = 1
                case 2: reply.value = "private"
                case 3: reply.truncated = true
                case 4: reply.offer = .init(id: request.operationID!, state: "opened")
                default: reply.scope = self.waitScope(state: "stopped", captureControl: true)
                }
                return reply
            })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertTrue(result.stderr.contains("outcome is unknown"))
        }
        for arguments in [["flows", "offer", "current"], ["flows", "offer", alias, alias],
                          ["flows", "offer", alias, "--status", "422"], ["flows", "offer", alias, "--jsonl"]] {
            XCTAssertEqual(invoke(arguments).code, 2)
        }
    }

    func testCaptureRejectsInvalidSyntaxBeforeReadingGrant() {
        let invalid = [
            ["capture"], ["capture", "result"], ["capture", "captureStart"], ["capture", "Start"],
            ["capture", "status", "start"], ["capture", "stop", runID], ["capture", "status", "--jsonl"],
            ["capture", "start", "--json", "--json"], ["capture", "start", "--host", "api.parcel.test"],
            ["capture", "pause", "--status", "4xx"], ["capture", "pause", "--limit", "20"],
            ["capture", "resume", "--timeout", "1s"], ["capture", "stop", "--from", "now"],
            ["capture", "stop", "--run", runID], ["capture", "status", "--field", "error"],
            ["capture", "start", "--grant"], ["capture", "start", "--grant", "/a", "--grant", "/b"],
            ["flows", "captureStart"], ["flows", "captureResult"], ["runs", "captureStart"]
        ]
        for arguments in invalid {
            let result = invoke(arguments, readGrant: { _ in
                XCTFail("Invalid capture arguments must be rejected before reading a grant")
                return "fixture-token"
            })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testExtendedFiltersRejectUnknownValuesAndUnsupportedCommandsBeforeReadingGrant() {
        let invalid = [
            ["flows", "list", "--method", "post"], ["flows", "list", "--method", "PRI"],
            ["flows", "list", "--state", "opaqueclosed"], ["flows", "list", "--state", "removed"],
            ["flows", "list", "--method", "POST", "--method", "GET"],
            ["flows", "list", "--state", "failed", "--state", "pending"],
            ["flows", "list", "--run", runID, "--method", "POST"],
            ["flows", "list", "--run", runID, "--state", "failed"],
            ["flows", "watch", "--timeout", "1s", "--state", "failed"],
            ["flows", "watch", "--timeout", "1s", "--method", "post"],
            ["flows", "show", "flow-1", "--method", "POST"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--method", "POST"],
            ["flows", "body", "flow-1", "--field", "error", "--state", "failed"],
            ["flows", "diff", "flow-1", "flow-2", "--state", "pending"],
            ["flows", "listFiltered", "--method", "POST"], ["flows", "watchFiltered", "--timeout", "1s"],
            ["status", "--method", "POST"], ["capture", "status", "--state", "failed"],
            ["capture", "start", "--method", "POST"], ["runs", "end", runID, "--method", "POST"]
        ]
        for arguments in invalid {
            let result = invoke(arguments, readGrant: { _ in
                XCTFail("Invalid filter arguments must be rejected before reading a grant")
                return "fixture-token"
            })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testCaptureStatusIsAnAliasOnLegacyAndControlGrants() throws {
        let marked = CLIStatus(host: "127.0.0.1", state: "live", session: "legacy-marked", mode: "project",
                               field: nil, expiresIn: 58, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443")
        let host = CLIStatus(host: "api.parcel.test", state: "live", session: "legacy-host", mode: "allApps",
                             field: "error", expiresIn: 30, tlsFailure: nil)
        let parcel = CLIStatus(host: "api.parcel.test", state: "offline", session: "legacy-parcel", mode: "parcel",
                               field: nil, expiresIn: 30, tlsFailure: nil)
        for scope in [marked, host, parcel, captureScope(state: "ready"), captureScope(state: "stopped")] {
            let reply = CLIReply(scope: scope)
            let alias = invoke(["--grant", "/tmp/capture.grant", "capture", "status", "--json"], readGrant: { path in
                XCTAssertEqual(path, "/tmp/capture.grant")
                return "fixture-token"
            }, call: { request, _ in
                XCTAssertEqual(request.action, "status")
                assertDefaultCaptureOptions(request)
                XCTAssertNil(request.operationID)
                return reply
            })
            let status = invoke(["status"], call: { _, _ in reply })
            XCTAssertEqual(alias.code, 0)
            XCTAssertEqual(alias.stdout, status.stdout)
            XCTAssertEqual(try alias.records().first?.scope?.captureControl, scope.captureControl)
            XCTAssertNil(try alias.records().first?.operation)
            XCTAssertTrue(alias.stderr.isEmpty)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: alias.stdout) as? [String: Any])
            XCTAssertNil(json["operation"])
            if scope.captureControl == nil {
                XCTAssertNil((json["scope"] as? [String: Any])?["captureControl"])
            }
        }
        for arguments in [["status"], ["capture", "status"]] {
            let result = invoke(arguments, call: { _, _ in
                CLIReply(scope: self.captureScope(state: "live"),
                         operation: CLICaptureOperation(id: self.runID, action: "captureStart", state: "succeeded"))
            })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testCaptureActionsMutateOnceAndPollOnlyTheSameOperationID() throws {
        let cases = [
            ("start", "captureStart", "starting", "live"),
            ("pause", "capturePause", "live", "paused"),
            ("resume", "captureResume", "paused", "live"),
            ("stop", "captureStop", "stopping", "stopped")
        ]
        var mutationIDs = Set<String>()
        for (verb, action, pending, confirmed) in cases {
            let start = ContinuousClock.now
            var time = start
            var actions: [String] = []
            var id: String?
            var output = Data()
            let code = CLIClient.run(["capture", verb, "--json"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture-token" }, call: { request, token, budget in
                XCTAssertTrue(output.isEmpty)
                XCTAssertEqual(token, "fixture-token")
                XCTAssertEqual(budget, .seconds(2))
                assertDefaultCaptureOptions(request)
                actions.append(request.action)
                let first = actions.count == 1
                if first { id = request.operationID }
                XCTAssertEqual(request.operationID, id)
                return CLIReply(scope: captureScope(state: first ? pending : confirmed, seconds: first ? 40 : 39),
                                operation: CLICaptureOperation(id: id ?? "", action: action,
                                                               state: first ? "pending" : "succeeded"))
            }, write: { output.append($0) }, diagnose: { XCTFail($0) }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, 0)
            XCTAssertEqual(actions, [action, "captureResult"])
            XCTAssertEqual(start.duration(to: time), .milliseconds(200))
            let operationID = try XCTUnwrap(id)
            XCTAssertNotNil(UUID(uuidString: operationID))
            XCTAssertTrue(mutationIDs.insert(operationID).inserted)
            let records = try Result(code: code, stdout: output, stderr: "").records()
            XCTAssertEqual(records.count, 1)
            let record = try XCTUnwrap(records.first)
            XCTAssertEqual(record.operation, CLICaptureOperation(id: operationID, action: action, state: "succeeded"))
            XCTAssertEqual(record.scope?.state, confirmed)
            XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("fixture-token"))
        }
    }

    func testCaptureErrorsStopWithoutRetryingOrPrintingServerText() {
        let cases: [(error: String, code: Int32)] = [
            ("denied", 5), ("expired", 5), ("staleSession", 6), ("staleOperation", 6),
            ("invalidRequest", 7), ("unsupportedVersion", 7), ("captureBusy", 8),
            ("captureUnavailable", 8), ("fixture-token\n\u{001b}[2J", 8)
        ]
        for (error, code) in cases {
            for duringPoll in [false, true] {
                var actions: [String] = []
                let result = invoke(["capture", "start"], call: { request, _ in
                    actions.append(request.action)
                    if duringPoll, actions.count == 1 {
                        return self.captureStartReply(request: request, state: "pending")
                    }
                    return CLIReply(error: error, value: "secret value")
                })
                XCTAssertEqual(actions, duringPoll ? ["captureStart", "captureResult"] : ["captureStart"])
                XCTAssertEqual(result.code, code, error)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertFalse(result.stderr.contains("fixture-token"))
                XCTAssertFalse(result.stderr.contains("secret value"))
                XCTAssertFalse(result.stderr.contains("\u{001b}"))
                if duringPoll { XCTAssertTrue(result.stderr.contains("capture status")) }
            }
        }
        let failed = invoke(["capture", "stop"], call: { request, _ in
            CLIReply(scope: self.captureScope(state: "failed"),
                     operation: CLICaptureOperation(id: request.operationID ?? "", action: "captureStop", state: "failed"))
        })
        XCTAssertEqual(failed.code, 8)
        XCTAssertTrue(failed.stdout.isEmpty)
        XCTAssertTrue(failed.stderr.contains("operation failed"))
    }

    func testCaptureDiscardsMalformedRepliesAndStopsOnStaleIdentity() {
        let row = CLIRow(id: "secret-row", method: "GET", state: "pending", status: nil, milliseconds: nil,
                         app: nil, mocked: false, mapped: false, streamed: false)
        let malformed: [(inout CLIReply) -> Void] = [
            { $0.version = 2 }, { $0.scope = nil }, { $0.operation = nil },
            { $0.scope?.captureControl = nil }, { $0.scope?.captureControl = false },
            { $0.scope?.runOrigin = "https://127.0.0.1:7443" },
            { $0.scope = self.captureScope(state: "live", host: "https://secret-host/path") },
            { $0.scope = self.captureScope(state: "live", host: "API.parcel.test") },
            { $0.scope = self.captureScope(state: "live", mode: "project") },
            { $0.scope = self.captureScope(state: "live", field: "secret-field") },
            { $0.scope = self.captureScope(state: "live", session: "") },
            { $0.scope = self.captureScope(state: "live", session: "secret\npath") },
            { $0.scope = self.captureScope(state: "live", seconds: -1) },
            { $0.scope = self.captureScope(state: "live", tlsFailure: "secret-tls") },
            { $0.scope = self.captureScope(state: "failed") }, { $0.scope = self.captureScope(state: "unknown") },
            { $0.operation = CLICaptureOperation(id: "secret-id", action: "captureStart", state: "succeeded") },
            { $0.operation = CLICaptureOperation(id: $0.operation?.id ?? "", action: "captureStop", state: "succeeded") },
            { $0.operation = CLICaptureOperation(id: $0.operation?.id ?? "", action: "captureStart", state: "secret-state") },
            { $0.operation = CLICaptureOperation(id: $0.operation?.id ?? "", action: "captureStart", state: "pending") },
            { $0.rows = [row] }, { $0.truncated = true }, { $0.cursor = 1 }, { $0.value = "secret-value" },
            { $0.run = CLIRunSummary(id: self.runID, state: "ready", marker: self.marker) }
        ]
        let stale: [(inout CLIReply) -> Void] = [
            { $0.scope = self.captureScope(state: "live", session: "different-session") },
            { $0.scope = self.captureScope(state: "live", host: "different.parcel.test") },
            { $0.scope = self.captureScope(state: "live", field: "error") },
            { $0.operation = CLICaptureOperation(id: self.runID, action: "captureStart", state: "succeeded") }
        ]
        for (edits, code) in [(malformed, Int32(7)), (stale, Int32(6))] {
            for edit in edits {
                var actions: [String] = []
                let result = invoke(["capture", "start"], call: { request, _ in
                    actions.append(request.action)
                    if actions.count == 1 { return self.captureStartReply(request: request, state: "pending") }
                    var reply = self.captureStartReply(request: request, state: "succeeded")
                    edit(&reply)
                    return reply
                })
                XCTAssertEqual(actions, ["captureStart", "captureResult"])
                XCTAssertEqual(result.code, code)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertTrue(result.stderr.contains("capture outcome is unknown"))
                XCTAssertFalse(result.stderr.contains("secret"))
                XCTAssertFalse(result.stderr.contains(marker))
            }
        }
    }

    func testCaptureLostReplyReportsUnknownAndNeverRetransmits() {
        for duringPoll in [false, true] {
            var actions: [String] = []
            let result = invoke(["capture", "start"], call: { request, token in
                actions.append(request.action)
                if duringPoll, actions.count == 1 { return self.captureStartReply(request: request, state: "pending") }
                throw FixtureError.failed(token)
            })
            XCTAssertEqual(actions, duringPoll ? ["captureStart", "captureResult"] : ["captureStart"])
            XCTAssertEqual(result.code, 4)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertTrue(result.stderr.contains("capture outcome is unknown"))
            XCTAssertTrue(result.stderr.contains("capture status"))
            XCTAssertFalse(result.stderr.contains("fixture-token"))
        }
    }

    func testCaptureListenerCannotSwitchToAllAppsWhilePolling() throws {
        for finalMode in ["proxyListener", "allApps"] {
            let result = invoke(["capture", "start", "--json"], call: { request, _ in
                let starting = request.action == "captureStart"
                var reply = self.captureStartReply(request: request, state: starting ? "pending" : "succeeded")
                reply.scope = self.captureScope(state: starting ? "starting" : "live",
                                                mode: starting ? "proxyListener" : finalMode)
                return reply
            })
            if finalMode == "proxyListener" {
                XCTAssertEqual(result.code, 0)
                XCTAssertEqual(try result.records().first?.scope?.mode, finalMode)
            } else {
                XCTAssertEqual(result.code, 6)
                XCTAssertTrue(result.stdout.isEmpty)
            }
        }
    }

    func testCaptureImmediateSuccessDoesNotPoll() throws {
        var actions: [String] = []
        let result = invoke(["capture", "start"], call: { request, _ in
            actions.append(request.action)
            return self.captureStartReply(request: request, state: "succeeded")
        })
        XCTAssertEqual(actions, ["captureStart"])
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(try result.records().map { $0.operation?.state }, ["succeeded"])
    }

    func testCaptureDeadlineIncludesExchangesAndRejectsLateSuccess() {
        for lateSuccess in [false, true] {
            let start = ContinuousClock.now
            var time = start
            var budgets: [Duration?] = []
            var output = Data()
            var diagnostic = ""
            let code = CLIClient.run(["capture", "start"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { request, _, budget in
                budgets.append(budget)
                XCTAssertEqual(request.action, budgets.count == 1 ? "captureStart" : "captureResult")
                time += .seconds(2)
                return captureStartReply(request: request, state: budgets.count == 10 && lateSuccess ? "succeeded" : "pending")
            }, write: { output.append($0) }, diagnose: { diagnostic = $0 }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, 8)
            XCTAssertEqual(budgets, Array(repeating: .seconds(2), count: 9) + [.milliseconds(200)])
            XCTAssertTrue(output.isEmpty)
            XCTAssertTrue(diagnostic.contains("Timed out"))
            XCTAssertTrue(diagnostic.contains("capture status"))
        }
    }

    func testCapturePendingAtDeadlineDoesNotStartAnotherExchange() {
        var time = ContinuousClock.now
        var calls = 0
        let code = CLIClient.run(["capture", "start"], grantFromEnvironment: "/grant",
                                 readGrant: { _ in "fixture" }, call: { request, _, _ in
            calls += 1
            return captureStartReply(request: request, state: "pending")
        }, write: { _ in XCTFail("A pending reply must not be written") }, diagnose: { _ in },
           now: { time }, sleep: { _ in time += .seconds(20) })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(code, 8)
    }

    @MainActor
    func testCaptureFinalPollStopsWaitingOnRealTransportAtTheDeadline() async throws {
        let cliFinished = DispatchSemaphore(value: 0)
        var requests: [CLIRequest] = []
        let transport = try CLITransport { request in
            requests.append(request)
            let first = requests.count == 1
            if !first {
                XCTAssertEqual(cliFinished.wait(timeout: .now() + .milliseconds(1700)), .success)
            }
            return CLIReply(scope: CLIStatus(host: "api.parcel.test", state: first ? "starting" : "live",
                                             session: "fixture-session", mode: "allApps", field: nil, expiresIn: 12,
                                             tlsFailure: nil, captureControl: true),
                            operation: CLICaptureOperation(id: request.operationID ?? "", action: "captureStart",
                                                           state: first ? "pending" : "succeeded"))
        }
        defer { transport.stop() }
        let path = transport.grantPath
        let result = await offMain {
            defer { cliFinished.signal() }
            var output = Data()
            var diagnostic = ""
            var elapsed = Duration.zero
            let code = CLIClient.run(["capture", "start"], grantFromEnvironment: path,
                                     readGrant: CLITransport.readGrant, write: { output.append($0) },
                                     diagnose: { diagnostic.append($0) }, now: { .now + elapsed },
                                     sleep: { _ in elapsed += .seconds(19) })
            return Result(code: code, stdout: output, stderr: diagnostic)
        }
        XCTAssertEqual(requests.map(\.action), ["captureStart", "captureResult"])
        XCTAssertNotNil(requests.first?.operationID)
        XCTAssertEqual(requests.first?.operationID, requests.last?.operationID)
        XCTAssertEqual(result.code, 8)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertTrue(result.stderr.contains("Timed out"))
    }

    func testSingleCommandsSendExpectedRequests() throws {
        let commands: [(arguments: [String], action: String, ids: [String], status: String?, limit: Int, field: String?)] = [
            (["status", "--json"], "status", [], nil, 20, nil),
            (["flows", "list", "--limit", "5", "--status", "4xx"], "list", [], "4xx", 5, nil),
            (["flows", "show", "flow-1"], "show", ["flow-1"], nil, 20, nil),
            (["flows", "body", "flow-1", "--field", "error"], "body", ["flow-1"], nil, 20, "error"),
            (["flows", "diff", "flow-1", "flow-2"], "diff", ["flow-1", "flow-2"], nil, 20, nil)
        ]
        for command in commands {
            let result = invoke(command.arguments + ["--grant", "/tmp/private fixture/grant"],
                                readGrant: { path in
                XCTAssertEqual(path, "/tmp/private fixture/grant")
                return "fixture-token"
            }, call: { request, grant in
                XCTAssertEqual(grant, "fixture-token")
                XCTAssertEqual(request.version, 1)
                XCTAssertEqual(request.action, command.action)
                XCTAssertEqual(request.ids, command.ids)
                XCTAssertEqual(request.status, command.status)
                XCTAssertNil(request.method)
                XCTAssertNil(request.state)
                XCTAssertEqual(request.limit, command.limit)
                XCTAssertEqual(request.field, command.field)
                XCTAssertNil(request.cursor)
                XCTAssertNil(request.runID)
                XCTAssertNil(request.timeoutSeconds)
                XCTAssertNil(request.operationID)
                return CLIReply()
            })
            XCTAssertEqual(result.code, 0)
            XCTAssertTrue(result.stderr.isEmpty)
            XCTAssertEqual(try result.records().map(\.version), [1])
        }
    }

    func testListUsesTheExtendedActionForMethodOrStateFilters() throws {
        let commands: [(options: [String], method: String?, state: String?, status: String?)] = [
            (["--method", "POST"], "POST", nil, nil),
            (["--state", "decoded"], nil, "decoded", nil),
            (["--method", "POST", "--state", "decoded", "--status", "4xx"], "POST", "decoded", "4xx")
        ]
        let row = waitRow("decoded")
        for command in commands {
            let result = invoke(["flows", "list", "--limit", "1"] + command.options, call: { request, _ in
                XCTAssertEqual(request.action, "listFiltered")
                XCTAssertEqual(request.version, 1)
                XCTAssertTrue(request.ids.isEmpty)
                XCTAssertEqual(request.method, command.method)
                XCTAssertEqual(request.state, command.state)
                XCTAssertEqual(request.status, command.status)
                XCTAssertEqual(request.limit, 1)
                XCTAssertNil(request.cursor)
                return CLIReply(rows: [row], cursor: 2)
            })
            XCTAssertEqual(result.code, 0)
            XCTAssertTrue(result.stderr.isEmpty)
            XCTAssertEqual(try result.records().flatMap(\.rows), [row])
        }
    }

    func testMethodWatchRepeatsItsFiltersAndKeepsMatchingRemovals() throws {
        let row = waitRow("decoded")
        var removed = row
        removed.state = "removed"
        var cursors: [Int?] = []
        let result = invoke(["flows", "watch", "--method", "POST", "--status", "4xx", "--timeout", "1s"], call: { request, _ in
            XCTAssertEqual(request.action, "watchFiltered")
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.status, "4xx")
            XCTAssertNil(request.state)
            XCTAssertNil(request.timeoutSeconds)
            cursors.append(request.cursor)
            switch cursors.count {
            case 1: return CLIReply(cursor: 1)
            case 2: return CLIReply(rows: [row], cursor: 3)
            default: return CLIReply(rows: [removed], cursor: 4)
            }
        })
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.stderr.isEmpty)
        XCTAssertEqual(cursors, [nil, 1, 3])
        XCTAssertEqual(try result.records().map(\.rows), [[], [row], [removed]])
    }

    func testExtendedFiltersFailClosedOnUnsupportedOrInconsistentReplies() {
        let terminal = waitRow("decoded")
        let pending = waitRow("pending")
        let queries = [["flows", "list", "--state", "decoded"], ["flows", "watch", "--method", "GET", "--timeout", "1s"]]
        for query in queries {
            var calls = 0
            let old = invoke(query, call: { _, _ in
                calls += 1
                return CLIReply(error: "invalidRequest")
            })
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(old.code, 7)
            XCTAssertTrue(old.stdout.isEmpty)
            XCTAssertEqual(old.stderr, "mitten: The running app does not support method or state filters.\n")

            let wrongRow = query[1] == "list" ? pending : terminal
            let inconsistent = invoke(query, call: { _, _ in CLIReply(rows: [wrongRow], cursor: 7) })
            XCTAssertEqual(inconsistent.code, 7)
            XCTAssertTrue(inconsistent.stdout.isEmpty)
            XCTAssertEqual(inconsistent.stderr, "mitten: The running app returned an incompatible CLI response.\n")
        }
        let unexpected = [
            CLIReply(rows: [terminal], value: "withheld"),
            CLIReply(scope: waitScope(mode: "project", runOrigin: "https://127.0.0.1:4317"), rows: [terminal])
        ]
        for reply in unexpected {
            let result = invoke(["flows", "list", "--method", "POST"], call: { _, _ in reply })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
        }
        let legacy = invoke(["flows", "list", "--status", "4xx"], call: { _, _ in CLIReply(error: "invalidRequest") })
        XCTAssertEqual(legacy.code, 8)
        XCTAssertTrue(legacy.stdout.isEmpty)
        XCTAssertEqual(legacy.stderr, "mitten: Mitten rejected the CLI request.\n")
    }

    func testFlagParserRejectsBadValuesDuplicatesAndEveryOtherCommandBeforeGrantRead() {
        let invalid = [
            ["flows", "list", "--flag", "Mocked"], ["flows", "list", "--flag", "false"],
            ["flows", "list", "--flag", "mocked,mapped"], ["flows", "list", "--flag"],
            ["flows", "list", "--flag", "mocked", "--flag", "mocked"],
            ["flows", "watch", "--flag", "mapped", "--flag", "streamed", "--timeout", "1s"],
            ["flows", "watch", "--flag", "mapped", "--state", "decoded", "--timeout", "1s"],
            ["flows", "listFlagged", "--flag", "mocked"], ["flows", "watchFlagged", "--flag", "mapped", "--timeout", "1s"],
            ["flows", "list", "--run", runID, "--flag", "mocked"],
            ["status", "--flag", "mocked"], ["doctor", "--flag", "mocked"],
            ["flows", "show", "flow-1", "--flag", "mocked"],
            ["flows", "wait", "flow-1", "--timeout", "1s", "--flag", "mocked"],
            ["flows", "offer", runID, "--flag", "mocked"],
            ["flows", "diff", "a", "b", "--flag", "mapped"],
            ["flows", "body", "a", "--field", "error", "--flag", "mapped"],
            ["runs", "begin", "--timeout", "1s", "--flag", "mocked"],
            ["runs", "end", runID, "--flag", "mocked"], ["runs", "cancel", runID, "--flag", "mocked"]
        ] + ["status", "start", "pause", "resume", "stop"].map { ["capture", $0, "--flag", "mocked"] }
        for arguments in invalid {
            let result = invoke(arguments, readGrant: { _ in XCTFail("Invalid arguments read a grant"); return "fixture" })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty)
        }
        let help = String(decoding: invoke(["--help"], environment: nil).stdout, as: UTF8.self)
        for phrase in ["[--flag FLAG]", "mocked, mapped or streamed", "False does not prove", "no state filter"] {
            XCTAssertTrue(help.contains(phrase))
        }
    }

    private func flaggedRow(_ flag: String, state: String = "decoded") -> CLIRow {
        CLIRow(id: "flag-row", method: "POST", state: state, status: state == "pending" ? nil : 422,
               milliseconds: nil, app: "Parcel", mocked: flag == "mocked", mapped: flag == "mapped",
               streamed: flag == "streamed", sequence: 1)
    }

    func testFlagActionsRequireCorrectPositiveFlagAndPreserveV1Output() throws {
        for flag in CLIRow.filterFlags.sorted() {
            for mixed in [false, true] {
                let row = flaggedRow(flag)
                let args = ["flows", "list", "--flag", flag, "--limit", "1"] +
                    (mixed ? ["--method", "POST", "--state", "decoded", "--status", "4xx"] : [])
                let result = invoke(args, call: { request, _ in
                    XCTAssertEqual(request.action, "listFlagged")
                    XCTAssertEqual(request.flag, flag)
                    XCTAssertEqual(request.method, mixed ? "POST" : nil)
                    XCTAssertEqual(request.status, mixed ? "4xx" : nil)
                    XCTAssertEqual(request.state, mixed ? "decoded" : nil)
                    XCTAssertNil(request.runID)
                    return CLIReply(scope: self.waitScope(), rows: [row], cursor: 7)
                })
                XCTAssertEqual(result.code, 0)
                let reply = try XCTUnwrap(result.records().first)
                XCTAssertEqual(reply.rows, [row])
                let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
                XCTAssertEqual(Set(root.keys), ["version", "scope", "rows", "cursor", "truncated"])
                let projected = try XCTUnwrap((root["rows"] as? [[String: Any]])?.first)
                XCTAssertEqual(Set(projected.keys), ["id", "method", "state", "status", "app", "mocked", "mapped", "streamed", "sequence"])

                for wrong in CLIRow.filterFlags.subtracting([flag]) {
                    let rejected = invoke(args, call: { _, _ in
                        CLIReply(scope: self.waitScope(), rows: [self.flaggedRow(wrong)], cursor: 7)
                    })
                    XCTAssertEqual(rejected.code, 7)
                    XCTAssertTrue(rejected.stdout.isEmpty)
                }
            }
        }
    }

    func testFlagWatchReadinessOrderMembershipAndNoRetry() throws {
        for flag in CLIRow.filterFlags.sorted() {
            let row = flaggedRow(flag)
            var removed = row
            removed.state = "removed"
            var cursors: [Int?] = []
            let result = invoke(["flows", "watch", "--flag", flag, "--method", "POST", "--status", "422", "--timeout", "1s"], call: { request, _ in
                XCTAssertEqual(request.action, "watchFlagged")
                XCTAssertEqual(request.flag, flag)
                XCTAssertEqual(request.status, "422")
                XCTAssertEqual(request.method, "POST")
                cursors.append(request.cursor)
                let rows = cursors.count == 1 ? [] : cursors.count == 2 ? [row, removed, row] : [removed]
                return CLIReply(scope: self.waitScope(), rows: rows, cursor: cursors.count == 1 ? 10 : cursors.count == 2 ? 13 : 14)
            })
            XCTAssertEqual(result.code, 0)
            XCTAssertEqual(cursors, [nil, 10, 13])
            XCTAssertEqual(try result.records().map(\.rows), [[], [row, removed, row], [removed]])
        }
    }

    func testFlagCommandsFailClosedOnLegacyDeniedAndMalformedReplies() {
        for verb in ["list", "watch"] {
            let args = ["flows", verb, "--flag", "mocked"] + (verb == "watch" ? ["--timeout", "1s"] : [])
            var corruptCalls = 0
            let corrupt = invoke(args, call: { _, _ in
                corruptCalls += 1
                throw CLITransport.Failure.invalidMessage
            })
            XCTAssertEqual(corrupt.code, 7)
            XCTAssertEqual(corruptCalls, 1)
            XCTAssertTrue(corrupt.stdout.isEmpty)
            for (error, code) in [("invalidRequest", Int32(7)), ("denied", 5), ("expired", 5), ("cursorLost", 6)] {
                var calls = 0
                let result = invoke(args, call: { _, _ in calls += 1; return CLIReply(error: error) })
                XCTAssertEqual(result.code, code)
                XCTAssertEqual(calls, 1)
                XCTAssertTrue(result.stdout.isEmpty)
                if error == "invalidRequest" { XCTAssertTrue(result.stderr.contains("does not support flag filters")) }
            }
        }
        let row = flaggedRow("mocked")
        var removed = row
        removed.state = "removed"
        let invalid = [
            CLIReply(rows: [row], cursor: 1), CLIReply(scope: waitScope(), rows: [row]),
            CLIReply(scope: waitScope(), rows: [row], cursor: -1),
            CLIReply(scope: waitScope(), rows: [row], cursor: 1, value: "withheld"),
            CLIReply(scope: waitScope(runOrigin: "https://127.0.0.1:3443"), rows: [row], cursor: 1),
            CLIReply(scope: waitScope(), rows: [removed], cursor: 1),
            CLIReply(scope: waitScope(), rows: [row, row], cursor: 1),
            CLIReply(error: "denied", scope: waitScope(), rows: [row], cursor: 1)
        ]
        for reply in invalid {
            let result = invoke(["flows", "list", "--flag", "mocked"], call: { _, _ in reply })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
        }
        for defect in 0...4 {
            var calls = 0
            let result = invoke(["flows", "watch", "--flag", "mocked", "--timeout", "1s"], call: { _, _ in
                calls += 1
                if calls == 1 { return CLIReply(scope: self.waitScope(), cursor: 1) }
                switch defect {
                case 0: return CLIReply(scope: self.waitScope(), rows: [self.flaggedRow("mapped")], cursor: 2)
                case 1: return CLIReply(scope: self.waitScope(session: "other-session"), rows: [row], cursor: 2)
                case 2: return CLIReply(scope: self.waitScope(), rows: [row], cursor: 2, truncated: true)
                case 3: return CLIReply(scope: self.waitScope(), rows: [row, row], cursor: 2)
                default: return CLIReply(scope: self.waitScope(), cursor: 300)
                }
            })
            XCTAssertEqual(result.code, 7)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(try? result.records().count, 1)
        }
    }

    func testMarkedRunReadinessAndTerminalCommandsSendOnlyTheirOwnFields() throws {
        let scope = CLIStatus(host: "127.0.0.1", state: "live", session: "fixture-session", mode: "project",
                              field: nil, expiresIn: 18, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443")
        let ready = CLIRunSummary(id: runID, state: "ready", marker: marker, expiresIn: 18)
        let partial = CLIRunSummary(id: runID, state: "partial", matched: 1, pending: 1, reasons: ["timeout", "pending"])
        let empty = CLIRunSummary(id: runID, state: "empty")
        let cancelled = CLIRunSummary(id: runID, state: "cancelled")
        let row = CLIRow(id: "flow-1", method: "POST", state: "pending", status: nil, milliseconds: nil,
                         app: nil, mocked: false, mapped: false, streamed: false)
        let commands: [(arguments: [String], action: String, reply: CLIReply)] = [
            (["runs", "begin", "--timeout", "45s"], "runBegin", CLIReply(scope: scope, run: ready)),
            (["runs", "end", runID], "runEnd", CLIReply(run: empty)),
            (["runs", "end", runID], "runEnd", CLIReply(run: empty)),
            (["runs", "cancel", runID], "runCancel", CLIReply(run: cancelled)),
            (["runs", "cancel", runID], "runCancel", CLIReply(run: partial)),
            (["flows", "list", "--run", runID.lowercased()], "runList", CLIReply(rows: [row], run: partial)),
            (["flows", "list", "--run", runID], "runList", CLIReply(run: cancelled))
        ]
        for command in commands {
            var calls = 0
            let result = invoke(command.arguments + ["--json", "--grant", "/tmp/run.grant"], readGrant: { path in
                XCTAssertEqual(path, "/tmp/run.grant")
                return "fixture-token"
            }, call: { request, grant in
                calls += 1
                XCTAssertEqual(grant, "fixture-token")
                XCTAssertEqual(request.version, 1)
                XCTAssertEqual(request.action, command.action)
                XCTAssertEqual(request.runID, command.action == "runBegin" ? nil : command.arguments.last)
                XCTAssertEqual(request.timeoutSeconds, command.action == "runBegin" ? 45 : nil)
                XCTAssertTrue(request.ids.isEmpty)
                XCTAssertEqual(request.limit, 20)
                XCTAssertNil(request.status)
                XCTAssertNil(request.cursor)
                XCTAssertNil(request.field)
                XCTAssertNil(request.operationID)
                return command.reply
            })
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(result.code, 0, "\(command.arguments)")
            XCTAssertTrue(result.stderr.isEmpty)
            let records = try result.records()
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.scope?.runOrigin, command.reply.scope?.runOrigin)
            XCTAssertEqual(records.first?.run, command.reply.run)
            XCTAssertEqual(records.first?.rows, command.reply.rows)
        }
    }

    func testRunRepliesWithMismatchedReadinessOrSummaryAreNeverPrinted() {
        let ready = CLIRunSummary(id: runID, state: "ready", marker: marker, expiresIn: 12)
        let observed = CLIRunSummary(id: runID, state: "observed", matched: 1)
        let scope = CLIStatus(host: "127.0.0.1", state: "live", session: "fixture-session", mode: "project",
                              field: nil, expiresIn: 25, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443")
        let unsafeScope = CLIStatus(host: "127.0.0.1", state: "live", session: "fixture-session", mode: "project",
                                    field: nil, expiresIn: 25, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443/path")
        let cases: [(arguments: [String], replies: [CLIReply])] = [
            (["runs", "begin", "--timeout", "12s"], [
                CLIReply(),
                CLIReply(run: observed),
                CLIReply(run: ready),
                CLIReply(scope: scope, value: "unexpected", run: ready),
                CLIReply(scope: unsafeScope, run: ready),
                CLIReply(scope: scope, run: CLIRunSummary(id: "bad", state: "ready", marker: marker, expiresIn: 12)),
                CLIReply(scope: scope, run: CLIRunSummary(id: runID, state: "ready", expiresIn: 12)),
                CLIReply(scope: scope, run: CLIRunSummary(id: runID, state: "ready", marker: "not-uuid", expiresIn: 12)),
                CLIReply(scope: scope, run: CLIRunSummary(id: runID, state: "ready", marker: marker + "\u{0}", expiresIn: 12)),
                CLIReply(scope: scope, run: CLIRunSummary(id: runID, state: "ready", marker: runID.lowercased(), expiresIn: 12)),
                CLIReply(scope: scope, run: CLIRunSummary(id: runID, state: "ready", marker: marker, expiresIn: 13))
            ]),
            (["runs", "end", runID], [
                CLIReply(run: ready),
                CLIReply(run: CLIRunSummary(id: marker, state: "draining")),
                CLIReply(run: CLIRunSummary(id: runID, state: "observed", marker: marker)),
                CLIReply(run: CLIRunSummary(id: runID, state: "unknown"))
            ]),
            (["runs", "cancel", runID], [CLIReply(run: CLIRunSummary(id: runID, state: "draining"))]),
            (["flows", "list", "--run", runID], [
                CLIReply(run: CLIRunSummary(id: runID, state: "draining")),
                CLIReply(run: CLIRunSummary(id: marker, state: "observed"))
            ]),
            (["status"], [CLIReply(run: ready)])
        ]
        for item in cases {
            for reply in item.replies {
                var calls = 0
                let result = invoke(item.arguments, call: { _, _ in
                    calls += 1
                    return reply
                })
                XCTAssertEqual(calls, 1, "\(item.arguments)")
                XCTAssertEqual(result.code, 7, "\(item.arguments)")
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertFalse(result.stderr.contains(marker))
            }
        }
    }

    func testReadinessCanReportLessThanOneSecondRemaining() throws {
        let scope = CLIStatus(host: "127.0.0.1", state: "live", session: "fixture-session", mode: "project",
                              field: nil, expiresIn: 1, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443")
        let ready = CLIRunSummary(id: runID, state: "ready", marker: marker, expiresIn: 0)
        let result = invoke(["runs", "begin", "--timeout", "1s"], call: { _, _ in CLIReply(scope: scope, run: ready) })
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(try result.records().map(\.run), [ready])
    }

    func testRunBeginRequiresLiveProjectReadiness() {
        let ready = CLIRunSummary(id: runID, state: "ready", marker: marker, expiresIn: 45)
        for state in ["offline", "paused"] {
            let scope = CLIStatus(host: "127.0.0.1", state: state, session: "fixture-session", mode: "project",
                                  field: nil, expiresIn: 50, tlsFailure: nil, runOrigin: "https://127.0.0.1:7443")
            let result = invoke(["runs", "begin", "--timeout", "45s"], call: { _, _ in
                CLIReply(scope: scope, run: ready)
            })
            XCTAssertEqual(result.code, 7)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.contains(marker))
        }
    }

    func testRunListRejectsInconsistentEvidenceAndPrintsValidCappedSummary() throws {
        let rows = (1...100).map { index in
            CLIRow(id: "flow-\(index)", method: "POST", state: "decoded", status: 201, milliseconds: nil,
                   app: nil, mocked: false, mapped: false, streamed: false, sequence: index)
        }
        var pendingRow = rows[0]
        pendingRow.state = "pending"
        let invalid = [
            CLIReply(rows: rows, truncated: true, run: CLIRunSummary(id: runID, state: "observed", matched: 101)),
            CLIReply(rows: rows, run: CLIRunSummary(id: runID, state: "observed", matched: 101)),
            CLIReply(rows: rows, truncated: true,
                     run: CLIRunSummary(id: runID, state: "partial", matched: 101, reasons: ["evicted"])),
            CLIReply(rows: rows, run: CLIRunSummary(id: runID, state: "partial", matched: 100)),
            CLIReply(rows: rows, run: CLIRunSummary(id: runID, state: "partial", matched: 100, pending: 1,
                                                    reasons: ["timeout"])),
            CLIReply(run: CLIRunSummary(id: runID, state: "partial", matched: 1, pending: 1, reasons: ["pending"])),
            CLIReply(rows: [pendingRow], run: CLIRunSummary(id: runID, state: "observed", matched: 1)),
            CLIReply(rows: rows, run: CLIRunSummary(id: runID, state: "cancelled", matched: 100)),
            CLIReply(run: CLIRunSummary(id: runID, state: "observed", matched: 1)),
            CLIReply(run: CLIRunSummary(id: runID, state: "empty", matched: 1))
        ]
        let arguments = ["flows", "list", "--run", runID]
        for reply in invalid {
            let result = invoke(arguments, call: { _, _ in reply })
            XCTAssertEqual(result.code, 7, "\(String(describing: reply.run))")
            XCTAssertTrue(result.stdout.isEmpty)
        }
        let valid = [
            CLIReply(rows: rows, truncated: true,
                     run: CLIRunSummary(id: runID, state: "partial", matched: 101, reasons: ["limit"])),
            CLIReply(rows: rows, run: CLIRunSummary(id: runID, state: "observed", matched: 100)),
            CLIReply(run: CLIRunSummary(id: runID, state: "cancelled", matched: 101))
        ]
        for reply in valid {
            let result = invoke(arguments, call: { _, _ in reply })
            XCTAssertEqual(result.code, 0)
            XCTAssertTrue(result.stderr.isEmpty)
            let record = try XCTUnwrap(result.records().first)
            XCTAssertEqual(record.run, reply.run)
            XCTAssertEqual(record.rows, reply.rows)
            XCTAssertEqual(record.truncated, reply.truncated)
        }
    }

    func testMarkedRunErrorsAreExplicitAndDoNotRetryOrFallBack() {
        for (error, code, message) in [
            ("invalidRequest", Int32(7), "does not support this marked run command"),
            ("unsupportedVersion", Int32(7), "incompatible CLI response"),
            ("denied", Int32(5), "grant does not allow this access"),
            ("staleRun", Int32(6), "no longer has the requested marked run"),
            ("runBusy", Int32(8), "marked run is still open or draining")
        ] {
            for (arguments, action) in [
                (["runs", "begin", "--timeout", "1s"], "runBegin"),
                (["runs", "cancel", runID], "runCancel"),
                (["flows", "list", "--run", runID], "runList")
            ] {
                var actions: [String] = []
                let result = invoke(arguments, call: { request, _ in
                    actions.append(request.action)
                    return CLIReply(error: error)
                })
                XCTAssertEqual(actions, [action])
                XCTAssertEqual(result.code, code)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertTrue(result.stderr.contains(message))
            }
        }
    }

    func testRunEndPollsTheSameIDAndPrintsOnlyTheTerminalResult() throws {
        var time = ContinuousClock.now
        var budgets: [Duration?] = []
        var output = Data()
        let partial = CLIRunSummary(id: runID, state: "partial", matched: 3, pending: 1, reasons: ["pending"])
        let code = CLIClient.run(["runs", "end", runID], grantFromEnvironment: "/grant",
                                 readGrant: { _ in "fixture" }, call: { request, _, budget in
            XCTAssertEqual(request.action, "runEnd")
            XCTAssertEqual(request.runID, runID)
            XCTAssertNil(request.cursor)
            XCTAssertTrue(output.isEmpty)
            budgets.append(budget)
            return CLIReply(run: budgets.count < 3 ? CLIRunSummary(id: runID, state: "draining") : partial)
        }, write: { output.append($0) }, diagnose: { XCTFail($0) }, now: { time }, sleep: { time += $0 })
        XCTAssertEqual(code, 0)
        XCTAssertEqual(budgets, [.seconds(7), .milliseconds(6800), .milliseconds(6600)])
        XCTAssertEqual(try Result(code: code, stdout: output, stderr: "").records().map(\.run), [partial])
    }

    func testRunEndDeadlineIncludesExchangesAndRejectsAReplyArrivingAfterIt() {
        for finalState in ["draining", "observed"] {
            let start = ContinuousClock.now
            var time = start
            var budgets: [Duration?] = []
            var output = Data()
            var diagnostic = ""
            let code = CLIClient.run(["runs", "end", runID], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, budget in
                budgets.append(budget)
                time += .seconds(2)
                let state = budgets.count < 4 ? "draining" : finalState
                return CLIReply(run: CLIRunSummary(id: runID, state: state, matched: 1))
            }, write: { output.append($0) }, diagnose: { diagnostic = $0 }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, 8)
            XCTAssertEqual(budgets, [.seconds(7), .milliseconds(4800), .milliseconds(2600), .milliseconds(400)])
            XCTAssertTrue(output.isEmpty)
            XCTAssertTrue(diagnostic.contains("Timed out"))
        }
    }

    @MainActor
    func testRunEndStopsWaitingForRealTransportAtTheDeadline() async throws {
        let runID = self.runID
        let cliFinished = DispatchSemaphore(value: 0)
        var calls = 0
        let transport = try CLITransport { request in
            XCTAssertEqual(request.action, "runEnd")
            XCTAssertEqual(request.runID, runID)
            calls += 1
            if calls == 1 { return CLIReply(run: CLIRunSummary(id: runID, state: "draining")) }
            // The client must return within its remaining budget, while the
            // authenticated transport exchange is still waiting for the server.
            XCTAssertEqual(cliFinished.wait(timeout: .now() + .milliseconds(1700)), .success)
            return CLIReply(run: CLIRunSummary(id: runID, state: "empty"))
        }
        defer { transport.stop() }
        let path = transport.grantPath
        let result = await offMain {
            defer { cliFinished.signal() }
            var output = Data()
            var diagnostic = ""
            var elapsed = Duration.zero
            let code = CLIClient.run(["runs", "end", runID], grantFromEnvironment: path,
                                     readGrant: CLITransport.readGrant, write: { output.append($0) },
                                     diagnose: { diagnostic.append($0) }, now: { .now + elapsed },
                                     sleep: { _ in elapsed += .seconds(6) })
            return Result(code: code, stdout: output, stderr: diagnostic)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.code, 8)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertTrue(result.stderr.contains("Timed out"))
    }

    func testRunEndStopsOnDisconnectOrWrongIDWhileDraining() {
        for disconnect in [true, false] {
            var calls = 0
            let result = invoke(["runs", "end", runID], call: { _, _ in
                calls += 1
                if calls == 1 { return CLIReply(run: CLIRunSummary(id: runID, state: "draining")) }
                if disconnect { throw FixtureError.failed("fixture-token") }
                return CLIReply(run: CLIRunSummary(id: marker, state: "empty"))
            })
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(result.code, disconnect ? 4 : 7)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.contains("fixture-token"))
        }
    }

    func testMissingGrantAndTransportFailureHaveFixedDiagnostics() {
        XCTAssertEqual(invoke(["status"], environment: nil).code, 3)

        let unreadable = invoke(["status"], readGrant: { path in
            XCTAssertEqual(path, "/tmp/fixture.grant")
            throw FixtureError.failed("private-grant-path")
        })
        XCTAssertEqual(unreadable.code, 3)
        XCTAssertTrue(unreadable.stdout.isEmpty)
        XCTAssertEqual(unreadable.stderr, "mitten: The grant file could not be read or validated.\n")

        let disconnected = invoke(["status"], call: { _, token in throw FixtureError.failed(token) })
        XCTAssertEqual(disconnected.code, 4)
        XCTAssertTrue(disconnected.stdout.isEmpty)
        XCTAssertEqual(disconnected.stderr, "mitten: Mitten CLI is unavailable or the grant was revoked.\n")
    }

    func testVersionAndServerErrorsHaveDistinctExitStatuses() {
        let errors: [(reply: CLIReply, code: Int32)] = [
            (CLIReply(version: 2), 7),
            (CLIReply(error: "unsupportedVersion"), 7),
            (CLIReply(error: "denied"), 5),
            (CLIReply(error: "expired"), 5),
            (CLIReply(error: "staleSession"), 6),
            (CLIReply(error: "notFound"), 8),
            (CLIReply(error: "untrusted\ntext\u{001b}"), 8)
        ]
        for item in errors {
            let result = invoke(["status"], call: { _, _ in item.reply })
            XCTAssertEqual(result.code, item.code)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertFalse(result.stderr.contains("untrusted"))
            XCTAssertFalse(result.stderr.contains("\u{001b}"))
        }
    }

    func testAuthorizedBodyRemainsValidJSONWithoutRawControlCharacters() throws {
        let evidence = "quantité\n\u{001b}[2J\u{009b}2J\u{202e}\u{2028}\u{e0001}"
        let result = invoke(["flows", "body", "flow-1", "--field", "error"],
                            call: { _, _ in CLIReply(value: evidence) })
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.stderr.isEmpty)
        XCTAssertEqual(result.stdout.filter { $0 == 0x0a }.count, 1)
        let output = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertFalse(output.unicodeScalars.contains { [0x001b, 0x009b, 0x202e, 0x2028, 0xe0001].contains($0.value) })
        XCTAssertEqual(try result.records().first?.value, evidence)
    }

    func testWaitPollsOnlyShowOnTheSameGrantAndEmitsOneTerminalRecord() throws {
        for terminalState in ["decoded", "failed", "opaqueClosed", "opaqueError"] {
            let initial = terminalState.hasPrefix("opaque") ? "opaque" : "pending"
            let pending = CLIReply(scope: waitScope(field: "error", captureControl: true), rows: [waitRow(initial)])
            let terminal = CLIReply(scope: waitScope(state: "paused", field: "error", expiresIn: 29, captureControl: true),
                                    rows: [waitRow(terminalState)])
            var time = ContinuousClock.now
            var budgets: [Duration?] = []
            var sleeps: [Duration] = []
            var grantReads = 0
            var output = Data()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let code = CLIClient.run(["flows", "wait", "flow-1", "--timeout", "1s", "--json", "--grant", "/a grant"],
                                     grantFromEnvironment: "/other", readGrant: { path in
                XCTAssertEqual(path, "/a grant")
                grantReads += 1
                return "fixture-token"
            }, call: { request, grant, budget in
                XCTAssertEqual(grant, "fixture-token")
                let expected = CLIRequest(action: "show", ids: ["flow-1"])
                XCTAssertEqual(try encoder.encode(request), try encoder.encode(expected))
                XCTAssertTrue(output.isEmpty)
                budgets.append(budget)
                return budgets.count < 3 ? pending : terminal
            }, write: { output.append($0) }, diagnose: { XCTFail($0) }, now: { time }, sleep: {
                sleeps.append($0)
                time += $0
            })
            XCTAssertEqual(code, 0)
            XCTAssertEqual(grantReads, 1)
            XCTAssertEqual(budgets, [.seconds(1), .milliseconds(800), .milliseconds(600)])
            XCTAssertEqual(sleeps, [.milliseconds(200), .milliseconds(200)])
            XCTAssertEqual(output.filter { $0 == 10 }.count, 1)
            let reply = try JSONDecoder().decode(CLIReply.self, from: output)
            XCTAssertEqual(reply.rows, terminal.rows)
            XCTAssertEqual(reply.scope?.state, "paused")
            XCTAssertEqual(reply.scope?.field, "error")
            XCTAssertEqual(reply.scope?.captureControl, true)
            XCTAssertNil(reply.value)
            XCTAssertNil(reply.cursor)
        }
    }

    func testWaitAcceptsTheLastReplyBeforeTheDeadlineAndRejectsLateReplies() throws {
        for milliseconds in [249, 250, 251] {
            let pending = CLIReply(scope: waitScope(), rows: [waitRow("pending")])
            let terminal = CLIReply(scope: waitScope(), rows: [waitRow("decoded")])
            var time = ContinuousClock.now
            var budgets: [Duration?] = []
            var output = Data()
            var diagnostic = ""
            let code = CLIClient.run(["flows", "wait", "flow-1", "--timeout", "1"],
                                     grantFromEnvironment: "/grant", readGrant: { _ in "fixture" }, call: { _, _, budget in
                budgets.append(budget)
                if budgets.count == 1 {
                    time += .milliseconds(550)
                    return pending
                }
                time += .milliseconds(milliseconds)
                return terminal
            }, write: { output.append($0) }, diagnose: { diagnostic.append($0) }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(budgets, [.seconds(1), .milliseconds(250)])
            if milliseconds == 249 {
                XCTAssertEqual(code, 0)
                XCTAssertTrue(diagnostic.isEmpty)
                XCTAssertEqual(try JSONDecoder().decode(CLIReply.self, from: output).rows, terminal.rows)
            } else {
                XCTAssertEqual(code, 8)
                XCTAssertTrue(output.isEmpty)
                XCTAssertEqual(diagnostic, "mitten: Timed out waiting for the requested flow to finish.\n")
            }
        }
    }

    func testWaitCapsSleepAndDoesNotStartAPollAtTheDeadline() {
        for state in ["pending", "opaque"] {
            let pending = CLIReply(scope: waitScope(), rows: [waitRow(state)])
            var time = ContinuousClock.now
            var calls = 0
            var sleeps: [Duration] = []
            var diagnostic = ""
            let code = CLIClient.run(["flows", "wait", "flow-1", "--timeout", "1s"],
                                     grantFromEnvironment: "/grant", readGrant: { _ in "fixture" }, call: { _, _, budget in
                calls += 1
                XCTAssertEqual(budget, .seconds(1))
                time += .milliseconds(950)
                return pending
            }, write: { _ in XCTFail("An unfinished row went to stdout") },
               diagnose: { diagnostic.append($0) }, now: { time }, sleep: {
                sleeps.append($0)
                time += $0
            })
            XCTAssertEqual(code, 8)
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(sleeps, [.milliseconds(50)])
            XCTAssertEqual(diagnostic, "mitten: Timed out waiting for the requested flow to finish.\n")
        }
    }

    func testWaitKeepsShowErrorMappingsAndStopsOnFailure() {
        let pending = CLIReply(scope: waitScope(), rows: [waitRow("pending")])
        let unavailable = invoke(["flows", "wait", "flow-1", "--timeout", "1s"], environment: nil)
        XCTAssertEqual(unavailable.code, 3)
        XCTAssertTrue(unavailable.stdout.isEmpty)
        let cases: [(error: String?, code: Int32, message: String)] = [
            ("denied", 5, "The grant does not allow this access."),
            ("expired", 5, "The grant expired. Export a fresh grant in Mitten."),
            ("staleSession", 6, "The capture session changed. Export a fresh grant in Mitten."),
            ("notFound", 8, "The requested evidence is unavailable."),
            (nil, 4, "Mitten CLI is unavailable or the grant was revoked.")
        ]
        for scenario in cases {
            for previousPoll in [false, true] {
                var calls = 0
                let result = invoke(["flows", "wait", "flow-1", "--timeout", "60s"], call: { _, token in
                    calls += 1
                    if calls == 1 && previousPoll { return pending }
                    if let error = scenario.error { return CLIReply(error: error) }
                    throw FixtureError.failed(token)
                })
                XCTAssertEqual(calls, previousPoll ? 2 : 1)
                XCTAssertEqual(result.code, scenario.code)
                XCTAssertTrue(result.stdout.isEmpty)
                XCTAssertEqual(result.stderr, "mitten: \(scenario.message)\n")
            }
        }
    }

    func testWaitRejectsMalformedShowRepliesWithoutOutput() {
        let scope = waitScope()
        let row = waitRow("decoded")
        let malformed = [
            CLIReply(version: 2, scope: scope, rows: [row]),
            CLIReply(rows: [row]), CLIReply(scope: scope), CLIReply(scope: scope, rows: [row, row]),
            CLIReply(scope: scope, rows: [row], cursor: 1), CLIReply(scope: scope, rows: [row], value: "private field"),
            CLIReply(scope: scope, rows: [row], truncated: true),
            CLIReply(scope: scope, rows: [row], run: CLIRunSummary(id: runID, state: "observed")),
            CLIReply(scope: scope, rows: [row], operation: CLICaptureOperation(id: runID, action: "captureStart", state: "pending")),
            CLIReply(scope: waitScope(host: "untrusted/host"), rows: [row]),
            CLIReply(scope: waitScope(state: "stopping"), rows: [row]),
            CLIReply(scope: waitScope(mode: "project", runOrigin: "https://127.0.0.1:4317"), rows: [row]),
            CLIReply(scope: waitScope(field: "token"), rows: [row]),
            CLIReply(scope: waitScope(expiresIn: -1), rows: [row]),
            CLIReply(scope: scope, rows: [waitRow("decoded", sequence: 0)]),
            CLIReply(scope: scope, rows: [waitRow("decoded", id: "foreign-flow")]),
            CLIReply(scope: scope, rows: [waitRow("removed")])
        ]
        for (index, reply) in malformed.enumerated() {
            var calls = 0
            let result = invoke(["flows", "wait", "flow-1", "--timeout", "1s"], call: { _, _ in
                calls += 1
                return reply
            })
            XCTAssertEqual(calls, 1, "Case \(index)")
            XCTAssertEqual(result.code, 7, "Case \(index)")
            XCTAssertTrue(result.stdout.isEmpty, "Case \(index)")
            XCTAssertEqual(result.stderr, "mitten: The running app returned an incompatible CLI response.\n")
        }
    }

    func testWaitRejectsAChangedScopeOrSequenceEvenOnATerminalReply() {
        let scope = waitScope()
        let pending = CLIReply(scope: scope, rows: [waitRow("pending")])
        let row = waitRow("decoded")
        let changes = [
            CLIReply(scope: waitScope(session: "other-session"), rows: [row]),
            CLIReply(scope: waitScope(host: "other.test"), rows: [row]),
            CLIReply(scope: waitScope(mode: "project"), rows: [row]),
            CLIReply(scope: waitScope(field: "error"), rows: [row]),
            CLIReply(scope: waitScope(captureControl: true), rows: [row]),
            CLIReply(scope: scope, rows: [waitRow("decoded", sequence: row.sequence + 1)])
        ]
        for reply in changes {
            var calls = 0
            let result = invoke(["flows", "wait", "flow-1", "--timeout", "1s"], call: { _, _ in
                calls += 1
                return calls == 1 ? pending : reply
            })
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(result.code, 6)
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertEqual(result.stderr, "mitten: The capture session changed. Export a fresh grant in Mitten.\n")
        }
    }

    @MainActor
    func testWaitStopsWaitingForRealTransportAtTheDeadline() async throws {
        let pending = CLIReply(scope: waitScope(), rows: [waitRow("pending")])
        let terminal = CLIReply(scope: waitScope(), rows: [waitRow("decoded")])
        let cliFinished = DispatchSemaphore(value: 0)
        var calls = 0
        let transport = try CLITransport { request in
            XCTAssertEqual(request.action, "show")
            XCTAssertEqual(request.ids, ["flow-1"])
            calls += 1
            if calls == 1 { return pending }
            // Hold the reply until the command returns, with a watchdog shorter than the transport deadline.
            XCTAssertEqual(cliFinished.wait(timeout: .now() + .milliseconds(1700)), .success)
            return terminal
        }
        defer { transport.stop() }
        let path = transport.grantPath
        let result = await offMain {
            defer { cliFinished.signal() }
            var output = Data()
            var diagnostic = ""
            var elapsed = Duration.zero
            let code = CLIClient.run(["flows", "wait", "flow-1", "--timeout", "3s"], grantFromEnvironment: path,
                                     readGrant: CLITransport.readGrant, write: { output.append($0) },
                                     diagnose: { diagnostic.append($0) }, now: { .now + elapsed },
                                     sleep: { _ in elapsed += .seconds(2) })
            return Result(code: code, stdout: output, stderr: diagnostic)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.code, 8)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertEqual(result.stderr, "mitten: Timed out waiting for the requested flow to finish.\n")
    }

    func testWatchPublishesReadinessThenChangesAndFinishesAtDeadline() throws {
        let row = CLIRow(id: "flow-1", method: "POST", state: "complete", status: 422, milliseconds: nil,
                         app: nil, mocked: false, mapped: false, streamed: false)
        var removed = row
        removed.state = "removed"
        var cursors: [Int?] = []
        let result = invoke(["flows", "watch", "--status", "4xx", "--from", "now", "--timeout", "2s", "--jsonl"],
                            call: { request, _ in
            XCTAssertEqual(request.action, "watch")
            XCTAssertEqual(request.status, "4xx")
            cursors.append(request.cursor)
            switch cursors.count {
            case 1: return CLIReply(cursor: 10)
            case 2: return CLIReply(rows: [row], cursor: 11)
            case 3, 4: return CLIReply(cursor: 12)
            case 5: return CLIReply(rows: [removed], cursor: 13)
            default:
                XCTFail("Watch requested an unexpected cursor")
                return CLIReply(error: "cursorLost")
            }
        })
        XCTAssertEqual(cursors, [nil, 10, 11, 12, 12])
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.stderr.isEmpty)
        let records = try result.records()
        XCTAssertEqual(records.map(\.cursor), [10, 11, 13])
        XCTAssertEqual(records.map(\.rows), [[], [row], [removed]])
    }

    func testWatchStopsOnCursorLossOrExpiryWithoutStartingOver() throws {
        for (error, code) in [("cursorLost", Int32(6)), ("expired", Int32(5))] {
            var cursors: [Int?] = []
            let result = invoke(["flows", "watch", "--timeout", "60"], call: { request, _ in
                cursors.append(request.cursor)
                return request.cursor == nil ? CLIReply(cursor: 7) : CLIReply(error: error)
            })
            XCTAssertEqual(result.code, code)
            XCTAssertFalse(result.stderr.isEmpty)
            XCTAssertEqual(cursors, [nil, 7])
            XCTAssertEqual(try result.records().map(\.cursor), [7])
        }
    }

    func testWatchPublishesScopeChangesWithoutMatchingRows() throws {
        var updates: [(state: String, tlsFailure: String?)] = [
            ("live", nil), ("live", nil), ("live", "clientTLS"),
            ("paused", "clientTLS"), ("paused", "clientTLS")
        ]
        let result = invoke(["flows", "watch", "--timeout", "2s", "--status", "4xx"], call: { _, _ in
            guard let update = updates.first else {
                XCTFail("Unexpected watch poll")
                return CLIReply(error: "cursorLost")
            }
            updates.removeFirst()
            let scope = CLIStatus(host: "api.parcel.test", state: update.state, session: "fixture-session",
                                  mode: "allApps", field: nil, expiresIn: 295 + updates.count,
                                  tlsFailure: update.tlsFailure)
            return CLIReply(scope: scope, cursor: 7)
        })
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.stderr.isEmpty)
        XCTAssertTrue(updates.isEmpty)
        let records = try result.records()
        XCTAssertEqual(records.map(\.cursor), [7, 7, 7])
        XCTAssertTrue(records.allSatisfy { $0.rows.isEmpty })
        XCTAssertEqual(records.map { $0.scope?.state }, ["live", "live", "paused"])
        XCTAssertEqual(records.map { $0.scope?.tlsFailure }, [nil, "clientTLS", "clientTLS"])
    }

    func testSlowReadinessStillWatchesForFullIntervalAndFinalDisconnectFails() {
        var time = ContinuousClock.now
        var calls = 0
        var output = Data()
        let exitCode = CLIClient.run(["flows", "watch", "--timeout", "1"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, budget in
            XCTAssertNil(budget)
            calls += 1
            if calls == 1 { time += .milliseconds(1100) }
            if calls == 3 { throw FixtureError.failed("revoked") }
            return CLIReply(cursor: 1)
        }, write: { output.append($0) }, diagnose: { _ in }, now: { time }, sleep: { time += $0 })
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(exitCode, 4)
        XCTAssertEqual(output.filter { $0 == 10 }.count, 1)
    }

    func testWatchRejectsOutputThatPreventsFinalObservationWithoutCatchUp() throws {
        // Exercise rows, a scope-only update, and the method/status filtered action.
        for variant in 0..<3 {
            for delay in [Duration.milliseconds(500), .milliseconds(700)] {
                var time = ContinuousClock.now
                var cursors: [Int?] = []
                var writes = 0
                var output = Data()
                var diagnostic = ""
                let arguments = ["flows", "watch", "--timeout", "1s"]
                    + (variant == 2 ? ["--method", "POST", "--status", "4xx"] : [])
                let code = CLIClient.run(arguments, grantFromEnvironment: "/grant",
                                         readGrant: { _ in "fixture-token" }, call: { request, grant, budget in
                    XCTAssertEqual(grant, "fixture-token")
                    XCTAssertNil(budget)
                    XCTAssertEqual(request.action, variant == 2 ? "watchFiltered" : "watch")
                    if variant == 2 {
                        XCTAssertEqual(request.method, "POST")
                        XCTAssertEqual(request.status, "4xx")
                    }
                    cursors.append(request.cursor)
                    XCTAssertLessThanOrEqual(cursors.count, 2, "No post-deadline catch-up poll")
                    return CLIReply(scope: self.waitScope(state: cursors.count == 1 ? "live" : "paused"),
                                    rows: cursors.count == 1 || variant == 1 ? [] : [self.waitRow("decoded")],
                                    cursor: cursors.count == 1 || variant == 1 ? 7 : 8)
                }, write: {
                    writes += 1
                    output.append($0)
                    if writes == 2 { time += delay }
                }, diagnose: { diagnostic.append($0) }, now: { time }, sleep: { time += $0 })
                XCTAssertEqual(code, 8)
                XCTAssertEqual(cursors, [nil, 7])
                XCTAssertEqual(writes, 2)
                XCTAssertEqual(try Result(code: code, stdout: output, stderr: diagnostic).records().count, 2)
                XCTAssertEqual(diagnostic, "mitten: Watch coverage is partial because the deadline passed before the final observation. Start a new watch.\n")
            }
        }
    }

    func testWatchRecoversBeforeDeadlineAndStillMakesFinalIdleObservation() throws {
        for filtered in [false, true] {
            var time = ContinuousClock.now
            var cursors: [Int?] = []
            var sleeps: [Duration] = []
            var writes = 0
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"]
                                     + (filtered ? ["--method", "POST", "--status", "4xx"] : []),
                                     grantFromEnvironment: "/grant", readGrant: { _ in "fixture" }, call: { request, _, _ in
                cursors.append(request.cursor)
                return CLIReply(rows: cursors.count == 2 ? [self.waitRow("decoded")] : [],
                                cursor: cursors.count == 1 ? 7 : 8)
            }, write: { _ in
                writes += 1
                if writes == 2 { time += .milliseconds(400) }
            }, diagnose: { XCTFail($0) }, now: { time }, sleep: { sleeps.append($0); time += $0 })
            XCTAssertEqual(code, 0)
            XCTAssertEqual(cursors, [nil, 7, 8])
            XCTAssertEqual(sleeps, [.milliseconds(500), .milliseconds(100)])
            XCTAssertEqual(writes, 2, "Idle terminal observation needs no extra JSON record")
        }
    }

    func testWatchEarlierExchangeCompletingLateIsNotAFinalObservationEvenWhenIdle() {
        for hasRows in [false, true] {
            var time = ContinuousClock.now
            var calls = 0
            var writes = 0
            var diagnostic = ""
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, _ in
                calls += 1
                if calls == 2 { time += .milliseconds(600) }
                return CLIReply(rows: calls == 2 && hasRows ? [self.waitRow("decoded")] : [], cursor: calls)
            }, write: { _ in writes += 1 }, diagnose: { diagnostic.append($0) },
                                     now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, 8)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(writes, hasRows ? 2 : 1)
            XCTAssertTrue(diagnostic.contains("coverage is partial"))
        }
    }

    func testWatchFinalObservationPrecedesSlowFinalOutputAndWriteFailureIsNotRetried() {
        for failure in [false, true] {
            var time = ContinuousClock.now
            var calls = 0
            var writes = 0
            var diagnostic = ""
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, _ in
                calls += 1
                return CLIReply(rows: calls == 3 ? [self.waitRow("decoded")] : [], cursor: calls)
            }, write: { _ in
                writes += 1
                if writes == 2 {
                    time += .seconds(3)
                    if failure { throw FixtureError.failed("private-output-text") }
                }
            }, diagnose: { diagnostic.append($0) }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, failure ? 8 : 0)
            XCTAssertEqual(calls, 3)
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(diagnostic, failure ? "mitten: The CLI output could not be written.\n" : "")
        }
    }

    func testWatchDelayedFinalPollPreservesServerAndCursorChecks() {
        for (error, expected) in [("expired", Int32(5)), ("denied", 5), ("staleSession", 6),
                                  ("cursorLost", 6), ("unsupportedVersion", 7), ("hostile\ntext", 8)] {
            var time = ContinuousClock.now
            var calls = 0
            var writes = 0
            var diagnostic = ""
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, _ in
                calls += 1
                if calls == 3 { time += .seconds(2); return CLIReply(error: error) }
                return CLIReply(cursor: 7)
            }, write: { _ in writes += 1 }, diagnose: { diagnostic.append($0) },
                                     now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, expected)
            XCTAssertEqual(calls, 3, "No polling after a terminal error")
            XCTAssertEqual(writes, 1)
            XCTAssertFalse(diagnostic.contains("hostile"))
            XCTAssertFalse(diagnostic.contains("partial"))
        }
        for reply in [CLIReply(version: 2, cursor: 8), CLIReply(cursor: 6),
                      CLIReply(rows: [waitRow("decoded")], cursor: 7), CLIReply()] {
            var calls = 0
            let result = invoke(["flows", "watch", "--timeout", "1s"], call: { _, _ in
                calls += 1
                return calls == 3 ? reply : CLIReply(cursor: 7)
            })
            XCTAssertEqual(result.code, 7)
            XCTAssertEqual(calls, 3)
        }
    }

    func testWatchReadinessWriteStartsTheWindowOnlyAfterDeliveryAndDoesNotRetryFailure() {
        for failure in [false, true] {
            var time = ContinuousClock.now
            let start = time
            var calls = 0
            var writes = 0
            var diagnostic = ""
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, _ in
                calls += 1
                return CLIReply(cursor: 7)
            }, write: { _ in
                writes += 1
                time += .seconds(3)
                if failure { throw FixtureError.failed("private") }
            }, diagnose: { diagnostic.append($0) }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, failure ? 8 : 0)
            XCTAssertEqual(calls, failure ? 1 : 3)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(start.duration(to: time), .seconds(failure ? 3 : 4))
            XCTAssertEqual(diagnostic, failure ? "mitten: The CLI output could not be written.\n" : "")
        }
    }

    func testWatchWithActualSocketBackpressureAtReadinessEarlyAndFinalOutput() throws {
        // A tiny AF_UNIX socket is filled to EAGAIN, restored to blocking mode,
        // and drained later. FileHandle performs the same write as CLI main.
        for blockedWrite in 1...3 {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            guard fds[0] >= 0 else { return }
            let writer = FileHandle(fileDescriptor: fds[0], closeOnDealloc: false)
            defer { close(fds[0]); close(fds[1]) }
            var size: Int32 = 1024
            XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout.size(ofValue: size))), 0)
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            for fd in fds {
                XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
                XCTAssertEqual(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
            }
            var calls = 0
            var writes = 0
            var output = Data()
            var diagnostic = ""
            var blockedFor = Duration.zero
            let start = ContinuousClock.now
            let code = CLIClient.run(["flows", "watch", "--method", "POST", "--status", "4xx", "--timeout", "1s"],
                                     grantFromEnvironment: "/grant", readGrant: { _ in "fixture" }, call: { request, _, _ in
                XCTAssertEqual(request.action, "watchFiltered")
                XCTAssertEqual(request.cursor, calls == 0 ? nil : calls)
                calls += 1
                return CLIReply(rows: calls == 1 ? [] : [self.waitRow("decoded")], cursor: calls)
            }, write: { data in
                writes += 1
                var filled = 0
                let drain = DispatchGroup()
                let cancelDrain = DispatchSemaphore(value: 0)
                let delivered = Mutex<Data?>(nil)
                if writes == blockedWrite {
                    let flags = fcntl(fds[0], F_GETFL)
                    XCTAssertEqual(fcntl(fds[0], F_SETFL, flags | O_NONBLOCK), 0)
                    let filler = [UInt8](repeating: 0x78, count: 1024)
                    while true {
                        let count = Darwin.write(fds[0], filler, filler.count)
                        if count < 0 { XCTAssertEqual(errno, EAGAIN); break }
                        filled += count
                        if filled > 1024 * 1024 { XCTFail("Socket did not fill"); break }
                    }
                    XCTAssertGreaterThan(filled, 0)
                    XCTAssertEqual(fcntl(fds[0], F_SETFL, flags), 0)
                    let reader = fds[1]
                    let expected = filled + data.count
                    drain.enter()
                    DispatchQueue.global().async {
                        defer { drain.leave() }
                        // Start immediately with a cancellable delay, so timeout
                        // cleanup can wake and join even a not-yet-draining reader.
                        guard cancelDrain.wait(timeout: .now() + .milliseconds(1100)) == .timedOut else { return }
                        var received = Data()
                        var bytes = [UInt8](repeating: 0, count: 4096)
                        while received.count < expected {
                            let count = Darwin.read(reader, &bytes, min(bytes.count, expected - received.count))
                            if count <= 0 { break }
                            received.append(contentsOf: bytes.prefix(count))
                        }
                        delivered.withLock { $0 = received }
                    }
                }
                defer {
                    if writes == blockedWrite {
                        let finished = drain.wait(timeout: .now() + .seconds(5))
                        if finished != .success {
                            cancelDrain.signal()
                            // Wake an in-progress read as well as the initial delay.
                            // Always join before the outer defer closes either fd.
                            _ = shutdown(fds[1], SHUT_RD)
                            drain.wait()
                        }
                        XCTAssertEqual(finished, .success)
                        let bytes = delivered.withLock { $0 }
                        XCTAssertEqual(bytes?.count, filled + data.count)
                        XCTAssertEqual(bytes?.suffix(data.count), data)
                    }
                }
                let began = ContinuousClock.now
                try writer.write(contentsOf: data)
                if writes == blockedWrite {
                    blockedFor = began.duration(to: .now)
                } else {
                    var bytes = [UInt8](repeating: 0, count: data.count)
                    XCTAssertEqual(Darwin.read(fds[1], &bytes, bytes.count), data.count)
                    XCTAssertEqual(Data(bytes), data)
                }
                output.append(data)
            }, diagnose: { diagnostic.append($0) })
            XCTAssertGreaterThanOrEqual(blockedFor, .seconds(1))
            XCTAssertLessThan(start.duration(to: .now), .seconds(6))
            XCTAssertEqual(code, blockedWrite == 2 ? 8 : 0)
            XCTAssertEqual(calls, blockedWrite == 2 ? 2 : 3)
            XCTAssertEqual(writes, blockedWrite == 2 ? 2 : 3)
            XCTAssertEqual(try Result(code: code, stdout: output, stderr: diagnostic).records().count, writes)
            XCTAssertEqual(diagnostic.contains("coverage is partial"), blockedWrite == 2)
        }
    }

    func testWatchClosedPipeAtReadinessEarlyAndFinalOutputFailsWithoutRetry() throws {
        for closedWrite in 1...3 {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(pipe(&fds), 0)
            guard fds[0] >= 0 else { return }
            var readerOpen = true
            defer { close(fds[1]); if readerOpen { close(fds[0]) } }
            // Suppress SIGPIPE only on this test descriptor so FileHandle can
            // report EPIPE without changing the test process's signal disposition.
            XCTAssertEqual(fcntl(fds[1], F_SETNOSIGPIPE, 1), 0)
            let writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: false)
            var calls = 0
            var writes = 0
            var time = ContinuousClock.now
            var diagnostic = ""
            let code = CLIClient.run(["flows", "watch", "--timeout", "1s"], grantFromEnvironment: "/grant",
                                     readGrant: { _ in "fixture" }, call: { _, _, _ in
                calls += 1
                return CLIReply(rows: calls == 1 ? [] : [self.waitRow("decoded")], cursor: calls)
            }, write: { data in
                writes += 1
                if writes == closedWrite { close(fds[0]); readerOpen = false }
                try writer.write(contentsOf: data)
                var bytes = [UInt8](repeating: 0, count: data.count)
                XCTAssertEqual(Darwin.read(fds[0], &bytes, bytes.count), data.count)
                XCTAssertEqual(Data(bytes), data)
            }, diagnose: { diagnostic.append($0) }, now: { time }, sleep: { time += $0 })
            XCTAssertEqual(code, 8)
            XCTAssertEqual(calls, closedWrite)
            XCTAssertEqual(writes, closedWrite)
            XCTAssertEqual(diagnostic, "mitten: The CLI output could not be written.\n")
        }
    }

    private enum FixtureError: Error { case failed(String) }

    private func waitScope(host: String = "api.parcel.test", state: String = "live", session: String = "fixture-session",
                           mode: String = "allApps", field: String? = nil, expiresIn: Int = 30,
                           runOrigin: String? = nil, captureControl: Bool? = nil) -> CLIStatus {
        CLIStatus(host: host, state: state, session: session, mode: mode, field: field, expiresIn: expiresIn,
                  tlsFailure: nil, runOrigin: runOrigin, captureControl: captureControl)
    }

    private func waitRow(_ state: String, id: String = "flow-1", sequence: Int = 7) -> CLIRow {
        CLIRow(id: id, method: state.hasPrefix("opaque") ? "TLS" : "POST", state: state,
               status: state == "decoded" ? 422 : nil, milliseconds: nil, app: nil,
               mocked: false, mapped: false, streamed: false, sequence: sequence)
    }

    private func assertDefaultCaptureOptions(_ request: CLIRequest) {
        XCTAssertEqual(request.version, 1)
        XCTAssertTrue(request.ids.isEmpty)
        XCTAssertEqual(request.limit, 20)
        XCTAssertNil(request.status)
        XCTAssertNil(request.cursor)
        XCTAssertNil(request.field)
        XCTAssertNil(request.runID)
        XCTAssertNil(request.timeoutSeconds)
    }

    private func captureScope(state: String, host: String = "api.parcel.test", field: String? = nil,
                              session: String = "fixture-session", mode: String = "allApps", seconds: Int = 40,
                              tlsFailure: String? = nil) -> CLIStatus {
        CLIStatus(host: host, state: state, session: session, mode: mode, field: field, expiresIn: seconds,
                  tlsFailure: tlsFailure, captureControl: true)
    }

    private func captureStartReply(request: CLIRequest, state: String) -> CLIReply {
        CLIReply(scope: captureScope(state: state == "pending" ? "starting" : "live"),
                 operation: CLICaptureOperation(id: request.operationID ?? "", action: "captureStart", state: state))
    }

    private struct Result {
        let code: Int32
        let stdout: Data
        let stderr: String

        func records() throws -> [CLIReply] {
            try stdout.split(separator: 0x0a).map { try JSONDecoder().decode(CLIReply.self, from: Data($0)) }
        }
    }

    private func invoke(_ arguments: [String], environment: String? = "/tmp/fixture.grant",
                        readGrant: (String) throws -> String = { _ in "fixture-token" },
                        call: (CLIRequest, String) throws -> CLIReply = { _, _ in
                            XCTFail("No transport call was expected")
                            return CLIReply()
                        }) -> Result {
        var stdout = Data()
        var stderr = ""
        var time = ContinuousClock.now
        let code = CLIClient.run(arguments, grantFromEnvironment: environment,
                                 readGrant: readGrant, call: { request, grant, _ in try call(request, grant) },
                                 write: { stdout.append($0) },
                                 diagnose: { stderr.append($0) }, now: { time }, sleep: { time += $0 })
        return Result(code: code, stdout: stdout, stderr: stderr)
    }
}
