import Foundation
import XCTest
@testable import Mitten

final class CLIClientRunTests: XCTestCase {
    private let origin = "https://api.example.test:8443"
    private let session = "D4CF531B-9557-46E6-9803-FB06528F10E6"
    private var scope: CLIStatus {
        .init(host: "api.example.test", state: "live", session: session, mode: "proxyListener",
              field: nil, expiresIn: 225, tlsFailure: nil, hostInspectionActive: true)
    }
    private func arguments(_ runtime: String = "node") -> [String] {
        ["client", "run", "--runtime", runtime, "--origin", origin, "--ca", "/PRIVATE/ca.pem"]
    }

    func testInvalidCommandsDoNotReadGrantOrLaunch() {
        let bad = [
            arguments(), arguments() + ["--"], arguments() + ["node", "test.mjs"],
            arguments() + ["--setup", "--", "node", "test.mjs"],
            arguments() + ["--flow", "alias", "--", "node", "test.mjs"],
            arguments() + ["--timeout", "61s", "--", "node", "test.mjs"],
            arguments() + ["--timeout", "0", "--", "node", "test.mjs"],
            arguments() + ["--runtime-version", "26.7.0", "--", "node", "test.mjs"],
            Array(arguments().dropLast(2)) + ["--", "node", "test.mjs"],
            ["status", "--", "node", "test.mjs"], ["client", "plan", "--", "node", "test.mjs"]
        ]
        let node = [["npm", "test"], ["node", "-e", "test.js"], ["node", "--require", "evil.js"],
                    ["node", "-a.js"], ["./node", "test.js"], ["curl", "test.js"], ["node", "script.sh"],
                    ["node", "test.js", "\u{202e}"], ["node", "test.js", "\n"], ["node", "test.js", "\0"]]
        let curl = [["curl", "--insecure", origin], ["curl", "-K", "file", origin], ["curl", "-L", origin],
                    ["curl", "--proxy", "http://example.test", origin], ["curl", "-H", "Host: other", origin],
                    ["curl", "-H", "Authorization: PRIVATE", origin], ["curl", "--data", "@file", origin],
                    ["curl", origin, origin], ["curl", origin + "@evil.test"], ["curl", "https://api.example.test"],
                    ["curl", "--header", "Content-Type: unset\r\nHost: other", origin]]
        for args in bad + node.map({ arguments() + ["--"] + $0 }) + curl.map({ arguments("curl") + ["--"] + $0 }) {
            let result = CLIClient.run(args, grantFromEnvironment: "grant", readGrant: { _ in
                XCTFail("Invalid command read grant")
                return ""
            }, call: { _, _, _ in XCTFail("Ordinary call"); return CLIReply() },
               callSetup: { _, _ in XCTFail("Setup call"); return CLISetupReply() },
               write: { _ in XCTFail("Unexpected output") }, diagnose: { XCTAssertFalse($0.contains("PRIVATE")) })
            XCTAssertEqual(result, 2, "\(args)")
        }
    }

