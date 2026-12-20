import Darwin
import Foundation
import XCTest
@testable import Mitten

final class CLIClientPlanTests: XCTestCase {
    private let args = ["client", "plan", "--runtime", "node", "--origin", "https://API.example.test:8443"]
    private var scope: CLIStatus {
        .init(host: "api.example.test", state: "live", session: "share-1", mode: "proxyListener",
              field: nil, expiresIn: 240, tlsFailure: nil, hostInspectionActive: true)
    }

    func testInvalidOptionsAreRejectedBeforeReadingGrant() {
        let bad = [Array(args.dropLast(2)), args + ["--runtime", "curl"], args + ["--origin", "https://x"],
                   args + ["--flow", "../bad"], args + ["--field", "error"], args + ["--jsonl"],
                   args + ["--runtime-version", "v22.22.1\n"], args + ["--runtime-version", "22.0"],
                   args + ["--project"], args + ["--project", ""],
                   args + ["--project", "PRIVATE\0DIRECTORY"], args + ["--project", ".", "--project", "."],
                   args + ["--", "npm", "test"], ["client", "run"], ["doctor", "--runtime", "node"],
                   ["doctor", "--project", "."], ["status", "--project", "."],
                   ["client", "plan", "--runtime", "curl", "--origin", "https://localhost", "--project", "."],
                   ["client", "run", "--runtime", "node", "--origin", "https://localhost", "--ca", "/ca.pem",
                    "--project", ".", "--", "node", "test.js"],
                   ["client", "plan", "--runtime", "python", "--origin", "https://x"],
                   ["client", "plan", "--runtime", "curl", "--origin", "https://user:private@host"]]
        for command in bad {
            let code = CLIClient.run(command, grantFromEnvironment: "/private/path",
                                     readGrant: { _ in XCTFail("Grant read"); return "" },
                                     call: { _, _, _ in XCTFail("Sent request"); return CLIReply() },
                                     write: { _ in XCTFail("Unexpected output") },
                                     diagnose: { XCTAssertFalse($0.contains("private")) })
            XCTAssertEqual(code, 2, command.joined(separator: " "))
        }
    }

