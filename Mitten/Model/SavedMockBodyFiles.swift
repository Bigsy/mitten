import Darwin
import Foundation

/// Descriptors retained by the saved store. Child paths below the private support root are relative
/// to these descriptors. Callers supply only fixed names and canonical UUIDs.
final class SavedMockBodyFile {
    let fd: Int32
    let info: stat

    private init(taking fd: Int32, kind: mode_t, permissions: mode_t?) throws {
        guard fd >= 0 else { throw POSIXError.current }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == kind, permissions == nil || info.st_mode & 0o7777 == permissions else {
            close(fd)
            throw POSIXError(.EPERM)
        }
        self.fd = fd
        self.info = info
    }

    deinit { close(fd) }

    static func directory(taking fd: Int32) throws -> SavedMockBodyFile {
        try SavedMockBodyFile(taking: fd, kind: S_IFDIR, permissions: 0o700)
    }

    static func support(_ url: URL) throws -> SavedMockBodyFile {
        try SavedMockBodyFile(taking: open(url.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC),
                              kind: S_IFDIR, permissions: 0o700)
    }

    func directory(_ name: String, create: Bool = false, exclusive: Bool = false) throws -> SavedMockBodyFile {
        // A successful mkdir must be synced. Also sync after EEXIST when creating, in case another
        // process was interrupted before it could sync this entry.
        if create {
            guard mkdirat(fd, name, 0o700) == 0 || (!exclusive && errno == EEXIST) else {
                throw POSIXError.current
            }
        }
        let directory = try openDirectory(name, permissions: 0o700)
        if create { try sync() }
        return directory
    }

    private func openDirectory(_ name: String, permissions: mode_t?) throws -> SavedMockBodyFile {
        try SavedMockBodyFile(taking: openat(fd, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC),
                              kind: S_IFDIR, permissions: permissions)
    }

    func file(_ name: String, flags: Int32 = O_RDONLY) throws -> SavedMockBodyFile {
        try SavedMockBodyFile(taking: openat(fd, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600),
                              kind: S_IFREG, permissions: 0o600)
    }

    func entry(_ name: String) throws -> stat? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw POSIXError.current
    }

    var entries: [String] { get throws { try BodySpool.entries(fd) } }

    func lock(_ operation: Int32) throws {
        while flock(fd, operation) != 0 {
            if errno != EINTR { throw POSIXError.current }
        }
    }

    func sync() throws {
        try Self.sync(fd)
    }

    static func sync(_ fd: Int32) throws {
        // Flush the device cache along with filesystem buffers for the commit's ordering.
        while fcntl(fd, F_FULLFSYNC) != 0 {
            if errno != EINTR { throw POSIXError.current }
        }
    }

    func read(limit: Int) throws -> Data {
        guard info.st_size >= 0, info.st_size <= limit else { throw POSIXError(.EFBIG) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count == info.st_size else { throw POSIXError(.EIO) }
        return data
    }

    func write(_ data: Data) throws {
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
    }

    func unlink(_ name: String, directory: Bool = false) throws {
        guard unlinkat(fd, name, directory ? AT_REMOVEDIR : 0) == 0 || errno == ENOENT else {
            throw POSIXError.current
        }
    }

    /// Account for a misplaced directory without following symlinks or leaving the writing
    /// volume. An unreadable or unusually deep subtree consumes the remaining budget.
    func damagedDirectoryBytes(_ name: String, limit: Int, depth: Int = 16) -> Int {
        guard limit > 0, depth > 0, let child = try? openDirectory(name, permissions: nil),
              child.info.st_dev == info.st_dev, let entries = try? child.entries else { return limit }
        var remaining = limit - min(limit, Int(child.info.st_size))
        for entry in entries {
            if remaining == 0 { break }
            guard let info = try? child.entry(entry) else { return limit }
            if info.st_mode & S_IFMT == S_IFDIR {
                remaining -= child.damagedDirectoryBytes(entry, limit: remaining, depth: depth - 1)
            } else {
                remaining -= min(remaining, Int(info.st_size))
            }
        }
        return limit - remaining
    }

}
