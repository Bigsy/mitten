import Foundation

/// Parsed once per edit and shared by row filtering and selection reconciliation.
struct TrafficQuery: Sendable {
    private enum Term: Hashable, Sendable {
        case text(String), app(String), host(String, port: Int?), method(String)
        case status(ClosedRange<Int>)
        case port(Int)
        case invalid
    }

    private enum ContentTerm: Hashable, Sendable {
        case header(String), body(String)

        var value: String {
            switch self {
            case .header(let value), .body(let value): value
            }
        }

        func matches(_ message: MessageSnapshot, cancelled: () -> Bool) -> Bool {
            guard !cancelled() else { return false }
            switch self {
            case .header(let value):
                for header in message.headers ?? [] {
                    guard !cancelled() else { return false }
                    if Self.contains(value, in: header.name) || Self.contains(value, in: header.value) { return true }
                }
                return false
            case .body(let value):
                guard let preview = message.retainedPreview, preview.kind == .text, let text = preview.text else { return false }
                return Self.contains(value, in: text)
            }
        }

        private static func contains(_ value: String, in text: String) -> Bool {
            // The native Foundation search avoids constructing a Swift String range in a large field.
            (text as NSString).range(of: value, options: .caseInsensitive).location != NSNotFound
        }
    }

    private struct Token {
        var text = ""
        var fieldSeparator: Int?
        var source: Substring = ""
    }

    private let terms: [Term]
    private let content: [ContentTerm]
    let fullBodyTerms: [String]
    private let headerTerms: Int
    let protocolFilter: TrafficProtocolFilter?
    let contentFilter: TrafficContentFilter?
    let hidesSystemTraffic: Bool
    private let remainingQuery: String
    private var quickTermCount: Int { (protocolFilter == nil ? 0 : 1) + (contentFilter == nil ? 0 : 1) }
    var searchesFullBodies: Bool { !fullBodyTerms.isEmpty }
    var searchesBodies: Bool { searchesFullBodies || content.count > headerTerms || contentFilter != nil }
    var hasContent: Bool { searchesFullBodies || !content.isEmpty || quickTermCount > 0 }
    var isEmpty: Bool { terms.isEmpty && !hasContent && !hidesSystemTraffic }

    init(_ query: String) {
        var content: [ContentTerm] = []
        var fullBodyTerms: [String] = []
        var seenFullBody = Set<String>()
        var transport: TrafficProtocolFilter?
        var kind: TrafficContentFilter?
        var hideSystem = false
        var remainder = ""
        var cursor = query.startIndex
        func removeClause(_ source: Substring) {
            remainder += query[cursor..<source.startIndex]
            cursor = source.endIndex
            if cursor < query.endIndex {
                cursor = query.index(after: cursor)
            } else if remainder.last?.isWhitespace == true {
                remainder.removeLast()
            }
        }
        let metadata: [Term] = Self.tokenize(query).compactMap { token in
            guard let offset = token.fieldSeparator else { return .text(token.text) }
            let colon = token.text.index(token.text.startIndex, offsetBy: offset)
            let field = token.text[..<colon]
            let value = String(token.text[token.text.index(after: colon)...])
            // An empty known field is ignored while typing. Unknown prefixes remain text.
            guard ["app", "host", "port", "method", "status", "header", "body", "fullbody", "protocol", "type", "system"].contains(field)
            else { return .text(token.text) }
            guard !value.isEmpty else { return nil }
            switch field {
            case "app": return .app(value)
            case "host":
                // A bracketed IPv6 literal can carry a port. Never split a bare IPv6 address.
                if let parts = value.wholeMatch(of: #/(\[[^\]]+\]|[^:]+):([0-9]+)/#) {
                    guard let port = Int(parts.2), (1...65535).contains(port) else { return .invalid }
                    return .host(String(parts.1), port: port)
                }
                return .host(value, port: nil)
            case "port":
                guard value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let port = Int(value), (1...65535).contains(port) else { return .invalid }
                return .port(port)
            case "method": return .method(value)
            case "system":
                guard value == "hide" else { return .text(token.text) }
                hideSystem = true
                removeClause(token.source)
                return nil
            // Each group is single-select. Quoted literals and unknown values stay searchable.
            case "protocol":
                guard let choice = TrafficProtocolFilter.allCases.first(where: { $0.rawValue.lowercased() == value })
                else { return .text(token.text) }
                transport = choice
                removeClause(token.source)
                return nil
            case "type":
                guard let choice = TrafficContentFilter.allCases.first(where: { $0.rawValue.lowercased() == value })
                else { return .text(token.text) }
                kind = choice
                removeClause(token.source)
                return nil
            case "header":
                content.append(.header(value))
                return nil
            case "body":
                content.append(.body(value))
                return nil
            case "fullbody":
                if seenFullBody.insert(value).inserted { fullBodyTerms.append(value) }
                return nil
            default:
                let bytes = Array(value.utf8)
                guard bytes.count == 3, (49...57).contains(bytes[0]) else { return .invalid }
                if bytes[1] == 120 && bytes[2] == 120 {
                    let start = Int(bytes[0] - 48) * 100
                    return .status(start...(start + 99))
                }
                guard bytes.allSatisfy({ (48...57).contains($0) }), let code = Int(value) else {
                    return .invalid
                }
                return .status(code...code)
            }
        }
        protocolFilter = transport
        self.fullBodyTerms = fullBodyTerms
        contentFilter = kind
        hidesSystemTraffic = hideSystem
        remainingQuery = cursor == query.startIndex ? query : remainder + query[cursor...]
        var seenContent = Set<ContentTerm>()
        self.content = content.filter { seenContent.insert($0).inserted }
        var seenMetadata = Set<Term>()
        terms = content.isEmpty ? metadata : metadata.filter { seenMetadata.insert($0).inserted }
        headerTerms = self.content.count(where: {
            if case .header = $0 { return true }
            return false
        })
    }

