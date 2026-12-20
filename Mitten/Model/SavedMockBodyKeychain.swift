import CryptoKit
import Darwin
import Foundation
import Security

#if !DEBUG
extension SavedMockBodyStore {
    static func production(validate: @escaping Validate) throws -> SavedMockBodyStore {
        let support = try CaptureRuntime.supportDirectory()
        // CaptureRuntime may have just created the private Mitten directory.
        let parent = open(support.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError.current }
        defer { close(parent) }
        try SavedMockBodyFile.sync(parent)
        return try SavedMockBodyStore(supportDirectory: support, keys: LoginKeychainMockBodyKeys(), validate: validate)
    }
}
#endif

private struct LoginKeychainMockBodyKeys: SavedMockBodyKeyProvider {
    private static let service = "com.hedworth.Mitten.saved-mock-bodies"
    private static let account = "durable-master-key.v1"

    func load() throws -> SymmetricKey? {
        let keychain = try loginKeychain()
        var query = attributes
        query[kSecMatchSearchList] = [keychain]
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        query[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, data.count == 32 else { throw SavedMockBodyStore.Failure.keychainUnavailable }
        return SymmetricKey(data: data)
    }

    func create() throws -> SymmetricKey {
        let keychain = try loginKeychain()
        let key = SymmetricKey(size: .bits256)
        var item = attributes
        item[kSecUseKeychain] = keychain
        item[kSecAttrAccess] = try access()
        item[kSecValueData] = key.withUnsafeBytes { Data($0) }
        try check(SecItemAdd(item as CFDictionary, nil))
        return key
    }

    private var attributes: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: Self.account]
    }

    private func loginKeychain() throws -> SecKeychain {
        // A user can choose a different default item destination. Restrict the query and insert
        // to the login Keychain so that choice does not change which store the app uses.
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Keychains/login.keychain-db").path
        var keychain: SecKeychain?
        try check(SecKeychainOpen(path, &keychain))
        guard let keychain else { throw SavedMockBodyStore.Failure.keychainUnavailable }
        var status: SecKeychainStatus = 0
        try check(SecKeychainGetStatus(keychain, &status))
        guard status & SecKeychainStatus(kSecUnlockStateStatus) != 0 else {
            throw SavedMockBodyStore.Failure.keychainUnavailable
        }
        return keychain
    }

    private func access() throws -> SecAccess {
        // Only the Developer ID app creates the ACL. The trusted application represents the
        // running app's designated requirement, which survives properly signed upgrades.
        let signature = CodeIdentity.requirement(for: CodeIdentity.hostID) + " and "
            + CodeIdentity.developerIDIntermediate + " and " + CodeIdentity.developerIDLeaf
        var requirement: SecRequirement?
        var code: SecCode?
        try check(SecRequirementCreateWithString(signature as CFString, [], &requirement))
        try check(SecCodeCopySelf([], &code))
        guard let code, let requirement else { throw SavedMockBodyStore.Failure.keychainUnavailable }
        try check(SecCodeCheckValidity(code, [], requirement))
        var app: SecTrustedApplication?
        try check(SecTrustedApplicationCreateFromPath(nil, &app))
        guard let app else { throw SavedMockBodyStore.Failure.keychainUnavailable }
        var access: SecAccess?
        try check(SecAccessCreate("Mitten saved mock bodies" as CFString, [app] as CFArray, &access))
        guard let access else { throw SavedMockBodyStore.Failure.keychainUnavailable }
        return access
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw SavedMockBodyStore.Failure.keychainUnavailable }
    }
}
