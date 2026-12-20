import Darwin
import Foundation
@testable import Mitten

/// The engine's end of a capture's event socket: it reads command lines and writes event lines.
final class FakeEngine: @unchecked Sendable {
    private(set) var fd: Int32
    private var buffer = Data()

    /// Each read waits at most `receiveTimeout`. `sendBuffer` lets this end buffer a backlog that the app
    /// has not read yet.
    init(path: String, receiveTimeout: Int = 3, sendBuffer: Int32? = nil) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var deadline = timeval(tv_sec: receiveTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &deadline, socklen_t(MemoryLayout<timeval>.size))
        if let sendBuffer { bufferUnread(sendBuffer) }
        guard UnixSocket.withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 else {
            close()
            throw POSIXError(.ECONNREFUSED)
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// Lets this end buffer a backlog that the app has not read yet.
    func bufferUnread(_ bytes: Int32) {
        var size = bytes
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    func close() {
        Darwin.close(fd)
        fd = -1
    }

    func send(_ lines: String...) {
        send(contentsOf: lines)
    }

    /// Writes every line, newline-terminated, until the socket refuses more.
    func send(contentsOf lines: [String]) {
        let data = Data(lines.map { $0 + "\n" }.joined().utf8)
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            guard count > 0 else { return }
            offset += count
        }
    }

    /// One nonblocking write for tests that control an exact byte boundary on the reader queue.
    func sendAvailable(_ data: Data) -> Int {
        data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    }

    /// Answers a command the app sent, as the engine does on the event stream.
    func answer(_ command: [String: Any], session: String, error: String? = nil) {
        let id = command["id"] as? String ?? ""
        if let error {
            send(WireLine.answer(session, id: id, error: error))
        } else {
            send(WireLine.answer(session, id: id))
        }
    }

    /// When the app closed the connection, once every earlier byte has been read.
    func endOfFile() async -> ContinuousClock.Instant {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                while self.readLine() != nil {}
                continuation.resume(returning: .now)
            }
        }
    }

    /// The next command line, or nil after EOF or the socket read timeout. Read off the main actor.
    func nextLine() async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: self.readLine()) }
        }
    }

    /// The next command as a JSON object, or nil after EOF, the read timeout or a line that is not one.
    func command() async -> [String: Any]? {
        await nextLine().flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    private func readLine() -> Data? {
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return Data(line)
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }
}
