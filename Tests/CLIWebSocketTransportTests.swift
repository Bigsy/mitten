import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import Mitten

final class CLIWebSocketTransportTests: XCTestCase {
    @MainActor
    func testFullSizeBinaryPayloadReachesAsyncMainActorHandler() async throws {
        // Exercise a full 16 KiB message with slashes in almost every base64 position.
        let base64 = Data(repeating: 0xFF, count: 16 * 1024).base64EncodedString()
        let id = UUID().uuidString
        let transport = try CLITransport(webSocketHandler: { request in
            MainActor.preconditionIsolated()
            XCTAssertEqual(request.action, .send)
            XCTAssertEqual(request.id, id)
            XCTAssertEqual(request.direction, .sent)
            XCTAssertEqual(request.base64, base64)
            do { try await Task.sleep(for: .milliseconds(2_100)) }
            catch { XCTFail("The WebSocket handler was cancelled before its reply") }
            return CLIWebSocketReply(error: "denied")
        })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let reply = try await offMain {
            try CLITransport.callWebSocket(.init(action: .send, id: id, direction: .sent, base64: base64), grant: grant)
        }
        XCTAssertEqual(reply.error, "denied")
    }

    @MainActor
    func testEscapedTextFitsAndAmbiguousCommandsAreRejected() async throws {
        let text = String(repeating: "\u{01}", count: WebSocketEvent.payloadLimit)
        let id = UUID().uuidString
        let transport = try CLITransport(webSocketHandler: { request in
            XCTAssertEqual(request.text, text)
            return .init(error: "denied")
        })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let reply = try await offMain {
            try CLITransport.callWebSocket(.init(action: .send, id: id, direction: .received, text: text), grant: grant)
        }
        XCTAssertEqual(reply.error, "denied")
        let prefix = #"{"version":1,"action":"wsSend","id":"\#(id)","direction":"sent","text":"X""#
        for extra in [#","text":"Y""#, #","t\u0065xt":"Y""#, #","message":null"#, #","other":true"#,
                      #","base64":"AQ==""#, #","action":"wsDrop""#] {
            XCTAssertThrowsError(try CLIWebSocketRequest.decode(Data((prefix + extra + "}").utf8)))
        }
    }

    @MainActor
    func testSeparateSchemaAndFrameLimits() async throws {
        var reachedHandler = 0
        let transport = try CLITransport(webSocketHandler: { _ in
            reachedHandler += 1
            return CLIWebSocketReply(error: String(repeating: "x", count: 256 * 1024))
        })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let oversizedRequest = await offMainResult {
            try CLITransport.callWebSocket(
                .init(action: .send, id: UUID().uuidString, direction: .sent, base64: String(repeating: "x", count: 100 * 1024)),
                grant: grant)
        }
        guard case .failure(let oversizedError) = oversizedRequest else { return XCTFail("Oversized request was accepted") }
        XCTAssertEqual(oversizedError as? CLITransport.Failure, .oversized)

        let legacy = try JSONEncoder().encode(CLIRequest(action: "list"))
        XCTAssertThrowsError(try CLIWebSocketRequest.decode(legacy))
        XCTAssertEqual(reachedHandler, 0)

        let reply = try await offMain { try CLITransport.callWebSocket(.init(action: .list), grant: grant) }
        XCTAssertEqual(reply.error, "oversized")
        XCTAssertEqual(reachedHandler, 1)
    }

