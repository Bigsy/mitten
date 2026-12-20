import Darwin
import XCTest
@testable import Mitten

/// Mitten/Support/POSIX.swift: errno as an error, and writing a whole buffer.
final class POSIXTests: XCTestCase {
    func testCurrentReadsErrnoNow() {
        errno = ENOENT
        XCTAssertEqual(POSIXError.current.code, .ENOENT)
        errno = EACCES
        XCTAssertEqual(POSIXError.current.code, .EACCES)
        errno = 0
        XCTAssertEqual(POSIXError.current.code, .EIO, "errno 0 names no error")
        errno = 100_000
        XCTAssertEqual(POSIXError.current.code, .EIO, "an unknown errno falls back to EIO")
    }

    func testWriteAllDeliversEveryByteThroughShortWrites() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        defer { close(fds[0]) }
        // Larger than a pipe's buffer, so the writer blocks and resumes with short writes while the reader drains.
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let reader = fds[0]
        var collected = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(reader, &buffer, buffer.count)
                if count <= 0 { break }
                collected.append(contentsOf: buffer[..<count])
            }
            done.signal()
        }
        try writeAll(fds[1], payload)
        close(fds[1])
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(collected, payload)
    }

    func testWriteAllOfNothingWritesNothing() throws {
        try writeAll(-1, Data())
    }

    func testWriteAllThrowsTheWriteError() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        close(fds[0])
        close(fds[1])
        XCTAssertThrowsError(try writeAll(fds[1], Data("x".utf8))) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .EBADF)
        }
    }
}
