import Foundation
import XCTest
@testable import Mitten

final class CLISetupClientTests: XCTestCase {
    private let args = ["client", "plan", "--setup", "--runtime", "node", "--origin", "https://API.example.test:8443/"]
    private let fingerprint = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"
    private var scope: CLIStatus {
        .init(host: "api.example.test", state: "live", session: "D4CF531B-9557-46E6-9803-FB06528F10E6",
              mode: "proxyListener", field: nil, expiresIn: 240, tlsFailure: nil, hostInspectionActive: true)
    }

    private func receipt(origin: String = "https://api.example.test:8443", runtime: String = "node",
                         port: Int = 9191, requiresPassword: Bool = true, fingerprint: String? = nil) -> CLISetupReceipt {
        .init(origin: origin, runtime: runtime, port: port, requiresPassword: requiresPassword,
              publicCASHA256: fingerprint ?? self.fingerprint)
    }

    func testInvalidOptionsNeverReadGrantOrSendARequest() {
        let badOrigins = ["https://127.0.0.1", "https://[::1]", "https://127.1", "https://2130706433",
                          "https://0x7f000001", "https://host.0x42", "https://user:private@localhost",
                          "http://localhost", "https://localhost/path", "https://localhost?private=1",
                          "https://localhost#private", "https://localhost.:8443", "https://localhost:65536"]
        let commands = badOrigins.map { Array(args.dropLast()) + [$0] } + [
            Array(args.dropLast(2)), args + ["--flow", "alias"], args + ["--setup"],
            args + ["--runtime", "curl"], args + ["--runtime-version", "22.0"], args + ["--jsonl"],
            args + ["--", "npm", "test"], ["client", "run", "--setup"],
            ["status", "--setup"], ["doctor", "--setup"], ["flows", "list", "--setup"],
            ["client", "plan", "--setup", "--runtime", "python", "--origin", "https://localhost"]
        ]
        for command in commands {
            let code = CLIClient.run(command, grantFromEnvironment: "/private/path",
                                     readGrant: { _ in XCTFail("Grant read"); return "" },
                                     call: { _, _, _ in XCTFail("Sent ordinary request"); return CLIReply() },
                                     callSetup: { _, _ in XCTFail("Sent setup request"); return CLISetupReply() },
                                     write: { _ in XCTFail("Unexpected output") },
                                     diagnose: { XCTAssertFalse($0.contains("private")) })
            XCTAssertEqual(code, 2, command.joined(separator: " "))
        }
    }

    func testReadsExactOriginAndRuntimeOnceAndProducesRedactedReceipt() throws {
        var paths: [String] = []
        var requests: [CLIRequest] = []
        var output: [Data] = []
        let code = CLIClient.run(args + ["--grant", "/private/grant", "--runtime-version", "v26.7.0", "--json"],
                                 grantFromEnvironment: "/unused/path", readGrant: { path in
                                     paths.append(path)
                                     return "PRIVATE-GRANT"
                                 }, call: { _, _, _ in XCTFail("Sent ordinary request"); return CLIReply() },
                                 callSetup: { request, grant in
                                     requests.append(request)
                                     XCTAssertEqual(grant, "PRIVATE-GRANT")
                                     return .init(scope: self.scope, clientSetup: self.receipt())
                                 }, write: { output.append($0) }, diagnose: { XCTFail($0) },
                                 sleep: { _ in XCTFail("Should not poll") })
        XCTAssertEqual(code, 0)
        XCTAssertEqual(paths, ["/private/grant"])
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.action, "clientSetupPlan")
        XCTAssertEqual(request.setupRuntime, "node")
        XCTAssertEqual(request.setupOrigin, "https://api.example.test:8443")
        let requestJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(Set(requestJSON.keys), ["action", "ids", "limit", "setupOrigin", "setupRuntime", "version"])

