import Foundation

enum PostmanCollection {
    private typealias Problem = RequestImport.Problem
    private typealias Object = RequestImport.Object
    private static let schemaURLs: Set<String> = [
        "https://schema.getpostman.com/json/collection/v2.1.0/collection.json",
        "https://schema.postman.com/json/collection/v2.1.0/collection.json"
    ]

    static func read(from url: URL) throws -> RequestImport {
        let invalid = Problem("Choose a Postman Collection v2.1 JSON export.")
        let object = try RequestImport.readJSON(from: url, invalid: invalid)
        guard let info = object["info"] as? Object, let name = info["name"] as? String,
              let schema = info["schema"] as? String, let items = object["item"] as? [Any] else { throw invalid }
        guard schemaURLs.contains(schema) else { throw Problem("Export the collection in Postman Collection v2.1 format.") }
        var entries: [RequestImport.Entry] = []
        var visited = 0
        func walk(_ items: [Any], folders: [String], behavior: Behavior) throws {
            for item in items {
                try Task.checkCancellation()
                visited += 1
                guard visited <= RequestImport.entryLimit else { throw Problem("A collection can contain up to 2,000 requests and folders.") }
                let object = item as? Object ?? [:]
                let name = RequestImport.label(object["name"], fallback: object["item"] == nil ? "Unnamed request" : "Unnamed folder")
                let behavior = behavior.applying(object)
                if let children = object["item"] as? [Any], object["request"] == nil {
                    guard folders.count < 24 else { throw Problem("Collection folders can be nested up to 24 levels.") }
                    try walk(children, folders: folders + [name], behavior: behavior)
                } else {
                    let request: Result<ReplayDraft, Problem>
                    do {
                        guard object["item"] == nil else { throw Problem("This collection item has an invalid folder structure.") }
                        request = .success(try draft(object["request"], behavior: behavior))
                    } catch {
                        request = .failure(Problem(error.localizedDescription))
                    }
                    let context = folders.isEmpty ? nil : folders.joined(separator: " / ")
                    entries.append(.init(id: visited, name: name, context: context, request: request))
                }
            }
        }
        try walk(items, folders: [], behavior: Behavior().applying(object))
        guard !entries.isEmpty else { throw Problem("This collection has no requests.") }
        return RequestImport(name: RequestImport.label(name, fallback: "Untitled collection"), entries: entries)
    }

    private struct Behavior {
        var auth: Problem?
        var script: Problem?
        var profile: Problem?

        func applying(_ fields: Object) -> Self {
            var result = self
            if let value = fields["auth"], !(value is NSNull) {
                if let object = value as? Object, let type = object["type"] as? String, !type.isEmpty {
                    result.auth = type == "noauth" ? nil : Problem("Postman authentication helpers are unsupported.")
                } else {
                    result.auth = Problem("Postman authentication is malformed.")
                }
            }
            do {
                if let value = fields["event"] {
                    guard let events = value as? [Object] else { throw Problem("Postman script events are malformed.") }
                    for event in events where try !disabled(event) {
                        guard (event["listen"] as? String)?.isEmpty == false else {
                            throw Problem("A Postman script event is missing its type.")
                        }
                        throw Problem("This request uses a Postman script.")
                    }
                }
            } catch { result.script = Problem(error.localizedDescription) }
            if let value = fields["protocolProfileBehavior"] {
                if let options = value as? Object {
                    if !options.isEmpty && !(options.count == 1 && RequestImport.boolean(options["disableBodyPruning"]) == false) {
                        result.profile = Problem("This request uses unsupported Postman protocol options.")
                    }
                } else {
                    result.profile = Problem("Postman protocol options are malformed.")
                }
            }
            return result
        }
    }

    private static func draft(_ value: Any?, behavior: Behavior) throws -> ReplayDraft {
        let request: Object
        if let url = value as? String { request = ["method": "GET", "url": url] }
        else if let object = value as? Object { request = object }
        else { throw Problem("This collection item does not contain an HTTP request.") }

        let effective = behavior.applying(request)
        if let problem = effective.auth ?? effective.script ?? effective.profile { throw problem }
        guard request["certificate"] == nil, request["proxy"] == nil else {
            throw Problem("Custom Postman certificates and proxies are unsupported.")
        }
        guard let method = request["method"] as? String else { throw Problem("This request needs a method string.") }
        var draft = ReplayDraft()
        draft.method = try literal(method)
        draft.url = try address(request["url"])
        draft.headers = try headers(request["header"])
        draft.body = try body(request["body"])
        try draft.validateSize()
        return draft
    }

