import CryptoKit
import Darwin
import Dispatch
import Foundation
import Security
import Synchronization

/// The local command channel is separate from the capture engine. A grant belongs to one listener
/// and carries a key that is never sent over the socket.
final class CLITransport: Sendable {
    enum Failure: LocalizedError, Equatable {
        case invalidGrant, wrongGrantKind, unavailable, denied, timedOut, oversized, invalidMessage, closed

        var errorDescription: String? {
            switch self {
            case .invalidGrant: "The Mitten grant file is missing or invalid."
            case .wrongGrantKind: "This command requires a different type of Mitten grant."
            case .unavailable: "The Mitten CLI listener is unavailable."
            case .denied: "Could not authenticate the Mitten CLI connection."
            case .timedOut: "The Mitten CLI connection timed out."
            case .oversized: "The Mitten CLI message exceeds its size limit."
            case .invalidMessage: "The Mitten CLI message is invalid."
            case .closed: "The Mitten CLI connection closed."
            }
        }
    }

    private enum GrantKind: String, Codable { case webSocket }

    private struct Grant: Codable {
        let version: Int
        let socketPath: String
        let serverPID: pid_t
        let key: Data
        let kind: GrantKind?
    }

    private enum Message: UInt8 {
        case serverProof = 1, request, reply
    }

    private enum Endpoint {
        case standard, webSocket

        var grantKind: GrantKind? { self == .webSocket ? .webSocket : nil }
        // A 16 KiB text command can expand sixfold when encoded as JSON.
        var requestLimit: Int { self == .webSocket ? 6 * WebSocketEvent.payloadLimit + 4096 : 4096 }
        var timeout: DispatchTimeInterval { self == .webSocket ? .seconds(7) : CLITransport.timeout }
    }

    private enum StopMode { case immediate, afterCurrentDenial, deinitializing }

    private static let version = 1
    private static let grantLimit = 1024
    private static let replyLimit = 256 * 1024
    private static let keySize = 32
    private static let nonceSize = 32
    private static let tagSize = SHA256.byteCount
    private static let clientLimit = 8
    private static let timeout: DispatchTimeInterval = .seconds(2)

    let grantPath: String
    private let server: Server
    private typealias ReplyEncoder = @Sendable () throws -> Data
    private typealias PreparedRequest = @MainActor @Sendable () async -> ReplyEncoder

    convenience init(handler: @escaping @MainActor @Sendable (CLIRequest) -> CLIReply) throws {
        try self.init(decodeRequest: { try JSONDecoder().decode(CLIRequest.self, from: $0) },
                      invalidRequest: nil, oversized: JSONEncoder().encode(CLIReply(error: "oversized")),
                      handler: { request in
            let reply = handler(request)
            return { try JSONEncoder().encode(reply) }
        })
    }

    convenience init(savedHandler: @escaping @MainActor @Sendable (CLIRequest) -> CLISavedReply) throws {
        try self.init(decodeRequest: { try CLISavedWire.decodeRequest($0) },
                      invalidRequest: JSONEncoder().encode(CLISavedReply(error: "invalidRequest")),
                      oversized: JSONEncoder().encode(CLISavedReply(error: "oversized")), handler: { request in
            let reply = CLISavedWire.valid(request) ? savedHandler(request) : CLISavedReply(error: "denied")
            return { try JSONEncoder().encode(reply) }
        })
    }

    convenience init(allowsClientChecks: Bool = false,
                     setupHandler: @escaping @MainActor @Sendable (CLIRequest) -> CLISetupReply) throws {
        let denial = try JSONEncoder().encode(CLIReply(error: "denied"))
        try self.init(decodeRequest: { try CLISetupWire.decodeRequest($0, allowsClientChecks: allowsClientChecks) },
                      invalidRequest: denial, oversized: denial, handler: { request in
            let reply = setupHandler(request)
            return {
                if let error = reply.error { return try JSONEncoder().encode(CLIReply(error: error)) }
                return try JSONEncoder().encode(reply)
            }
        })
    }

    convenience init(webSocketHandler: @escaping @MainActor @Sendable (CLIWebSocketRequest) async -> CLIWebSocketReply) throws {
        try self.init(endpoint: .webSocket, decodeRequest: { try CLIWebSocketRequest.decode($0) },
                      invalidRequest: Self.encodeWebSocket(CLIWebSocketReply(error: "invalidRequest")),
                      oversized: Self.encodeWebSocket(CLIWebSocketReply(error: "oversized")), handler: { request in
            let reply = await webSocketHandler(request)
            return { try Self.encodeWebSocket(reply) }
        })
    }

