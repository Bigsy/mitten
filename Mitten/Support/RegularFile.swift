import Darwin
import Foundation

/// A file opened for reading only when it is a regular file. The open does not block, so a FIFO or a device
/// can't stall it, and the type and size are checked with fstat on the open descriptor, so a swap after the
/// check can't change what is read. Callers turn `Failure` into their own messages.
struct RegularFile {
    enum Failure: Error, Equatable {
        /// open(2) failed.
        case unopenable(POSIXError)
        /// A directory, FIFO, device or socket, or fstat failed.
        case notRegular
        /// Over the limit, by its size or by what a read returned.
        case tooLarge
    }

    let handle: FileHandle
    /// The open file's status when it was checked.
    let info: stat
    var descriptor: Int32 { handle.fileDescriptor }

    /// Opens `url` for reading if it is a regular file of at most `limit` bytes. Symlinks are followed.
    static func open(_ url: URL, limit: Int) throws -> RegularFile {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw Failure.unopenable(.current) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            try? handle.close()
            throw Failure.notRegular
        }
        guard info.st_size <= limit else {
            try? handle.close()
            throw Failure.tooLarge
        }
        return RegularFile(handle: handle, info: info)
    }

    /// Reads to the end in steps of at most 64 KiB. More than `limit` bytes throws `Failure.tooLarge`, even
    /// when the file grew after `open`. A failed read throws its own error. With `checkCancellation`, a
    /// cancelled task stops between steps.
    func readBounded(limit: Int, checkCancellation: Bool = false) throws -> Data {
        var data = Data()
        while true {
            let remaining = limit - data.count
            let bytes = try handle.read(upToCount: min(64 * 1024, remaining + 1)) ?? Data()
            if bytes.isEmpty { return data }
            if checkCancellation { try Task.checkCancellation() }
            guard bytes.count <= remaining else { throw Failure.tooLarge }
            data.append(bytes)
        }
    }

    func close() {
        try? handle.close()
    }
}
