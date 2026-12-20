import AppKit
import Darwin
import Security

/// App identity everywhere: what names an app in rules,
/// scopes, saved captures and HTTPS grants, from the verified executable path the extension reports.
///
/// The outermost app bundle containing the path gives `bundle:<CFBundleIdentifier>` (Chrome's helpers
/// are Google Chrome); an executable outside any bundle gives `path:<canonical path>`. The system
/// classification and domain keys share test vectors with the extension and the engine
/// (Tests/Vectors).
enum AppIdentity {
    struct Resolved: Equatable, Sendable {
        let identity: String
        let name: String
        /// The app bundle for the icon, or nil for a bare executable.
        let bundleURL: URL?
        let path: String
        let system: Bool
    }

    /// What identifies the Info.plist a cached identity was read from.
    private struct Stamp: Equatable {
        enum State { case noBundle, missing, present }
        var state: State
        var device: dev_t = 0
        var inode: ino_t = 0
        var seconds = 0
        var nanoseconds = 0
    }

    private struct Entry {
        /// The outermost bundle's Info.plist, worked out once: every event from the path checks it.
        let infoPath: String?
        let stamp: Stamp
        let resolved: Resolved
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Entry] = [:]

    /// The identity of a verified executable path. Cached, and re-read when the outermost bundle's
    /// Info.plist changes (device, inode, modification time, or appearing), so a different bundle put at
    /// the same path is labelled as itself.
    static func resolve(path: String) -> Resolved {
        let cached = lock.withLock { cache[path] }
        let infoPath: String?
        if let cached { infoPath = cached.infoPath } else { infoPath = outermostBundle(path).map { $0 + "/Contents/Info.plist" } }
        let stamp = infoPath.map(infoStamp) ?? Stamp(state: .noBundle)
        if let cached, cached.stamp == stamp { return cached.resolved }
        let resolved = compute(path: path, bundleIdentifier: { bundleInfo($0)?.id }, displayName: { bundleInfo($0)?.name })
        lock.withLock {
            if cache.count > 2048 { cache.removeAll() }
            cache[path] = Entry(infoPath: infoPath, stamp: stamp, resolved: resolved)
        }
        return resolved
    }

    private static func infoStamp(_ infoPath: String) -> Stamp {
        var info = stat()
        guard stat(infoPath, &info) == 0 else { return Stamp(state: .missing) }
        return Stamp(state: .present, device: info.st_dev, inode: info.st_ino,
                     seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    static func compute(path: String, bundleIdentifier: (String) -> String?, displayName: (String) -> String?) -> Resolved {
        let system = isSystem(path)
        if let root = outermostBundle(path), let id = bundleIdentifier(root), !id.isEmpty {
            let fallback = URL(fileURLWithPath: root).deletingPathExtension().lastPathComponent
            return Resolved(identity: "bundle:" + id, name: displayName(root) ?? fallback,
                            bundleURL: URL(fileURLWithPath: root, isDirectory: true), path: path, system: system)
        }
        return Resolved(identity: "path:" + path, name: URL(fileURLWithPath: path).lastPathComponent,
                        bundleURL: nil, path: path, system: system)
    }

    /// The outermost `.app` directory on the path, or nil.
    static func outermostBundle(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var prefix = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: true).dropLast() {
            prefix += "/" + component
            if component.hasSuffix(".app") { return prefix }
        }
        return nil
    }

    private static func bundleInfo(_ root: String) -> (id: String, name: String?)? {
        guard let info = NSDictionary(contentsOfFile: root + "/Contents/Info.plist"),
              let id = info["CFBundleIdentifier"] as? String else { return nil }
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
        return (id, name.flatMap { $0.isEmpty ? nil : $0 })
    }

    // MARK: System processes

    static let systemPrefixes = ["/System/Library/", "/System/Cryptexes/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"]

    /// A daemon, agent or service of macOS. Command-line tools in /usr/bin and /bin and app bundles under
    /// /Applications and /System/Applications are not. A cryptex is classified by the path inside it.
    static func isSystem(_ path: String) -> Bool {
        var path = path
        if path.hasPrefix("/System/Cryptexes/") {
            let inner = path.dropFirst("/System/Cryptexes/".count)
            guard let slash = inner.firstIndex(of: "/") else { return true }
            path = String(inner[slash...])
        }
        if path.hasPrefix("/Applications/") || path.hasPrefix("/System/Applications/") { return false }
        return systemPrefixes.contains { path.hasPrefix($0) }
    }

    // MARK: Grants

    /// The signing binding to save with a grant, read from the code on disk after validating it: its
    /// team ID, or `unsigned` for unsigned and ad hoc code. Nil when the code fails validation.
    static func binding(of url: URL, allowApplePlatform: Bool = false) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        let validity = SecStaticCodeCheckValidity(code, [], nil)
        if validity == errSecCSUnsigned { return "unsigned" }
        guard validity == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as NSDictionary? else { return nil }
        if let team = info[kSecCodeInfoTeamIdentifier] as? String, !team.isEmpty { return team }
        if allowApplePlatform {
            var requirement: SecRequirement?
            if SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
               let requirement, SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess { return "apple" }
        }
        let flags = (info[kSecCodeInfoFlags] as? NSNumber)?.uint32Value ?? 0
        // kSecCodeSignatureAdhoc from Security/CSCommon.h.
        return flags & 0x0002 != 0 ? "unsigned" : nil
    }