    /// Suggest a watch only for a single destination. A header or body can mention an
    /// unrelated localhost URL, so inspect the parsed clauses instead of scanning the filter.
    var localhostPort: UInt16? {
        var ports = Set<Int>()
        var hosts = Set<String>()
        for term in terms {
            switch term {
            case .host(let name, let port):
                // Host searches allow fragments, but a fragment alone cannot identify localhost.
                guard ["localhost", "127.0.0.1", "[::1]"].contains(name) else { return nil }
                hosts.insert(name)
                if let port { ports.insert(port) }
            case .port(let port):
                ports.insert(port)
            case .text(let text):
                let address = #/^(?:(?:https?|wss?):\/\/)?(localhost|127\.0\.0\.1|\[::1\]):([1-9][0-9]{0,4})(?:[\/?#]|$)/#
                if let match = text.firstMatch(of: address), let port = Int(match.2) {
                    hosts.insert(String(match.1))
                    ports.insert(port)
                }
            case .invalid: return nil
            default: continue
            }
        }
        guard hosts.count <= 1, ports.count == 1, let port = ports.first else { return nil }
        // All Apps also captures these ports on other hosts.
        if hosts.isEmpty && [80, 443, 8080, 8443].contains(port) { return nil }
        return UInt16(exactly: port)
    }

    static func removingFullBodyTerms(from query: String) -> String {
        tokenize(query).filter { token in
            token.fieldSeparator != "fullbody".count || !token.text.hasPrefix("fullbody:")
        }.map(\.source).joined(separator: " ")
    }

    func replacingQuickFilters(transport: TrafficProtocolFilter?, type: TrafficContentFilter?,
                              hideSystem: Bool? = nil) -> String {
        // Prefix the clauses so even an unfinished quoted search stays intact.
        [transport.map { "protocol:" + $0.rawValue.lowercased() }, type.map { "type:" + $0.rawValue.lowercased() },
         (hideSystem ?? hidesSystemTraffic) ? "system:hide" : nil,
         remainingQuery.isEmpty ? nil : remainingQuery].compactMap { $0 }.joined(separator: " ")
    }

    func includesSource(of flow: TrafficFlow, target: TargetLabel?) -> Bool {
        // Replays can inherit the original app's sidebar scope, but Mitten sent the request.
        !hidesSystemTraffic || flow.isLocallySent || flow.replayOf != nil || (flow.origin ?? target)?.system != true
    }

    func canSearchInline(_ flows: some Collection<TrafficFlow>) -> Bool {
        // Bound field traversal as well as text volume. Long edits and large captures search off the UI thread.
        if flows.isEmpty { return true }
        if searchesFullBodies { return false }
        guard flows.count <= 128, terms.count + content.count + quickTermCount <= 8,
              content.allSatisfy({ $0.value.utf8.count <= 256 }) else { return false }
        let bodyTerms = content.count - headerTerms
        let headerScans = headerTerms + quickTermCount
        var remaining = 512 * 1024
        for flow in flows where flow.tunnel == nil {
            remaining -= (flow.url?.utf8.count ?? 0) * quickTermCount
            if remaining < 0 { return false }
            if !terms.isEmpty {
                remaining -= ((flow.url?.utf8.count ?? 0) + (flow.error?.utf8.count ?? 0)
                              + (flow.statusReason?.utf8.count ?? 0)) * terms.count
                if remaining < 0 { return false }
            }
            for message in [flow.request, flow.response] {
                if contentFilter != nil {
                    // Content-Type can survive outside the header list in a captured or imported preview.
                    for preview in [message.body, message.streamPreview] {
                        remaining -= preview?.mime?.utf8.count ?? 0
                        remaining -= preview?.contentType?.utf8.count ?? 0
                    }
                    remaining -= message.stored?.contentType?.utf8.count ?? 0
                    if remaining < 0 { return false }
                }
                if headerScans > 0, let headers = message.headers {
                    for header in headers {
                        remaining -= (16 + header.name.utf8.count + header.value.utf8.count) * headerScans
                        if remaining < 0 { return false }
                    }
                }
                if bodyTerms > 0, let preview = message.retainedPreview, preview.kind == .text {
                    remaining -= preview.size * bodyTerms
                    if remaining < 0 { return false }
                }
            }
        }
        return true
    }