    @MainActor
    func testWrongGrantKindsExitFiveWithoutCallingEitherHandler() async throws {
        let traffic = try CLITransport { _ in
            XCTFail("A WebSocket command reached the traffic handler")
            return CLIReply(error: "denied")
        }
        let socket = try CLITransport(webSocketHandler: { _ in
            XCTFail("A traffic command reached the WebSocket handler")
            return CLIWebSocketReply(error: "denied")
        })
        defer { traffic.stop(); socket.stop() }
        let existingGrant = try CLITransport.readGrant(traffic.grantPath)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(existingGrant.utf8)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["version", "socketPath", "serverPID", "key"])
        for (arguments, path, diagnostic) in [
            (["ws", "list"], traffic.grantPath, "requires a WebSocket grant"),
            (["status"], socket.grantPath, "Use a traffic or Client Setup grant"),
            (["saved", "status"], socket.grantPath, "requires a saved inspection grant"),
        ] {
            let result = await offMain {
                var output = Data()
                var message = ""
                let exit = CLIClient.run(arguments, grantFromEnvironment: path, readGrant: CLITransport.readGrant,
                                         write: { output.append($0) }, diagnose: { message += $0 })
                return (exit, output, message)
            }
            XCTAssertEqual(result.0, 5, "\(arguments)")
            XCTAssertTrue(result.1.isEmpty)
            XCTAssertTrue(result.2.contains(diagnostic), result.2)
        }
    }

    @MainActor
    func testTerminalDenialClosesOtherClientsAndSurvivesEndpointDeinit() async throws {
        var started = false
        var cancelled = false
        var transport: CLITransport?
        transport = try CLITransport(webSocketHandler: { request in
            if request.limit == 1 {
                transport?.stop(afterCurrentDenial: true)
                transport = nil
                return .init(error: "expired")
            }
            started = true
            do { try await Task.sleep(for: .seconds(10)) }
            catch { cancelled = Task.isCancelled }
            return .init(error: "denied")
        })
        defer { transport?.stop(); transport = nil }
        let path = try XCTUnwrap(transport?.grantPath)
        let grant = try CLITransport.readGrant(path)
        async let other = offMainResult { try CLITransport.callWebSocket(.init(action: .list), grant: grant) }
        guard await eventually("the other handler to suspend", until: { started }) else { return }
        let reply = try await offMain { try CLITransport.callWebSocket(.init(action: .list, limit: 1), grant: grant) }
        XCTAssertEqual(reply.error, "expired")
        XCTAssertNil(reply.scope)
        XCTAssertThrowsError(try CLITransport.readGrant(path))
        guard case .failure(let error) = await other else { return XCTFail("Another client received a reply") }
        XCTAssertEqual(error as? CLITransport.Failure, .closed)
        await eventually("the other handler to be cancelled") { cancelled }
        XCTAssertThrowsError(try CLITransport.callWebSocket(.init(action: .list), grant: grant)) {
            XCTAssertEqual($0 as? CLITransport.Failure, .unavailable)
        }
    }

    @MainActor
    func testStoppingEndpointCancelsSuspendedHandler() async throws {
        var started = false
        var cancelled = false
        let transport = try CLITransport(webSocketHandler: { _ in
            started = true
            do { try await Task.sleep(for: .seconds(10)) }
            catch { cancelled = Task.isCancelled }
            return CLIWebSocketReply(error: "denied")
        })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        async let exchange = offMainResult { try CLITransport.callWebSocket(.init(action: .list), grant: grant) }
        guard await eventually("the WebSocket handler to suspend", until: { started }) else { return }
        transport.stop()
        await eventually("the WebSocket handler to be cancelled") { cancelled }
        guard case .failure(let error) = await exchange else { return XCTFail("Stopped endpoint replied") }
        XCTAssertEqual(error as? CLITransport.Failure, .closed)
    }

    @MainActor
    func testAuthenticatedRequestDisconnectedWhileMainActorWasBusyStaysStaged() async throws {
        let transport = try CLITransport(webSocketHandler: { request in
            XCTAssertEqual(request.action, .list, "The disconnected send reached the handler")
            return CLIWebSocketReply(error: "denied")
        })
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let body = try JSONEncoder().encode(CLIWebSocketRequest(action: .send, id: UUID().uuidString,
                                                                 direction: .sent, text: "staged"))
        let closed = Mutex<Result<Bool, Error>?>(nil)
        DispatchQueue.global().async {
            let outcome = Result { try Self.abandonRequest(body, grant: grant) }
            closed.withLock { $0 = outcome }
        }
        guard spin("the abandoned request to close while MainActor is occupied", until: {
            closed.withLock { $0 != nil }
        }) else { return }
        XCTAssertTrue(try XCTUnwrap(closed.withLock { $0 }).get())
        let reply = try await offMain { try CLITransport.callWebSocket(.init(action: .list), grant: grant) }
        XCTAssertEqual(reply.error, "denied")
    }

    private struct Grant: Decodable { let socketPath: String; let key: Data }

    /// Authenticate one complete request, then close the write side before the server can reply.
    private static func abandonRequest(_ body: Data, grant: String) throws -> Bool {
        let grant = try JSONDecoder().decode(Grant.self, from: Data(grant.utf8))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
              UnixSocket.withAddress(grant.socketPath, { Darwin.connect(fd, $0, $1) }) == 0
        else { throw POSIXError.current }
        let clientNonce = Data(repeating: 1, count: 32)
        try writeAll(fd, clientNonce)
        var proof = Data(count: 64)
        let received = proof.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard received == proof.count else { throw POSIXError.current }
        let input = Data("mitten-cli-v1".utf8) + Data([2]) + clientNonce + proof.prefix(32) + body
        let tag = Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: grant.key)))
        var size = UInt32(body.count).bigEndian
        try writeAll(fd, withUnsafeBytes(of: &size) { Data($0) } + body + tag)
        guard shutdown(fd, SHUT_WR) == 0 else { throw POSIXError.current }
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 0
    }
}
