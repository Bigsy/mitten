import Darwin
import Foundation
import os
import XCTest
@testable import Mitten

final class CLIClientRelayTests: XCTestCase {
    private let authority = "api.parcel.test:8443"
    private let hello = Data([22, 3, 1, 0, 4, 1, 0, 0, 0])

    func testAuthenticatedConnectRebuildsHeadersAndRelaysOneTunnel() throws {
        let upstream = try Socket.listener()
        let password = "test-listener-password"
        let relay = try makeRelay(upstream, password: password)
        defer { relay.stop() }
        let proxy = try Proxy(relay)
        XCTAssertFalse(relay.proxyURL.contains(password))
        XCTAssertEqual(relay.evidence, "unobserved")
        XCTAssertNotEqual(try Proxy(makeRelay(upstream)).authorization, proxy.authorization)
        let client = try Socket.connect(port: proxy.port)
        try client.send("CONNECT API.Parcel.test:8443 HTTP/1.1\r\nHost: never-forward.test\r\n")
        try client.send("Proxy-Authorization: \(proxy.authorization)\r\nX-Client: ignored\r\n\r\n")

        let peer = try upstream.accept()
        let upstreamAuth = Data("mitten:\(password)".utf8).base64EncodedString()
        XCTAssertEqual(try peer.readHead(),
                       "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\nProxy-Authorization: Basic \(upstreamAuth)\r\n\r\n")
        try peer.send("HTTP/1.1 200 Connection Established\r\nX-Listener: \(upstreamAuth)\r\n\r\n")
        XCTAssertEqual(try client.readHead(), "HTTP/1.1 200 Connection Established\r\n\r\n")
        XCTAssertThrowsError(try Socket.connect(port: proxy.port))
        try client.send(Data(hello.prefix(2)))
        try client.send(Data(hello.dropFirst(2)))
        XCTAssertEqual(try peer.receive(count: hello.count), hello)
        try client.send(Data([1, 2, 3]))
        try client.finishWriting()
        XCTAssertEqual(try peer.receive(count: 3), Data([1, 2, 3]))
        XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
        try peer.send(Data([4, 5]))
        try peer.finishWriting()
        XCTAssertEqual(try client.receive(count: 2), Data([4, 5]))
        XCTAssertTrue(try client.receive(count: 1, exact: false).isEmpty)
        relay.stop()
        XCTAssertEqual(relay.evidence, "connected")
    }

    func testRefusesWrongAuthWrongAuthorityAndPlainHTTPWithoutDialingListener() throws {
        let upstream = try Socket.listener()
        for request in [
            "CONNECT \(authority) HTTP/1.1\r\nProxy-Authorization: Basic bWVhbg==\r\n\r\n",
            "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n",
            "CONNECT \(authority) HTTP/1.1\r\nProxy-Authorization: AUTH\r\nProxy-Authorization: AUTH\r\n\r\n",
            "CONNECT other.parcel.test:8443 HTTP/1.1\r\nProxy-Authorization: AUTH\r\n\r\n",
            "CONNECT api.parcel.test:443 HTTP/1.1\r\nProxy-Authorization: AUTH\r\n\r\n",
            "CONNECT \(authority) HTTP/1.1\r\nProxy-Authorization: AUTH\r\nContent-Length: 1\r\n\r\n",
            "GET http://\(authority)/ HTTP/1.1\r\nProxy-Authorization: AUTH\r\n\r\n"
        ] {
            let relay = try makeRelay(upstream)
            defer { relay.stop() }
            let proxy = try Proxy(relay)
            let client = try Socket.connect(port: proxy.port)
            try client.send(request.replacingOccurrences(of: "AUTH", with: proxy.authorization))
            XCTAssertTrue(try client.readHead().hasPrefix("HTTP/1.1 403 "))
            XCTAssertEqual(relay.evidence, "refused")
            XCTAssertFalse(upstream.waitingForAccept())
        }
    }

