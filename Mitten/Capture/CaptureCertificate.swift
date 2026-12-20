import CryptoKit
import Darwin
import Foundation
import Security

typealias CertificateIssue = MessageError

struct CaptureCertificate {
    static let signingFile = "mitmproxy-ca.pem"
    let der: Data
    let publicURL: URL

    var fingerprint: String { SHA256.hash(data: der).hex(uppercase: true) }

    // The pinned runtime loads the first certificate in mitmproxy-ca.pem. Only its
    // DER representation leaves this directory for the authorization or status check.
    static func prepare(in directory: URL, engine: URL?, exportPublic: Bool = true) throws -> Self {
        let lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw POSIXError(.EACCES) }
        defer { close(lock) }
        let busy = CertificateIssue("Another process is preparing the capture CA. Try again.")
        let locked = try waitUntil(.now + .seconds(8), interval: .milliseconds(25)) {
            guard flock(lock, LOCK_EX | LOCK_NB) != 0 else { return true }
            let error = errno
            try Task.checkCancellation()
            guard error == EWOULDBLOCK else { throw busy }
            return false
        }
        guard locked else { throw busy }
        try Task.checkCancellation()

        let fm = FileManager.default
        let combined = directory.appending(path: signingFile)
        let publicURL = directory.appending(path: CaptureRuntime.certificate)
        if !(try regularFile(combined, privateFile: true)) {
            guard try !fm.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasPrefix("mitmproxy-ca") }) else {
                throw CertificateIssue("The local CA signing file is missing. Restore the original Mitten capture directory.")
            }
            let executable = try CaptureRuntime.verifyEngine(engine)
            let staging = directory.appending(path: UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            // Read an empty flow file and exit. No listener or redirector is started.
            _ = try CaptureRuntime.runCheck(executable, ["-n", "--set", "server=false", "-r", "/dev/null",
                                                        "--set", "confdir=\(staging.path)"])
            let generated = staging.appending(path: combined.lastPathComponent)
            guard try regularFile(generated, privateFile: true) else {
                throw CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine did not create a capture CA.",
                                                 replacement: "The engine in MITTEN_MITMDUMP did not create a capture CA.")
            }
            try fm.moveItem(at: generated, to: combined)
        }
        let (identity, pem) = try readSigningIdentity(from: combined, publicURL: publicURL)
        if exportPublic {
            let exists = try regularFile(publicURL)
            if !exists || (try? String(contentsOf: publicURL, encoding: .utf8)) != pem {
                try pem.write(to: publicURL, atomically: true, encoding: .utf8)
            }
        }
        return identity
    }

    /// The status check reads the current signing identity without creating or exporting a CA.
    static func existing(in directory: URL, requirePrivate: Bool = false) throws -> Self? {
        let combined = directory.appending(path: signingFile)
        guard try regularFile(combined, requirePrivate: requirePrivate) else { return nil }
        return try readSigningIdentity(from: combined, publicURL: directory.appending(path: CaptureRuntime.certificate)).0
    }

    private static func readSigningIdentity(from combined: URL, publicURL: URL) throws -> (Self, String) {
        let bundle = try String(contentsOf: combined, encoding: .utf8)
        guard let pem = block("CERTIFICATE", in: bundle),
              let der = decodeCertificate(pem), let cert = SecCertificateCreateWithData(nil, der as CFData),
              let publicKey = SecCertificateCopyKey(cert) else {
            throw CertificateIssue("The local CA signing file contains an invalid certificate.")
        }
        guard let privatePEM = block("RSA PRIVATE KEY", in: bundle) ?? block("PRIVATE KEY", in: bundle),
              signingKeyMatches(privatePEM, publicKey: publicKey) else {
            throw CertificateIssue("The capture CA needs the private key that matches its certificate. Restore the original signing PEM.")
        }
        return (Self(der: der, publicURL: publicURL), pem)
    }

    // The pinned engine creates RSA keys. Import in memory so PKCS#1 and
    // unencrypted PKCS#8 restores work without creating a keychain item.
    private static func signingKeyMatches(_ pem: String, publicKey: SecKey) -> Bool {
        var format = SecExternalFormat.formatUnknown
        var type = SecExternalItemType.itemTypePrivateKey
        var items: CFArray?
        guard SecItemImport(Data(pem.utf8) as CFData, nil, &format, &type, [], nil, nil, &items) == errSecSuccess,
              let first = (items as? [AnyObject])?.first, CFGetTypeID(first) == SecKeyGetTypeID(),
              let derived = SecKeyCopyPublicKey(first as! SecKey),
              let left = SecKeyCopyExternalRepresentation(derived, nil) as Data?,
              let right = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { return false }
        return left == right
    }

    static func readPublic(_ source: URL) throws -> Self {
        let invalid = CertificateIssue("Choose a file containing one public PEM or DER certificate.")
        let path = source.resolvingSymlinksInPath().path
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let limit = 64 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, (1...limit).contains(Int(info.st_size)),
              let input = try file.read(upToCount: limit + 1), input.count <= limit else { throw invalid }
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        let der: Data
        if let text = String(data: input, encoding: .ascii) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(begin), trimmed.hasSuffix(end) else { throw invalid }
            let payload = trimmed.dropFirst(begin.count).dropLast(end.count).filter { !$0.isWhitespace }
            guard let decoded = Data(base64Encoded: String(payload)) else { throw invalid }
            der = decoded
        } else {
            der = input
        }
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              SecCertificateCopyData(certificate) as Data == der else { throw invalid }
        return Self(der: der, publicURL: source)
    }

    var pem: Data {
        let content = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN CERTIFICATE-----\n\(content)\n-----END CERTIFICATE-----\n".utf8)
    }

    static func exportedIdentity(in directory: URL) throws -> Self {
        let url = directory.appending(path: CaptureRuntime.certificate)
        guard try regularFile(url),
              let pem = try? String(contentsOf: url, encoding: .utf8),
              let der = decodeCertificate(pem), SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw CertificateIssue("The public capture certificate is unavailable.")
        }
        return Self(der: der, publicURL: url)
    }

    private static func block(_ label: String, in pem: String) -> String? {
        guard let start = pem.range(of: "-----BEGIN \(label)-----"),
              let end = pem.range(of: "-----END \(label)-----", range: start.upperBound..<pem.endIndex) else { return nil }
        return String(pem[start.lowerBound..<end.upperBound]) + "\n"
    }

    private static func decodeCertificate(_ pem: String) -> Data? {
        let lines = pem.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----" else { return nil }
        return Data(base64Encoded: lines.dropFirst().dropLast().joined())
    }

    private static func regularFile(_ url: URL, privateFile: Bool = false, requirePrivate: Bool = false) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(.EACCES)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              !requirePrivate || info.st_mode & 0o777 == 0o600,
              !privateFile || chmod(url.path, 0o600) == 0 else {
            throw CertificateIssue("Check the ownership and permissions of \(url.lastPathComponent) in the capture directory.")
        }
        return true
    }
}
