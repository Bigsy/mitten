import Darwin
import Foundation

/// Files and directories only this user can use.
enum PrivateFS {
    /// Creates a file that must not exist yet, mode 0600. O_EXCL refuses anything already at the path, a
    /// symlink included; O_NOFOLLOW says the same again.
    static func createExclusive(_ path: String, flags: Int32 = O_WRONLY) throws -> FileHandle {
        let fd = Darwin.open(path, flags | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError.current }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// `createExclusive`, then writes `data` and closes the file. A failed write leaves the file in place.
    static func writeExclusive(_ data: Data, to path: String) throws {
        let file = try createExclusive(path)
        try file.write(contentsOf: data)
        try file.close()
    }

    /// A new directory, mode 0700, at `/tmp/<prefix>.` and eight random characters. Throws EACCES if mkdtemp fails.
    static func makeTempDirectory(prefix: String) throws -> String {
        var template = Array("/tmp/\(prefix).XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw POSIXError(.EACCES) }
        return template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// A directory owned by this user, mode 0700. With `create`, a missing one is made 0700. The checks run on
    /// a descriptor opened without following a symlink, so the path can't be swapped between check and use.
    /// Another owner, a symlink or anything but a directory throws EACCES. So does any mode but 0700, unless
    /// `repairMode` sets 0700 instead.
    static func ensurePrivateDirectory(_ url: URL, create: Bool, repairMode: Bool) throws {
        if create && mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.EACCES) }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else { throw POSIXError(.EACCES) }
        if repairMode {
            guard fchmod(fd, 0o700) == 0 else { throw POSIXError(.EACCES) }
        } else {
            guard info.st_mode & 0o777 == 0o700 else { throw POSIXError(.EACCES) }
        }
    }
}
