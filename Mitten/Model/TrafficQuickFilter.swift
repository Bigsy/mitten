import Foundation

enum TrafficProtocolFilter: String, CaseIterable, Sendable {
    case http = "HTTP"
    case https = "HTTPS"
    case webSocket = "WebSocket"

    func matches(_ flow: TrafficFlow) -> Bool {
        guard flow.tunnel == nil else { return false }
        let scheme = TrafficQuickFilter.scheme(of: flow.url)
        let webSocket = flow.webSocket != nil || scheme == "ws" || scheme == "wss" || TrafficQuickFilter.hasWebSocketHandshake(flow)
        switch self {
        case .webSocket: return webSocket
        case .http: return !webSocket && scheme == "http"
        case .https: return !webSocket && scheme == "https"
        }
    }
}

enum TrafficContentFilter: String, CaseIterable, Sendable {
    case json = "JSON"
    case form = "Form"
    case xml = "XML"
    case js = "JS"
    case css = "CSS"
    case graphQL = "GraphQL"
    case document = "Document"
    case media = "Media"
    case other = "Other"

    func matches(_ flow: TrafficFlow) -> Bool {
        guard flow.tunnel == nil else { return false }
        if (self == .graphQL || self == .other), !flow.urlTruncated, TrafficQuickFilter.isGraphQLEndpoint(flow.url) {
            return self == .graphQL
        }
        if self == .other {
            return !Self.recognizes(TrafficQuickFilter.mime(of: flow.request))
                && !Self.recognizes(TrafficQuickFilter.mime(of: flow.response))
        }
        return matches(TrafficQuickFilter.mime(of: flow.request)) || matches(TrafficQuickFilter.mime(of: flow.response))
    }

    private func matches(_ mime: String) -> Bool {
        switch self {
        case .json:
            return mime == "application/json" || mime == "text/json"
                || ((mime.hasPrefix("application/") || mime.hasPrefix("text/")) && mime.hasSuffix("+json"))
        case .form:
            return mime == "application/x-www-form-urlencoded" || mime == "multipart/form-data"
        case .xml:
            return mime == "application/xml" || mime == "text/xml"
                || ((mime.hasPrefix("application/") || mime.hasPrefix("text/")) && mime.hasSuffix("+xml"))
        case .js:
            return ["text/javascript", "application/javascript", "application/x-javascript",
                    "text/ecmascript", "application/ecmascript"].contains(mime)
        case .css: return mime == "text/css"
        case .graphQL:
            return mime == "application/graphql" || mime == "application/graphql+json"
                || mime == "application/graphql-response+json"
        case .document:
            return ["text/html", "application/xhtml+xml", "application/pdf", "text/plain",
                    "application/msword", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"].contains(mime)
        case .media:
            return mime.hasPrefix("image/") || mime.hasPrefix("audio/") || mime.hasPrefix("video/")
        case .other: return false
        }
    }

    private static func recognizes(_ mime: String) -> Bool {
        !mime.isEmpty && allCases.contains { $0.matches(mime) }
    }
}

private enum TrafficQuickFilter {
    static func scheme(of url: String?) -> String? {
        guard let url, let colon = url.prefix(9).firstIndex(of: ":"),
              url[colon...].hasPrefix("://") else { return nil }
        return url[..<colon].lowercased()
    }

    static func hasWebSocketHandshake(_ flow: TrafficFlow) -> Bool {
        for message in [flow.request, flow.response] {
            guard let headers = message.headers else { continue }
            if headers.contains(where: { header in
                if header.name.caseInsensitiveCompare("sec-websocket-key") == .orderedSame
                    || header.name.caseInsensitiveCompare("sec-websocket-accept") == .orderedSame {
                    return true
                }
                return header.name.caseInsensitiveCompare("upgrade") == .orderedSame
                    && header.value.split(separator: ",").contains {
                        $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("websocket") == .orderedSame
                    }
            }) {
                return true
            }
        }
        return false
    }

    static func mime(of message: MessageSnapshot) -> String {
        let declared = BodyRequest.contentType(of: message)
        let value = declared.flatMap { $0.isEmpty ? nil : $0 }
            ?? message.body?.mime ?? message.streamPreview?.mime
        // The media type ends before the first parameter. Skip charset and boundary parsing for every row.
        return value?.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }

    static func isGraphQLEndpoint(_ url: String?) -> Bool {
        guard let url else { return false }
        // Inspect the path only; a query value containing "graphql" is not an endpoint.
        let path = URLComponents(string: url)?.path.lowercased() ?? ""
        return path == "/graphql" || path.hasSuffix("/graphql/") || path.hasSuffix("/graphql")
    }
}