    func testUpstreamAuthenticationFailureUsesFixedResponse() throws {
        let upstream = try Socket.listener()
        let relay = try makeRelay(upstream)
        defer { relay.stop() }
        let client = try connectClient(relay)
        let peer = try upstream.accept()
        XCTAssertEqual(try peer.readHead(), "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n")
        try peer.send("HTTP/1.1 407 Private\r\nProxy-Authenticate: Basic realm=\"private\"\r\nContent-Length: 7\r\n\r\nprivate")
        XCTAssertEqual(try client.readHead(),
                       "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Mitten Client Relay\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
        XCTAssertTrue(try client.receive(count: 1, exact: false).isEmpty)
        XCTAssertEqual(relay.evidence, "proxyAuthentication")
    }

    func testRecheckedAuthorizationPreventsSendingCredentials() throws {
        let upstream = try Socket.listener()
        let relay = try makeRelay(upstream, password: "listener-secret", authorized: { false })
        defer { relay.stop() }
        let client = try connectClient(relay)
        let peer = try upstream.accept()
        XCTAssertTrue(try client.readHead().hasPrefix("HTTP/1.1 403 "))
        XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
        XCTAssertEqual(relay.evidence, "refused")
    }

    func testDoesNotForwardPlaintextThroughEstablishedConnect() throws {
        let upstream = try Socket.listener()
        let relay = try makeRelay(upstream)
        defer { relay.stop() }
        let client = try connectClient(relay)
        let peer = try upstream.accept()
        _ = try peer.readHead()
        try peer.send("HTTP/1.1 200 Connection Established\r\n\r\n")
        _ = try client.readHead()
        try client.send("GET / HTTP/1.1\r\nHost: \(authority)\r\n\r\n")
        XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
        XCTAssertEqual(relay.evidence, "connected")
    }

    func testStopInterruptsIdleAndStalledHandshakeAndClosesBothSockets() throws {
        let upstream = try Socket.listener()
        let idle = try makeRelay(upstream)
        let idleProxy = try Proxy(idle)
        idle.stop()
        idle.stop()
        XCTAssertEqual(idle.evidence, "unobserved")
        XCTAssertThrowsError(try Socket.connect(port: idleProxy.port))

        let relay = try makeRelay(upstream)
        defer { relay.stop() }
        let client = try connectClient(relay)
        let peer = try upstream.accept()
        _ = try peer.readHead()
        let start = DispatchTime.now()
        relay.stop()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 1_000_000_000)
        XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
        XCTAssertTrue(try client.receive(count: 1, exact: false).isEmpty)
        XCTAssertEqual(relay.evidence, "unobserved")
    }

