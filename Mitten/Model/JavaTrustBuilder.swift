import Darwin
import Foundation

/// Builds a separate JSSE trust store. The selected file is read once, and its
/// contents and password travel to the JDK over stdin only.
enum JavaTrustBuilder {
    private static let limit = 16 * 1024 * 1024

    static func build(certificate: Data, source: URL?, password: String) throws -> Data {
        let failed = MessageError("Could not build the Java trust store. Check that a JDK 17 or later is installed.")
        guard (1...65536).contains(certificate.count) else { throw MessageError("The capture certificate is invalid.") }
        do {
            var input = Data()
            if let source {
                let secret = Data(password.utf8)
                guard secret.count <= 4096 else { throw MessageError("The trust store password is too long.") }
                var length = UInt32(secret.count).bigEndian
                withUnsafeBytes(of: &length) { input.append(contentsOf: $0) }
                input.append(secret)
                input.append(try readStore(source))
            }
            let directory = URL(fileURLWithPath: try PrivateFS.makeTempDirectory(prefix: "mitten-java"), isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = directory.appending(path: "trust.p12")
            try PrivateFS.writeExclusive(certificate, to: directory.appending(path: "ca.der").path)
            try PrivateFS.writeExclusive(Data(helper.utf8), to: directory.appending(path: "MittenTrust.java").path)
            try PrivateFS.writeExclusive(Data(), to: output.path)

            let status = try run(directory, supplied: source != nil, input: input)
            try Task.checkCancellation()
            switch status {
            case 0: return try readStore(output)
            case 10: throw MessageError("Install a JDK 17 or later to build a Java trust store.")
            case 11: throw MessageError(source == nil ? "Could not read the installed JDK’s default cacerts trust store." :
                                        "Could not read the trust store. Check its format and password.")
            case 12: throw MessageError("Choose a certificate-only Java trust store. It must contain no private or secret keys.")
            case 14: throw MessageError("The trust store contains no certificates recognized as trusted by Java. Check that it was created as a Java trust store.")
            default: throw failed
            }
        } catch let error as MessageError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failed
        }
    }

    private static func readStore(_ url: URL) throws -> Data {
        let invalid = MessageError("Choose a regular trust store file of up to 16 MiB, with no symbolic link.")
        guard url.isFileURL else { throw invalid }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...limit).contains(Int(info.st_size)) else { throw invalid }
        var data = Data()
        while let chunk = try file.read(upToCount: min(65536, limit - data.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            guard data.count <= limit else { throw invalid }
        }
        guard !data.isEmpty else { throw invalid }
        return data
    }

    private static func run(_ directory: URL, supplied: Bool, input: Data) throws -> Int32 {
        let process = Process()
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let fd = writer.fileDescriptor
        defer { try? writer.close() }
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError.current }
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/java_home")
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": directory.path]
        // java_home's '+' filter can fail on macOS even with a newer JDK installed.
        // Select its preferred JDK, with no install prompt, and check its version in Java.
        process.arguments = ["-F", "--exec", "java", "-Xmx128m",
                             "-Djava.io.tmpdir=\(directory.path)", "--class-path", directory.appending(path: "classes").path,
                             "MittenTrust.java", supplied ? "supplied" : "default"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }

        let deadline = ContinuousClock.now + .seconds(25)
        var sent = 0
        var closed = false
        while process.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw MessageError("Building the Java trust store timed out. Try again.") }
            if sent < input.count {
                let count = input.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, input.count - sent) }
                if count > 0 { sent += count; continue }
                if count < 0 && errno == EPIPE { sent = input.count }
                else if count < 0 && errno != EAGAIN && errno != EINTR { throw POSIXError.current }
            }
            if sent == input.count && !closed { try writer.close(); closed = true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return process.terminationStatus
    }

    private static let helper = #"""
    import java.io.*;
    import java.nio.file.*;
    import java.nio.charset.StandardCharsets;
    import java.security.*;
    import java.security.cert.*;
    import java.util.*;
    import javax.net.ssl.*;

    class MittenTrust {
        public static void main(String[] args) {
            if (Runtime.version().feature() < 17) System.exit(10);
            final int limit = 16 * 1024 * 1024;
            KeyStore source;
            char[] password = null;
            try {
                byte[] bytes;
                if (args[0].equals("supplied")) {
                    var in = new DataInputStream(System.in);
                    int length = in.readInt();
                    if (length < 0 || length > 4096) throw new IOException();
                    byte[] secret = in.readNBytes(length);
                    if (secret.length != length) throw new IOException();
                    password = new String(secret, StandardCharsets.UTF_8).toCharArray();
                    Arrays.fill(secret, (byte) 0);
                    bytes = in.readNBytes(limit + 1);
                } else {
                    password = "changeit".toCharArray();
                    var path = Path.of(System.getProperty("java.home"), "lib", "security", "cacerts");
                    if (!Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) throw new IOException();
                    try (var in = Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS)) {
                        bytes = in.readNBytes(limit + 1);
                    }
                }
                if (bytes.length < 4 || bytes.length > limit) throw new IOException();
                int magic = new DataInputStream(new ByteArrayInputStream(bytes)).readInt();
                Security.setProperty("keystore.type.compat", "false");
                source = KeyStore.getInstance(magic == 0xfeedfeed ? "JKS" : "PKCS12", "SUN");
                source.load(new ByteArrayInputStream(bytes), password);
            } catch (Exception e) {
                System.exit(11);
                return;
            } finally {
                if (password != null) Arrays.fill(password, '\0');
            }

            try {
                var output = KeyStore.getInstance("PKCS12", "SUN");
                output.load(null, null);
                var expected = new HashSet<X509Certificate>();
                for (var alias : Collections.list(source.aliases())) {
                    if (!source.isCertificateEntry(alias) || !(source.getCertificate(alias) instanceof X509Certificate cert)) {
                        System.exit(12);
                        return;
                    }
                    output.setCertificateEntry(alias, cert);
                    expected.add(cert);
                }
                if (expected.isEmpty()) {
                    System.exit(14);
                    return;
                }
                try (var in = Files.newInputStream(Path.of("ca.der"))) {
                    var ca = (X509Certificate) CertificateFactory.getInstance("X.509").generateCertificate(in);
                    if (in.read() != -1) throw new IOException();
                    if (expected.add(ca)) {
                        String alias = "mitten-ca";
                        for (int suffix = 2; output.containsAlias(alias); suffix++) alias = "mitten-ca-" + suffix;
                        output.setCertificateEntry(alias, ca);
                    }
                }
                var path = Path.of("trust.p12").toAbsolutePath();
                try (var out = Files.newOutputStream(path)) { output.store(out, null); }
                if (Files.size(path) > limit) throw new IOException();
                // Exercise the same passwordless load as an ordinary JSSE client.
                System.setProperty("javax.net.ssl.trustStore", path.toString());
                System.setProperty("javax.net.ssl.trustStoreType", "PKCS12");
                System.clearProperty("javax.net.ssl.trustStorePassword");
                var factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
                factory.init((KeyStore) null);
                var issuers = new HashSet<X509Certificate>();
                for (var manager : factory.getTrustManagers()) {
                    if (manager instanceof X509TrustManager trust) Collections.addAll(issuers, trust.getAcceptedIssuers());
                }
                if (!issuers.equals(expected)) throw new IOException();
            } catch (Exception e) {
                System.exit(13);
            }
        }
    }
    """#
}