    private init<Request: Sendable>(endpoint: Endpoint = .standard,
                 decodeRequest: @escaping @Sendable (Data) throws -> Request,
                 invalidRequest: Data?, oversized: Data,
                 handler: @escaping @MainActor @Sendable (Request) async -> ReplyEncoder) throws {
        let directory = try PrivateFS.makeTempDirectory(prefix: "mitten-cli")
        let grantPath = directory + "/grant"
        let socketPath = directory + "/socket"
        do {
            let key = try Self.randomBytes(count: Self.keySize)
            let grant = Grant(version: Self.version, socketPath: socketPath, serverPID: getpid(), key: key,
                              kind: endpoint.grantKind)
            let listener = try Self.makeSocket()
            do {
                guard UnixSocket.withAddress(socketPath, { Darwin.bind(listener, $0, $1) }) == 0,
                      chmod(socketPath, 0o600) == 0,
                      Darwin.listen(listener, Int32(Self.clientLimit)) == 0 else { throw POSIXError.current }
                try PrivateFS.writeExclusive(JSONEncoder().encode(grant), to: grantPath)
            } catch {
                close(listener)
                throw error
            }
            self.grantPath = grantPath
            server = Server(listener: listener, key: SymmetricKey(data: key), endpoint: endpoint,
                            invalidRequest: invalidRequest, oversized: oversized, prepareRequest: { payload in
                let request = try decodeRequest(payload)
                return { await handler(request) }
            })
        } catch {
            Self.removeGrant(grantPath, socketPath: socketPath, directory: directory)
            throw error
        }
    }

    deinit { stop(.deinitializing) }

    /// A terminal denial can finish on its authenticated connection. The listener and all other
    /// clients close immediately, and the denial remains subject to the connection's deadline.
    func stop(afterCurrentDenial: Bool = false) {
        stop(afterCurrentDenial ? .afterCurrentDenial : .immediate)
    }

    private func stop(_ mode: StopMode) {
        guard server.stop(mode) else { return }
        let directory = String(grantPath.dropLast("/grant".count))
        Self.removeGrant(grantPath, socketPath: directory + "/socket", directory: directory)
    }

