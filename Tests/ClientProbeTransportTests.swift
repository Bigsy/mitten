import Foundation
import os
import XCTest
@testable import Mitten

final class ClientProbeTransportTests: XCTestCase {
    func testMatchingCAAllowsOneMarkedGETWithoutFollowingRedirect() async throws {
        let fixture = try startFixture("redirect")
        let probe = UUID()
        let marker = UUID()
        let password = "listener-test-password"
        let result = await ClientProbeTransport.run(
            origin: fixture.origin, listener: .init(port: fixture.port, access: .password(password)),
            certificatePEM: fixture.certificate, probeID: probe, marker: marker, authorized: { true }
        )

        XCTAssertEqual(result, .init(connection: "connected", exitCode: 0))
        let connect = try fixture.readHead()
        XCTAssertEqual(connect.first, "CONNECT localhost:\(fixture.port) HTTP/1.1")
        XCTAssertTrue(connect.contains("X-Mitten-Client-Run: \(marker.uuidString)"))
        XCTAssertTrue(connect.contains("Proxy-Authorization: Basic " + Data("mitten:\(password)".utf8).base64EncodedString()))
        XCTAssertFalse(connect.joined().contains(probe.uuidString))

        let request = try fixture.readHead()
        XCTAssertEqual(request.first, "GET / HTTP/1.1")
        XCTAssertTrue(request.contains("X-Mitten-Probe: \(probe.uuidString)"))
        XCTAssertFalse(request.joined().contains(marker.uuidString))
        XCTAssertFalse(request.dropFirst().contains { line in
            let name = line.split(separator: ":").first?.lowercased()
            return ["authorization", "proxy-authorization", "cookie", "transfer-encoding", "content-length"].contains(name)
        })
    }

    func testUntrustedCertificateFailsAfterConnect() async throws {
        let fixture = try startFixture("untrusted")
        let result = await run(fixture)

        XCTAssertEqual(result, .init(connection: "connected", exitCode: 60))
        XCTAssertEqual(try fixture.readHead().first, "CONNECT localhost:\(fixture.port) HTTP/1.1")
        XCTAssertEqual(try fixture.readLine(), "tls-rejected")
    }

    func testProxyAuthenticationFailureIsReportedByRelay() async throws {
        let fixture = try startFixture("proxy-auth")
        let result = await run(fixture)

        XCTAssertEqual(result.connection, "proxyAuthentication")
        XCTAssertNotEqual(result.exitCode, 0)
    }

    func testResponseOverSizeLimitStopsCurlWithOrWithoutContentLength() async throws {
        for scenario in ["oversized", "chunked"] {
            let fixture = try startFixture(scenario)
            let result = await run(fixture, certificate: fixture.certificate)

            XCTAssertEqual(result, .init(connection: "connected", exitCode: 63), scenario)
            _ = try fixture.readHead()
            XCTAssertEqual(try fixture.readHead().first, "GET / HTTP/1.1")
        }
    }

    func testCancellationClosesStalledConnect() async throws {
        let fixture = try startFixture("stall")
        let task = Task { await run(fixture) }
        defer { task.cancel() }
        XCTAssertEqual(try fixture.readHead().first, "CONNECT localhost:\(fixture.port) HTTP/1.1")

        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value

        XCTAssertEqual(result, .init(connection: "cancelled", exitCode: nil))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(try fixture.readLine(), "closed")
    }

    func testRevocationClosesStalledConnect() async throws {
        let fixture = try startFixture("stall")
        let permission = OSAllocatedUnfairLock(initialState: true)
        let task = Task { await run(fixture, authorized: { permission.withLock { $0 } }) }
        defer { task.cancel() }
        XCTAssertEqual(try fixture.readHead().first, "CONNECT localhost:\(fixture.port) HTTP/1.1")

        let start = ContinuousClock.now
        permission.withLock { $0 = false }
        let result = await task.value

        XCTAssertEqual(result, .init(connection: "cancelled", exitCode: nil))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(try fixture.readLine(), "closed")
    }