    func testStopInterruptsBackpressure() throws {
        let upstream = try Socket.listener()
        let relay = try makeRelay(upstream)
        defer { relay.stop() }
        let client = try connectClient(relay)
        let peer = try upstream.accept()
        try peer.setReceiveBuffer(4_096)
        _ = try peer.readHead()
        try peer.send("HTTP/1.1 200 Connection Established\r\n\r\n")
        _ = try client.readHead()
        try client.send(hello)
        XCTAssertEqual(try peer.receive(count: hello.count), hello)
        try client.fillWriteBuffer()
        let start = DispatchTime.now()
        relay.stop()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 1_000_000_000)
        XCTAssertEqual(relay.evidence, "connected")
    }

    func testReusableRelayAdmitsConcurrentAndSequentialTunnelsAfterRefusals() throws {
        let upstream = try Socket.listener()
        let password = "test-listener-password"
        let relay = try makeRelay(upstream, password: password, marker: UUID(), reusable: true)
        defer { relay.stop() }
        let proxy = try Proxy(relay)
        let otherRelay = try makeRelay(upstream, reusable: true)
        defer { otherRelay.stop() }
        let otherProxy = try Proxy(otherRelay)
        for (target, authorization) in [(authority, otherProxy.authorization), ("api.parcel.test:443", proxy.authorization)] {
            let denied = try Socket.connect(port: proxy.port)
            try denied.send("CONNECT \(target) HTTP/1.1\r\nProxy-Authorization: \(authorization)\r\n\r\n")
            XCTAssertTrue(try denied.readHead().hasPrefix("HTTP/1.1 403 "))
            XCTAssertFalse(upstream.waitingForAccept())
        }

        let upstreamAuth = Data("mitten:\(password)".utf8).base64EncodedString()
        let upstreamHead = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\nProxy-Authorization: Basic \(upstreamAuth)\r\n\r\n"
        let connected = "HTTP/1.1 200 Connection Established\r\n\r\n"
        let first = try connectClient(relay)
        let firstPeer = try upstream.accept()
        XCTAssertEqual(try firstPeer.readHead(), upstreamHead)
        let second = try connectClient(relay)
        let secondPeer = try upstream.accept()
        XCTAssertEqual(try secondPeer.readHead(), upstreamHead)

        // Both CONNECTs reached the upstream while the first one was still waiting for a reply.
        for (client, peer, payload) in [(first, firstPeer, hello + Data([1])), (second, secondPeer, hello + Data([2]))] {
            try peer.send(connected)
            XCTAssertEqual(try client.readHead(), connected)
            try client.send(payload)
            XCTAssertEqual(try peer.receive(count: payload.count), payload)
        }
        for (client, peer) in [(first, firstPeer), (second, secondPeer)] {
            try client.finishWriting()
            try peer.finishWriting()
            XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
            XCTAssertTrue(try client.receive(count: 1, exact: false).isEmpty)
        }

        let next = try connectClient(relay)
        let nextPeer = try upstream.accept()
        XCTAssertEqual(try nextPeer.readHead(), upstreamHead)
        try nextPeer.send(connected)
        XCTAssertEqual(try next.readHead(), connected)
    }

    func testReusableRelayRechecksAuthorizationBeforeEachUpstreamConnect() throws {
        let upstream = try Socket.listener()
        let allowed = OSAllocatedUnfairLock(initialState: true)
        let password = "listener-secret"
        let relay = try makeRelay(upstream, password: password, reusable: true, authorized: { allowed.withLock { $0 } })
        defer { relay.stop() }
        let first = try connectClient(relay)
        let firstPeer = try upstream.accept()
        let upstreamAuth = Data("mitten:\(password)".utf8).base64EncodedString()
        XCTAssertTrue(try firstPeer.readHead().contains("Proxy-Authorization: Basic \(upstreamAuth)\r\n"))
        try firstPeer.send("HTTP/1.1 200 Connection Established\r\n\r\n")
        XCTAssertTrue(try first.readHead().hasPrefix("HTTP/1.1 200 "))

        allowed.withLock { $0 = false }
        let denied = try connectClient(relay)
        let deniedPeer = try upstream.accept()
        XCTAssertTrue(try denied.readHead().hasPrefix("HTTP/1.1 403 "))
        XCTAssertTrue(try deniedPeer.receive(count: 1, exact: false).isEmpty)
    }

    func testReusableRelayBoundsWorkersAndStopsWhileAtCapacity() throws {
        let upstream = try Socket.listener()
        let relay = try makeRelay(upstream, reusable: true)
        defer { relay.stop() }
        let proxy = try Proxy(relay)
        let tunnel = try connectClient(relay)
        let tunnelPeer = try upstream.accept()
        try tunnelPeer.setReceiveBuffer(4_096)
        _ = try tunnelPeer.readHead()
        try tunnelPeer.send("HTTP/1.1 200 Connection Established\r\n\r\n")
        _ = try tunnel.readHead()
        try tunnel.send(hello)
        XCTAssertEqual(try tunnelPeer.receive(count: hello.count), hello)
        try tunnel.fillWriteBuffer()

        var handshakes: [(Socket, Socket)] = []
        for _ in 0..<7 {
            let client = try connectClient(relay)
            let peer = try upstream.accept()
            _ = try peer.readHead()
            handshakes.append((client, peer))
        }
        let queued = try connectClient(relay)
        XCTAssertFalse(upstream.waitingForAccept(timeout: 100))
        let (released, releasedPeer) = handshakes.removeFirst()
        try releasedPeer.send("HTTP/1.1 403 Forbidden\r\n\r\n")
        XCTAssertTrue(try released.readHead().hasPrefix("HTTP/1.1 403 "))
        let queuedPeer = try upstream.accept()
        _ = try queuedPeer.readHead()

        let start = DispatchTime.now()
        relay.stop()
        relay.stop()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 1_000_000_000)
        XCTAssertThrowsError(try Socket.connect(port: proxy.port))
        for (client, peer) in handshakes + [(queued, queuedPeer)] {
            XCTAssertTrue(try peer.receive(count: 1, exact: false).isEmpty)
            XCTAssertTrue(try client.receive(count: 1, exact: false).isEmpty)
        }
    }

    private func makeRelay(_ upstream: Socket, password: String? = nil, marker: UUID? = nil, reusable: Bool = false,
                           authorized: @escaping @Sendable () -> Bool = { true }) throws -> CLIClientRelay {
        let origin = try XCTUnwrap(ClientSetup.Origin("https://\(authority)"))
        return try CLIClientRelay(origin: origin, listenerPort: upstream.port(), password: password, marker: marker,
                                  reusable: reusable, authorized: authorized)
    }

    private func connectClient(_ relay: CLIClientRelay) throws -> Socket {
        let proxy = try Proxy(relay)
        let client = try Socket.connect(port: proxy.port)
        try client.send("CONNECT \(authority) HTTP/1.1\r\nProxy-Authorization: \(proxy.authorization)\r\n\r\n")
        return client
    }

    private struct Proxy {
        let port: Int
        let authorization: String

        init(_ relay: CLIClientRelay) throws {
            let url = try XCTUnwrap(URL(string: relay.proxyURL))
            XCTAssertEqual(url.scheme, "http")
            XCTAssertEqual(url.host, "127.0.0.1")
            port = try XCTUnwrap(url.port)
            let user = try XCTUnwrap(url.user)
            let password = try XCTUnwrap(url.password)
            XCTAssertTrue(password.wholeMatch(of: #/[A-Za-z0-9_-]{32}/#) != nil)
            authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        }
    }

    private final class Socket {
        private let fd: Int32

        init(_ fd: Int32 = socket(AF_INET, SOCK_STREAM, 0)) throws {
            guard fd >= 0 else { throw Self.failure() }
            self.fd = fd
            var enabled: Int32 = 1
            var timeout = timeval(tv_sec: 4, tv_usec: 0)
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw Self.failure()
            }
        }

        deinit { close(fd) }

        static func listener() throws -> Socket {
            let socket = try Socket()
            guard address(0, { Darwin.bind(socket.fd, $0, $1) }) == 0, listen(socket.fd, 4) == 0 else { throw failure() }
            return socket
        }

        static func connect(port: Int) throws -> Socket {
            let socket = try Socket()
            guard address(port, { Darwin.connect(socket.fd, $0, $1) }) == 0 else { throw failure() }
            return socket
        }

        func accept() throws -> Socket {
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 4_000) > 0 else { throw POSIXError(.ETIMEDOUT) }
            return try Socket(Darwin.accept(fd, nil, nil))
        }

        func waitingForAccept(timeout: Int32 = 0) -> Bool {
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&waiting, 1, timeout) > 0
        }

        func port() throws -> Int {
            var address = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard withUnsafeMutablePointer(to: &address, { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }) == 0 else { throw Self.failure() }
            return Int(UInt16(bigEndian: address.sin_port))
        }

        func send(_ string: String) throws { try send(Data(string.utf8)) }

        func send(_ data: Data) throws {
            var offset = 0
            while offset < data.count {
                let sent = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + offset, $0.count - offset, 0) }
                guard sent > 0 else { throw Self.failure() }
                offset += sent
            }
        }

        func receive(count: Int, exact: Bool = true) throws -> Data {
            var data = Data()
            while data.count < count {
                var chunk = Data(count: count - data.count)
                let received = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                guard received >= 0 else { throw Self.failure() }
                if received == 0 {
                    guard !exact else { throw POSIXError(.ECONNRESET) }
                    break
                }
                data.append(chunk.prefix(received))
                if !exact { break }
            }
            return data
        }

        func readHead() throws -> String {
            var data = Data()
            let end = Data([13, 10, 13, 10])
            while data.count < 4_096, data.suffix(4) != end {
                data.append(try receive(count: 1))
            }
            guard data.suffix(4) == end else { throw POSIXError(.EMSGSIZE) }
            return String(decoding: data, as: UTF8.self)
        }

        func finishWriting() throws {
            guard shutdown(fd, SHUT_WR) == 0 else { throw Self.failure() }
        }

        func setReceiveBuffer(_ count: Int32) throws {
            var count = count
            guard setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &count, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Self.failure()
            }
        }

        func fillWriteBuffer() throws {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Self.failure() }
            let bytes = Data(repeating: 32, count: 65_536)
            for _ in 0..<256 {
                let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                if sent < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
                guard sent > 0 else { throw Self.failure() }
            }
            XCTFail("The relay did not backpressure a stalled receiver")
        }

        private static func address(_ port: Int, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(port).bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }

        private static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
