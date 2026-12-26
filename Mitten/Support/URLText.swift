import Foundation

extension StringProtocol {
    /// Whether any scalar is whitespace or a newline, which no URL or path Mitten accepts may contain.
    var containsWhitespace: Bool {
        unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
    }
}

extension URLComponents {
    /// Checks the original authority of an absolute URL, excluding user information and IPv6 colons.
    /// Foundation can return a nil port for an explicit empty or overflowing port.
    func hasExplicitPort(in rawURL: String) -> Bool {
        guard let scheme else { return false }
        let authority = rawURL.utf8.dropFirst(scheme.utf8.count + 3).prefix { !"/?#".utf8.contains($0) }
        let host = authority.lastIndex(of: UInt8(ascii: "@")).map { authority[authority.index(after: $0)...] } ?? authority
        let afterHost = host.first == UInt8(ascii: "[")
            ? host.drop(while: { $0 != UInt8(ascii: "]") })
            : host
        return afterHost.contains(UInt8(ascii: ":"))
    }
}

extension RequestImport {
    /// The most requests and folders, or paths and operations, one import may list.
    static let entryLimit = 2_000
}