    private func run(_ fixture: Fixture, certificate: Data? = nil,
                     authorized: @escaping @Sendable () -> Bool = { true }) async -> ClientProbeTransport.Result {
        await ClientProbeTransport.run(
            origin: fixture.origin, listener: .init(port: fixture.port, access: .passwordFree),
            certificatePEM: certificate, probeID: UUID(), marker: UUID(), authorized: authorized
        )
    }

    private func startFixture(_ scenario: String) throws -> Fixture {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        process.arguments = ["-B", "-c", Self.fixtureScript, scenario]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let reader = output.fileHandleForReading
        let port = try XCTUnwrap(Int(Fixture.readLine(reader)))
        return try Fixture(
            reader: reader, port: port, certificate: XCTUnwrap(Data(base64Encoded: Fixture.readLine(reader))),
            origin: XCTUnwrap(ClientSetup.Origin("https://localhost:\(port)"))
        )
    }

    private struct Fixture {
        let reader: FileHandle
        let port: Int
        let certificate: Data
        let origin: ClientSetup.Origin

        func readLine() throws -> String { try Self.readLine(reader) }

        func readHead() throws -> [String] {
            let head = try XCTUnwrap(Data(base64Encoded: readLine()))
            return String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        }

        static func readLine(_ reader: FileHandle) throws -> String {
            var bytes = Data()
            while let byte = try reader.read(upToCount: 1), !byte.isEmpty {
                if byte == Data([10]) { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
            throw POSIXError(.EPIPE)
        }
    }

    private static let fixtureScript = #"""
        import base64
        from pathlib import Path
        import socket
        import ssl
        import sys
        import tempfile
        from origin_helpers import issue_leaf, make_ca, server_context

        def report(data):
            print(base64.b64encode(data).decode("ascii"), flush=True)

        def read_head(conn):
            head = bytearray()
            while not head.endswith(b"\r\n\r\n"):
                byte = conn.recv(1)
                if not byte or len(head) == 16384:
                    raise RuntimeError("Incomplete request head")
                head.extend(byte)
            return head

        scenario = sys.argv[1]
        with tempfile.TemporaryDirectory() as folder, socket.socket() as listener:
            pem = b""
            if scenario in ("redirect", "untrusted", "oversized", "chunked"):
                root = Path(folder)
                ca = make_ca(root, "probe-ca")
                key, cert = issue_leaf(root, "localhost", ca, "DNS:localhost")
                context = server_context(cert, key)
                pem = ca[1].read_bytes()
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(5)
            print(listener.getsockname()[1], flush=True)
            report(pem)
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(5)
                report(read_head(conn))
                if scenario == "stall":
                    assert conn.recv(1) == b""
                    print("closed", flush=True)
                elif scenario == "proxy-auth":
                    conn.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\n"
                                 b"Proxy-Authenticate: Basic realm=fixture\r\nContent-Length: 0\r\n\r\n")
                else:
                    conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                    try:
                        with context.wrap_socket(conn, server_side=True) as tls:
                            report(read_head(tls))
                            if scenario == "redirect":
                                tls.sendall(b"HTTP/1.1 302 Found\r\nLocation: /follow-up\r\n"
                                            b"Set-Cookie: probe=1\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                            elif scenario == "chunked":
                                tls.sendall(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
                                chunk = b"1000\r\n" + b"x" * 4096 + b"\r\n"
                                for _ in range(257):
                                    tls.sendall(chunk)
                                tls.sendall(b"0\r\n\r\n")
                            else:
                                tls.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2097152\r\n\r\n")
                    except (BrokenPipeError, ConnectionResetError):
                        if scenario != "chunked":
                            raise
                    except ssl.SSLError:
                        print("tls-rejected", flush=True)
        """#
}