    private static func address(_ value: Any?) throws -> String {
        let raw: String
        let structured = value as? Object
        if let url = value as? String { raw = try literal(url) }
        else if let url = structured?["raw"] as? String { raw = try literal(url) }
        else { throw Problem("This request needs a literal URL string or a URL object with a raw URL.") }
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), parts.host?.isEmpty == false else {
            throw Problem("This request needs an absolute HTTP or HTTPS URL.")
        }
        guard parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw Problem("Postman URLs with credentials or fragments are unsupported.")
        }
        guard parts.port.map({ (1...65535).contains($0) }) ?? !parts.hasExplicitPort(in: raw) else {
            throw Problem("The URL port is invalid.")
        }
        guard !parts.percentEncodedPath.split(separator: "/").contains(where: { $0.hasPrefix(":") }) else {
            throw Problem("This request uses a Postman path variable.")
        }
        guard let structured else { return raw }

        if let value = structured["variable"] {
            guard let variables = value as? [Any] else { throw Problem("Postman URL variables are malformed.") }
            guard variables.isEmpty else { throw Problem("This request uses a Postman path variable.") }
        }
        guard structured["auth"] == nil, structured["hash"] == nil else {
            throw Problem("Postman URL objects with credentials or fragments are unsupported.")
        }
        if ["protocol", "host", "port", "path", "query"].contains(where: { structured[$0] != nil }) {
            try compareURL(structured, with: parts, scheme: scheme)
        }
        return raw
    }

    private static func compareURL(_ fields: Object, with parts: URLComponents, scheme: String) throws {
        let conflict = Problem("The raw URL and its Postman URL fields disagree or are malformed.")
        let rawHost = parts.percentEncodedHost?.lowercased()
        let host: String
        if let text = fields["host"] as? String { host = text }
        else if let labels = fields["host"] as? [String] {
            // A bracketed IPv6 address is one host component.
            let singleIPv6 = labels.count == 1 && rawHost?.hasPrefix("[") == true
            let separators = CharacterSet(charactersIn: ".:/?#@[]\\")
            guard singleIPv6 || labels.allSatisfy({ $0.rangeOfCharacter(from: separators) == nil }) else { throw conflict }
            host = labels.joined(separator: ".")
        } else { throw conflict }
        guard (fields["protocol"] as? String)?.lowercased() == scheme,
              host.lowercased() == rawHost else { throw conflict }
        let defaultPort = Int(SavedRule.Scheme(rawValue: scheme)?.defaultPort ?? 80)
        let port: Int
        if let value = fields["port"] {
            guard let text = value as? String else { throw conflict }
            if text.isEmpty { port = defaultPort }
            else {
                guard let number = Int(text), String(number) == text, (1...65535).contains(number) else { throw conflict }
                port = number
            }
        } else { port = defaultPort }
        guard port == (parts.port ?? defaultPort) else { throw conflict }

        let rawPath = parts.percentEncodedPath
        let path: String
        if let value = fields["path"] {
            if let text = value as? String { path = text.isEmpty || text.hasPrefix("/") ? text : "/" + text }
            else if let segments = value as? [String], !segments.contains(where: { $0.contains("/") }) {
                path = segments.isEmpty ? "" : "/" + segments.joined(separator: "/")
            } else { throw conflict }
        } else { path = "" }
        guard path.utf8.elementsEqual(rawPath.utf8) || (path.isEmpty && rawPath == "/") else { throw conflict }

        let rawQuery = parts.percentEncodedQuery.map { $0.components(separatedBy: "&") } ?? []
        guard let value = fields["query"] else {
            guard rawQuery.isEmpty else { throw conflict }
            return
        }
        guard let query = value as? [Object] else { throw conflict }
        guard try !query.contains(where: disabled) else { throw Problem("This request contains disabled Postman query parameters.") }
        guard query.count == rawQuery.count else { throw conflict }
        for (parameter, raw) in zip(query, rawQuery) {
            let key = try queryText(parameter["key"], conflict: conflict) ?? ""
            let value = try queryText(parameter["value"], conflict: conflict)
            if let equals = raw.firstIndex(of: "=") {
                guard let value, raw[..<equals].utf8.elementsEqual(key.utf8),
                      raw[raw.index(after: equals)...].utf8.elementsEqual(value.utf8) else { throw conflict }
            } else {
                guard value == nil, raw.utf8.elementsEqual(key.utf8) else { throw conflict }
            }
        }
    }

    private static func queryText(_ field: Any?, conflict: Problem) throws -> String? {
        guard let field, !(field is NSNull) else { return nil }
        guard let text = field as? String else { throw conflict }
        return text
    }

    private static func headers(_ value: Any?) throws -> String {
        guard let value else { return "" }
        guard let headers = value as? [Object] else { throw Problem("Postman headers must be an array of name and value pairs.") }
        var lines: [String] = []
        for header in headers where try !disabled(header) {
            guard let name = header["key"] as? String, let value = header["value"] as? String else {
                throw Problem("An enabled Postman header needs a name and value string.")
            }
            guard try ReplayDraft.token(literal(name)), !value.utf8.contains(10), !value.utf8.contains(13) else {
                throw Problem("A Postman header contains an invalid name or a line break.")
            }
            lines.append("\(name): \(try literal(value))")
        }
        return lines.joined(separator: "\n")
    }

    private static func body(_ value: Any?) throws -> String {
        guard let value, !(value is NSNull) else { return "" }
        guard let body = value as? Object else { throw Problem("The Postman request body is malformed.") }
        if try body.isEmpty || disabled(body) { return "" }
        guard let mode = body["mode"] as? String else { throw Problem("The Postman request body needs a body mode.") }
        guard mode == "raw" else { throw Problem("Only empty and raw text Postman bodies are supported.") }
        guard let text = body["raw"] as? String else { throw Problem("A raw Postman body needs a text value.") }
        return try literal(text)
    }

    private static func literal(_ text: String) throws -> String {
        if let start = text.range(of: "{{"), text.range(of: "}}", range: start.upperBound..<text.endIndex) != nil {
            throw Problem("This request contains unresolved Postman variables.")
        }
        return text
    }

    private static func disabled(_ object: Object) throws -> Bool {
        guard let value = object["disabled"] else { return false }
        guard let flag = RequestImport.boolean(value) else { throw Problem("A Postman disabled flag must be true or false.") }
        return flag
    }
}
