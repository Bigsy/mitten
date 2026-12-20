import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

/// Raw authenticated peers exercise defects Codable would otherwise discard.
/// The fixture uses only private synthetic credentials and Unix sockets.
final class CLIDoctorWireTests: XCTestCase {
    private static let alias = "217C92F7-9879-4CA8-824C-59569A7474E9"
    private static let explanation = """
        {"version":1,"scope":{"host":"api.example.test","state":"live","session":"share-1","mode":"allApps","expiresIn":240},"rows":[{"id":"217C92F7-9879-4CA8-824C-59569A7474E9","method":"POST","state":"pending","mocked":false,"mapped":false,"streamed":false,"sequence":1}],"truncated":false,"explanation":{"decisions":[{"phase":"request","action":"breakpoint","outcome":"held"}],"holdQueue":{"state":"observed","phases":["request"]}}}
        """

    func testExplainWireRejectsDefectsAtEveryObjectBoundaryAndStrictTypes() throws {
        let base = Self.explanation
        func validate(_ raw: String) throws {
            let data = Data(raw.utf8)
            try CLIExplain.validateWireReply(data)
            try CLIExplain.validate(JSONDecoder().decode(CLIReply.self, from: data), id: Self.alias)
        }
        try validate(base)
        // Compact re-encoding loses wire padding; enforce the original value's
        // exact byte bound while allowing ordinary JSON whitespace outside it.
        let explanationStart = "\"explanation\":{"
        let valueSize = base.utf8.count - base.range(of: explanationStart)!.lowerBound.utf16Offset(in: base)
            - "\"explanation\":".utf8.count - 1
        let atLimit = base.replacingOccurrences(of: explanationStart,
                                               with: explanationStart + String(repeating: " ", count: 2048 - valueSize))
        try validate(atLimit)
        XCTAssertThrowsError(try validate(atLimit.replacingOccurrences(of: explanationStart, with: explanationStart + " ")))
        try validate(base.replacingOccurrences(of: explanationStart, with: "\"explanation\": " + String(repeating: " ", count: 2048) + "{"))
        let escaped = base.replacingOccurrences(of: "\"explanation\":{", with: "\"explanation\":{ " + String(repeating: " ", count: 2048))
        XCTAssertThrowsError(try validate(escaped))
        var variants: [String] = []
        // Root, scope, row, explanation, decision and queue all remain closed.
        for token in ["\"version\":1", "\"host\":\"api.example.test\"", "\"sequence\":1",
                      "\"decisions\":[{\"phase\":\"request\",\"action\":\"breakpoint\",\"outcome\":\"held\"}]",
                      "\"outcome\":\"held\"", "\"phases\":[\"request\"]"] {
            variants.append(base.replacingOccurrences(of: token, with: token + "," + token))
            variants.append(base.replacingOccurrences(of: token, with: token + ",\"PRIVATE-UNKNOWN\":\"PRIVATE-HOLD\""))
            let key = String(token.prefix(through: token.firstIndex(of: ":")!))
            variants.append(base.replacingOccurrences(of: token, with: key + "null"))
        }
        for (token, replacement) in [
            ("\"version\":1", "\"version\":true"), ("\"version\":1", "\"version\":2"),
            ("\"truncated\":false", "\"truncated\":0"), ("\"mocked\":false", "\"mocked\":0"),
            ("\"mapped\":false", "\"mapped\":\"false\""), ("\"streamed\":false", "\"streamed\":1"),
            ("\"expiresIn\":240", "\"expiresIn\":true"), ("\"expiresIn\":240", "\"expiresIn\":1.5"),
            ("\"sequence\":1", "\"sequence\":true"), ("\"sequence\":1", "\"sequence\":1.5"),
            ("\"sequence\":1", "\"sequence\":1,\"status\":true"),
            ("\"state\":\"pending\"", "\"state\":\"failed\",\"milliseconds\":true"),
            ("\"state\":\"pending\"", "\"state\":\"failed\",\"milliseconds\":1e999"),
            ("\"state\":\"pending\"", "\"state\":\"decoded\",\"status\":99"),
            ("\"state\":\"pending\"", "\"state\":\"decoded\""),
            ("\"expiresIn\":240", "\"expiresIn\":240,\"hostInspectionActive\":1"),
            ("\"host\":\"api.example.test\"", "\"host\":false"),
            ("\"outcome\":\"held\"", "\"outcome\":\"prepared\""),
            ("\"phase\":\"request\"", "\"phase\":\"PRIVATE-PHASE\""),
            ("\"phases\":[\"request\"]", "\"phases\":[false]"),
            ("\"state\":\"observed\"", "\"state\":\"unavailable\""),
            ("\"state\":\"pending\"", "\"state\":\"opaque\""),
            ("\"method\":\"POST\"", "\"method\":\"TLS\"")
        ] { variants.append(base.replacingOccurrences(of: token, with: replacement)) }
        for field in ["cursor", "value", "run", "operation", "offer", "diagnostics", "error"] {
            variants.append(String(base.dropLast()) + ",\"\(field)\":null}")
            variants.append(String(base.dropLast()) + ",\"\(field)\":{}}")
        }
        for field in ["captureControl", "runOrigin"] {
            for value in ["false", "null", "\"PRIVATE-DESTINATION\""] {
                variants.append(base.replacingOccurrences(of: "\"expiresIn\":240", with: "\"expiresIn\":240,\"\(field)\":\(value)"))
            }
        }
        for field in ["app", "replayOf"] {
            variants.append(base.replacingOccurrences(of: "\"sequence\":1", with: "\"sequence\":1,\"\(field)\":null"))
        }
        for raw in variants {
            XCTAssertNotEqual(raw, base)
            XCTAssertThrowsError(try validate(raw))
        }
        let error = "{\"version\":1,\"error\":\"denied\",\"rows\":[],\"truncated\":false}"
        try validate(error)
        for raw in [error.replacingOccurrences(of: "\"denied\"", with: "null"),
                    error.replacingOccurrences(of: "\"denied\"", with: "true"),
                    error.replacingOccurrences(of: "\"version\":1", with: "\"version\":true"),
                    error.replacingOccurrences(of: "\"error\":\"denied\"", with: "\"error\":\"denied\",\"error\":\"denied\""),
                    error.replacingOccurrences(of: "\"truncated\":false", with: "\"truncated\":0"),
                    String(error.dropLast()) + ",\"scope\":null}",
                    String(error.dropLast()) + ",\"value\":\"PRIVATE-ERROR\"}"] {
            XCTAssertThrowsError(try validate(raw))
        }
    }

