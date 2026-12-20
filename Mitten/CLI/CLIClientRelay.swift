import Darwin
import Foundation
import os
import Security

/// Authenticated HTTPS tunnels to the approved authority through Mitten's loopback listener.
final class CLIClientRelay: Sendable {
    private enum Evidence: String {
        case unobserved, refused, proxyAuthentication, connected, failed
    }

    private enum Failure: Error {
        case unavailable, stopped, timedOut, closed, invalidHead
    }

    private struct State {
        var wakeWriter: Int32
        var stopped = false
        var evidence = Evidence.unobserved
    }

    private static let headLimit = 16_384
    private static let chunkSize = 65_536
    private static let headEnd = Data([13, 10, 13, 10])
    private static let clientLimit: Int32 = 8

    let proxyURL: String
    private let state: OSAllocatedUnfairLock<State>
    private let worker = DispatchGroup()

    var evidence: String { state.withLock { $0.evidence.rawValue } }

    init(origin: ClientSetup.Origin, listenerPort: Int, password: String?, marker: UUID? = nil,
         reusable: Bool = false, authorized: @escaping @Sendable () -> Bool = { true }) throws {
        guard let upstreamPort = UInt16(exactly: listenerPort), upstreamPort != 0 else { throw Failure.unavailable }
        let credential = "mitten:\(try Self.randomPassword())"
        let expectedAuth = Data(credential.utf8).base64EncodedData()
        let authority = "\(origin.host):\(origin.port)"
        var request = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
        if !reusable, let marker { request += "X-Mitten-Client-Run: \(marker.uuidString)\r\n" }
        if let password {
            let upstreamAuth = Data("mitten:\(password)".utf8).base64EncodedString()
            request += "Proxy-Authorization: Basic \(upstreamAuth)\r\n"
        }
        let upstreamRequest = Data((request + "\r\n").utf8)

        let listener = try Self.makeSocket()
        var address = Self.loopback(port: 0)
        let sockets: (reader: Int32, writer: Int32)
        do {
            guard Self.withAddress(&address, { bind(listener, $0, $1) }) == 0,
                  listen(listener, reusable ? Self.clientLimit : 1) == 0 else { throw Failure.unavailable }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard withUnsafeMutablePointer(to: &address, { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
            }) == 0 else { throw Failure.unavailable }
            sockets = try Self.makeWakePair()
        } catch {
            close(listener)
            throw error
        }

        proxyURL = "http://\(credential)@127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        let state = OSAllocatedUnfairLock(initialState: State(wakeWriter: sockets.writer))
        self.state = state
        DispatchQueue.global(qos: .utility).async(group: worker) {
            let clients = DispatchGroup()
            defer {
                state.withLock {
                    close($0.wakeWriter)
                    $0.wakeWriter = -1
                }
                clients.wait()
                close(sockets.reader)
            }
            @Sendable func record(_ result: Evidence) {
                state.withLock { if !$0.stopped { $0.evidence = result } }
            }

            let loop = Loop(wake: sockets.reader)
            @Sendable func serve(_ client: Int32) {
                defer { close(client) }
                do {
                    try loop.serve(client, authority: authority, auth: expectedAuth, upstreamPort: upstreamPort,
                                   upstreamRequest: upstreamRequest, authorized: authorized, record: record)
                } catch Failure.stopped {
                    return
                } catch {
                    record(.failed)
                }
            }

            do {
                if reusable {
                    defer { close(listener) }
                    let slots = DispatchSemaphore(value: Int(Self.clientLimit))
                    while true {
                        slots.wait()
                        let client: Int32
                        do {
                            client = try loop.acceptClient(listener)
                        } catch {
                            slots.signal()
                            throw error
                        }
                        DispatchQueue.global(qos: .utility).async(group: clients) {
                            defer { slots.signal() }
                            serve(client)
                        }
                    }
                } else {
                    serve(try loop.acceptOnce(listener))
                }
            } catch Failure.stopped {
                return
            } catch {
                record(.failed)
            }
        }
    }

    deinit { stop() }

    func stop() {
        state.withLock {
            guard !$0.stopped else { return }
            $0.stopped = true
            if $0.wakeWriter >= 0 { shutdown($0.wakeWriter, SHUT_WR) }
        }
        worker.wait()
    }

