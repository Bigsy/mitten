import Darwin
import Foundation

struct MapRemoteOrigin: Codable, Equatable, Sendable {
    let scheme: SavedRule.Scheme
    let host: String
    let port: UInt16

    var url: String {
        "\(scheme.rawValue)://\(host)" + (port == scheme.defaultPort ? "" : ":\(port)")
    }

    init?(_ text: String) {
        guard text.utf8.count <= 270, text.utf8.allSatisfy({ $0 < 128 }),
              let parsed = text.wholeMatch(of: #/(https?)://(\[[^\]/?#]+\]|[^:\[\]/?#]+)(?::([0-9]+))?/?/#),
              let scheme = SavedRule.Scheme(rawValue: String(parsed.1)),
              !parsed.2.contains("%"), let host = AppIdentity.domainKey(String(parsed.2)),
              !host.contains("_"), !host.split(separator: ".").contains(where: { $0.hasPrefix("-") || $0.hasSuffix("-") })
        else { return nil }
        let port = parsed.3.flatMap { UInt16($0) } ?? (parsed.3 == nil ? scheme.defaultPort : 0)
        guard port > 0 else { return nil }
        var address = in_addr()
        if inet_aton(host, &address) == 1, inet_pton(AF_INET, host, &address) != 1 { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        let text = try value.decode(String.self)
        guard let origin = Self(text), origin.url == text else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid Map Remote origin.")
        }
        self = origin
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(url)
    }

    static func source(for match: SavedRule.Match, port: UInt16? = nil) -> Self? {
        guard case .exact(let method, let url) = match,
              ReplayDraft.token(method), method.utf8.count <= MessageLimits.method, method.uppercased() != "CONNECT",
              url.utf8.count <= MessageLimits.url,
              !url.utf8.contains(where: { $0 <= 32 || $0 == 127 || $0 == 35 }),
              let scheme = url.range(of: "://"),
              let path = url[scheme.upperBound...].firstIndex(of: "/"),
              let source = Self(String(url[..<path])), port == nil || source.port == port
        else { return nil }
        return source
    }

    static func validate(match: SavedRule.Match, port: UInt16?, destination: Self) throws {
        switch match {
        case .exact:
            guard let source = source(for: match, port: port) else {
                throw ReplayProblem(message: "Map Remote needs an exact HTTP or HTTPS request matching its scope, with a method other than CONNECT.")
            }
            guard source != destination else {
                throw ReplayProblem(message: "Choose a destination origin different from the source origin.")
            }
        case .pattern(let method, let scheme, let host, let sourcePort, let path):
            if let method {
                guard ReplayDraft.token(method), method.utf8.count <= MessageLimits.method else {
                    throw ReplayProblem(message: "Enter a valid HTTP method or leave it blank for any method.")
                }
                guard method.uppercased() != "CONNECT" else {
                    throw ReplayProblem(message: "Choose a method other than CONNECT for Map Remote.")
                }
            }
            guard SavedRule.Match.canonicalRuleHost(host) == host else {
                throw ReplayProblem(message: "Enter a host or a wildcard such as *.example.test.")
            }
            guard sourcePort.map({ (1...65535).contains($0) }) ?? true else {
                throw ReplayProblem(message: "Enter a port from 1 to 65535 or leave it blank for the scheme’s default port.")
            }
            if let port, sourcePort != Int(port) {
                throw ReplayProblem(message: "Enter the approved localhost port explicitly for this pattern.")
            }
            guard SavedRule.Match.validPatternPath(path), path.utf8.count <= MessageLimits.url else {
                throw ReplayProblem(message: "Enter a valid path with an optional final *.")
            }
            // A path or method restriction must not allow forwarding back to any origin covered by the pattern.
            let overlaps = (scheme == nil || scheme == destination.scheme)
                && (sourcePort ?? Int(destination.scheme.defaultPort)) == Int(destination.port)
                && SavedRule.Match.matchesHost(host, key: destination.host)
            guard !overlaps else {
                throw ReplayProblem(message: "Choose a destination origin outside the source host, scheme and port pattern.")
            }
        }
    }
}

struct MapRemotePath: Codable, Equatable, Sendable {
    static let byteLimit = 4096

    let escaped: String

    init?(_ text: String) {
        // RFC 3986 pchar and slash separators, with a single leading slash.
        guard text.utf8.count <= Self.byteLimit, text.utf8.allSatisfy({ $0 < 128 }),
              text.wholeMatch(of: #/\/(?!\/)(?:[A-Za-z0-9._~!$&'()*+,;=:@/-]|%[0-9A-Fa-f]{2})*/#) != nil
        else { return nil }
        escaped = text
    }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let path = try Self(value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid Map Remote destination path.")
        }
        self = path
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(escaped)
    }
}