    func matches(_ flow: TrafficFlow, target: TargetLabel?, cancelled: () -> Bool = { false },
                 matchFullBody: ([String]) -> Bool = { _ in false }) -> Bool {
        guard includesSource(of: flow, target: target) else { return false }
        if let protocolFilter, !protocolFilter.matches(flow) { return false }
        if let contentFilter, !contentFilter.matches(flow) { return false }
        var searchableText: String?
        let metadataMatches = terms.allSatisfy { term in
            guard !cancelled() else { return false }
            switch term {
            case .app(let value):
                return flow.appNames(target: target)
                    .contains { $0.range(of: value, options: .caseInsensitive) != nil }
            case .host(let value, let port):
                guard let url = flow.url, let components = URLComponents(string: url) else { return false }
                if let port, port != Self.destinationPort(flow, url: url, components: components) { return false }
                // Accept both the wire spelling (punycode) and the readable Unicode hostname.
                return [components.encodedHost, components.host].compactMap { $0 }
                    .contains { $0.range(of: value, options: .caseInsensitive) != nil }
            case .port(let value):
                if let port = flow.tunnel?.port { return port == value }
                guard let url = flow.url, let components = URLComponents(string: url) else { return false }
                return Self.destinationPort(flow, url: url, components: components) == value
            case .method(let value):
                return flow.method?.lowercased() == value
            case .status(let range):
                return flow.status.map { range.contains($0) } ?? false
            case .invalid:
                return false
            case .text(let value):
                if searchableText == nil {
                    searchableText = (flow.appNames(target: target) + [flow.url, flow.method,
                                      flow.detailStatus, flow.error, flow.replayOf != nil ? "replay" : nil,
                                      flow.isPending ? "pending" : nil,
                                      flow.isFailed ? "failed" : nil]
                        .compactMap { $0 }).joined(separator: "\n").lowercased()
                }
                return searchableText?.contains(value) == true
            }
        }
        guard metadataMatches, !content.isEmpty || searchesFullBodies else { return metadataMatches }
        // Only open a spool reader for a candidate that passed every in-memory clause.
        guard flow.tunnel == nil, content.allSatisfy({
            $0.matches(flow.request, cancelled: cancelled) || $0.matches(flow.response, cancelled: cancelled)
        }) else { return false }
        return !searchesFullBodies || matchFullBody(fullBodyTerms)
    }

    private static func destinationPort(_ flow: TrafficFlow, url: String, components: URLComponents) -> Int? {
        if let port = flow.tunnel?.port { return port }
        guard let scheme = components.scheme?.lowercased(), components.host?.isEmpty == false else { return nil }
        if flow.urlTruncated {
            // A cut authority can still grow another port digit or gain a port entirely.
            let rest = url.utf8.dropFirst(scheme.utf8.count + 3)
            guard rest.contains(where: { "/?#".utf8.contains($0) }) else { return nil }
        }
        if let port = components.port { return port }
        guard !components.hasExplicitPort(in: url) else { return nil }
        switch scheme {
        case "http", "ws": return 80
        case "https", "wss": return 443
        default: return nil
        }
    }

    private static func tokenize(_ query: String) -> [Token] {
        var tokens: [Token] = []
        var token = Token()
        var quoted = false
        var start = query.startIndex
        func finish(at end: String.Index) {
            if !token.text.isEmpty {
                token.source = query[start..<end]
                token.text = token.text.lowercased()
                tokens.append(token)
            }
            token = Token()
        }
        for index in query.indices {
            let character = query[index]
            if character == "\"" {
                quoted.toggle()
            } else if character.isWhitespace && !quoted {
                finish(at: index)
                start = query.index(after: index)
            } else {
                if character == ":" && !quoted && token.fieldSeparator == nil {
                    token.fieldSeparator = token.text.count
                }
                token.text.append(character)
            }
        }
        // An open quote consumes the remainder, so app:"Parcel Hel works while typing.
        finish(at: query.endIndex)
        return tokens
    }
}