    /// Reads the credential once through descriptors pinned to the user-owned directory and file.
    /// The returned string is opaque to the caller and must never appear in diagnostic output.
    static func readGrant(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let slash = path.lastIndex(of: "/") else {
            throw Failure.invalidGrant
        }
        let parent = String(path[..<slash])
        let name = String(path[path.index(after: slash)...])
        guard !parent.isEmpty, !name.isEmpty, name != ".", name != ".." else { throw Failure.invalidGrant }
        let directory = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.invalidGrant }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            throw Failure.invalidGrant
        }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidGrant }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o7777 == 0o600, info.st_size > 0, info.st_size <= grantLimit else {
            throw Failure.invalidGrant
        }

        // The file can grow between fstat and read. Read at most one byte past the limit.
        var bytes = Data(count: grantLimit + 1)
        var count = 0
        while count <= grantLimit {
            let received = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress! + count, buffer.count - count)
            }
            if received < 0 && errno == EINTR { continue }
            guard received >= 0 else { throw Failure.invalidGrant }
            if received == 0 { break }
            count += received
        }
        guard count <= grantLimit, let grant = String(data: bytes.prefix(count), encoding: .utf8) else {
            throw Failure.invalidGrant
        }
        _ = try parseGrant(grant)
        return grant
    }

    /// One synchronous client exchange. The command-line process calls this from its own thread.
    static func call(_ request: CLIRequest, grant: String,
                     validateReply: (Data) throws -> Void = { _ in }) throws -> CLIReply {
        let reply = try exchange(request, grant: grant)
        try validateReply(reply)
        guard let decoded = try? JSONDecoder().decode(CLIReply.self, from: reply) else { throw Failure.invalidMessage }
        return decoded
    }

    static func callSaved(_ request: CLIRequest, grant: String) throws -> CLISavedReply {
        guard CLISavedWire.valid(request) else { throw CLISavedWire.InvalidMessage() }
        return try CLISavedWire.validateReply(exchange(request, grant: grant), for: request)
    }

    static func callSetup(_ request: CLIRequest, grant: String,
                          timeout: DispatchTimeInterval = CLITransport.timeout) throws -> CLISetupReply {
        guard CLISetupWire.valid(request, allowsClientChecks: true) else { throw CLISetupWire.InvalidMessage() }
        return try CLISetupWire.decodeReply(exchange(request, grant: grant, timeout: timeout), for: request)
    }

    static func callWebSocket(_ request: CLIWebSocketRequest, grant: String) throws -> CLIWebSocketReply {
        let reply = try exchange(request, grant: grant, endpoint: .webSocket)
        guard let decoded = try? JSONDecoder().decode(CLIWebSocketReply.self, from: reply),
              decoded.version == version else { throw Failure.invalidMessage }
        return decoded
    }

    private static func encodeWebSocket(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func exchange(_ request: some Encodable, grant: String,
                                 timeout: DispatchTimeInterval? = nil, endpoint: Endpoint = .standard) throws -> Data {
        let grant = try parseGrant(grant)
        guard grant.kind == endpoint.grantKind else { throw Failure.wrongGrantKind }
        let body = try endpoint == .webSocket ? encodeWebSocket(request) : JSONEncoder().encode(request)
        guard body.count <= endpoint.requestLimit else { throw Failure.oversized }
        let key = SymmetricKey(data: grant.key)
        let deadline = DispatchTime.now() + (timeout ?? endpoint.timeout)
        let fd = try makeSocket()
        defer { close(fd) }
        try connect(fd, to: grant.socketPath, deadline: deadline)
        guard isLocalUser(fd), UnixSocket.peerPID(fd) == grant.serverPID else { throw Failure.denied }

        let clientNonce = try randomBytes(count: nonceSize)
        try send(clientNonce, to: fd, deadline: deadline)
        let proof = try receive(nonceSize + tagSize, from: fd, deadline: deadline)
        let transcript = clientNonce + proof.prefix(nonceSize)
        try authenticate(proof.suffix(tagSize), message: .serverProof, transcript: transcript, key: key)

        try sendFrame(body, message: .request, transcript: transcript, key: key, to: fd, deadline: deadline)
        let reply = try receiveFrame(replyLimit, message: .reply, transcript: transcript, key: key, from: fd, deadline: deadline)
        return reply
    }

    private final class Server: Sendable {
        private final class Client: Sendable {
            let fd: Int32
            init(_ fd: Int32) { self.fd = fd }
        }

        @TaskLocal private static var currentClient: Client?

        private struct State {
            var stopped = false
            var clients: [Int32: Client] = [:]
            var pendingHandlers = 0
        }

        private final class PendingReply: Sendable {
            let value = Mutex<ReplyEncoder?>(nil)
            let ready = DispatchSemaphore(value: 0)
        }

        private let source: any DispatchSourceRead
        private let key: SymmetricKey
        private let endpoint: Endpoint
        private let prepareRequest: @Sendable (Data) throws -> PreparedRequest
        private let invalidRequest: Data?
        private let oversized: Data
        private let state = Mutex(State())

        init(listener: Int32, key: SymmetricKey, endpoint: Endpoint,
             invalidRequest: Data?, oversized: Data,
             prepareRequest: @escaping @Sendable (Data) throws -> PreparedRequest) {
            self.key = key
            self.endpoint = endpoint
            self.prepareRequest = prepareRequest
            self.invalidRequest = invalidRequest
            self.oversized = oversized
            source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "mitten.cli.accept"))
            source.setCancelHandler { close(listener) }
            source.setEventHandler { [weak self] in self?.acceptClients(on: listener) }
            source.activate()
        }

        func stop(_ mode: StopMode) -> Bool {
            let serving = mode == .afterCurrentDenial && !Task.isCancelled ? Self.currentClient : nil
            let firstStop = state.withLock { state in
                let firstStop = !state.stopped
                // Deinitialization after a denial preserves its connection. An explicit Stop can
                // still close it even if the listener has already stopped.
                guard firstStop || mode == .immediate else { return false }
                state.stopped = true
                for client in state.clients.values where client !== serving { shutdown(client.fd, SHUT_RDWR) }
                return firstStop
            }
            if firstStop { source.cancel() }
            return firstStop
        }

        private func acceptClients(on listener: Int32) {
            // A full backlog can't monopolize the accept queue or create an unbounded worker queue.
            for _ in 0..<CLITransport.clientLimit {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { return }
                let deadline = DispatchTime.now() + endpoint.timeout
                guard (try? CLITransport.configure(fd)) != nil, CLITransport.isLocalUser(fd) else {
                    close(fd)
                    continue
                }
                let client = Client(fd)
                let admitted = state.withLock { state in
                    guard !state.stopped, state.clients.count < CLITransport.clientLimit else { return false }
                    state.clients[fd] = client
                    return true
                }
                guard admitted else {
                    close(fd)
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async { self.serve(client, deadline: deadline) }
            }
        }

        private func serve(_ client: Client, deadline: DispatchTime) {
            let fd = client.fd
            defer {
                // After removal, stop() can't call shutdown on this descriptor.
                _ = state.withLock { $0.clients.removeValue(forKey: fd) }
                close(fd)
            }
            do {
                let clientNonce = try CLITransport.receive(CLITransport.nonceSize, from: fd, deadline: deadline)
                let serverNonce = try CLITransport.randomBytes(count: CLITransport.nonceSize)
                let transcript = clientNonce + serverNonce
                let proof = CLITransport.tag(.serverProof, transcript: transcript, key: key)
                try CLITransport.send(serverNonce + proof, to: fd, deadline: deadline)

                let payload = try CLITransport.receiveFrame(endpoint.requestLimit, message: .request,
                                                            transcript: transcript, key: key, from: fd, deadline: deadline)
                let request: PreparedRequest
                do { request = try prepareRequest(payload) }
                catch {
                    guard let invalidRequest else { throw error }
                    try CLITransport.sendFrame(invalidRequest, message: .reply, transcript: transcript, key: key,
                                               to: fd, deadline: deadline)
                    return
                }
                // Keep encoding off MainActor, as on the original legacy path.
                let reply = try runHandler(request, client: client, deadline: deadline)()
                let body = reply.count <= CLITransport.replyLimit ? reply : oversized
                try CLITransport.sendFrame(body, message: .reply, transcript: transcript, key: key, to: fd, deadline: deadline)
            } catch {
                // Authentication and framing failures close the connection without producing a reply.
            }
        }

        private func runHandler(_ request: @escaping PreparedRequest, client: Client,
                                deadline: DispatchTime) throws -> ReplyEncoder {
            // Bound queued MainActor work even when requests expire before the UI can run them.
            let admitted = state.withLock { state in
                guard !state.stopped, state.pendingHandlers < CLITransport.clientLimit else { return false }
                state.pendingHandlers += 1
                return true
            }
            guard admitted else { throw Failure.closed }
            let pending = PendingReply()
            let monitorPeer = endpoint == .webSocket
            let fd = client.fd
            let task = Task { @MainActor in
                defer {
                    state.withLock { $0.pendingHandlers -= 1 }
                    pending.ready.signal()
                }
                // A queued handler cannot use a descriptor released by its worker. The OS may have
                // already allocated that number to a different client.
                guard state.withLock({ state in
                    !Task.isCancelled && DispatchTime.now() < deadline && !state.stopped
                        && state.clients[fd] === client
                        && (!monitorPeer || CLITransport.peerIsWaiting(fd))
                }) else { return }
                let reply = await Self.$currentClient.withValue(client, operation: request)
                pending.value.withLock { $0 = reply }
            }
            defer { task.cancel() }
            // A client can disconnect while a WebSocket command awaits another MainActor operation.
            while true {
                let wait = monitorPeer ? min(deadline, DispatchTime.now() + .milliseconds(50)) : deadline
                if pending.ready.wait(timeout: wait) == .success { break }
                guard DispatchTime.now() < deadline else { throw Failure.timedOut }
                guard !monitorPeer || CLITransport.peerIsWaiting(fd) else { throw Failure.closed }
            }
            guard let reply = pending.value.withLock({ $0 }) else { throw Failure.closed }
            return reply
        }
    }

    private static func removeGrant(_ grantPath: String, socketPath: String, directory: String) {
        unlink(grantPath)
        unlink(socketPath)
        rmdir(directory)
    }

    private static func parseGrant(_ text: String) throws -> Grant {
        guard text.utf8.count <= grantLimit,
              let grant = try? JSONDecoder().decode(Grant.self, from: Data(text.utf8)),
              grant.version == version, grant.serverPID > 1, grant.key.count == keySize,
              grant.socketPath.hasPrefix("/"), !grant.socketPath.utf8.contains(0),
              grant.socketPath.utf8.count <= UnixSocket.pathLimit else { throw Failure.invalidGrant }
        return grant
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.unavailable }
        return bytes
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            try configure(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func configure(_ fd: Int32) throws {
        var enabled: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Failure.unavailable
        }
    }

    private static func isLocalUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    private static func peerIsWaiting(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        while true {
            let received = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if received < 0 && errno == EINTR { continue }
            // A one-request connection has no additional data while the client awaits its reply.
            return received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
        }
    }

    private static func connect(_ fd: Int32, to path: String, deadline: DispatchTime) throws {
        if UnixSocket.withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 { return }
        guard errno == EINPROGRESS || errno == EINTR else { throw Failure.unavailable }
        try wait(fd, for: POLLOUT, deadline: deadline)
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw Failure.unavailable }
    }

    private static func authenticationInput(_ message: Message, transcript: Data, payload: Data) -> Data {
        // The two nonces are fixed-width. The role and protocol version prevent cross-message use of a tag.
        Data("mitten-cli-v1".utf8) + Data([message.rawValue]) + transcript + payload
    }

    private static func tag(_ message: Message, transcript: Data, payload: Data = Data(), key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: authenticationInput(message, transcript: transcript, payload: payload), using: key))
    }

    private static func authenticate(_ tag: Data, message: Message, transcript: Data,
                                     payload: Data = Data(), key: SymmetricKey) throws {
        let input = authenticationInput(message, transcript: transcript, payload: payload)
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: input, using: key) else { throw Failure.denied }
    }

    private static func sendFrame(_ body: Data, message: Message, transcript: Data, key: SymmetricKey,
                                  to fd: Int32, deadline: DispatchTime) throws {
        var size = UInt32(body.count).bigEndian
        let header = withUnsafeBytes(of: &size) { Data($0) }
        try send(header + body + tag(message, transcript: transcript, payload: body, key: key), to: fd, deadline: deadline)
    }

    private static func receiveFrame(_ limit: Int, message: Message, transcript: Data, key: SymmetricKey,
                                     from fd: Int32, deadline: DispatchTime) throws -> Data {
        let header = try receive(MemoryLayout<UInt32>.size, from: fd, deadline: deadline)
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        guard size > 0 else { throw Failure.invalidMessage }
        guard size <= limit else { throw Failure.oversized }
        let frame = try receive(size + tagSize, from: fd, deadline: deadline)
        let body = frame.prefix(size)
        try authenticate(frame.suffix(tagSize), message: message, transcript: transcript, payload: body, key: key)
        return body
    }

    private static func receive(_ count: Int, from fd: Int32, deadline: DispatchTime) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            try transfer(count, on: fd, for: POLLIN, deadline: deadline) { offset in
                Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
            }
        }
        return data
    }

    private static func send(_ data: Data, to fd: Int32, deadline: DispatchTime) throws {
        try data.withUnsafeBytes { buffer in
            try transfer(buffer.count, on: fd, for: POLLOUT, deadline: deadline) { offset in
                Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            }
        }
    }

    private static func transfer(_ count: Int, on fd: Int32, for events: Int32, deadline: DispatchTime,
                                 operation: (Int) -> Int) throws {
        var offset = 0
        while offset < count {
            guard DispatchTime.now() < deadline else { throw Failure.timedOut }
            let result = operation(offset)
            if result > 0 {
                offset += result
            } else if result < 0 && errno == EINTR {
                continue
            } else if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                try wait(fd, for: events, deadline: deadline)
            } else {
                throw Failure.closed
            }
        }
    }

    private static func wait(_ fd: Int32, for events: Int32, deadline: DispatchTime) throws {
        var pollFD = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw Failure.timedOut }
            let remaining = deadline.uptimeNanoseconds - now
            let milliseconds = Int32((remaining + 999_999) / 1_000_000)
            let ready = poll(&pollFD, 1, milliseconds)
            if ready > 0 { return }
            if ready == 0 || errno == EINTR { continue }
            throw Failure.closed
        }
    }
}