    private static func randomPassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw Failure.unavailable }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    private static func allows(_ head: String, authority: String, auth: Data) -> Bool {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[0] == "CONNECT", request[1].lowercased() == authority,
              request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { return false }

        var authenticated = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return false }
            let name = line[..<colon]
            guard !name.isEmpty, name.utf8.allSatisfy(isHeaderNameByte) else { return false }
            switch name.lowercased() {
            case "content-length", "transfer-encoding":
                return false
            case "proxy-authorization":
                let value = line[line.index(after: colon)...].split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard !authenticated, value.count == 2, value[0].lowercased() == "basic",
                      value[1].utf8.count == auth.count,
                      zip(value[1].utf8, auth).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { return false }
                authenticated = true
            default:
                break
            }
        }
        return authenticated
    }

    private static func isHeaderNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122: true
        default: "!#$%&'*+-.^`_|~".utf8.contains(byte)
        }
    }

    private static func statusCode(_ head: String) -> Int? {
        let line = head.components(separatedBy: "\r\n")[0]
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "HTTP/1.1" || parts[0] == "HTTP/1.0",
              parts[1].utf8.count == 3, parts[1].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(parts[1])
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return address
    }

    private static func withAddress<T>(_ address: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private static func configure(_ fd: Int32) throws {
        var enabled: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Failure.unavailable
        }
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            try configure(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func makeWakePair() throws -> (Int32, Int32) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.unavailable }
        do {
            try configure(pair[0])
            try configure(pair[1])
            return (pair[0], pair[1])
        } catch {
            close(pair[0])
            close(pair[1])
            throw error
        }
    }

    /// Each worker owns its data sockets. All workers watch the same wake socket for
    /// EOF, which stops them without closing data descriptors from a different thread.
    private struct Loop: Sendable {
        let wake: Int32

        func acceptOnce(_ listener: Int32) throws -> Int32 {
            defer { close(listener) }
            return try acceptClient(listener)
        }

        func acceptClient(_ listener: Int32) throws -> Int32 {
            while true {
                try wait(listener, for: POLLIN)
                let fd = accept(listener, nil, nil)
                if fd >= 0 {
                    do {
                        try configure(fd)
                        return fd
                    } catch {
                        close(fd)
                        throw error
                    }
                }
                guard errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK else { throw Failure.closed }
            }
        }

        func serve(_ client: Int32, authority: String, auth: Data, upstreamPort: UInt16, upstreamRequest: Data,
                   authorized: () -> Bool, record: (Evidence) -> Void) throws {
            let deadline = DispatchTime.now() + .seconds(10)
            let allowed: Bool
            do {
                let (head, rest) = try readHead(client, until: deadline)
                allowed = rest.isEmpty && allows(head, authority: authority, auth: auth)
            } catch Failure.invalidHead {
                allowed = false
            }
            guard allowed else {
                record(.refused)
                try? sendReply("403 Forbidden", to: client, until: deadline)
                return
            }

            let upstream = try makeSocket()
            defer { close(upstream) }
            let status: Int
            do {
                try connect(upstream, port: upstreamPort, until: deadline)
                guard authorized() else {
                    record(.refused)
                    try? sendReply("403 Forbidden", to: client, until: deadline)
                    return
                }
                try send(upstreamRequest, to: upstream, until: deadline)
                let (head, rest) = try readHead(upstream, until: deadline)
                guard let result = statusCode(head), !(200...299).contains(result) || rest.isEmpty else {
                    throw Failure.invalidHead
                }
                status = result
            } catch Failure.stopped {
                throw Failure.stopped
            } catch {
                record(.failed)
                try? sendReply("502 Bad Gateway", to: client, until: deadline)
                return
            }

            switch status {
            case 200...299:
                try send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), to: client, until: deadline)
                record(.connected)
                // The CONNECT outcome remains available after the tunnel closes.
                try? tunnel(client: client, upstream: upstream)
            case 407:
                record(.proxyAuthentication)
                try? sendReply("407 Proxy Authentication Required", to: client, until: deadline)
            case 403:
                record(.refused)
                try? sendReply("403 Forbidden", to: client, until: deadline)
            default:
                record(.failed)
                try? sendReply("502 Bad Gateway", to: client, until: deadline)
            }
        }

        func connect(_ fd: Int32, port: UInt16, until deadline: DispatchTime) throws {
            var address = loopback(port: port)
            if withAddress(&address, { Darwin.connect(fd, $0, $1) }) == 0 { return }
            guard errno == EINPROGRESS || errno == EINTR else { throw Failure.unavailable }
            try wait(fd, for: POLLOUT, until: deadline)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw Failure.unavailable }
        }

        func readHead(_ fd: Int32, until deadline: DispatchTime) throws -> (String, Data) {
            var bytes = Data()
            while bytes.count < headLimit {
                bytes.append(try read(fd, count: min(4_096, headLimit - bytes.count), until: deadline))
                guard let delimiter = bytes.range(of: headEnd) else { continue }
                let head = bytes[..<delimiter.lowerBound]
                // Strip only CRLF pairs. Reject bare line endings, controls and obs-text.
                let text = String(decoding: head, as: UTF8.self)
                guard text.components(separatedBy: "\r\n").allSatisfy({
                    $0.utf8.allSatisfy { $0 == 9 || (32...126).contains($0) }
                }) else { throw Failure.invalidHead }
                return (text, Data(bytes[delimiter.upperBound...]))
            }
            throw Failure.invalidHead
        }

        func sendReply(_ status: String, to fd: Int32, until deadline: DispatchTime) throws {
            let challenge = status.hasPrefix("407") ? "Proxy-Authenticate: Basic realm=\"Mitten Client Relay\"\r\n" : ""
            let reply = "HTTP/1.1 \(status)\r\n\(challenge)Connection: close\r\nContent-Length: 0\r\n\r\n"
            try send(Data(reply.utf8), to: fd, until: deadline)
        }

        func send(_ data: Data, to fd: Int32, until deadline: DispatchTime) throws {
            var remaining = data
            while !remaining.isEmpty {
                try wait(fd, for: POLLOUT, until: deadline)
                try write(&remaining, to: fd)
            }
        }

        func tunnel(client: Int32, upstream: Int32) throws {
            // Normal CONNECT clients wait for 200, then start TLS with a ClientHello.
            let deadline = DispatchTime.now() + .seconds(10)
            var hello = Data()
            while hello.count < 6 {
                hello.append(try read(client, count: 6 - hello.count, until: deadline))
            }
            let length = Int(hello[3]) << 8 | Int(hello[4])
            guard hello[0] == 22, hello[1] == 3, (1...3).contains(hello[2]), (1...16_384).contains(length),
                  hello[5] == 1 else { return }

            var toUpstream = Direction(data: hello)
            var toClient = Direction()
            while !toUpstream.ended || !toClient.ended {
                var sockets = [
                    pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
                    toUpstream.descriptor(client, writable: !toClient.data.isEmpty),
                    toClient.descriptor(upstream, writable: !toUpstream.data.isEmpty)
                ]
                try wait(&sockets)
                if sockets[1].revents != 0 {
                    try pump(&toUpstream, incoming: client, outgoing: upstream, events: sockets[1].revents)
                    try flush(&toClient, to: client, events: sockets[1].revents)
                }
                if sockets[2].revents != 0 {
                    try pump(&toClient, incoming: upstream, outgoing: client, events: sockets[2].revents)
                    try flush(&toUpstream, to: upstream, events: sockets[2].revents)
                }
            }
        }

        private struct Direction {
            var data = Data()
            var ended = false

            var readable: Bool { !ended && data.isEmpty }

            func descriptor(_ fd: Int32, writable: Bool) -> pollfd {
                let events = (readable ? POLLIN : 0) | (writable ? POLLOUT : 0)
                return pollfd(fd: events == 0 ? -1 : fd, events: Int16(events), revents: 0)
            }
        }

        private func pump(_ direction: inout Direction, incoming: Int32, outgoing: Int32, events: Int16) throws {
            guard direction.readable, events & Int16(POLLIN | POLLHUP | POLLERR) != 0,
                  let bytes = try receiveAvailable(incoming, count: chunkSize) else { return }
            if bytes.isEmpty {
                direction.ended = true
                shutdown(outgoing, SHUT_WR)
            } else {
                direction.data = bytes
            }
        }

        private func flush(_ direction: inout Direction, to fd: Int32, events: Int16) throws {
            if !direction.data.isEmpty, events & Int16(POLLOUT | POLLHUP | POLLERR) != 0 {
                try write(&direction.data, to: fd)
            }
        }

        private func read(_ fd: Int32, count: Int, until deadline: DispatchTime) throws -> Data {
            while true {
                try wait(fd, for: POLLIN, until: deadline)
                if let bytes = try receiveAvailable(fd, count: count) {
                    guard !bytes.isEmpty else { throw Failure.closed }
                    return bytes
                }
            }
        }

        private func receiveAvailable(_ fd: Int32, count: Int) throws -> Data? {
            var data = Data(count: count)
            let amount = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, count, 0) }
            if amount < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { return nil }
                throw Failure.closed
            }
            data.count = amount
            return data
        }

        private func write(_ data: inout Data, to fd: Int32) throws {
            let amount = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if amount > 0 {
                data.removeFirst(amount)
            } else if amount == 0 || !(errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                throw Failure.closed
            }
        }

        private func wait(_ fd: Int32, for events: Int32, until deadline: DispatchTime? = nil) throws {
            var sockets = [
                pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
                pollfd(fd: fd, events: Int16(events), revents: 0)
            ]
            try wait(&sockets, until: deadline)
        }

        private func wait(_ sockets: inout [pollfd], until deadline: DispatchTime? = nil) throws {
            while true {
                var timeout: Int32 = -1
                if let deadline {
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now < deadline.uptimeNanoseconds else { throw Failure.timedOut }
                    timeout = Int32(clamping: (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
                }
                let ready = poll(&sockets, nfds_t(sockets.count), timeout)
                if ready > 0 {
                    guard sockets[0].revents == 0 else { throw Failure.stopped }
                    guard !sockets.dropFirst().contains(where: { $0.revents & Int16(POLLNVAL) != 0 }) else {
                        throw Failure.closed
                    }
                    return
                }
                if ready < 0 && errno != EINTR { throw Failure.closed }
            }
        }
    }
}