    func testVersionIsCallerSuppliedAndPATHChecksDoNotLaunchAnything() throws {
        for version in ["22.21.0", "22.22.1", "24.5.0", "25.0.0", "v26.7.0"] {
            XCTAssertEqual(CLIClientPlan(runtime: "node", origin: args.last, version: version)?.proxyFlag, .documented)
        }
        for version in ["20.0.0", "22.20.9", "23.9.1", "24.4.1"] {
            XCTAssertEqual(CLIClientPlan(runtime: "node", origin: args.last, version: version)?.proxyFlag, .unsupported)
        }
        let node = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: nil))
        XCTAssertEqual(node.proxyFlag, .unknown)
        XCTAssertNil(node.version)
        XCTAssertFalse(node.output(scope: scope, row: nil, path: nil).executableOnPath)
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let probe = directory.appending(path: "node")
        let sentinel = directory.appending(path: "ran")
        try "#!/bin/sh\ntouch '\(sentinel.path)'\n".write(to: probe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        XCTAssertTrue(node.output(scope: scope, row: nil, path: directory.path).executableOnPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
        let curl = try XCTUnwrap(CLIClientPlan(runtime: "curl", origin: args.last, version: "8.7.1"))
        XCTAssertEqual(curl.proxyFlag, .notApplicable)
    }

    func testPlanMatchesCLIExampleAndHasNoRunnableCommandOrCredential() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        try FileManager.default.createSymbolicLink(atPath: directory.appending(path: "node").path,
                                                   withDestinationPath: "/usr/bin/false")
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: "v26.7.0"))
        var output = CLIDoctor.explain(.init(scope: scope))
        output.clientPlan = plan.output(scope: scope, row: nil, path: directory.path)
        let data = try JSONEncoder().encode(output)
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/client-plan.json")
        let example = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, example)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(directory.path))
    }

    func testProjectPlanMatchesExampleAndOnlyReturnsRecognizedHints() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        try FileManager.default.createSymbolicLink(atPath: directory.appending(path: "node").path,
                                                   withDestinationPath: "/usr/bin/false")
        try "v26.7.0\n".write(to: directory.appending(path: ".node-version"), atomically: true, encoding: .utf8)
        let package = """
            {"name":"PRIVATE_PACKAGE", "scripts":{"test":"PRIVATE_COMMAND"},
             "engines":{"node":"26.7.0"}, "volta":{"node":"v26.7.0"},
             "dependencies":{"axios":"PRIVATE_SPECIFIER", "PRIVATE_DEPENDENCY":"1.0.0"},
             "devDependencies":{"axios":"1.0.0", "undici":"2.0.0"},
             "optionalDependencies":{"node-fetch":42}}
            """
        let file = directory.appending(path: "package.json")
        try package.write(to: file, atomically: true, encoding: .utf8)
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: nil, project: directory.path))
        var output = CLIDoctor.explain(.init(scope: scope))
        output.clientPlan = plan.output(scope: scope, row: nil, path: directory.path)
        let data = try JSONEncoder().encode(output)
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/client-project.json")
        let example = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, example)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(directory.path))
        XCTAssertFalse(text.contains("PRIVATE"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), package)
    }

    func testProjectVersionsIgnoreRangesAndCompareExactDeclarations() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let versionFile = directory.appending(path: ".nvmrc")
        let packageFile = directory.appending(path: "package.json")
        try "lts/*\n".write(to: versionFile, atomically: true, encoding: .utf8)
        try #"{"engines":{"node":">=22.21.0"}, "peerDependencies":{"got":"*"}}"#
            .write(to: packageFile, atomically: true, encoding: .utf8)

        func plan(_ version: String?) throws -> CLIClientPlan.Output {
            let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: version, project: directory.path))
            return plan.output(scope: scope, row: nil, path: nil)
        }

        let unknown = try plan(nil)
        XCTAssertEqual(unknown.project?.versionEvidence, .unknown)
        XCTAssertNil(unknown.project?.nodeVersion)
        XCTAssertEqual(unknown.project?.clientLibraries, [.got])
        try " v22.21.0\r\n".write(to: versionFile, atomically: true, encoding: .utf8)
        let same = try plan("22.21.0")
        XCTAssertEqual(same.project?.versionEvidence, .same)
        XCTAssertEqual(same.project?.nodeVersion, "22.21.0")
        XCTAssertEqual(same.nodeProxyFlag, .documented)
        let mismatch = try plan("22.20.0")
        XCTAssertEqual(mismatch.project?.versionEvidence, .conflicting)
        XCTAssertEqual(mismatch.project?.nodeVersion, "22.21.0")
        XCTAssertEqual(mismatch.runtimeVersion, "22.20.0")
        XCTAssertEqual(mismatch.nodeProxyFlag, .unsupported)
        try #"{"volta":{"node":"24.5.0"}}"#.write(to: packageFile, atomically: true, encoding: .utf8)
        let conflict = try plan(nil)
        XCTAssertEqual(conflict.project?.versionEvidence, .conflicting)
        XCTAssertNil(conflict.project?.nodeVersion)
        XCTAssertEqual(conflict.nodeProxyFlag, .unknown)
    }

    func testProjectIgnoresSymlinksFIFOsAndOversizedFiles() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let external = try makeTemporaryDirectory(mode: 0o700).appending(path: "private-version")
        try "22.21.0".write(to: external, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: ".nvmrc"), withDestinationURL: external)
        XCTAssertEqual(mkfifo(directory.appending(path: ".node-version").path, 0o600), 0)
        let package = directory.appending(path: "package.json")
        try (#"{"dependencies":{"axios":"1.0.0"}}"# + String(repeating: " ", count: 64 * 1024))
            .write(to: package, atomically: true, encoding: .utf8)
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: nil, project: directory.path))
        let project = try XCTUnwrap(plan.output(scope: scope, row: nil, path: nil).project)
        XCTAssertEqual(project.versionEvidence, .unknown)
        XCTAssertNil(project.nodeVersion)
        XCTAssertTrue(project.clientLibraries.isEmpty)
    }

    func testProjectIsLocalToOrdinaryAndSetupPlans() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        try "22.21.0".write(to: directory.appending(path: ".nvmrc"), atomically: true, encoding: .utf8)
        let setupScope = CLIStatus(host: scope.host, state: scope.state, session: "D4CF531B-9557-46E6-9803-FB06528F10E6",
                                   mode: scope.mode, field: nil, expiresIn: 240, tlsFailure: nil, hostInspectionActive: true)
        let receipt = CLISetupReceipt(origin: "https://api.example.test:8443", runtime: "node", port: 9191,
                                      requiresPassword: true, publicCASHA256: String(repeating: "A", count: 64))
        for setup in [false, true] {
            var requests: [CLIRequest] = []
            var output = Data()
            let command = args + ["--project", directory.path] + (setup ? ["--setup"] : [])
            let code = CLIClient.run(command, grantFromEnvironment: "grant", readGrant: { _ in "PRIVATE_GRANT" },
                                     call: { request, _, _ in requests.append(request); return .init(scope: self.scope) },
                                     callSetup: { request, _ in
                                         requests.append(request)
                                         return .init(scope: setupScope, clientSetup: receipt)
                                     }, write: { output.append($0) }, diagnose: { XCTFail($0) })
            XCTAssertEqual(code, 0)
            XCTAssertEqual(requests.map(\.action), [setup ? "clientSetupPlan" : "status"])
            let request = try XCTUnwrap(requests.first)
            let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
            let keys: Set<String> = setup ? ["action", "ids", "limit", "setupOrigin", "setupRuntime", "version"]
                : ["action", "ids", "limit", "version"]
            XCTAssertEqual(Set(try XCTUnwrap(value).keys), keys)
            XCTAssertFalse(String(decoding: output, as: UTF8.self).contains(directory.path))
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
            let plan = try XCTUnwrap(reply["clientPlan"] as? [String: Any])
            let project = try XCTUnwrap(plan["project"] as? [String: Any])
            XCTAssertEqual(project["versionEvidence"] as? String, "exact")
            XCTAssertEqual(project["nodeVersion"] as? String, "22.21.0")
            XCTAssertNil(plan["runtimeVersion"])
            XCTAssertEqual(plan["nodeProxyFlag"] as? String, "unknown")
            XCTAssertEqual(reply["clientSetup"] != nil, setup)
        }
    }

    func testProjectPreservesObservedRouteAndPrioritizesInspectionApproval() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: args.last, version: "26.7.0", project: directory.path))
        let decoded = CLIRow(id: "alias", method: "GET", state: "decoded", status: 422, milliseconds: nil, app: nil,
                             mocked: false, mapped: false, streamed: false, sequence: 1)
        let path = directory.path
        try FileManager.default.createSymbolicLink(atPath: directory.appending(path: "node").path,
                                                   withDestinationPath: "/usr/bin/false")
        let observed = plan.output(scope: scope, row: decoded, path: path)
        XCTAssertEqual(observed.routeEvidence, "sharedHost")
        XCTAssertTrue(observed.route.contains("Keep that route"))
        XCTAssertTrue(observed.nextStep.contains("Inspection worked"))
        XCTAssertNil(observed.configuration)
        let unapproved = CLIStatus(host: scope.host, state: scope.state, session: scope.session, mode: scope.mode,
                                   field: nil, expiresIn: 240, tlsFailure: nil, hostInspectionActive: false)
        let approval = plan.output(scope: unapproved, row: nil, path: path)
        XCTAssertTrue(approval.nextStep.contains("Inspect HTTPS"))
        XCTAssertTrue(approval.trust.contains("After approval"))
        XCTAssertNil(approval.configuration)
    }

    func testOneReadPreservesRedactionAndHostLevelEvidence() throws {
        var requests: [CLIRequest] = []
        var output = Data()
        let row = CLIRow(id: "alias", method: "POST", state: "decoded", status: 422, milliseconds: 9,
                         app: "PRIVATE-APP", mocked: true, mapped: false, streamed: false, sequence: 1)
        let code = CLIClient.run(args + ["--flow", "alias", "--runtime-version", "26.7.0", "--json"],
                                 grantFromEnvironment: "/private/path", readGrant: { _ in "PRIVATE-GRANT" },
                                 call: { request, _, _ in
                                     requests.append(request)
                                     return CLIReply(scope: self.scope, rows: [row])
                                 }, write: { output.append($0) }, diagnose: { XCTFail($0) },
                                 sleep: { _ in XCTFail("Should not poll") })
        XCTAssertEqual(code, 0)
        XCTAssertEqual(requests.map(\.action), ["show"])
        XCTAssertEqual(requests.first?.ids, ["alias"])
        let request = String(decoding: try JSONEncoder().encode(requests), as: UTF8.self)
        for privateValue in ["PRIVATE", "8443", "node", "api.example.test"] { XCTAssertFalse(request.contains(privateValue)) }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let plan = try XCTUnwrap(reply["clientPlan"] as? [String: Any])
        XCTAssertEqual(plan["origin"] as? String, "https://api.example.test:8443")
        XCTAssertEqual(plan["routeEvidence"] as? String, "sharedHost")
        XCTAssertEqual(plan["clientTrust"] as? String, "unknown")
        XCTAssertEqual(plan["nodeProxyFlag"] as? String, "documented")
        XCTAssertNil(plan["command"])
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("PRIVATE"))
        let diagnostics = try XCTUnwrap(reply["diagnostics"] as? [[String: String]])
        XCTAssertTrue(diagnostics.last?["guidance"]?.contains("Mock flag") == true)
    }

    func testRefusedStaleMalformedAndMismatchedScopesDoNotProduceAPlan() throws {
        let project = CLIStatus(host: "127.0.0.1", state: "live", session: "project", mode: "project",
                                field: nil, expiresIn: 42, tlsFailure: nil, runOrigin: "https://127.0.0.1:443")
        XCTAssertTrue(try XCTUnwrap(CLIClientPlan(runtime: "node", origin: "https://127.0.0.1", version: nil)).matches(project))
        for (reply, expected) in [(CLIReply(error: "denied"), 5), (CLIReply(error: "expired"), 5),
                                  (CLIReply(error: "staleSession"), 6), (CLIReply(scope: project), 5),
                                  (CLIReply(scope: scope), 5), (CLIReply(scope: scope, value: "PRIVATE"), 7)] {
            var calls = 0
            let code = CLIClient.run(Array(args.dropLast()) + ["https://127.0.0.1:7443"], grantFromEnvironment: "grant",
                                     readGrant: { _ in "PRIVATE" },
                                     call: { _, _, _ in calls += 1; return reply },
                                     write: { _ in XCTFail("Unexpected output") }, diagnose: { XCTAssertFalse($0.contains("PRIVATE")) })
            XCTAssertEqual(code, Int32(expected))
            XCTAssertEqual(calls, 1)
        }
    }

    @MainActor
    func testRealCLIStatusNeverExportsListenerPasswordOrPortAndRespectsRevocation() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let session = capture.startForTesting(.proxyListener(port: 23456), socket: try EventSocket())
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 23456)])
        try CLIInspector.start(capture: capture, host: scope.host, allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let run = try cliInvocation(grant: access.grantPath)
        let result = try await run(args)
        XCTAssertEqual(result.exit, 0)
        let output = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertFalse(output.contains("23456"))
        XCTAssertFalse(output.contains(String(repeating: "a", count: 64)))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let plan = try XCTUnwrap(reply["clientPlan"] as? [String: Any])
        XCTAssertEqual(plan["executableOnPath"] as? Bool, false)
        XCTAssertTrue((plan["nextStep"] as? String)?.contains("PATH") == true)
        access.revoke()
        let revoked = try await run(args)
        XCTAssertEqual(revoked.exit, 3)
        XCTAssertTrue(revoked.stdout.isEmpty)
        XCTAssertEqual(capture.phase, .live)
    }
}
