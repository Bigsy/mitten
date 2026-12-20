import CryptoKit
import Darwin
import Foundation

/// Short-lived publication files. The app and engine hold shared owner locks until they
/// are done with the run; only a sweep that can take the exclusive lock removes a directory.
final class MockBodyRun: @unchecked Sendable {
    static let decodedLimit = 64 << 20
    private static let runLimit = 65 << 20
    private static let userLimit = 130 << 20
    private static let ownerName = "owner.lock"
    private static var rootURL: URL {
        BodySpoolPolicy.root.deletingLastPathComponent().appending(path: "MockBodies", directoryHint: .isDirectory)
    }

    struct Transfer: Sendable {
        let source: SavedMockBodyStore.Reference
        let target: SavedMockBodyStore.Reference

        init(source: SavedMockBodyStore.Reference) {
            self.source = source
            target = .init(name: UUID().uuidString.lowercased(), bytes: source.bytes, sha256: source.sha256, mode: source.mode)
        }
    }

    let path: String
    private let root: SavedMockBodyFile
    private let directory: SavedMockBodyFile
    private let name: String
    private let owner: SavedMockBodyFile
    private let key: SymmetricKey

    init(id: String, key: SymmetricKey, rootURL: URL = MockBodyRun.rootURL) throws {
        let name = id.lowercased()
        guard Self.isName(name) else { throw POSIXError(.EINVAL) }
        let root = try Self.openRoot(rootURL)
        let lock = try Self.lock(root)
        defer { withExtendedLifetime(lock) {} }
        try Self.sweep(root)
        let directory = try root.directory(name, create: true, exclusive: true)
        do {
            let owner = try directory.file(Self.ownerName, flags: O_RDWR | O_CREAT | O_EXCL)
            try owner.lock(LOCK_SH)
            self.owner = owner
        } catch {
            try? Self.remove(name, directory: directory, from: root)
            throw error
        }
        self.root = root
        self.directory = directory
        self.name = name
        self.key = key
        path = rootURL.appending(path: name).path
    }

    deinit {
        // The app retains this run through engine exit. If the engine still owns its lock
        // (for example after an abrupt app exit), the next sweep will collect the directory.
        guard let lock = try? Self.lock(root) else { return }
        defer { withExtendedLifetime(lock) {} }
        guard (try? owner.lock(LOCK_EX | LOCK_NB)) != nil else { return }
        try? Self.remove(name, directory: directory, from: root)
    }

    static func sweep() {
        guard let root = try? openRoot(rootURL), let lock = try? lock(root) else { return }
        withExtendedLifetime(lock) { try? sweep(root) }
    }

    private static func isName(_ name: String) -> Bool {
        UUID(uuidString: name)?.uuidString.lowercased() == name
    }

    private static func openRoot(_ url: URL) throws -> SavedMockBodyFile {
        try SavedMockBodyFile.directory(taking: BodySpool.openRoot(url))
    }

    private static func lock(_ root: SavedMockBodyFile) throws -> SavedMockBodyFile {
        let lock = try root.file("root.lock", flags: O_RDWR | O_CREAT)
        try lock.lock(LOCK_EX)
        return lock
    }

    private static func sweep(_ root: SavedMockBodyFile) throws {
        for name in try root.entries where isName(name) {
            guard let directory = try? root.directory(name) else { continue }
            if try directory.entry(ownerName) == nil {
                try? remove(name, directory: directory, from: root)
            } else if let owner = try? directory.file(ownerName, flags: O_RDWR),
                      (try? owner.lock(LOCK_EX | LOCK_NB)) != nil {
                withExtendedLifetime(owner) { try? remove(name, directory: directory, from: root) }
            }
        }
    }

    private static func remove(_ name: String, directory: SavedMockBodyFile, from root: SavedMockBodyFile) throws {
        for entry in try directory.entries where isName(entry) { try directory.unlink(entry) }
        try directory.unlink(ownerName)
        try root.unlink(name, directory: true)
    }

    private static func bytes(in root: SavedMockBodyFile, cap: Int) throws -> Int {
        var remaining = cap + 1
        for name in try root.entries {
            guard let info = try root.entry(name) else { continue }
            let bytes = info.st_mode & S_IFMT == S_IFDIR
                ? root.damagedDirectoryBytes(name, limit: remaining) : Int(info.st_size)
            remaining -= min(bytes, remaining)
            if remaining == 0 { break }
        }
        return cap + 1 - remaining
    }

    func stage(_ transfers: [Transfer], from storage: SavedMockBodyStore) throws {
        guard transfers.reduce(0, { $0 + $1.source.bytes }) <= Self.decodedLimit else {
            throw ReplayProblem(message: "The enabled mock bodies exceed the \(ByteSize.text(Self.decodedLimit)) limit.")
        }
        let required = transfers.reduce(0) { $0 + BodyFormat.diskSize($1.source.bytes) }
        let lock = try Self.lock(root)
        defer { withExtendedLifetime(lock) {} }
        try Self.sweep(root)
        guard try required <= Self.runLimit - Self.bytes(in: directory, cap: Self.runLimit),
              try required <= Self.userLimit - Self.bytes(in: root, cap: Self.userLimit) else {
            throw ReplayProblem(message: "The private mock publication folder is full.")
        }
        var volume = statfs()
        guard fstatfs(directory.fd, &volume) == 0, volume.f_bsize > 0,
              volume.f_bavail >= UInt64((2 << 30) + required) / UInt64(volume.f_bsize) + 1 else {
            throw SavedMockBodyStore.Failure.diskLow
        }
        var created: [String] = []
        do {
            for transfer in transfers {
                try Task.checkCancellation()
                let name = transfer.target.name
                let file = try directory.file(name, flags: O_WRONLY | O_CREAT | O_EXCL)
                created.append(name)
                try withExtendedLifetime(file) {
                    var writer = try BodyWriter(descriptor: file.fd, name: name, key: key)
                    try storage.read(transfer.source) { try writer.write($0) }
                    try writer.finish()
                }
            }
        } catch {
            for name in created { try? directory.unlink(name) }
            throw error
        }
    }

    func release(_ transfers: [Transfer]) {
        for transfer in transfers { try? directory.unlink(transfer.target.name) }
    }
}
