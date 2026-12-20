import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

final class CLISavedTransportTests: XCTestCase {
    @MainActor
    func testExecutableSavedCommandsAndLegacyDenialsUseTheSelectedCodec() async throws {
        let rows = [CLISavedRow(id: CLISavedWireTests.first, method: "POST", state: "interrupted",
                               status: 422, milliseconds: nil, sequence: 1),
                    CLISavedRow(id: CLISavedWireTests.second, method: "TLS", state: "opaqueEnded",
                               status: nil, milliseconds: nil, sequence: 2)]
        var calls = 0
        let transport = try CLITransport(savedHandler: { request in
            calls += 1
            XCTAssertTrue(CLISavedWire.valid(request))
            let selected: [CLISavedRow]
            switch request.action {
            case "savedStatus": selected = []
            case "savedList": selected = rows.reversed().filter { CLISavedWire.matches($0, request: request) }
            default:
                selected = request.ids.compactMap { id in rows.first { UUID(uuidString: $0.id) == UUID(uuidString: id) } }
                if selected.count != request.ids.count { return CLISavedReply(error: "notFound") }
            }
            return CLISavedReply(scope: CLISavedWireTests.scope, rows: selected)
        })
        defer { transport.stop() }
        let scratch = try PrivateFS.makeTempDirectory(prefix: "mitten-saved-test")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let invoke = try cliInvocation(grant: transport.grantPath, diagnostics: URL(fileURLWithPath: scratch + "/stderr"))
        for arguments in [["saved", "status"], ["saved", "flows", "list"],
                          ["saved", "flows", "list", "--status", "4xx", "--method", "POST", "--state", "interrupted"],
                          ["saved", "flows", "show", CLISavedWireTests.first.lowercased()],
                          ["saved", "flows", "diff", CLISavedWireTests.first, CLISavedWireTests.second]] {
            let result = try await invoke(arguments)
            XCTAssertEqual(result.exit, 0)
            let reply = try JSONDecoder().decode(CLISavedReply.self, from: result.stdout)
            XCTAssertEqual(reply.scope, CLISavedWireTests.scope)
        }
        XCTAssertEqual(calls, 5)
        for arguments in [["status"], ["doctor"], ["flows", "list"], ["flows", "show", CLISavedWireTests.first],
                          ["flows", "offer", CLISavedWireTests.first], ["flows", "explain", CLISavedWireTests.first],
                          ["flows", "body", CLISavedWireTests.first, "--field", "error"],
                          ["flows", "wait", CLISavedWireTests.first, "--timeout", "1s"],
                          ["flows", "watch", "--timeout", "1s"], ["capture", "start"], ["capture", "pause"],
                          ["capture", "resume"], ["capture", "stop"], ["runs", "begin", "--timeout", "1s"]] {
            let result = try await invoke(arguments)
            XCTAssertEqual(result.exit, 5, "\(arguments)")
            XCTAssertTrue(result.stdout.isEmpty)
        }
        XCTAssertEqual(calls, 5)
        let absent = try await invoke(["saved", "flows", "diff", CLISavedWireTests.first, UUID().uuidString])
        XCTAssertEqual(absent.exit, 8)
        XCTAssertTrue(absent.stdout.isEmpty)
        transport.stop()
        let stopped = try await invoke(["saved", "status"])
        XCTAssertEqual(stopped.exit, 3)
        XCTAssertTrue(stopped.stdout.isEmpty)
    }

    @MainActor
    func testOldListenerIsUnsupportedWithoutFallbackAndLegacyDTOCannotPass() async throws {
        var calls = 0
        let transport = try CLITransport { request in
            calls += 1
            XCTAssertEqual(request.action, "savedStatus")
            return CLIReply(error: "invalidRequest")
        }
        defer { transport.stop() }
        let invoke = try cliInvocation(grant: transport.grantPath)
        let result = try await invoke(["saved", "status"])
        XCTAssertEqual(result.exit, 7)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertEqual(calls, 1)
        let legacy = try CLITransport { _ in
            CLIReply(scope: CLIStatus(host: "example.test", state: "offline", session: "legacy", mode: "parcel",
                                       field: nil, expiresIn: 300, tlsFailure: nil))
        }
        defer { legacy.stop() }
        let grant = try CLITransport.readGrant(legacy.grantPath)
        let invalid = await offMainResult { try CLITransport.callSaved(CLIRequest(action: "savedStatus"), grant: grant) }
        guard case .failure(let error) = invalid else { return XCTFail("legacy reply passed") }
        XCTAssertTrue(error is CLISavedWire.InvalidMessage)
    }

