import Darwin
import Foundation

extension POSIXError {
    /// The calling thread's errno as an error, read now. EIO when errno names no POSIX error (including 0).
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Writes every byte to `fd`, retrying after EINTR and continuing after short writes.
/// Throws `POSIXError.current` when a write fails or writes nothing.
func writeAll(_ fd: Int32, _ buffer: UnsafeRawBufferPointer) throws {
    var done = 0
    while done < buffer.count {
        let written = Darwin.write(fd, buffer.baseAddress! + done, buffer.count - done)
        if written < 0 && errno == EINTR { continue }
        guard written > 0 else { throw POSIXError.current }
        done += written
    }
}

func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { try writeAll(fd, $0) }
}