    func testOnlyOriginAndRuntimeCrossTheWireEvenWhenChildHasCLIOptions() throws {
        let node = arguments() + ["--timeout", "10s", "--json", "--", "/opt/bin/node", "PRIVATE.js",
                                  "--grant", "/PRIVATE/grant", "--", "--json", "--origin"]
        let curl = arguments("curl") + ["--", "curl", "--header", "Content-Type: application/json",
                                       "-H", "X-Mitten-Test: PRIVATE", "--data-binary", "{}", origin + "/PRIVATE"]
        for (args, runtime) in [(node, "node"), (curl, "curl")] {
            var reads = 0
            let result = CLIClient.run(args, grantFromEnvironment: "/grant", readGrant: { path in
                XCTAssertEqual(path, "/grant")
                return "PRIVATE-TOKEN"
            }, call: { _, _, _ in XCTFail("Ordinary call"); return CLIReply() },
               callSetup: { request, _ in
                reads += 1
                XCTAssertEqual(request.setupOrigin, self.origin)
                XCTAssertEqual(request.setupRuntime, runtime)
                XCTAssertEqual(request.action, "clientSetupPlan")
                let frame = try JSONEncoder().encode(request)
                XCTAssertNoThrow(try CLISetupWire.decodeRequest(frame))
                XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains("PRIVATE"))
                return CLISetupReply(error: "denied")
            }, write: { _ in XCTFail("Denied") }, diagnose: { XCTAssertFalse($0.contains("PRIVATE")) })
            XCTAssertEqual(result, 5)
            XCTAssertEqual(reads, 1)
        }
    }

    func testLocalReviewRechecksSetupAndKeepsSecretsOutOfTheChild() throws {
        let dir = try makeTemporaryDirectory(mode: 0o700)
        let ca = try CaptureCertificate.prepare(in: dir, engine: CaptureRuntime.embeddedEngine())
        let tool = dir.appending(path: "node")
        let script = dir.appending(path: "test with spaces.mjs")
        let marker = dir.appending(path: "ran")
        let password = String(repeating: "d", count: 64)
        let synthetic = """
        #!/bin/sh
        [ "$1" = --use-env-proxy ] && [ "$3" = '$(exit 6)' ] || exit 11
        [ -z "$MITTEN_GRANT$NODE_OPTIONS$NODE_TLS_REJECT_UNAUTHORIZED$no_proxy$https_proxy" ] || exit 12
        case "$HTTPS_PROXY" in http://mitten:*@127.0.0.1:*) ;; *) exit 13 ;; esac
        IFS= read -r line < "$NODE_EXTRA_CA_CERTS" || exit 14
        [ "$line" = '-----BEGIN CERTIFICATE-----' ] || exit 15
        printf '%s' "$HTTPS_PROXY" > "$4"
        exit 23
        """
        try synthetic.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        try Data().write(to: script)
        let request = CLIRequest(action: "clientSetupPlan", setupOrigin: origin, setupRuntime: "node")
        let plan = try XCTUnwrap(CLIClientPlan(runtime: "node", origin: origin, version: nil))
        let command = ["node", script.path, "$(exit 6)", marker.path]
        let env = ["PATH": dir.path, "MITTEN_GRANT": "/PRIVATE/grant", "NODE_OPTIONS": "PRIVATE",
                   "NODE_TLS_REJECT_UNAUTHORIZED": "0", "no_proxy": "*", "https_proxy": "PRIVATE"]
        let settings = CLISetupReceipt(origin: origin, runtime: "node", port: 9191, requiresPassword: true,
                                       publicCASHA256: ca.fingerprint)
        let reply = CLISetupReply(scope: scope, clientSetup: settings)
        func run(_ file: URL, environment: [String: String]? = nil, ask: (String) -> String?,
                 refresh: CLISetupReply? = nil) throws -> CLIClientRun.Output {
            let test = try XCTUnwrap(CLIClientRun(plan: plan, ca: file.path, timeout: 5, command: command))
            return try test.execute(scope: scope, receipt: settings, request: request, grant: "PRIVATE-TOKEN",
                                    grantPath: "/PRIVATE/grant", environment: environment ?? env,
                                    ask: ask, check: { _, _ in refresh ?? reply })
        }

        let noPrompt: (String) -> String? = { _ in XCTFail("Unexpected approval prompt"); return nil }
        XCTAssertThrowsError(try run(ca.publicURL, environment: [:], ask: noPrompt))
        XCTAssertThrowsError(try run(ca.publicURL, environment: ["PATH": dir.path, "NODE_EXTRA_CA_CERTS": "custom"], ask: noPrompt))
        XCTAssertThrowsError(try run(dir.appending(path: CaptureCertificate.signingFile), ask: noPrompt))
        XCTAssertThrowsError(try run(ca.publicURL, ask: { _ in "no" }))
        let changed = CLISetupReceipt(origin: origin, runtime: "node", port: 9192, requiresPassword: true,
                                      publicCASHA256: ca.fingerprint)
        for stale in [CLISetupReply(error: "expired"), .init(scope: scope, clientSetup: changed)] {
            XCTAssertThrowsError(try run(ca.publicURL, ask: { prompt in
                XCTAssertTrue(prompt.contains("Type RUN"))
                return "RUN"
            }, refresh: stale))
        }
        let observed = try XCTUnwrap(CLIClientRun(plan: plan, ca: ca.publicURL.path, timeout: 5,
                                                  command: command, observe: true))
        XCTAssertThrowsError(try observed.execute(scope: scope, receipt: settings, request: request,
                                                  grant: "PRIVATE-TOKEN", grantPath: "/PRIVATE/grant",
                                                  environment: env, ask: { prompt in
            XCTAssertTrue(prompt.contains("replaces the previous check"))
            return "RUN"
        }, check: { registration, _ in
            XCTAssertEqual(registration.action, "clientSetupObserve")
            XCTAssertNotNil(registration.runID)
            return CLISetupReply(error: "denied")
        })) { error in
            XCTAssertEqual((error as? CLIClient.Failure)?.code, 5)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let modified = try run(ca.publicURL, ask: { prompt in
            if prompt.contains("Type RUN") {
                try? Data("updated".utf8).write(to: script, options: .atomic)
                return "RUN"
            }
            return password
        })
        XCTAssertEqual(modified.clientRun.state, "accessLost")
        XCTAssertEqual(modified.scope.expiresIn, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        var prompts: [String] = []
        let completed = try run(ca.publicURL, ask: {
            prompts.append($0)
            return prompts.count == 1 ? "RUN" : password
        })
        XCTAssertEqual(prompts.count, 2)
        for expected in [script.path, tool.path, origin, "127.0.0.1:9191", ca.fingerprint, "--use-env-proxy", "$(exit 6)"] {
            XCTAssertTrue(prompts[0].contains(expected))
        }
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(completed.clientRun.exitCode, 23)
        XCTAssertEqual(completed.clientRun.connection, "unobserved")
        let proxy = try String(contentsOf: marker, encoding: .utf8)
        XCTAssertFalse(proxy.contains(password))
        let output = String(decoding: try JSONEncoder().encode(completed), as: UTF8.self)
        for forbidden in [password, "PRIVATE", tool.path, script.path, marker.path, ca.publicURL.path, proxy, ca.fingerprint] {
            XCTAssertFalse(output.contains(forbidden))
        }
    }

    func testExampleMatchesLocalRunEnvelope() throws {
        let receipt = CLIClientRun.Receipt(id: "881EC78F-F3E8-453B-9537-67F0CFB2CD69", origin: origin, runtime: .node,
                                           state: "exited", exitCode: 1, signal: nil, connection: "connected", cleanedUp: true)
        let output = CLIClientRun.Output(scope: scope, clientRun: receipt)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/cli-examples/client-run.json")
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: example)) as? NSDictionary
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(output)) as? NSDictionary, expected)
    }
}