    @MainActor
    func testRawRequestsRejectMalformedFieldsBeforeSavedHandlerAndDenyLegacy() async throws {
        var calls = 0
        let transport = try CLITransport(savedHandler: { _ in calls += 1; return CLISavedReply(scope: CLISavedWireTests.scope) })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let base = "{\"version\":1,\"action\":\"savedStatus\",\"ids\":[],\"limit\":20}"
        for suffix in [",\"version\":1", ",\"vers\\u0069on\":1", ",\"method\":\"GET\"", ",\"field\":null", ",\"unknown\":true"] {
            let payload = Data((String(base.dropLast()) + suffix + "}").utf8)
            let data = try await offMain { try Self.rawCall(payload, grant: grant) }
            XCTAssertEqual(try JSONDecoder().decode(CLISavedReply.self, from: data).error, "invalidRequest")
        }
        for action in ["status", "list", "show", "diff", "watch", "body", "offer", "flowExplain", "captureStart",
                       "capturePause", "captureResume", "captureStop", "runBegin", "runEnd", "runCancel", "runList"] {
            let data = try JSONEncoder().encode(CLIRequest(action: action, ids: [CLISavedWireTests.first], field: "error",
                                                         operationID: CLISavedWireTests.second))
            let reply = try await offMain { try Self.rawCall(data, grant: grant) }
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
            XCTAssertEqual(Set(root.keys), ["version", "error", "rows", "truncated"])
            XCTAssertEqual(root["error"] as? String, "denied")
        }
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testSavedOversizeReplyUsesClosedErrorAndStopCutsOffCopiedGrant() async throws {
        let transport = try CLITransport(savedHandler: { _ in
            CLISavedReply(error: String(repeating: "PRIVATE", count: 50000))
        })
        let grant = try CLITransport.readGrant(transport.grantPath)
        let reply = try await offMain { try CLITransport.callSaved(CLIRequest(action: "savedStatus"), grant: grant) }
        XCTAssertEqual(reply.error, "oversized")
        XCTAssertTrue(reply.rows.isEmpty)
        XCTAssertNil(reply.scope)
        transport.stop()
        let result = await offMainResult { try CLITransport.callSaved(CLIRequest(action: "savedStatus"), grant: grant) }
        guard case .failure(let error) = result else { return XCTFail("revoked grant succeeded") }
        XCTAssertEqual(error as? CLITransport.Failure, .unavailable)
    }

    /// Uses only the synthetic credential issued above, never a user's grant or capture file.
    private static func rawCall(_ payload: Data, grant: String) throws -> Data {
        struct Credential: Decodable { let socketPath: String; let key: Data }
        let credential = try JSONDecoder().decode(Credential.self, from: Data(grant.utf8))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              UnixSocket.withAddress(credential.socketPath, { Darwin.connect(fd, $0, $1) }) == 0 else { throw POSIXError.current }
        let nonce = Data(repeating: 17, count: 32)
        try writeAll(fd, nonce)
        let proof = try receive(64, from: fd)
        let transcript = nonce + proof.prefix(32)
        func tag(_ role: UInt8, _ body: Data) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data("mitten-cli-v1".utf8) + Data([role]) + transcript + body,
                                               using: SymmetricKey(data: credential.key)))
        }
        guard proof.suffix(32) == tag(1, Data()) else { throw POSIXError(.EPROTO) }
        var count = UInt32(payload.count).bigEndian
        try writeAll(fd, withUnsafeBytes(of: &count) { Data($0) } + payload + tag(2, payload))
        let header = try receive(4, from: fd)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...256 * 1024).contains(length) else { throw POSIXError(.EMSGSIZE) }
        let body = try receive(length, from: fd)
        guard try receive(32, from: fd) == tag(3, body) else { throw POSIXError(.EPROTO) }
        return body
    }

    private static func receive(_ count: Int, from fd: Int32) throws -> Data {
        var data = Data(count: count)
        let received = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard received == count else { throw POSIXError(.EIO) }
        return data
    }
}
