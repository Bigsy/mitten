import Darwin
import Foundation
import Security

struct CertificateTrust: Equatable {
    enum Rule { case absent, ssl, custom, containsDeny }
    let installed: Bool
    let rule: Rule
    let administratorSettings: Bool

    var description: String {
        switch (installed, rule) {
        case (true, .ssl): "Installed & trusted for SSL"
        case (false, .absent): "Not installed"
        case (true, .absent): "Installed without account trust"
        case (false, .ssl): "SSL trust present, certificate missing from default keychain"
        case (_, .containsDeny): installed ? "Installed with an account deny rule" : "Account deny rule present, certificate missing from default keychain"
        case (true, .custom): "Installed with custom account trust settings"
        case (false, .custom): "Custom trust present, certificate missing from default keychain"
        }
    }

    static func read(_ identity: CaptureCertificate) throws -> Self {
        guard let certificate = SecCertificateCreateWithData(nil, identity.der as CFData) else {
            throw CertificateIssue("Invalid public certificate.")
        }
        return try read(identity, certificate: certificate, keychain: userKeychain())
    }

    private static func read(_ identity: CaptureCertificate, certificate: SecCertificate, keychain: SecKeychain) throws -> Self {
        let installed = try persistentReference(identity, in: keychain) != nil
        return Self(installed: installed, rule: classify(try settings(certificate, .user)),
                    administratorSettings: try settings(certificate, .admin) != nil)
    }

    private static func userKeychain() throws -> SecKeychain {
        var keychain: SecKeychain?
        try check(SecKeychainCopyDomainDefault(.user, &keychain))
        guard let keychain else { throw CertificateIssue("Cannot open your default keychain.") }
        return keychain
    }

    private static func persistentReference(_ identity: CaptureCertificate, in keychain: SecKeychain) throws -> Data? {
        let query: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecMatchSearchList: [keychain],
                                      kSecMatchLimit: kSecMatchLimitAll, kSecReturnData: true, kSecReturnPersistentRef: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let certificates = result as? [[String: Any]] else { throw CertificateIssue("Cannot read your default keychain.") }
        guard let item = certificates.first(where: { $0[kSecValueData as String] as? Data == identity.der }) else { return nil }
        guard let ref = item[kSecValuePersistentRef as String] as? Data else { throw CertificateIssue("Cannot identify the keychain item.") }
        return ref
    }

    private static func settings(_ cert: SecCertificate, _ domain: SecTrustSettingsDomain) throws -> [[String: Any]]? {
        var settings: CFArray?
        let status = SecTrustSettingsCopyTrustSettings(cert, domain, &settings)
        if status == errSecItemNotFound || status == errSecNoTrustSettings { return nil }
        try check(status)
        guard let entries = settings as? [[String: Any]] else { throw CertificateIssue("Cannot read trust settings.") }
        return entries
    }

    static func classify(_ settings: [[String: Any]]?) -> Rule {
        guard let settings else { return .absent }
        if settings.contains(where: {
            ($0[kSecTrustSettingsResult as String] as? NSNumber)?.uint32Value == SecTrustSettingsResult.deny.rawValue
        }) { return .containsDeny }
        // security add-trusted-cert serializes the default trustRoot result by omission.
        // macOS also returns the SSL server policy name alongside its policy object.
        let nameKey = "kSecTrustSettingsPolicyName"
        guard settings.count == 1, let entry = settings.first,
              Set(entry.keys).isSubset(of: [kSecTrustSettingsPolicy as String, kSecTrustSettingsResult as String, nameKey]),
              entry[nameKey] == nil || entry[nameKey] as? String == "sslServer",
              entry[kSecTrustSettingsResult as String] == nil ||
                (entry[kSecTrustSettingsResult as String] as? NSNumber)?.uint32Value == SecTrustSettingsResult.trustRoot.rawValue,
              let policy = entry[kSecTrustSettingsPolicy as String], CFGetTypeID(policy as CFTypeRef) == SecPolicyGetTypeID()
        else { return .custom }
        guard let properties = SecPolicyCopyProperties(policy as! SecPolicy) as NSDictionary? else { return .custom }
        return properties[kSecPolicyOid] as? String == kSecPolicyAppleSSL as String ? .ssl : .custom
    }

