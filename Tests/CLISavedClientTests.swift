import Foundation
import XCTest
@testable import Mitten

final class CLISavedClientTests: XCTestCase {
    private func invoke(_ arguments: [String], environment: String? = "fixture",
                        read: (String) throws -> String = { _ in "synthetic" },
                        call: (CLIRequest, String) throws -> CLISavedReply = { _ , _ in CLISavedReply(scope: CLISavedWireTests.scope) })
        -> (code: Int32, output: Data, diagnostic: String) {
        var output = Data()
        var diagnostic = ""
        let code = CLISavedClient.run(arguments, grantFromEnvironment: environment, readGrant: read, call: call,
                                     write: { output += $0 }, diagnose: { diagnostic += $0 })
        return (code, output, diagnostic)
    }

    func testGrammarBuildsOnlySavedRequestsWithOneRead() throws {
        for (arguments, action) in [(["saved", "status"], "savedStatus"), (["saved", "flows", "list"], "savedList"),
                                    (["saved", "flows", "show", CLISavedWireTests.first.lowercased()], "savedShow"),
                                    (["saved", "flows", "diff", CLISavedWireTests.first, CLISavedWireTests.second], "savedDiff")] {
            var reads = 0
            var calls = 0
            let result = invoke(["--grant", "synthetic-path"] + arguments + ["--json"], read: { path in
                XCTAssertEqual(path, "synthetic-path"); reads += 1; return "synthetic"
            }, call: { request, grant in
                calls += 1
                XCTAssertEqual(request.action, action)
                XCTAssertEqual(grant, "synthetic")
                XCTAssertTrue(CLISavedWire.valid(request))
                return CLISavedReply(error: "denied")
            })
            XCTAssertEqual(result.code, 5)
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(calls, 1)
            XCTAssertTrue(result.output.isEmpty)
        }
        let result = invoke(["saved", "flows", "list", "--method", "POST", "--state", "interrupted", "--status", "4xx", "--limit", "100"], call: { request, _ in
            XCTAssertEqual(request.method, "POST"); XCTAssertEqual(request.state, "interrupted")
            XCTAssertEqual(request.status, "4xx"); XCTAssertEqual(request.limit, 100)
            return CLISavedReply(scope: CLISavedWireTests.scope)
        })
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.diagnostic.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(CLISavedReply.self, from: result.output).scope, CLISavedWireTests.scope)
    }

    func testInvalidSyntaxPrecedesAnyCredentialRead() {
        let invalid = [["saved"], ["saved", "status", "file.mitten"], ["saved", "flows", "show", "raw-id"],
                       ["saved", "flows", "diff", CLISavedWireTests.first], ["saved", "flows", "list", "file.mitten"],
                       ["saved", "flows", "list", "--status", "600"], ["saved", "flows", "list", "--limit", "101"],
                       ["saved", "flows", "list", "--limit", "0"], ["saved", "flows", "list", "--method", "custom"],
                       ["saved", "flows", "list", "--state", "pending"], ["saved", "flows", "list", "--json", "--json"],
                       ["saved", "status", "--limit", "1"], ["saved", "status", "--grant", "a", "--grant", "b"]]
        let verbs = ["watch", "wait", "explain", "offer", "body", "replay", "save", "open", "export", "select"]
        let flags = [["--flag", "mocked"], ["--field", "error"], ["--run", CLISavedWireTests.first],
                     ["--timeout", "1s"], ["--from", "now"], ["--jsonl"], ["--host", "example.test"], ["--file", "fixture"]]
        for arguments in invalid + verbs.map({ ["saved", "flows", $0, CLISavedWireTests.first] }) +
            flags.map({ ["saved", "flows", "list"] + $0 }) + [["saved", "doctor"], ["saved", "capture", "start"], ["saved", "runs", "begin"]] {
            let result = invoke(arguments, read: { _ in XCTFail("Syntax read a credential"); return "" })
            XCTAssertEqual(result.code, 2, "\(arguments)")
            XCTAssertTrue(result.output.isEmpty)
        }
    }

    func testFixedErrorMappingAndNoRetryOrArbitraryOutput() {
        for (error, expected) in [("denied", 5), ("expired", 5), ("staleSession", 6), ("notFound", 8),
                                  ("invalidRequest", 7), ("unsupportedVersion", 7), ("oversized", 7), ("PRIVATE-CANARY", 7)] {
            var calls = 0
            let result = invoke(["saved", "flows", "show", CLISavedWireTests.first], call: { _, _ in
                calls += 1; return CLISavedReply(error: error)
            })
            XCTAssertEqual(result.code, Int32(expected)); XCTAssertEqual(calls, 1)
            XCTAssertTrue(result.output.isEmpty); XCTAssertFalse(result.diagnostic.contains("PRIVATE-CANARY"))
        }
        XCTAssertEqual(invoke(["saved", "status"], environment: nil).code, 3)
        XCTAssertEqual(invoke(["saved", "status"], read: { _ in throw CocoaError(.fileReadNoPermission) }).code, 3)
        for failure: any Error in [CLITransport.Failure.closed, CLITransport.Failure.unavailable,
                                   CLISavedWire.InvalidMessage(), CLITransport.Failure.invalidMessage] {
            let result = invoke(["saved", "status"], call: { _, _ in throw failure })
            XCTAssertEqual(result.code, failure is CLISavedWire.InvalidMessage || failure as? CLITransport.Failure == .invalidMessage ? 7 : 4)
            XCTAssertTrue(result.output.isEmpty)
        }
    }
}
