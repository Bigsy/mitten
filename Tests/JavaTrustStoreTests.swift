import Foundation
import SwiftUI
import XCTest
@testable import Mitten

final class JavaTrustStoreTests: XCTestCase {
    @MainActor
    func testSheetFitsCompactWindow() async {
        for args in [[], ["--custom-trust-preview"], ["--created-trust-preview"]] {
            for appearance in [ColorScheme.light, .dark] {
                let sheet = JavaTrustSheet(engine: nil, preview: true, flags: PreviewFlags(args))
                    .environment(\.colorScheme, appearance)
                let size = NSHostingView(rootView: sheet).fittingSize
                XCTAssertEqual(size.width, 504, accuracy: 1)
                XCTAssertGreaterThan(size.height, 250)
                XCTAssertLessThan(size.height, 550, "Sheet too tall for compact layout \(args)")
            }
        }
    }

    func testDefaultStoreSurvivesReopeningAndRejectsReplacedFilesAndStaleCA() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        try requireJDK(in: root)
        let ca = try CaptureCertificate.prepare(in: root, engine: CaptureRuntime.embeddedEngine())
        let signing = root.appending(path: CaptureCertificate.signingFile)
        let original = try Data(contentsOf: signing)
        XCTAssertNil(try JavaTrustStore.current(in: root))
        let store = try JavaTrustStore.create(in: root, certificate: ca, source: nil, password: "")
        XCTAssertEqual(try JavaTrustStore.current(in: root), store)
        let flags = try store.flags(for: ca)
        XCTAssertEqual(flags, "-Djavax.net.ssl.trustStore=\"\(store.url.path)\" -Djavax.net.ssl.trustStoreType=PKCS12")
        XCTAssertThrowsError(try store.flags(for: nil))
        XCTAssertThrowsError(try store.flags(for: CaptureCertificate(der: Data(), publicURL: ca.publicURL)))
        try verify(store, in: root, ca: ca, expected: "default")
        try store.remove()
        XCTAssertNil(try JavaTrustStore.current(in: root))
        try FileManager.default.createSymbolicLink(at: store.url, withDestinationURL: signing)
        XCTAssertThrowsError(try store.flags(for: ca))
        XCTAssertThrowsError(try store.remove())
        XCTAssertEqual(try Data(contentsOf: signing), original)
    }

    func testCustomStoresPreserveRootsAndNeverCopyPrivateKeys() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        try requireJDK(in: root)
        let ca = try CaptureCertificate.prepare(in: root, engine: CaptureRuntime.embeddedEngine())
        let other = try makeTemporaryDirectory(mode: 0o700)
        let seed = try CaptureCertificate.prepare(in: other, engine: CaptureRuntime.embeddedEngine())
        for type in ["JKS", "PKCS12"] {
            let source = root.appending(path: "project store.\(type)")
            try run(["keytool", "-importcert", "-noprompt", "-alias", "project", "-file", seed.publicURL.path,
                     "-storetype", type, "-keystore", source.path, "-storepass", "test-only"], in: root)
            let original = try Data(contentsOf: source)
            XCTAssertThrowsError(try JavaTrustStore.create(in: root, certificate: ca, source: source, password: "wrong"))
            XCTAssertNil(try JavaTrustStore.current(in: root))
            let store = try JavaTrustStore.create(in: root, certificate: ca, source: source, password: "test-only")
            try verify(store, in: root, ca: ca, expected: seed.publicURL.path)
            try store.remove()
            XCTAssertEqual(try Data(contentsOf: source), original)
            if type == "PKCS12" {
                try run(["keytool", "-delete", "-keystore", source.path, "-alias", "project", "-storepass", "test-only"], in: root)
                XCTAssertThrowsError(try JavaTrustStore.create(in: root, certificate: ca, source: source, password: "test-only"))
                XCTAssertNil(try JavaTrustStore.current(in: root))
            }
        }
        let privateStore = root.appending(path: "identity.p12")
        try run(["keytool", "-genkeypair", "-alias", "identity", "-dname", "CN=test", "-keyalg", "EC",
                 "-storetype", "PKCS12", "-keystore", privateStore.path, "-storepass", "test-only"], in: root)
        XCTAssertThrowsError(try JavaTrustStore.create(in: root, certificate: ca, source: privateStore, password: "test-only"))
        XCTAssertNil(try JavaTrustStore.current(in: root))
    }

    private func requireJDK(in root: URL) throws {
        guard (try? run(["javac", "--release", "17", "--version"], in: root)) != nil else {
            throw XCTSkip("Install a registered JDK 17+ to exercise Java trust stores.")
        }
    }

    private func run(_ arguments: [String], in root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/java_home")
        process.arguments = ["-F", "--exec"] + arguments
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MessageError("JDK test helper failed.") }
    }

    // Read the actual JSSE defaults in a fresh JVM, without a store password.
    private func verify(_ store: JavaTrustStore, in root: URL, ca: CaptureCertificate, expected: String) throws {
        let script = root.appending(path: "Verify.java")
        try """
        import java.nio.file.*;
        import java.security.KeyStore;
        import java.security.cert.CertificateFactory;
        import java.util.*;
        import javax.net.ssl.*;
        class Verify {
            public static void main(String[] args) throws Exception {
                var factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
                factory.init((KeyStore) null);
                var roots = Arrays.asList(((X509TrustManager) factory.getTrustManagers()[0]).getAcceptedIssuers());
                for (String arg : args) {
                    if (arg.equals("default")) {
                        if (roots.size() < 2) throw new AssertionError("Missing JDK roots");
                    } else try (var input = Files.newInputStream(Path.of(arg))) {
                        if (!roots.contains(CertificateFactory.getInstance("X.509").generateCertificate(input)))
                            throw new AssertionError("Missing certificate");
                    }
                }
            }
        }
        """.write(to: script, atomically: true, encoding: .utf8)
        try run(["java", "-Djavax.net.ssl.trustStore=\(store.url.path)", "-Djavax.net.ssl.trustStoreType=PKCS12",
                 script.path, ca.publicURL.path, expected], in: root)
    }
}