    static func signedDevelopmentCode(at root: String, app: String) -> (team: String, code: PolicyGrant.DevelopmentCode)? {
        let url = URL(fileURLWithPath: root, isDirectory: true)
        var code: SecStaticCode?
        var values: CFDictionary?
        guard canonical(root) == root,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &values) == errSecSuccess,
              let info = values as? [String: Any],
              let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              plist["MittenDevelopmentClient"] as? Bool == true,
              let bundleID = plist["CFBundleIdentifier"] as? String, app == "bundle:" + bundleID,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20,
              let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
              let path = canonical(executable.path), path.hasPrefix(root + "/"), !isSystem(path) else { return nil }
        return (team, PolicyGrant.DevelopmentCode(path: path, cdHash: hash.hex()))
    }

    /// Canonical paths of the app bundles that carry a bundle identifier, as Launch Services knows them.
    static func roots(for bundleID: String) -> [String] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
            .compactMap { canonical($0.path) }
            .filter { $0.hasSuffix(".app") }
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Domain keys

    /// The one normalised key that names a domain everywhere: a lowercased IDNA (A-label) hostname without a
    /// trailing dot, dotted-decimal IPv4, or compressed IPv6 in brackets. Ports are not part of it. Shares
    /// Tests/Vectors/domain-keys.json with the engine's domain_key.
    static func domainKey(_ host: String) -> String? {
        guard !host.isEmpty, !host.contains("\0") else { return nil }
        var text = host
        if text.hasPrefix("[") || text.hasSuffix("]") {
            guard text.hasPrefix("["), text.hasSuffix("]"), text.count >= 2 else { return nil }
            text = String(text.dropFirst().dropLast())
        }
        let bare = text.contains(":") ? String(text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") : text
        var v4 = in_addr()
        if !bare.contains(":"), inet_pton(AF_INET, bare, &v4) == 1 {
            return withUnsafeBytes(of: v4) { $0.map(String.init).joined(separator: ".") }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            return "[" + compressed(withUnsafeBytes(of: v6) { Array($0) }) + "]"
        }
        if host.hasPrefix("[") { return nil }
        var name = text
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
        if !name.allSatisfy(\.isASCII) {
            guard let encoded = NSURL(string: "https://" + name + "/")?.host, encoded.allSatisfy(\.isASCII) else { return nil }
            name = encoded
        }
        name = name.lowercased()
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count)
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }) else { return nil }
        return name
    }

    /// RFC 4291 text with the longest run of two or more zero groups shortened, the first on a tie, and
    /// hexadecimal groups without leading zeros (Python's IPv6Address.compressed).
    static func compressed(_ bytes: [UInt8]) -> String {
        let groups = (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
        var best = (start: -1, length: 0)
        var index = 0
        while index < 8 {
            guard groups[index] == 0 else { index += 1; continue }
            var end = index
            while end < 8 && groups[end] == 0 { end += 1 }
            if end - index > best.length && end - index >= 2 { best = (index, end - index) }
            index = end
        }
        let text = groups.map { String($0, radix: 16) }
        guard best.start >= 0 else { return text.joined(separator: ":") }
        let head = text[..<best.start].joined(separator: ":")
        let tail = text[(best.start + best.length)...].joined(separator: ":")
        return head + "::" + tail
    }
}
