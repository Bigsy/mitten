import AppKit
import CryptoKit
import Foundation
import Security
import XCTest
@testable import Mitten

final class CertificateTests: XCTestCase {
    func testCertificateSetupDoesNotExecuteAnUnpreparedExternalEngine() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(mode: 0o700)
        let executable = root.appending(path: "mitmdump")
        let marker = root.appending(path: "executed")
        try Data("#!/bin/sh\ntouch '\(marker.path)'\nprintf 'Mitmproxy: 12.3.2\\n'\n".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        XCTAssertThrowsError(try CaptureCertificate.prepare(in: root, engine: executable))
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
    }

    func testFirstSetupReusesSigningIdentityAndRestoresPublicExport() throws {
        let engine = CaptureRuntime.embeddedEngine().path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: engine), "Build must include the pinned runtime")
        let fm = FileManager.default
        let directory = try makeTemporaryDirectory(mode: 0o700)
        XCTAssertNil(try CaptureCertificate.existing(in: directory))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
        let ca = try CaptureCertificate.prepare(in: directory, engine: URL(fileURLWithPath: engine))
        let key = directory.appending(path: "mitmproxy-ca.pem")
        XCTAssertEqual((try fm.attributesOfItem(atPath: key.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let publicPEM = try String(contentsOf: ca.publicURL, encoding: .utf8)
        XCTAssertFalse(publicPEM.contains("PRIVATE KEY"))
        try fm.removeItem(at: ca.publicURL)
        XCTAssertEqual(try CaptureCertificate.existing(in: directory)?.der, ca.der)
        XCTAssertFalse(fm.fileExists(atPath: ca.publicURL.path))
        let recovered = try CaptureCertificate.prepare(in: directory, engine: nil)
        XCTAssertEqual(recovered.fingerprint, ca.fingerprint)
        XCTAssertEqual(try String(contentsOf: ca.publicURL, encoding: .utf8), publicPEM)
        try "wrong public certificate".write(to: ca.publicURL, atomically: true, encoding: .utf8)
        let capture = try CaptureCertificate.prepare(in: directory, engine: nil, exportPublic: false)
        XCTAssertEqual(capture.der, ca.der)
        XCTAssertEqual(try String(contentsOf: ca.publicURL, encoding: .utf8), "wrong public certificate")
        XCTAssertEqual(try CaptureCertificate.prepare(in: directory, engine: nil).der, ca.der)
        XCTAssertEqual(try String(contentsOf: ca.publicURL, encoding: .utf8), publicPEM)
        let signingPEM = try String(contentsOf: key, encoding: .utf8)
        try publicPEM.write(to: key, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CaptureCertificate.prepare(in: directory, engine: nil))
        let other = directory.appending(path: "other")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let otherCA = try CaptureCertificate.prepare(in: other, engine: URL(fileURLWithPath: engine))
        let wrongCert = try String(contentsOf: otherCA.publicURL, encoding: .utf8)
        let mismatched = signingPEM.replacingOccurrences(of: publicPEM, with: wrongCert)
        XCTAssertNotEqual(mismatched, signingPEM)
        try mismatched.write(to: key, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CaptureCertificate.prepare(in: directory, engine: nil))
        try fm.removeItem(at: key)
        XCTAssertThrowsError(try CaptureCertificate.prepare(in: directory, engine: URL(fileURLWithPath: engine)))
        XCTAssertFalse(fm.fileExists(atPath: key.path))
    }

    func testEngineDiscoveryUsesTheEnvironmentOverrideOrTheBundle() {
        let embedded = URL(fileURLWithPath: "/Applications/Mitten Test.app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump")
        func selected(_ environment: [String: String]) -> URL? {
            CaptureRuntime.discoverEngine(environment: environment, bundled: embedded)
        }
        XCTAssertEqual(selected([:]), embedded)
        XCTAssertEqual(selected(["MITTEN_MITMDUMP": ""]), embedded)
        XCTAssertEqual(selected(["MITTEN_MITMDUMP": "/custom/environment"]), URL(fileURLWithPath: "/custom/environment"))
        XCTAssertEqual(selected(["MITTEN_MITMDUMP": "/missing/engine"]), URL(fileURLWithPath: "/missing/engine"))
        XCTAssertNil(selected(["MITTEN_MITMDUMP": "relative/engine"]))
    }

    func testASavedEngineChoiceNoLongerSelectsTheEngine() {
        // The argument domain is in memory only, so this never writes the app's saved preferences.
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        let stale = "/private/tmp/engine/mitmproxy.app/Contents/MacOS/mitmdump"
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.merging(["engineExecutable": stale]) { $1 },
                                   forName: UserDefaults.argumentDomain)
        XCTAssertEqual(defaults.string(forKey: "engineExecutable"), stale)
        XCTAssertEqual(CaptureRuntime.discoverEngine(environment: [:]), CaptureRuntime.embeddedEngine())
        XCTAssertEqual(CaptureRuntime.discoverEngine(environment: ["MITTEN_MITMDUMP": "/custom/environment"]),
                       URL(fileURLWithPath: "/custom/environment"))
    }

    private func engine(in root: URL, _ name: String, prepared: Bool = true, shebang: String? = "#!/bin/sh",
                        _ script: String) throws -> URL {
        let fm = FileManager.default
        let app = root.appending(path: "\(name)/mitmproxy.app")
        let executable = app.appending(path: "Contents/MacOS/mitmdump")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(((shebang.map { $0 + "\n" } ?? "") + script + "\n").utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        if prepared {
            let module = app.appending(path: "Contents/Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so")
            let receipt = app.appending(path: "Contents/Resources/mitten-launcher.json")
            try fm.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: module)
            try Data(#"{"launcher_protocol":2,"extension_identifier":"com.hedworth.Mitten.NetworkExtension","module_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8)
                .write(to: receipt)
        }
        return executable
    }

    func testMissingAndInvalidEmbeddedExtensionRequireASignedBuild() throws {
        let app = try makeTemporaryDirectory(mode: 0o700).appending(path: "Mitten.app")
        XCTAssertThrowsError(try CaptureRuntime.verifyEmbeddedExtension(in: app)) { error in
            let issue = error as? CaptureIssue
            XCTAssertEqual(issue?.action, .signedBuild)
            XCTAssertTrue(issue?.message.contains("missing") == true)
        }

        let provider = app.appending(path: "Contents/Library/SystemExtensions/\(CaptureRuntime.extensionID).systemextension")
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        XCTAssertThrowsError(try CaptureRuntime.verifyEmbeddedExtension(in: app)) { error in
            let issue = error as? CaptureIssue
            XCTAssertEqual(issue?.action, .signedBuild)
            XCTAssertTrue(issue?.message.contains("could not verify") == true)
        }
    }

    func testExtensionListingDistinguishesFirstInstallFromApprovalAndUpdates() {
        func state(_ listing: String) -> CaptureRuntime.ExtensionState {
            CaptureRuntime.extensionState(in: listing, version: "3.1", build: "14")
        }
        let extensionID = CaptureRuntime.extensionID
        XCTAssertEqual(state("0 extension(s)\n"), .missing)
        XCTAssertEqual(state("1 extension(s)\n* * OTHERTEAM \(extensionID) (3.1/14) Other [activated enabled]"), .missing)
        XCTAssertEqual(state("1 extension(s)\n* * HD342US4ZN com.hedworth.ProxyVM.PacketTunnel (3.1/13) Mitten Network Extension [activated enabled]"), .missing)
        XCTAssertEqual(state("1 extension(s)\n* * HD342US4ZN \(extensionID) (3.1/14) Mitten Network Extension [activated enabled]"), .active)
        XCTAssertEqual(state("1 extension(s)\n* * HD342US4ZN \(extensionID) (3.1/13) Mitten Network Extension [activated enabled]"), .updateRequired)
        XCTAssertEqual(state("1 extension(s)\nHD342US4ZN \(extensionID) (3.1/14) Mitten Network Extension [activated waiting for user]"), .inactive)
        XCTAssertEqual(state("systemextensionsctl: list command failed"), .unknown)
    }

    func testEngineProblemsSayToReinstallMittenOrToFixTheOverride() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(mode: 0o700)
        let marker = root.appending(path: "executed")
        func issue(_ executable: URL?, bundled: URL) -> CaptureIssue? {
            do { _ = try CaptureRuntime.verifyEngine(executable, bundled: bundled); return nil }
            catch { return error as? CaptureIssue }
        }
        let missing = root.appending(path: "missing/mitmproxy.app/Contents/MacOS/mitmdump")
        let old = try engine(in: root, "old", "printf 'Mitmproxy: 11.0.0\\n'")
        let failing = try engine(in: root, "failing", "exit 1")
        // Process.run() fails with ENOENT and ENOEXEC for these.
        let noInterpreter = try engine(in: root, "no-interpreter", shebang: "#!/missing/interpreter", "printf 'Mitmproxy: 12.3.2\\n'")
        let noShebang = try engine(in: root, "no-shebang", shebang: nil, "printf 'Mitmproxy: 12.3.2\\n'")
        let unprepared = try engine(in: root, "unprepared", prepared: false, "touch '\(marker.path)'; printf 'Mitmproxy: 12.3.2\\n'")
        let current = try engine(in: root, "current", "printf 'Mitmproxy: 12.3.2\\n'")

        // Problems with the bundled engine send the user to reinstall Mitten.
        for (bundled, problem) in [(missing, "is missing"), (old, "is damaged"), (failing, "is damaged"),
                                   (noInterpreter, "is damaged"), (noShebang, "is damaged")] {
            let found = try XCTUnwrap(issue(bundled, bundled: bundled), "\(bundled.path): \(problem)")
            XCTAssertEqual(found.action, .reinstall)
            XCTAssertEqual(found.message, "Mitten’s capture engine \(problem). Reinstall Mitten.")
        }
        // Problems with a replacement engine in MITTEN_MITMDUMP name the variable.
        let replacements: [(URL?, String)] = [
            (nil, "MITTEN_MITMDUMP is not an absolute path."),
            (missing, "The engine in MITTEN_MITMDUMP is missing or not executable."),
            (unprepared, "The engine in MITTEN_MITMDUMP is not a mitmdump prepared with prepare-replacement-engine.py."),
            (old, "The engine in MITTEN_MITMDUMP is not mitmdump 12.3.2."),
            (failing, "The engine in MITTEN_MITMDUMP failed to run."),
            (noInterpreter, "The engine in MITTEN_MITMDUMP failed to run."),
            (noShebang, "The engine in MITTEN_MITMDUMP failed to run."),
        ]
        for (executable, problem) in replacements {
            let found = try XCTUnwrap(issue(executable, bundled: current), "\(executable?.path ?? "nil"): \(problem)")
            XCTAssertEqual(found.action, .replacementEngine)
            XCTAssertEqual(found.message, problem + " Fix or unset MITTEN_MITMDUMP, then reopen Mitten.")
        }
        XCTAssertFalse(fm.fileExists(atPath: marker.path), "An unprepared engine ran")
        XCTAssertEqual(try CaptureRuntime.verifyEngine(current, bundled: missing), current)

        let link = root.appending(path: "link/mitmdump")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: current)
        let launch = CaptureIssue.engineProblem(link, bundled: "Mitten could not launch its capture engine.",
                                                replacement: "Unused.", embedded: current)
        XCTAssertEqual(launch.action, .reinstall)
        XCTAssertEqual(launch.message, "Mitten could not launch its capture engine. Reinstall Mitten.")
    }

    func testEngineCheckTimeoutOffersRetryOnlyForTheBundledEngine() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        let slow = try engine(in: root, "slow", "exec /bin/sleep 5")
        let other = root.appending(path: "other/mitmdump")
        func timedOut(bundled: URL) throws -> CaptureIssue {
            do {
                _ = try CaptureRuntime.runCheck(slow, ["--version"], bundled: bundled, timeout: .milliseconds(300))
            } catch let issue as CaptureIssue {
                return issue
            }
            XCTFail("The check did not time out")
            throw CancellationError()
        }
        let bundled = try timedOut(bundled: slow)
        XCTAssertEqual(bundled.action, .retry)
        XCTAssertEqual(bundled.message, "The capture engine check timed out. Try again.")
        let replacement = try timedOut(bundled: other)
        XCTAssertEqual(replacement.action, .replacementEngine)
        XCTAssertEqual(replacement.message,
                       "The engine in MITTEN_MITMDUMP did not finish its check in time. Fix or unset MITTEN_MITMDUMP, then reopen Mitten.")
    }

    func testBundledEngineUsesItsBuildReceiptWithoutExecuting() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        let marker = root.appending(path: "executed")
        let executable = try engine(in: root, "Mitten.app/Contents/Helpers", prepared: false,
                                    "touch '\(marker.path)'; printf 'Mitmproxy: 12.3.2\\n'")
        let receipt = root.appending(path: "Mitten.app/Contents/Resources/CaptureRuntime/embedded-engine.json")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        let digest = try SHA256.hash(data: Data(contentsOf: executable)).map { String(format: "%02x", $0) }.joined()
        func writeReceipt(version: String, sha256: String) throws {
            try JSONEncoder().encode(["mitmproxy": version, "sha256": sha256]).write(to: receipt)
        }

        XCTAssertThrowsError(try CaptureRuntime.verifyEngine(executable, bundled: executable)) {
            XCTAssertEqual(($0 as? CaptureIssue)?.action, .reinstall)
        }
        try writeReceipt(version: "12.3.2", sha256: digest)
        XCTAssertEqual(try CaptureRuntime.verifyEngine(executable, bundled: executable), executable)
        for invalid in [("11.0.0", digest), ("12.3.2", String(repeating: "0", count: 64))] {
            try writeReceipt(version: invalid.0, sha256: invalid.1)
            XCTAssertThrowsError(try CaptureRuntime.verifyEngine(executable, bundled: executable)) {
                XCTAssertEqual(($0 as? CaptureIssue)?.action, .reinstall)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCAGenerationFailureNamesTheEngine() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        // Answers the version check but writes no CA.
        let quiet = try engine(in: root, "quiet", "[ \"$1\" = --version ] && printf 'Mitmproxy: 12.3.2\\n'; exit 0")
        let directory = root.appending(path: "capture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try CaptureCertificate.prepare(in: directory, engine: quiet)) { error in
            let issue = error as? CaptureIssue
            XCTAssertEqual(issue?.action, .replacementEngine)
            XCTAssertEqual(issue?.message,
                           "The engine in MITTEN_MITMDUMP did not create a capture CA. Fix or unset MITTEN_MITMDUMP, then reopen Mitten.")
        }
    }

    @MainActor
    func testCaptureMenuOffersNoEngineChoice() throws {
        let menus = NSApp.mainMenu?.items ?? []
        let capture = try XCTUnwrap(menus.first { $0.title == "Capture" }?.submenu, "\(menus.map(\.title))")
        capture.update()
        let titles = capture.items.map(\.title)
        XCTAssertTrue(titles.contains("HTTPS Certificate…"), "\(titles)")
        XCTAssertFalse(titles.contains { $0.localizedCaseInsensitiveContains("engine") }, "\(titles)")
    }

    func testTrustOperationsAreIdempotentAndRecoverPartialChanges() throws {
        let absent = CertificateTrust(installed: false, rule: .absent, administratorSettings: false)
        let installed = CertificateTrust(installed: true, rule: .ssl, administratorSettings: false)
        XCTAssertEqual(try absent.steps(for: .remove), [])
        XCTAssertEqual(try installed.steps(for: .install), [])
        XCTAssertEqual(try absent.steps(for: .install), [.installPublicItem, .trustSSL])
        XCTAssertEqual(try installed.steps(for: .remove), [.removeTrust, .removePublicItem])
        let untrusted = CertificateTrust(installed: true, rule: .absent, administratorSettings: false)
        XCTAssertEqual(try untrusted.steps(for: .remove), [.removePublicItem])
        let trustOnly = CertificateTrust(installed: false, rule: .ssl, administratorSettings: false)
        XCTAssertEqual(try trustOnly.steps(for: .install), [.installPublicItem])
        XCTAssertEqual(try trustOnly.steps(for: .remove), [.removeTrust])
        let custom = CertificateTrust(installed: true, rule: .custom, administratorSettings: false)
        XCTAssertThrowsError(try custom.steps(for: .install))
        XCTAssertEqual(try custom.steps(for: .remove), [.removeTrust, .removePublicItem])
        let managed = CertificateTrust(installed: true, rule: .containsDeny, administratorSettings: true)
        XCTAssertThrowsError(try managed.steps(for: .remove))
    }

    func testTrustRuleClassificationPreservesCustomSettings() {
        let ssl: [String: Any] = [kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
                                  kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)]
        XCTAssertEqual(CertificateTrust.classify(nil), .absent)
        XCTAssertEqual(CertificateTrust.classify([]), .custom)
        XCTAssertEqual(CertificateTrust.classify([ssl]), .ssl)
        let serialized: [String: Any] = [kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
                                         "kSecTrustSettingsPolicyName": "sslServer"]
        XCTAssertEqual(CertificateTrust.classify([serialized]), .ssl)
        XCTAssertEqual(CertificateTrust.classify([ssl, ssl]), .custom)
        let deny = [kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.deny.rawValue)]
        XCTAssertEqual(CertificateTrust.classify([ssl, deny]), .containsDeny)
        var constrained = ssl
        constrained[kSecTrustSettingsPolicyString as String] = "localhost"
        XCTAssertEqual(CertificateTrust.classify([constrained]), .custom)
    }

    private final class FakeKeychain {
        var ref: Data?
        var rule = CertificateTrust.Rule.absent
        var authorize: () throws -> Void = {}
        var failDelete = false
        let newRef = Data([4, 2])

        var operations: CertificateTrust.Operations {
            .init(read: { CertificateTrust(installed: self.ref != nil, rule: self.rule, administratorSettings: false) },
                  add: { self.ref = self.newRef; return self.newRef },
                  trust: { try self.authorize(); self.rule = .ssl },
                  untrust: { self.rule = .absent },
                  reference: { self.ref },
                  delete: { ref in
                      XCTAssertEqual(ref, self.newRef)
                      if self.failDelete { throw CertificateIssue("Delete refused.") }
                      self.ref = nil
                  })
        }
    }

    private func withRegistration(_ body: (TrustRegistration, CaptureCertificate, FakeKeychain) throws -> Void) throws {
        let root = try makeTemporaryDirectory()
        var anchors: CFArray?
        XCTAssertEqual(SecTrustCopyAnchorCertificates(&anchors), errSecSuccess)
        let cert = try XCTUnwrap((anchors as? [SecCertificate])?.first)
        let identity = CaptureCertificate(der: SecCertificateCopyData(cert) as Data,
                                          publicURL: root.appending(path: "Capture/mitmproxy-ca-cert.pem"))
        try body(TrustRegistration(directory: root), identity, FakeKeychain())
    }

    func testReceiptRecoversExactRootAfterLossOfSignerAndCaptureDirectory() throws {
        try withRegistration { registration, ca, keychain in
            let capture = registration.directory.appending(path: "Capture")
            try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: false)
            try registration.change(.install, identity: ca, operations: keychain.operations) {}
            func assertRecoverable() throws {
                let selected = try registration.selection { XCTFail("Must not prepare a replacement"); return ca }
                XCTAssertEqual(selected.identity.der, ca.der)
                XCTAssertFalse(selected.canInstall)
                XCTAssertTrue(selected.recorded)
            }
            try assertRecoverable()
            try FileManager.default.removeItem(at: capture)
            try assertRecoverable()
            try registration.change(.remove, identity: ca, operations: keychain.operations) { XCTFail("Removal needs no signer") }
            XCTAssertNil(try registration.recordedIdentity())
            XCTAssertNil(keychain.ref)
            XCTAssertEqual(keychain.rule, .absent)
        }
    }

    func testReceiptCanBeRemovedAfterTrustWasClearedElsewhere() throws {
        try withRegistration { registration, ca, keychain in
            let capture = registration.directory.appending(path: "Capture")
            try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: false)
            try Data().write(to: capture.appending(path: CaptureCertificate.signingFile))
            try registration.change(.install, identity: ca, operations: keychain.operations) {}
            keychain.ref = nil
            keychain.rule = .absent

            let selection = try registration.selection { ca }
            XCTAssertTrue(selection.canInstall)
            XCTAssertTrue(try keychain.operations.read().canRemove(recorded: selection.recorded))
            try registration.change(.remove, identity: ca, operations: keychain.operations) { XCTFail("Removal needs no signer") }
            XCTAssertNil(try registration.recordedIdentity())
            XCTAssertFalse(try keychain.operations.read().canRemove(recorded: false))
        }
    }

    func testTrustWithdrawalIsReportedWhenDeletingPublicItemFails() throws {
        try withRegistration { registration, ca, keychain in
            try registration.change(.install, identity: ca, operations: keychain.operations) {}
            keychain.failDelete = true
            var signaled = 0
            XCTAssertThrowsError(try registration.change(.remove, identity: ca, operations: keychain.operations,
                                                         didWithdrawTrust: {
                XCTAssertEqual(keychain.rule, .absent)
                XCTAssertNotNil(keychain.ref)
                signaled += 1
            }) {}) { error in
                XCTAssertEqual(error.localizedDescription, "Delete refused.")
            }
            XCTAssertEqual(signaled, 1)
            XCTAssertEqual(try registration.recordedIdentity()?.der, ca.der)

            keychain.failDelete = false
            try registration.change(.remove, identity: ca, operations: keychain.operations) {}
            XCTAssertNil(keychain.ref)
            XCTAssertNil(try registration.recordedIdentity())
        }
    }

    func testReceiptRejectsDamagedDataAndSymbolicLinks() throws {
        try withRegistration { registration, ca, _ in
            let receipt = registration.directory.appending(path: "AccountCaptureCA.der")
            try Data([1]).write(to: receipt)
            XCTAssertThrowsError(try registration.recordedIdentity())
            try FileManager.default.removeItem(at: receipt)

            let target = receipt.deletingLastPathComponent().appending(path: "public.der")
            try ca.der.write(to: target)
            try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: target)
            XCTAssertThrowsError(try registration.recordedIdentity())
            try FileManager.default.removeItem(at: target)
            XCTAssertThrowsError(try registration.recordedIdentity(), "A dangling receipt is damage, not absence")
        }
    }

    func testOverlappingRemoveDuringAuthorizationAndCancellationRollback() throws {
        try withRegistration { registration, ca, keychain in
            keychain.authorize = {
                XCTAssertThrowsError(try registration.change(.remove, identity: ca, operations: keychain.operations) {}) {
                    XCTAssertTrue($0.localizedDescription.contains("Another Mitten"))
                }
                throw CertificateIssue("Authorization canceled.")
            }
            XCTAssertThrowsError(try registration.change(.install, identity: ca, operations: keychain.operations) {})
            XCTAssertNil(keychain.ref)
            XCTAssertNil(try registration.recordedIdentity())

            keychain.ref = Data([1])
            XCTAssertThrowsError(try registration.change(.install, identity: ca, operations: keychain.operations) {})
            XCTAssertEqual(keychain.ref, Data([1]))
        }
    }

    func testRollbackFailurePreservesAuthorizationErrorAndRecoverableReceipt() throws {
        try withRegistration { registration, ca, keychain in
            keychain.authorize = { throw CertificateIssue("Authorization canceled.") }
            keychain.failDelete = true
            XCTAssertThrowsError(try registration.change(.install, identity: ca, operations: keychain.operations) {}) {
                XCTAssertTrue($0.localizedDescription.contains("Authorization canceled."))
                XCTAssertTrue($0.localizedDescription.contains("Delete refused."))
            }
            XCTAssertEqual(try registration.recordedIdentity()?.der, ca.der)
            XCTAssertEqual(keychain.rule, .absent)
            keychain.failDelete = false
            try registration.change(.remove, identity: ca, operations: keychain.operations) {}
            XCTAssertNil(keychain.ref)
        }
    }

    func testRuntimeCheckDoesNotWaitForInheritedOutputPipe() throws {
        let start = ContinuousClock.now
        let output = try CaptureRuntime.runCheck(URL(fileURLWithPath: "/bin/sh"),
                                                 ["-c", "sleep 5 & printf ready"])
        XCTAssertEqual(output, "ready")
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }

    func testRuntimeCheckKeepsOutputUpToItsLimit() throws {
        let script = "head -c 20000 /dev/zero | tr '\\0' x; printf tail"
        let whole = try CaptureRuntime.runCheck(URL(fileURLWithPath: "/bin/sh"), ["-c", script], limit: 64 * 1024)
        XCTAssertEqual(whole.utf8.count, 20_004)
        XCTAssertTrue(whole.hasSuffix("xtail"))
        let bounded = try CaptureRuntime.runCheck(URL(fileURLWithPath: "/bin/sh"), ["-c", script])
        XCTAssertEqual(bounded.utf8.count, 8192)
    }

    func testCanceledPreparationReleasesCaptureStartupWhileDirectoryIsLocked() async throws {
        let root = try makeTemporaryDirectory()
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let task = Task.detached { try CaptureCertificate.prepare(in: root, engine: nil) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let start = ContinuousClock.now
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }
}