    func testExecutableExplainUsesAuthenticatedRawHookWithOneReadAndNoSensitiveOutput() async throws {
        let base = Self.explanation
        let sensitive = ["32D8514E-1D82-4DD9-A46B-16AF6E4025BC",
                         "78779F8E-1184-4853-B7C2-464D18F28235", "https://private.invalid/destination",
                         "PRIVATE-BODY", "PRIVATE-APP", "PRIVATE-ERROR", "PRIVATE-HOLD"]
        let extra = "{\"sourceID\":\"\(sensitive[0])\",\"ruleID\":\"\(sensitive[1])\",\"destination\":\"\(sensitive[2])\",\"body\":\"\(sensitive[3])\",\"app\":\"\(sensitive[4])\",\"error\":\"\(sensitive[5])\",\"hold\":\"\(sensitive[6])\"}"
        let error: (String) -> String = { "{\"version\":1,\"error\":\"\($0)\",\"rows\":[],\"truncated\":false}" }
        let cases: [(String, Int32)] = [
            (base, 0),
            (base.replacingOccurrences(of: "\"phases\":[\"request\"]", with: "\"phases\":[]"), 0),
            (base.replacingOccurrences(of: "[{\"phase\":\"request\",\"action\":\"breakpoint\",\"outcome\":\"held\"}]", with: "[]")
                 .replacingOccurrences(of: "\"phases\":[\"request\"]", with: "\"phases\":[]"), 0),
            (base.replacingOccurrences(of: "{\"state\":\"observed\",\"phases\":[\"request\"]}", with: "{\"state\":\"unavailable\"}"), 0),
            (error("invalidRequest"), 7), (error("denied"), 5), (error("notFound"), 8),
            (base.replacingOccurrences(of: "\"outcome\":\"held\"", with: "\"outcome\":\"held\",\"outcome\":\"held\""), 7),
            (base.replacingOccurrences(of: "\"expiresIn\":240", with: "\"expiresIn\":240,\"field\":null"), 7),
            (base.replacingOccurrences(of: "\"explanation\":{", with: "\"explanation\":{ " + String(repeating: " ", count: 2048)), 7),
            (String(base.dropLast()) + ",\"private\":\(extra)}", 7),
            (base.replacingOccurrences(of: "\"sequence\":1", with: "\"sequence\":1,\"app\":\"PRIVATE-APP\""), 7),
            (String(error("denied").dropLast()) + ",\"value\":\(extra)}", 7)
        ]
        for (raw, code) in cases {
            let result = try await rawPeer(raw, arguments: ["flows", "explain", Self.alias], action: "flowExplain")
            XCTAssertEqual(result.exit, code)
            if code == 0 {
                let reply = try JSONDecoder().decode(CLIReply.self, from: result.stdout)
                try CLIExplain.validate(reply, id: Self.alias)
                XCTAssertEqual(result.stdout.split(separator: 10).count, 1)
                XCTAssertTrue(result.stderr.isEmpty)
            } else {
                XCTAssertTrue(result.stdout.isEmpty)
                if code == 7 { XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "mitten: The running app returned an incompatible CLI response.\n") }
            }
            for sentinel in sensitive {
                XCTAssertFalse(String(decoding: result.stdout + result.stderr, as: UTF8.self).contains(sentinel))
            }
        }
        let status = "{\"version\":1,\"scope\":{\"host\":\"api.example.test\",\"state\":\"live\",\"session\":\"share-1\",\"mode\":\"allApps\",\"expiresIn\":240},\"rows\":[],\"truncated\":false}"
        for command in ["status", "doctor"] {
            let ordinary = try await rawPeer(status, arguments: [command], action: "status")
            XCTAssertEqual(ordinary.exit, 0)
            XCTAssertTrue(ordinary.stderr.isEmpty)
            XCTAssertFalse(ordinary.stdout.isEmpty)
            let unsolicited = String(status.dropLast()) + ",\"explanation\":{\"decisions\":[],\"holdQueue\":{\"state\":\"unavailable\"}}}"
            let rejected = try await rawPeer(unsolicited, arguments: [command], action: "status")
            XCTAssertEqual(rejected.exit, 7)
            XCTAssertTrue(rejected.stdout.isEmpty)
        }
    }

    private func rawPeer(_ raw: String, arguments: [String], action: String) async throws
        -> (exit: Int32, stdout: Data, stderr: Data) {
        let directory = try PrivateFS.makeTempDirectory(prefix: "mitten-explain-wire")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = directory + "/socket"
        let grantPath = directory + "/grant"
        let key = Data(repeating: 7, count: 32)
        try PrivateFS.writeExclusive(JSONEncoder().encode(Grant(socketPath: socketPath, serverPID: getpid(), key: key)), to: grantPath)
        let listener = try Self.listen(socketPath)
        defer { close(listener) }
        async let server: Void = offMain {
            try Self.serve(listener, key: key, payload: Data(raw.utf8), action: action)
        }
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let result = try await Task.detached {
            let child = Process()
            let output = Pipe(), diagnostic = Pipe()
            child.executableURL = executable
            child.arguments = ["--cli", "--grant", grantPath] + arguments
            child.environment = [:]
            child.standardOutput = output
            child.standardError = diagnostic
            try child.run()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = diagnostic.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            return (exit: child.terminationStatus, stdout: stdout, stderr: stderr)
        }.value
        try await server
        var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&waiting, 1, 0), 0, "The one-shot command made another connection")
        return result
    }

    func testExecutableRejectsWireOnlyDefectsWithoutChangingOrdinaryStatus() async throws {
        let scope = CLIStatus(host: "api.example.test", state: "live", session: "share-1",
                              mode: "allApps", field: nil, expiresIn: 240, tlsFailure: nil)
        let normal = CLIReply(scope: scope)
        let base = String(decoding: try JSONEncoder().encode(normal), as: UTF8.self)
        let variants = [
            String(base.dropLast()) + ",\"advice\":\"DO-NOT-PRINT\"}",
            base.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1"),
            base.replacingOccurrences(of: "\"expiresIn\":240", with: "\"expiresIn\":240,\"field\":null")
        ]
        for raw in variants {
            XCTAssertNotEqual(raw, base)
            let payload = Data(raw.utf8)
            // Isolate the wire boundary: all three pass post-Codable semantics.
            try CLIDoctor.validate(JSONDecoder().decode(CLIReply.self, from: payload), id: nil)
            let directory = try PrivateFS.makeTempDirectory(prefix: "mitten-doctor-wire")
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let socketPath = directory + "/socket"
            let grantPath = directory + "/grant"
            let key = Data(repeating: 7, count: 32)
            try PrivateFS.writeExclusive(JSONEncoder().encode(Grant(socketPath: socketPath, serverPID: getpid(), key: key)),
                                         to: grantPath)
            let listener = try Self.listen(socketPath)
            defer { close(listener) }
            async let server: Void = offMain {
                for _ in 0..<2 { try Self.serve(listener, key: key, payload: payload) }
            }
            let invoke = try cliInvocation(grant: grantPath)
            let doctor = try await invoke(["doctor"])
            XCTAssertEqual(doctor.exit, 7)
            XCTAssertTrue(doctor.stdout.isEmpty)
            let ordinary = try await invoke(["status"])
            XCTAssertEqual(ordinary.exit, 0)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: ordinary.stdout) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: JSONEncoder().encode(normal)) as? NSDictionary)
            try await server
        }
    }

    private struct Grant: Encodable {
        let version = 1
        let socketPath: String
        let serverPID: pid_t
        let key: Data
    }

    private static func listen(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError.current }
        guard UnixSocket.withAddress(path, { Darwin.bind(fd, $0, $1) }) == 0,
              chmod(path, 0o600) == 0, Darwin.listen(fd, 1) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        return fd
    }

    private static func serve(_ listener: Int32, key: Data, payload: Data, action: String = "status") throws {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 4000) > 0 else { throw POSIXError(.ETIMEDOUT) }
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw POSIXError.current
        }
        let nonce = try receive(32, from: fd)
        let serverNonce = Data(repeating: 9, count: 32)
        let transcript = nonce + serverNonce
        try writeAll(fd, serverNonce + tag(1, transcript: transcript, payload: Data(), key: key))
        let header = try receive(4, from: fd)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...4096).contains(length) else { throw POSIXError(.EMSGSIZE) }
        let request = try receive(length, from: fd)
        let proof = try receive(32, from: fd)
        let decoded = try JSONDecoder().decode(CLIRequest.self, from: request)
        guard proof == tag(2, transcript: transcript, payload: request, key: key), decoded.action == action else {
            throw POSIXError(.EPROTO)
        }
        if action == "flowExplain" {
            guard decoded.ids == [alias], decoded.limit == 20, decoded.version == 1,
                  decoded.status == nil, decoded.method == nil, decoded.state == nil, decoded.flag == nil,
                  decoded.cursor == nil, decoded.field == nil, decoded.runID == nil,
                  decoded.timeoutSeconds == nil, decoded.operationID == nil else { throw POSIXError(.EPROTO) }
        }
        var count = UInt32(payload.count).bigEndian
        let size = withUnsafeBytes(of: &count) { Data($0) }
        try writeAll(fd, size + payload + tag(3, transcript: transcript, payload: payload, key: key))
    }

    private static func tag(_ role: UInt8, transcript: Data, payload: Data, key: Data) -> Data {
        let input = Data("mitten-cli-v1".utf8) + Data([role]) + transcript + payload
        return Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key)))
    }

    private static func receive(_ count: Int, from fd: Int32) throws -> Data {
        var bytes = Data(count: count)
        let received = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard received == count else { throw POSIXError(.EIO) }
        return bytes
    }
}