    private static func check(_ status: OSStatus) throws {
        if status == errSecUserCanceled || status == errAuthorizationCanceled {
            throw CertificateIssue("Authorization canceled.")
        }
        guard status == errSecSuccess else {
            throw CertificateIssue((SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)")
        }
    }

    enum Action { case install, remove }

    enum Step: Equatable { case trustSSL, installPublicItem, removeTrust, removePublicItem }

    var hasCustomRule: Bool { rule == .custom || rule == .containsDeny }
    var protectsDenyRule: Bool { rule == .containsDeny && administratorSettings }

    func canRemove(recorded: Bool) -> Bool {
        !protectsDenyRule && (installed || rule != .absent || recorded)
    }

    func steps(for action: Action) throws -> [Step] {
        var steps: [Step] = []
        switch action {
        case .install:
            guard !hasCustomRule else { throw CertificateIssue("Review the custom trust settings in Keychain Access.") }
            if !installed { steps.append(.installPublicItem) }
            if rule == .absent { steps.append(.trustSSL) }
        case .remove:
            guard !protectsDenyRule else {
                throw CertificateIssue("Removing this account rule could enable administrator trust. Review both rules in Keychain Access.")
            }
            if rule != .absent { steps.append(.removeTrust) }
            if installed { steps.append(.removePublicItem) }
        }
        return steps
    }

    struct Operations {
        var read: () throws -> CertificateTrust
        var add: () throws -> Data?
        var trust: () throws -> Void
        var untrust: () throws -> Void
        var reference: () throws -> Data?
        var delete: (Data) throws -> Void
    }

    static func operations(for identity: CaptureCertificate) throws -> Operations {
        guard let certificate = SecCertificateCreateWithData(nil, identity.der as CFData) else {
            throw CertificateIssue("Invalid public certificate.")
        }
        let keychain = try userKeychain()
        let reference = { try persistentReference(identity, in: keychain) }
        return Operations(read: { try read(identity, certificate: certificate, keychain: keychain) }, add: {
            let item: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecValueRef: certificate,
                                         kSecUseKeychain: keychain]
            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem { return nil }
            try check(status)
            guard let ref = try reference() else { throw CertificateIssue("Cannot identify the newly added certificate.") }
            return ref
        }, trust: {
            let rule: [String: Any] = [kSecTrustSettingsPolicy: SecPolicyCreateSSL(true, nil),
                                       kSecTrustSettingsResult: SecTrustSettingsResult.trustRoot.rawValue]
            try check(SecTrustSettingsSetTrustSettings(certificate, .user, [rule] as CFArray))
        }, untrust: {
            let status = SecTrustSettingsRemoveTrustSettings(certificate, .user)
            if status != errSecItemNotFound { try check(status) }
        }, reference: reference, delete: removeItem)
    }

    private static func removeItem(_ ref: Data) throws {
        let status = SecItemDelete([kSecValuePersistentRef: ref] as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}

// Persist only public DER outside the engine directory, before the first keychain
// write. A crash, lost signer or re-created Capture directory cannot hide the old root.
struct TrustRegistration {
    let directory: URL
    private var receipt: URL { directory.appending(path: "AccountCaptureCA.der") }

    func recordedIdentity() throws -> CaptureCertificate? {
        let invalid = CertificateIssue("The saved public CA record cannot be read. Follow the damaged CA record instructions in Installation Help before removing it.")
        let fd = open(receipt.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw invalid
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let limit = 64 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              (1...limit).contains(Int(info.st_size)), let der = try? file.read(upToCount: limit + 1), der.count <= limit,
              let cert = SecCertificateCreateWithData(nil, der as CFData), SecCertificateCopyData(cert) as Data == der else {
            throw invalid
        }
        return CaptureCertificate(der: der, publicURL: directory.appending(path: "Capture/\(CaptureRuntime.certificate)"))
    }

    struct Selection {
        let identity: CaptureCertificate
        var canInstall = true
        var recorded = false
        var message: String?
    }

    func selection(prepare: () throws -> CaptureCertificate) throws -> Selection {
        let saved = try recordedIdentity()
        let capture = directory.appending(path: "Capture")
        if let saved, !FileManager.default.fileExists(atPath: capture.appending(path: "mitmproxy-ca.pem").path) {
            return Selection(identity: saved, canInstall: false, recorded: true,
                             message: "The signing file is missing. You can still remove the saved CA.")
        }
        do {
            let current = try prepare()
            if let saved, saved.der != current.der {
                return Selection(identity: saved, canInstall: false, recorded: true,
                                 message: "The engine CA changed. Remove the previous CA before trusting its replacement.")
            }
            return Selection(identity: current, recorded: saved != nil)
        } catch {
            guard let prior = saved ?? (try? CaptureCertificate.exportedIdentity(in: capture)) else { throw error }
            return Selection(identity: prior, canInstall: false, recorded: saved != nil, message: error.localizedDescription)
        }
    }

    func change(_ action: CertificateTrust.Action, identity: CaptureCertificate,
                operations: CertificateTrust.Operations, didWithdrawTrust: () -> Void = {},
                validateSigner: () throws -> Void) throws {
        // Directory locks are shared across Mitten processes and disappear on exit.
        // The engine uses a different lock, on the Capture subdirectory.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw CertificateIssue("Another Mitten window is changing certificate trust. Refresh when it finishes.")
        }
        let saved = try recordedIdentity()
        guard saved == nil || saved?.der == identity.der else {
            throw CertificateIssue("The saved CA changed. Refresh and review its fingerprint.")
        }
        if action == .install { try validateSigner() }
        let trust = try operations.read()
        let steps = try trust.steps(for: action)
        if action == .remove, trust.rule == .absent { didWithdrawTrust() }
        if action == .install && saved == nil {
            try identity.der.write(to: receipt, options: .atomic)
        }
        var added: Data?
        do {
            for step in steps {
                switch step {
                case .installPublicItem: added = try operations.add()
                case .trustSSL: try operations.trust()
                case .removeTrust:
                    try operations.untrust()
                    didWithdrawTrust()
                case .removePublicItem:
                    if let ref = try operations.reference() { try operations.delete(ref) }
                }
            }
        } catch {
            let original = error
            if let added {
                do { try operations.delete(added) } catch {
                    throw CertificateIssue("\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)")
                }
            }
            if action == .install, let observed = try? operations.read(), !observed.installed, observed.rule == .absent {
                try? FileManager.default.removeItem(at: receipt)
            }
            throw original
        }
        guard try operations.read().steps(for: action).isEmpty else {
            throw CertificateIssue("Your keychain did not reach the requested state. Refresh to review it.")
        }
        if action == .remove && saved != nil { try FileManager.default.removeItem(at: receipt) }
    }
}
