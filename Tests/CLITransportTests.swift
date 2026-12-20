import Darwin
import Foundation
import XCTest
@testable import Mitten

final class CLITransportTests: XCTestCase {
    @MainActor
    func testCurrentGrantReachesMainActorAndStopRemovesIt() async throws {
        let transport = try CLITransport { request in
            MainActor.preconditionIsolated()
            return CLIReply(error: request.action)
        }
        let directory = URL(fileURLWithPath: transport.grantPath).deletingLastPathComponent().path
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(transport.grantPath), 0o600)
        let grant = try CLITransport.readGrant(transport.grantPath)

        let reply = try await offMain { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }
        XCTAssertEqual(reply.error, "status")

        transport.stop()
        transport.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        XCTAssertThrowsError(try CLITransport.readGrant(transport.grantPath)) {
            XCTAssertEqual($0 as? CLITransport.Failure, .invalidGrant)
        }
        expectFailure(await offMainResult { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }, .unavailable)
    }

    func testGrantReadRejectsLinksFIFOsLooseModesAndOversizedFiles() throws {
        let transport = try CLITransport { _ in CLIReply(error: "unexpected") }
        defer { transport.stop() }
        let parent = URL(fileURLWithPath: transport.grantPath).deletingLastPathComponent().path
        let scratch = try PrivateFS.makeTempDirectory(prefix: "mitten-cli-tests")
        defer { try? FileManager.default.removeItem(atPath: scratch) }

        let link = scratch + "/link"
        XCTAssertEqual(symlink(transport.grantPath, link), 0)
        let parentLink = scratch + "/parent"
        XCTAssertEqual(symlink(parent, parentLink), 0)
        let fifo = scratch + "/fifo"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let large = scratch + "/large"
        try PrivateFS.writeExclusive(Data(repeating: 0, count: 4096), to: large)
        let loose = scratch + "/loose"
        try PrivateFS.writeExclusive(Data(contentsOf: URL(fileURLWithPath: transport.grantPath)), to: loose)
        XCTAssertEqual(chmod(loose, 0o644), 0)
        for path in [link, parentLink + "/grant", fifo, large, loose, scratch] {
            XCTAssertThrowsError(try CLITransport.readGrant(path)) {
                XCTAssertEqual($0 as? CLITransport.Failure, .invalidGrant)
            }
        }

        XCTAssertEqual(chmod(parent, 0o755), 0)
        XCTAssertThrowsError(try CLITransport.readGrant(transport.grantPath)) {
            XCTAssertEqual($0 as? CLITransport.Failure, .invalidGrant)
        }
    }

    @MainActor
    func testRequestWithForgedTagIsDeniedBeforeTheHandler() async throws {
        let transport = try CLITransport { _ in
            XCTFail("unauthenticated request reached the handler")
            return CLIReply(error: "unexpected")
        }
        let path = socketPath(for: transport)
        let body = try JSONEncoder().encode(CLIRequest(action: "status"))
        let count = try await offMain {
            let fd = try Self.connect(to: path)
            defer { close(fd) }
            try writeAll(fd, Data(repeating: 0, count: 32))
            _ = try Self.receive(64, from: fd)
            var size = UInt32(body.count).bigEndian
            let sizeBytes = withUnsafeBytes(of: &size) { Data($0) }
            try writeAll(fd, sizeBytes + body + Data(repeating: 0, count: 32))
            var byte: UInt8 = 0
            return Darwin.read(fd, &byte, 1)
        }
        XCTAssertEqual(count, 0)
        withExtendedLifetime(transport) {}
    }

    @MainActor
    func testAnAlteredReplyIsNotAcceptedAfterAValidProof() async throws {
        let transport = try CLITransport { _ in CLIReply(error: "ok") }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let path = socketPath(for: transport)
        // Keep a connection to the genuine listener so the replacement can relay its proof and request.
        let genuine = try Self.connect(to: path)
        defer { close(genuine) }
        XCTAssertEqual(unlink(path), 0)
        let listener = try Self.listen(at: path)
        defer { close(listener) }

        async let replacement: Void = offMain {
            let client = try Self.acceptPeer(listener)
            defer { close(client) }
            try writeAll(genuine, Self.receive(32, from: client))
            try writeAll(client, Self.receive(64, from: genuine))
            try writeAll(genuine, Self.receiveFrame(from: client))
            var reply = try Self.receiveFrame(from: genuine)
            reply[reply.count - 1] ^= 1
            try writeAll(client, reply)
        }
        expectFailure(await offMainResult { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }, .denied)
        try await replacement
        withExtendedLifetime(transport) {}
    }

    @MainActor
    func testMessageLimitsBoundRequestsAndReplies() async throws {
        let transport = try CLITransport { request in
            XCTAssertEqual(request.action, "status")
            return CLIReply(value: String(repeating: "x", count: 256 * 1024))
        }
        defer { transport.stop() }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let oversized = await offMainResult {
            try CLITransport.call(CLIRequest(action: String(repeating: "x", count: 4 * 1024)), grant: grant)
        }
        expectFailure(oversized, .oversized)
        let reply = try await offMain { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }
        XCTAssertEqual(reply.error, "oversized")
        XCTAssertNil(reply.value)
    }

    func testReplacementSocketWithTheSamePIDCannotGetTheRequest() async throws {
        let transport = try CLITransport { _ in CLIReply(error: "unexpected") }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let path = socketPath(for: transport)
        XCTAssertEqual(unlink(path), 0)
        let listener = try Self.listen(at: path)
        defer { close(listener) }

        async let replacement: Int = offMain {
            let fd = try Self.acceptPeer(listener)
            defer { close(fd) }
            _ = try Self.receive(32, from: fd)
            try writeAll(fd, Data(repeating: 0, count: 64))
            var byte: UInt8 = 0
            return Darwin.read(fd, &byte, 1)
        }
        expectFailure(await offMainResult { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }, .denied)
        let nextRead = try await replacement
        XCTAssertEqual(nextRead, 0)
        withExtendedLifetime(transport) {}
    }

    @MainActor
    func testTricklingPeerExpiresWhileOtherRequestsSucceed() async throws {
        let transport = try CLITransport { _ in CLIReply(error: "ok") }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let path = socketPath(for: transport)
        let fd = try Self.connect(to: path)
        defer { close(fd) }
        try writeAll(fd, Data([0]))

        let reply = try await offMain { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }
        XCTAssertEqual(reply.error, "ok")
        // Keep the peer active just short of completing the client nonce. An idle timeout alone would never fire.
        let closed = try await offMain {
            for _ in 0..<14 {
                var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pollFD, 1, 250)
                if ready > 0 { return Self.didClose(fd) }
                if ready < 0 { throw POSIXError.current }
                do {
                    try writeAll(fd, Data([0]))
                } catch let error as POSIXError where error.code == .EPIPE || error.code == .ECONNRESET {
                    return true
                }
            }
            return false
        }
        XCTAssertTrue(closed)
        withExtendedLifetime(transport) {}
    }

    @MainActor
    func testClientLimitAndStopWithPartialRequests() async throws {
        let transport = try CLITransport { _ in
            XCTFail("incomplete request reached the handler")
            return CLIReply(error: "unexpected")
        }
        let path = socketPath(for: transport)
        let waiting = try await offMain {
            var clients: [Int32] = []
            do {
                for _ in 0..<8 {
                    let fd = try Self.connect(to: path)
                    clients.append(fd)
                    try writeAll(fd, Data(repeating: 0, count: 32))
                    _ = try Self.receive(64, from: fd)
                    try writeAll(fd, Data([0]))
                }
                let excess = try Self.connect(to: path)
                defer { close(excess) }
                XCTAssertTrue(Self.didClose(excess))
                return clients
            } catch {
                for fd in clients { close(fd) }
                throw error
            }
        }
        defer { for fd in waiting { close(fd) } }
        transport.stop()
        let closed = await offMain { waiting.allSatisfy(Self.didClose) }
        XCTAssertTrue(closed)
    }

    func testClientTimesOutIfPeerNeverFinishesItsProof() async throws {
        let transport = try CLITransport { _ in CLIReply(error: "unexpected") }
        let grant = try CLITransport.readGrant(transport.grantPath)
        let path = socketPath(for: transport)
        XCTAssertEqual(unlink(path), 0)
        let listener = try Self.listen(at: path)
        defer { close(listener) }

        async let replacement: Int = offMain {
            let fd = try Self.acceptPeer(listener)
            defer { close(fd) }
            _ = try Self.receive(32, from: fd)
            try writeAll(fd, Data([0]))
            var byte: UInt8 = 0
            return Darwin.read(fd, &byte, 1)
        }
        expectFailure(await offMainResult { try CLITransport.call(CLIRequest(action: "status"), grant: grant) }, .timedOut)
        let nextRead = try await replacement
        XCTAssertEqual(nextRead, 0)
        withExtendedLifetime(transport) {}
    }

    func testDeinitRevokesGrantAndClosesAWaitingConnection() throws {
        var transport: CLITransport? = try CLITransport { _ in CLIReply(error: "unexpected") }
        let path = try XCTUnwrap(transport?.grantPath)
        let socket = socketPath(for: try XCTUnwrap(transport))
        let fd = try Self.connect(to: socket)
        defer { close(fd) }
        try writeAll(fd, Data(repeating: 0, count: 32))
        _ = try Self.receive(64, from: fd)
        transport = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.read(fd, &byte, 1), 0)
    }

    private func socketPath(for transport: CLITransport) -> String {
        URL(fileURLWithPath: transport.grantPath).deletingLastPathComponent().appending(path: "socket").path
    }

    private func mode(_ path: String) throws -> mode_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError.current }
        return info.st_mode & 0o7777
    }

    private func expectFailure(_ result: Result<CLIReply, any Error>, _ expected: CLITransport.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result else {
            return XCTFail("expected transport failure", file: file, line: line)
        }
        XCTAssertEqual(error as? CLITransport.Failure, expected, file: file, line: line)
    }

    private static func listen(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError.current }
        guard UnixSocket.withAddress(path, { Darwin.bind(fd, $0, $1) }) == 0, Darwin.listen(fd, 1) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        return fd
    }

    private static func acceptPeer(_ listener: Int32) throws -> Int32 {
        var pollFD = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pollFD, 1, 4000) > 0 else { throw POSIXError(.ETIMEDOUT) }
        return try configure(accept(listener, nil, nil))
    }

    private static func connect(to path: String) throws -> Int32 {
        let fd = try configure(socket(AF_UNIX, SOCK_STREAM, 0))
        guard UnixSocket.withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        return fd
    }

    private static func configure(_ fd: Int32) throws -> Int32 {
        guard fd >= 0 else { throw POSIXError.current }
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        return fd
    }

    private static func receive(_ count: Int, from fd: Int32) throws -> Data {
        var bytes = Data(count: count)
        let received = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard received == count else { throw POSIXError.current }
        return bytes
    }

    private static func receiveFrame(from fd: Int32) throws -> Data {
        let header = try receive(4, from: fd)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...4096).contains(length) else { throw POSIXError(.EMSGSIZE) }
        return header + (try receive(length + 32, from: fd))
    }

    private static func didClose(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        return count == 0 || (count < 0 && errno == ECONNRESET)
    }
}
