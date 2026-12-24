import Darwin
import Foundation
import os

/// Private output staged beside its destination, then published by one rename. Saved captures, HAR exports,
/// saved filters and saved bodies can hold credentials, so the staging file is hidden, mode 0600, and has an
/// empty access list before anything is written: a folder's inherited grants never reach it, and the rename
/// keeps both.
final class StagedFile: Sendable {
    private let destination: URL
    private enum Staging: Sendable {
        case replace(OSAllocatedUnfairLock<URL?>)
        case exclusive(NewFile)
    }

    private let staging: Staging

    /// Stages `write`'s output and then the Finder tags, then flushes and closes the file. Any failure
    /// removes the staging file and leaves the destination as it was.
    init(to url: URL, tags: [String] = [], write: (FileHandle) throws -> Void) throws {
        guard url.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        // A hidden name beside the destination, so the final rename stays on one volume.
        let stem = String(decoding: url.lastPathComponent.utf8.prefix(180), as: UTF8.self)
        var template = Array(url.deletingLastPathComponent().appendingPathComponent(".\(stem).mitten-XXXXXX").path.utf8CString)
        let fd = mkostemp(&template, O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current }
        let temporary = URL(fileURLWithPath: String(cString: template))
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // mkostemp's 0600 is not all: the folder can hand the new file an inherited access entry. A volume
            // without extended ACLs (EOPNOTSUPP) has nothing to inherit; any other failure fails the staging.
            let failure = Self.clearAccess(fd)
            guard failure == 0 || failure == EOPNOTSUPP else { throw POSIXError(.init(rawValue: failure) ?? .EPERM) }
            try write(file)
            if !tags.isEmpty {
                var staged = temporary
                var metadata = URLResourceValues()
                metadata.tagNames = tags
                try staged.setResourceValues(metadata)
            }
            guard fsync(fd) == 0 else { throw POSIXError.current }
            try file.close()
        } catch {
            try? file.close()
            unlink(temporary.path)
            throw error
        }
        destination = url
        staging = .replace(.init(initialState: temporary))
    }

    /// Stages output with a private, descriptor-relative source for atomic new-file-only publication.
    /// Existing capture, HAR, filter and body saves use the original replacement initializer.
    init(newFileAt url: URL, write: (FileHandle) throws -> Void) throws {
        destination = url
        staging = .exclusive(try NewFile(to: url, write: write))
    }

    deinit { discardReplacement() }

    /// A detached task can retain its result after the caller has finished with it.
    /// Consume the temporary name once, whether the save is discarded or committed.
    func discardReplacement() {
        guard case .replace(let pending) = staging else { return }
        pending.withLock { temporary in
            guard let url = temporary else { return }
            if unlink(url.path) == 0 || errno == ENOENT { temporary = nil }
        }
    }

    func commit() throws {
        guard case .replace(let pending) = staging else { throw POSIXError(.EINVAL) }
        try pending.withLock { temporary in
            guard let url = temporary else { throw POSIXError(.EALREADY) }
            let result = url.withUnsafeFileSystemRepresentation { source in
                destination.withUnsafeFileSystemRepresentation { destination in
                    Darwin.rename(source!, destination!)
                }
            }
            guard result == 0 else { throw POSIXError.current }
            temporary = nil
        }
    }

    /// Only a new destination can be published by this commit. The operation never falls back to replacement.
    func commitNew() throws {
        guard case .exclusive(let file) = staging else { throw POSIXError(.EINVAL) }
        try file.commit()
    }

    /// Pin both directories across staging, commit and cleanup. A private subdirectory prevents another
    /// writer in the destination folder from substituting the source of the final exclusive rename.
    private final class NewFile: Sendable {
        private static let sourceName = "report"
        private let folder: URL
        private let name: String
        private let parent: Int32
        private let directory: Int32
        private let directoryName: String
        private let directoryInfo: stat
        private let fileInfo: stat
        private let committed = OSAllocatedUnfairLock(initialState: false)

        init(to url: URL, write: (FileHandle) throws -> Void) throws {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  !name.utf8.contains(0) else { throw POSIXError(.EINVAL) }
            let folder = url.deletingLastPathComponent()
            let parent = try Self.openParent(folder)
            var complete = false
            defer { if !complete { close(parent) } }

            let directoryName = ".mitten-report-\(UUID().uuidString)"
            guard mkdirat(parent, directoryName, 0o700) == 0 else { throw POSIXError.current }
            var directoryInfo = stat()
            var result: Int32
            repeat { result = fstatat(parent, directoryName, &directoryInfo, AT_SYMLINK_NOFOLLOW) }
            while result != 0 && errno == EINTR
            guard result == 0, directoryInfo.st_mode & S_IFMT == S_IFDIR, directoryInfo.st_uid == geteuid() else {
                throw POSIXError(.EPERM)
            }
            defer {
                if !complete { Self.removeDirectory(parent: parent, name: directoryName, expected: directoryInfo) }
            }

            let directory = openat(parent, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw POSIXError.current }
            defer { if !complete { close(directory) } }
            var opened = stat()
            guard fstat(directory, &opened) == 0, Self.sameEntry(opened, directoryInfo),
                  opened.st_uid == geteuid(), opened.st_mode & 0o7777 == 0o700 else {
                throw POSIXError(.EPERM)
            }
            try Self.makePrivate(directory, mode: 0o700)

            let fd = openat(directory, Self.sourceName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError.current }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var closed = false
            defer { if !closed { try? file.close() } }
            var created = stat()
            guard fstat(fd, &created) == 0 else { throw POSIXError.current }
            defer { if !complete { Self.removeSource(directory: directory, expected: created) } }
            try Self.makePrivate(fd, mode: 0o600)
            try write(file)
            guard fsync(fd) == 0 else { throw POSIXError.current }
            var fileInfo = stat()
            guard fstat(fd, &fileInfo) == 0, fileInfo.st_mode & S_IFMT == S_IFREG,
                  fileInfo.st_uid == geteuid(), fileInfo.st_mode & 0o7777 == 0o600, fileInfo.st_nlink == 1 else {
                throw POSIXError(.EPERM)
            }
            try file.close()
            closed = true
            try Task.checkCancellation()
            self.folder = folder
            self.name = name
            self.parent = parent
            self.directory = directory
            self.directoryName = directoryName
            self.directoryInfo = directoryInfo
            self.fileInfo = fileInfo
            complete = true
        }

        deinit {
            // Cleanup is descriptor-relative; the user's destination is never a cleanup target.
            if !committed.withLock({ $0 }) {
                Self.removeSource(directory: directory, expected: fileInfo)
                Self.removeDirectory(parent: parent, name: directoryName, expected: directoryInfo)
            }
            close(directory)
            close(parent)
        }

        func commit() throws {
            try committed.withLock { committed in
                guard !committed else { throw POSIXError(.EALREADY) }
                try Task.checkCancellation()
                // If the chosen folder moved or was replaced, fail. Descriptor-relative rename still pins
                // the target if a directory move races the identity check itself.
                let current = try Self.openParent(folder)
                defer { close(current) }
                var pinned = stat()
                var observed = stat()
                guard fstat(parent, &pinned) == 0, fstat(current, &observed) == 0,
                      Self.sameEntry(pinned, observed),
                      fstatat(parent, directoryName, &observed, AT_SYMLINK_NOFOLLOW) == 0,
                      Self.sameEntry(observed, directoryInfo),
                      fstatat(directory, Self.sourceName, &observed, AT_SYMLINK_NOFOLLOW) == 0,
                      Self.sameEntry(fileInfo, observed), observed.st_nlink == 1,
                      observed.st_uid == geteuid(), observed.st_mode & 0o7777 == 0o600,
                      observed.st_size == fileInfo.st_size,
                      observed.st_mtimespec.tv_sec == fileInfo.st_mtimespec.tv_sec,
                      observed.st_mtimespec.tv_nsec == fileInfo.st_mtimespec.tv_nsec,
                      observed.st_ctimespec.tv_sec == fileInfo.st_ctimespec.tv_sec,
                      observed.st_ctimespec.tv_nsec == fileInfo.st_ctimespec.tv_nsec else { throw POSIXError(.EPERM) }
                try Task.checkCancellation()
                guard renameatx_np(directory, Self.sourceName, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError.current
                }
                committed = true
                // Publication succeeded. Neither a concurrently cancelled task nor a cleanup failure
                // can turn that success into a reported failure.
                Self.removeDirectory(parent: parent, name: directoryName, expected: directoryInfo)
            }
        }

        private static func openParent(_ folder: URL) throws -> Int32 {
            let fd = folder.withUnsafeFileSystemRepresentation { path in
                path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
            }
            guard fd >= 0 else { throw POSIXError.current }
            return fd
        }

        private static func sameEntry(_ left: stat, _ right: stat) -> Bool {
            left.st_dev == right.st_dev && left.st_ino == right.st_ino
        }

        private static func removeSource(directory: Int32, expected: stat) {
            var info = stat()
            if fstatat(directory, sourceName, &info, AT_SYMLINK_NOFOLLOW) == 0, sameEntry(info, expected) {
                unlinkat(directory, sourceName, 0)
            }
        }

        private static func removeDirectory(parent: Int32, name: String, expected: stat) {
            var info = stat()
            if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, sameEntry(info, expected) {
                unlinkat(parent, name, AT_REMOVEDIR)
            }
        }

        private static func makePrivate(_ fd: Int32, mode: mode_t) throws {
            let failure = StagedFile.clearAccess(fd)
            guard failure == 0 || failure == EOPNOTSUPP else {
                throw POSIXError(.init(rawValue: failure) ?? .EPERM)
            }
            guard fchmod(fd, mode) == 0 else { throw POSIXError.current }
        }
    }

    /// Gives the file an empty access list, removing any entry its folder handed it. Returns 0 or an errno.
    private static func emptyAccessList(_ fd: Int32) -> Int32 {
        guard let empty = acl_init(0) else { return errno == 0 ? ENOMEM : errno }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        return acl_set_fd(fd, empty) == 0 ? 0 : errno
    }

    #if DEBUG
    /// Tests replace it to inject failures.
    nonisolated(unsafe) static var clearAccess: (Int32) -> Int32 = emptyAccessList
    #else
    private static func clearAccess(_ fd: Int32) -> Int32 { emptyAccessList(fd) }
    #endif
}

func writeCaptureFileAtomically(to url: URL, beforeCommit: () throws -> Void = {},
                                write: (FileHandle) throws -> Void) throws {
    let file = try StagedFile(to: url, write: write)
    try beforeCommit()
    try file.commit()
}