        XCTAssertEqual(output.count, 1)
        let record = try XCTUnwrap(output.first)
        let line = String(decoding: record, as: UTF8.self)
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)
        XCTAssertFalse(line.contains("PRIVATE"))
        XCTAssertFalse(line.contains("/private"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: record) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "scope", "rows", "truncated", "clientPlan", "clientSetup"])
        let setup = try XCTUnwrap(json["clientSetup"] as? [String: Any])
        XCTAssertEqual(Set(setup.keys), ["origin", "runtime", "port", "requiresPassword", "publicCASHA256"])
        XCTAssertEqual(setup["port"] as? Int, 9191)
        XCTAssertEqual(setup["requiresPassword"] as? Bool, true)
        XCTAssertEqual(setup["publicCASHA256"] as? String, fingerprint)
        let plan = try XCTUnwrap(json["clientPlan"] as? [String: Any])
        XCTAssertEqual(plan["runtimeVersion"] as? String, "26.7.0")
        XCTAssertEqual(plan["routeEvidence"] as? String, "unknown")
        XCTAssertNil(plan["command"])
        XCTAssertNil(plan["password"])
    }

    func testSetupAcceptsLocalhostAndNormalizesDefaultPortForCurl() throws {
        var output = Data()
        let scope = CLIStatus(host: "localhost", state: "live", session: self.scope.session,
                              mode: "proxyListener", field: nil, expiresIn: 1, tlsFailure: nil, hostInspectionActive: true)
        let reply = CLISetupReply(scope: scope,
                                  clientSetup: receipt(origin: "https://localhost", runtime: "curl", port: 65535,
                                                       requiresPassword: false))
        let code = CLIClient.run(["client", "plan", "--setup", "--runtime", "curl", "--origin", "https://LOCALHOST:443/"],
                                 grantFromEnvironment: "/private/path", readGrant: { _ in "grant" },
                                 call: { _, _, _ in XCTFail("Sent ordinary request"); return CLIReply() },
                                 callSetup: { request, _ in
                                     XCTAssertEqual(request.setupOrigin, "https://localhost")
                                     XCTAssertEqual(request.setupRuntime, "curl")
                                     return reply
                                 }, write: { output.append($0) }, diagnose: { XCTFail($0) })
        XCTAssertEqual(code, 0)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let setup = try XCTUnwrap(json["clientSetup"] as? [String: Any])
        XCTAssertEqual(setup["requiresPassword"] as? Bool, false)
        let plan = try XCTUnwrap(json["clientPlan"] as? [String: Any])
        XCTAssertEqual(plan["nodeProxyFlag"] as? String, "notApplicable")
        XCTAssertNil(plan["runtimeVersion"])
    }

    func testDenialsAndInvalidRepliesNeverFallbackOrWriteOutput() {
        let replies: [(CLISetupReply, Int32)] = [
            (.init(error: "denied"), 5), (.init(error: "expired"), 5), (.init(error: "staleSession"), 6),
            (.init(error: "unsupportedVersion"), 7), (.init(error: "invalidRequest"), 7),
            (.init(error: "PRIVATE-ERROR"), 7), (.init(version: 2, scope: scope, clientSetup: receipt()), 7),
            (.init(error: "denied", scope: scope, clientSetup: receipt()), 7), (.init(scope: scope), 7),
            (.init(scope: scope, clientSetup: receipt(origin: "https://api.example.test:8444")), 7),
            (.init(scope: scope, clientSetup: receipt(runtime: "curl")), 7),
            (.init(scope: scope, clientSetup: receipt(port: 443)), 7),
            (.init(scope: scope, clientSetup: receipt(fingerprint: fingerprint.lowercased())), 7)
        ]
        for (reply, expected) in replies {
            var requests = 0
            let code = CLIClient.run(args, grantFromEnvironment: "/private/path", readGrant: { _ in "PRIVATE-GRANT" },
                                     call: { _, _, _ in XCTFail("Sent ordinary request"); return CLIReply() },
                                     callSetup: { _, _ in requests += 1; return reply },
                                     write: { _ in XCTFail("Unexpected output") },
                                     diagnose: { XCTAssertFalse($0.contains("PRIVATE")) })
            XCTAssertEqual(code, expected)
            XCTAssertEqual(requests, 1)
        }
    }

    func testTransportErrorsNeverFallbackOrWriteOutput() {
        let errors: [(any Error, Int32)] = [
            (CLISetupWire.InvalidMessage(), 7), (CLITransport.Failure.invalidMessage, 7),
            (CLITransport.Failure.denied, 4), (CLITransport.Failure.closed, 4)
        ]
        for (error, expected) in errors {
            var requests = 0
            let code = CLIClient.run(args, grantFromEnvironment: "/private/path", readGrant: { _ in "grant" },
                                     call: { _, _, _ in XCTFail("Sent ordinary request"); return CLIReply() },
                                     callSetup: { _, _ in requests += 1; throw error },
                                     write: { _ in XCTFail("Unexpected output") }, diagnose: { _ in })
            XCTAssertEqual(code, expected)
            XCTAssertEqual(requests, 1)
        }
    }

    func testSetupOutputMatchesExampleAndNeverLaunchesRuntime() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let runtime = directory.appending(path: "node")
        let sentinel = directory.appending(path: "ran")
        try "#!/bin/sh\ntouch '\(sentinel.path)'\n".write(to: runtime, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: "v26.7.0"))
        let output = plan.output(scope: scope, receipt: receipt(), path: directory.path)
        let data = try JSONEncoder().encode(output)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/client-setup.json")
        let example = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? NSDictionary
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, example)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    }
}
