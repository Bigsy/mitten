import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureAuthorizationTests: XCTestCase {
    func testStopIsSerializedWithFinalPermitWrite() throws {
        let gate = try CaptureAuthorization(path: "/tmp/mitten-auth-stop-" + UUID().uuidString,
                                             policy: ["session": "test"])
        defer { gate.stop() }
        let engine = ProcessIdentity(id: 99, parent: getpid(), startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/engine")
        let helper = ProcessIdentity(id: 100, parent: 99, startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/helper")
        gate.start(engine: engine)
        let writing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let stopping = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            gate.issue(["session": "test"], helper: helper, currentEngine: engine) {
                writing.signal()
                _ = release.wait(timeout: .now() + 3)
            }
        }
        XCTAssertEqual(writing.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async { stopping.signal(); gate.stop(); stopped.signal() }
        XCTAssertEqual(stopping.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(stopped.wait(timeout: .now() + .milliseconds(50)), .timedOut)
        release.signal()
        XCTAssertEqual(stopped.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(gate.issue(["session": "test"], helper: helper, currentEngine: engine) { XCTFail("Issued after Stop") })
    }

    private static let permit = ["MITTEN_SESSION_ID": "session", "MITTEN_RULES_SOCKET": "/tmp/rules",
                                 "MITTEN_CAPTURE_SCOPE": "all", "MITTEN_ROUTING_DIGEST": String(repeating: "a", count: 64)]

    func testCaptureAuthorizationChecksKernelPeerChain() throws {
        let path = "/tmp/mitten-auth-wire-" + UUID().uuidString
        let policy = Self.permit
        let gate = try CaptureAuthorization(path: path, policy: policy)
        defer { gate.stop() }
        let child = Process()
        let input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", #"""
import sys,subprocess
sys.stdout.write('R'); sys.stdout.flush()
sys.stdin.readline()
client = "import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.settimeout(3); s.connect(sys.argv[1]); time.sleep(0.2); s.sendall(sys.argv[2].encode()+b'\\n'); print(s.recv(1).hex())"
subprocess.run([sys.executable, '-c', client, sys.argv[1], sys.argv[2]], check=True, timeout=5)
"""#, path, String(decoding: try JSONSerialization.data(withJSONObject: policy), as: UTF8.self)]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        // /usr/bin/python3 execs Xcode's interpreter; enroll after that exec.
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1), Data("R".utf8))
        let identity = try XCTUnwrap(ProcessCatalog.identity(child.processIdentifier))
        gate.start(engine: identity)
        input.fileHandleForWriting.write(Data("go\n".utf8))
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "01\n")
    }

    func testCaptureAuthorizationRequiresActiveRunAndItsExactEngineAndPolicy() throws {
        let path = "/tmp/mitten-auth-test-" + UUID().uuidString
        let policy = Self.permit
        let gate = try CaptureAuthorization(path: path, policy: policy)
        defer { gate.stop() }
        let engine = ProcessIdentity(id: 99, parent: getpid(), startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/engine")
        let helper = ProcessIdentity(id: 100, parent: 99, startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/helper")
        XCTAssertFalse(gate.permits(policy, helper: helper, currentEngine: engine))
        gate.start(engine: engine)
        XCTAssertTrue(gate.permits(policy, helper: helper, currentEngine: engine))
        let caEngine = ProcessIdentity(id: 101, parent: getpid(), startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/engine")
        XCTAssertFalse(gate.permits(policy, helper: helper, currentEngine: caEngine))
        var changed = policy
        changed["MITTEN_ROUTING_DIGEST"] = String(repeating: "b", count: 64)
        XCTAssertFalse(gate.permits(changed, helper: helper, currentEngine: engine))
        // A helper that also carries a process list, even an empty one, asks for another permit.
        var members = policy
        members["MITTEN_MEMBERS"] = ""
        XCTAssertFalse(gate.permits(members, helper: helper, currentEngine: engine))
        gate.stop()
        XCTAssertFalse(gate.permits(policy, helper: helper, currentEngine: engine))
        XCTAssertFalse(gate.issue(policy, helper: helper, currentEngine: engine) { XCTFail("Revoked permit was issued") })
    }

    func testRedirectorRejectsUnrelatedParentWithConsistentInputs() {
        let executable = Bundle.main.executableURL!.path
        let engine = ProcessIdentity(id: 99, parent: 98, startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/engine")
        let caller = ProcessIdentity(id: 98, parent: 1, startSeconds: 1, startMicros: 0, pidVersion: 2, path: "/unrelated")
        XCTAssertFalse(EmbeddedRedirector.authorizedParent(99, lookup: { $0 == 99 ? engine : caller }, trustedHost: { _ in true }))
        let host = ProcessIdentity(id: 98, parent: 1, startSeconds: 1, startMicros: 0, pidVersion: 2, path: executable)
        XCTAssertFalse(EmbeddedRedirector.authorizedParent(99, lookup: { $0 == 99 ? engine : host }, trustedHost: { _ in false }))
        XCTAssertTrue(EmbeddedRedirector.authorizedParent(99, lookup: { $0 == 99 ? engine : host }, trustedHost: { _ in true }))
    }

    func testManagedRunCannotRequestAnOrdinarySetupPermit() throws {
        let path = "/tmp/mitten-auth-managed-" + UUID().uuidString
        let key = CaptureAuthorization.managedSetupKey
        XCTAssertTrue(CaptureAuthorization.policyKeys.contains(key))
        var managed = Self.permit
        managed[key] = "1"
        let gate = try CaptureAuthorization(path: path, policy: managed)
        defer { gate.stop() }
        let engine = ProcessIdentity(id: 99, parent: getpid(), startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/engine")
        let helper = ProcessIdentity(id: 100, parent: 99, startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/helper")
        gate.start(engine: engine)
        XCTAssertTrue(gate.permits(managed, helper: helper, currentEngine: engine))
        XCTAssertFalse(gate.permits(Self.permit, helper: helper, currentEngine: engine))
        managed[key] = "0"
        XCTAssertFalse(gate.permits(managed, helper: helper, currentEngine: engine))
    }

    func testStartupAdvancesFromExtensionToProxyAndDoesNotCallConfigurationErrorRefusal() {
        let messages = EngineMessages()
        messages.append(Data("MITTEN_STARTUP extension-pending\n".utf8), stream: 1)
        XCTAssertEqual(messages.startupState, .extensionPending)
        messages.append(Data("MITTEN_STARTUP extension-ready\nMITTEN_STARTUP proxy-pending\n".utf8), stream: 1)
        XCTAssertEqual(messages.startupState, .proxyPending)
        messages.append(Data("MITTEN_PROXY_ERROR NEVPNErrorDomain 4\n".utf8), stream: 1)
        XCTAssertEqual(messages.latest, .proxyFailed)
        messages.append(Data("MITTEN_EXTENSION_POLICY_BLOCKED\n".utf8), stream: 1)
        XCTAssertEqual(messages.latest, .policyBlocked)
    }

    func testExternalEngineCompatibilityRequiresMatchingModuleReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appending(path: "Contents/MacOS/mitmdump")
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
        let module = root.appending(path: "Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so")
        let receipt = root.appending(path: "Contents/Resources/mitten-launcher.json")
        try FileManager.default.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: module)
        // Both the handshake and the provider identity must match.
        try Data(#"{"launcher_protocol":1,"extension_identifier":"com.hedworth.Mitten.NetworkExtension","module_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8).write(to: receipt)
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
        try Data(#"{"launcher_protocol":2,"module_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8).write(to: receipt)
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
        try Data(#"{"launcher_protocol":2,"extension_identifier":"com.hedworth.ProxyVM.PacketTunnel","module_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8).write(to: receipt)
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
        try Data(#"{"launcher_protocol":2,"extension_identifier":"com.hedworth.Mitten.NetworkExtension","module_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8).write(to: receipt)
        XCTAssertTrue(CaptureRuntime.compatibleEngine(executable))
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable.deletingLastPathComponent().appending(path: "mitmweb")))
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sibling = executable.deletingLastPathComponent().appending(path: "mitmweb")
        try Data().write(to: sibling)
        try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: sibling)
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
        try FileManager.default.removeItem(at: executable)
        try Data("changed".utf8).write(to: module)
        XCTAssertFalse(CaptureRuntime.compatibleEngine(executable))
    }

    func testEmbeddedRedirectorRejectsUnboundOrIncompleteStartup() {
        let environment = ["MITTEN_RULES_SOCKET": "/private/tmp/rules.sock", "MITTEN_SESSION_ID": "session",
                           "MITTEN_CAPTURE_SCOPE": "all", "MITTEN_ROUTING_FILE": "/private/tmp/mitten.x/routing.json",
                           "MITTEN_ROUTING_DIGEST": String(repeating: "a", count: 64)]
        let arguments = ["/Applications/Mitten.app/Contents/MacOS/Mitten", "--mitten-extension", "/tmp/mitmproxy-99"]
        XCTAssertTrue(EmbeddedRedirector.validInvocation(arguments: arguments, environment: environment, engine: 99))
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: environment, engine: 98))
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: environment, engine: 1))
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments + ["extra"], environment: environment, engine: 99))
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: [], environment: environment, engine: 99))
        for key in environment.keys {
            var missing = environment
            missing[key] = ""
            XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: missing, engine: 99))
        }
    }

    func testEmbeddedApprovalFailureSurvivesGenericExitDiagnostic() {
        let messages = EngineMessages()
        messages.append(Data("Mitten extension approval fai".utf8), stream: 1)
        messages.append(Data("led: request canceled\nmacos-redirector exited with status 1\n".utf8), stream: 1)
        XCTAssertEqual(messages.latest, .approvalFailed)
    }
}
