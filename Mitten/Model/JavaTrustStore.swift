import CryptoKit
import Darwin
import Foundation

/// One removable store per installation. A new set of roots gets a new path,
/// so old launch flags cannot silently start using different trust settings.
struct JavaTrustStore: Equatable, Sendable {
    let url: URL

    private static let invalid = MessageError("The temporary Java trust store changed. Check Mitten’s JavaTrust folder in Application Support.")
    private static let limit = 32 * 1024 * 1024

    private static func directory(in support: URL) -> URL {
        support.appending(path: "JavaTrust", directoryHint: .isDirectory)
    }

    static func current(in support: URL) throws -> Self? {
        let directory = directory(in: support)
        var info = stat()
        if lstat(directory.path, &info) != 0 && errno == ENOENT { return nil }
        try PrivateFS.ensurePrivateDirectory(directory, create: false, repairMode: false)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".p12") }
        guard let name = names.first else { return nil }
        guard names.count == 1, name.wholeMatch(of: #/[A-F0-9]{32}-[A-F0-9]{32}\.p12/#) != nil else { throw invalid }
        return Self(url: directory.appending(path: name))
    }

    static func create(in support: URL, certificate: CaptureCertificate, source: URL?, password: String) throws -> Self {
        let data = try JavaTrustBuilder.build(certificate: certificate.der, source: source, password: password)
        guard !data.isEmpty, data.count <= limit else { throw invalid }
        let directory = directory(in: support)
        try PrivateFS.ensurePrivateDirectory(directory, create: true, repairMode: false)
        let name = "\(certificate.fingerprint.prefix(32))-\(digest(data)).p12"
        let store = Self(url: directory.appending(path: name))
        let fd = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, try current(in: support) == nil else {
            throw MessageError("Remove the existing temporary trust store before creating another.")
        }
        // A failed or interrupted write must never appear as a removable store.
        let staging = directory.appending(path: ".\(UUID().uuidString).partial")
        let file = try PrivateFS.createExclusive(staging.path)
        defer { unlink(staging.path) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard renameatx_np(fd, staging.lastPathComponent, fd, name, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError.current
        }
        return store
    }

    private static func digest(_ data: Data) -> String {
        String(SHA256.hash(data: data).hex(uppercase: true).prefix(32))
    }

    private func validate() throws {
        try PrivateFS.ensurePrivateDirectory(url.deletingLastPathComponent(), create: false, repairMode: false)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600, (1...Self.limit).contains(Int(info.st_size)),
              let data = try file.read(upToCount: Self.limit + 1), data.count == info.st_size,
              url.lastPathComponent.hasSuffix("-\(Self.digest(data)).p12") else { throw Self.invalid }
    }

    func flags(for certificate: CaptureCertificate?) throws -> String {
        try validate()
        guard let certificate, url.lastPathComponent.hasPrefix("\(certificate.fingerprint.prefix(32))-") else {
            throw MessageError("Mitten’s CA has changed or is missing. Remove this store and create a new one.")
        }
        // These options can be pasted into either a shell or an IDE's VM options.
        guard url.path.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "\"\\`$!"))) == nil else {
            throw MessageError("This home folder path cannot be safely copied as JVM options.")
        }
        return "-Djavax.net.ssl.trustStore=\"\(url.path)\" -Djavax.net.ssl.trustStoreType=PKCS12"
    }

    func remove() throws {
        try validate()
        guard unlink(url.path) == 0 else { throw Self.invalid }
    }
}
