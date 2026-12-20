import Foundation

struct OpenAPIDescription {
    private typealias Object = RequestImport.Object
    private typealias Problem = RequestImport.Problem
    private static let methods = ["delete", "get", "head", "options", "patch", "post", "put", "trace"]
    private static let reservedHeaders: Set<String> = ["accept", "authorization", "content-type"]
    private let checkCancellation: () throws -> Void

    static func read(from url: URL, checkCancellation: @escaping () throws -> Void = { try Task.checkCancellation() }) throws -> RequestImport {
        let invalid = Problem("Choose an OpenAPI 3.0 or 3.1 JSON description.")
        let document = try RequestImport.readJSON(from: url, invalid: invalid)
        return try Self(checkCancellation: checkCancellation).catalog(document, invalid: invalid)
    }

    private func catalog(_ document: Object, invalid: Problem) throws -> RequestImport {
        try checkCancellation()
        guard let version = document["openapi"] as? String else { throw invalid }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "3", ["0", "1"].contains(parts[1]),
              !parts[2].isEmpty, parts[2].utf8.allSatisfy({ (48...57).contains($0) }) else { throw invalid }
        guard let info = document["info"] as? Object, let title = info["title"] as? String else { throw invalid }
        guard let pathValue = document["paths"] else { throw Problem("This description has no OpenAPI operations.") }
        guard let paths = pathValue as? Object else { throw invalid }
        let keys = paths.keys.filter { !$0.hasPrefix("x-") }
        let tooMany = Problem("An OpenAPI description can contain up to 2,000 paths and operations.")
        var count = keys.count
        guard count <= RequestImport.entryLimit else { throw tooMany }
        var entries: [RequestImport.Entry] = []
        for path in keys.sorted() {
            try checkCancellation()
            let label = RequestImport.label(path, fallback: "Unnamed path")
            let item: Object
            let variables: Set<String>
            do {
                guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#"), path.utf8.count <= 64 * 1024,
                      !path.containsWhitespace,
                      let value = paths[path] as? Object else { throw Problem("This OpenAPI path item is malformed.") }
                item = value
                guard item["$ref"] == nil else { throw Problem("This OpenAPI path item uses a reference.") }
                variables = try placeholders(in: path)
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                entries.append(.init(id: entries.count, name: label, context: nil,
                                     request: .failure(Problem(error.localizedDescription))))
                continue
            }
            for method in Self.methods {
                guard let value = item[method] else { continue }
                count += 1
                guard count <= RequestImport.entryLimit else { throw tooMany }
                try checkCancellation()
                entries.append(try operation(id: entries.count, method: method.uppercased(), path: path, label: label,
                                             variables: variables, value: value, item: item, document: document))
            }
        }
        try checkCancellation()
        guard !entries.isEmpty else { throw Problem("This description has no OpenAPI operations.") }
        return RequestImport(name: RequestImport.label(title, fallback: "Untitled OpenAPI description"), entries: entries)
    }

    private func operation(id: Int, method: String, path: String, label: String, variables: Set<String>,
                           value: Any, item: Object, document: Object) throws -> RequestImport.Entry {
        let object = value as? Object
        let target = "\(method) \(label)"
        let label = RequestImport.label(object?["operationId"], fallback: target)
        let name = RequestImport.label(object?["summary"], fallback: label)
        let context = name == target ? nil : target
        do {
            guard let object else { throw Problem("This OpenAPI operation is malformed.") }
            guard object["$ref"] == nil else { throw Problem("This OpenAPI operation uses a reference.") }
            try checkSecurity(object["security"] ?? document["security"])
            try checkParameters(item["parameters"], object["parameters"], pathVariables: variables)

            var draft = ReplayDraft()
            draft.method = method
            if let example = try jsonExample(object["requestBody"]) {
                draft.headers = "Content-Type: application/json"
                draft.body = String(decoding: example, as: UTF8.self)
            }
            let base = try server(object["servers"] ?? item["servers"] ?? document["servers"])
            let reason: String?
            switch base {
            case .absolute(let address) where variables.isEmpty:
                draft.url = address + path
                reason = nil
            case .absolute:
                reason = "Replace the path variables."
            case .manual(let problem):
                reason = problem
            }

            // Check method and body eligibility even when the user needs to provide a URL.
            var candidate = draft
            if candidate.url.isEmpty { candidate.url = "https://example.invalid/" }
            _ = try candidate.validated()
            let manual = reason.map { RequestImport.ManualURL(reason: $0, target: "\(method) \(path)") }
            return .init(id: id, name: name, context: manual == nil ? nil : context, request: .success(draft), manualURL: manual)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            return .init(id: id, name: name, context: context, request: .failure(Problem(error.localizedDescription)))
        }
    }

    private enum Server {
        case absolute(String)
        case manual(String)
    }

    private func server(_ value: Any?) throws -> Server {
        guard let value else { return .manual("The description has no absolute server.") }
        guard let servers = value as? [Any] else { throw Problem("The OpenAPI servers field must be an array.") }
        guard !servers.isEmpty else { return .manual("The description has no absolute server.") }
        let addresses = try servers.map { value -> Server in
            try checkCancellation()
            guard let entry = value as? Object, let raw = entry["url"] as? String, !raw.isEmpty,
                  !raw.containsWhitespace else {
                throw Problem("An OpenAPI server needs a valid URL string.")
            }
            let authority = raw.range(of: "://").map { raw[$0.upperBound...] }
                ?? (raw.hasPrefix("//") ? raw.dropFirst(2) : "")
            guard !raw.contains("?"), !raw.contains("#"), !authority.prefix(while: { $0 != "/" }).contains("@") else {
                throw Problem("OpenAPI server URLs cannot contain credentials, a query or a fragment.")
            }
            if try !placeholders(in: raw).isEmpty { return .manual("The server URL contains variables.") }
            guard let parts = URLComponents(string: raw), let url = URL(string: raw, encodingInvalidCharacters: false),
                  url.absoluteString == raw else { throw Problem("The OpenAPI server URL is malformed.") }
            guard parts.scheme != nil else { return .manual("The server URL is relative.") }
            var draft = ReplayDraft()
            draft.url = raw
            guard (try? draft.validated()) != nil else {
                throw Problem("An absolute OpenAPI server needs a valid HTTP or HTTPS URL with its own host.")
            }
            return .absolute(raw)
        }
        return addresses.count == 1 ? addresses[0] : .manual("The operation lists multiple servers.")
    }

    private func placeholders(in text: String) throws -> Set<String> {
        let parts = text.split(separator: "{", omittingEmptySubsequences: false)
        let malformed = Problem("The OpenAPI URL template is malformed.")
        guard parts.first?.contains("}") != true else { throw malformed }
        return try Set(parts.dropFirst().map { part in
            try checkCancellation()
            let pair = part.split(separator: "}", omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty else { throw malformed }
            return String(pair[0])
        })
    }

    private struct Parameter: Hashable {
        let location: String
        let name: String
    }

    private func parameters(_ value: Any?) throws -> [Parameter: Bool] {
        guard let value else { return [:] }
        guard let parameters = value as? [Any] else { throw Problem("The OpenAPI parameters field must be an array.") }
        var fields: [Parameter: Bool] = [:]
        for value in parameters {
            try checkCancellation()
            guard let parameter = value as? Object else { throw Problem("An OpenAPI parameter must be an object.") }
            guard parameter["$ref"] == nil else { throw Problem("This operation uses an OpenAPI parameter reference.") }
            guard let name = parameter["name"] as? String, !name.isEmpty, let location = parameter["in"] as? String,
                  ["path", "query", "header", "cookie"].contains(location) else {
                throw Problem("An OpenAPI parameter needs a name and a supported location.")
            }
            let required = try requiredFlag(parameter, kind: "parameter")
            guard location != "path" || required else { throw Problem("An OpenAPI path parameter must be required.") }
            let field = Parameter(location: location, name: name)
            guard fields.updateValue(required, forKey: field) == nil else { throw Problem("This operation declares duplicate parameters.") }
        }
        return fields
    }

    private func checkParameters(_ path: Any?, _ operation: Any?, pathVariables: Set<String>) throws {
        let effective = try parameters(path).merging(parameters(operation)) { _, override in override }
        var unresolved: Parameter?
        for (field, required) in effective {
            try checkCancellation()
            guard required else { continue }
            if field.location == "path" && pathVariables.contains(field.name) { continue }
            if field.location == "header" && Self.reservedHeaders.contains(field.name.lowercased()) { continue }
            if let first = unresolved, (first.location, first.name) < (field.location, field.name) { continue }
            unresolved = field
        }
        if let field = unresolved {
            let name = RequestImport.label(field.name, fallback: "unnamed")
            throw Problem(field.location == "path" ? "The path parameter \(name) has no matching URL variable."
                         : "This operation requires the \(field.location) parameter \(name).")
        }
    }

    private func checkSecurity(_ value: Any?) throws {
        guard let value else { return }
        let malformed = Problem("The OpenAPI security requirements are malformed.")
        guard let requirements = value as? [Any] else { throw malformed }
        var anonymous = requirements.isEmpty
        for value in requirements {
            try checkCancellation()
            guard let requirement = value as? Object else { throw malformed }
            for value in requirement.values {
                try checkCancellation()
                guard let scopes = value as? [Any], try scopes.allSatisfy({ scope in
                    try checkCancellation()
                    return scope is String
                }) else { throw malformed }
            }
            anonymous = anonymous || requirement.isEmpty
        }
        guard anonymous else { throw Problem("This OpenAPI operation requires authentication.") }
    }

    private func jsonExample(_ value: Any?) throws -> Data? {
        guard let value else { return nil }
        guard let body = value as? Object else { throw Problem("The OpenAPI request body is malformed.") }
        guard body["$ref"] == nil else { throw Problem("This operation uses an OpenAPI request body reference.") }
        let required = try requiredFlag(body, kind: "request body")
        guard let content = body["content"] as? Object, !content.isEmpty else {
            throw Problem("The OpenAPI request body needs a content object.")
        }
        for value in content.values {
            try checkCancellation()
            guard let media = value as? Object else { throw Problem("An OpenAPI media type must be an object.") }
            guard media["$ref"] == nil else { throw Problem("This operation uses an OpenAPI media type reference.") }
        }
        if let json = content["application/json"] as? Object {
            if let examples = json["examples"], !(examples is Object) || json["example"] != nil {
                throw Problem("The OpenAPI JSON examples are malformed.")
            }
            if let example = json["example"] {
                return try JSONSerialization.data(withJSONObject: example, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
            }
        }
        guard !required else { throw Problem("The required OpenAPI body needs an inline application/json example.") }
        return nil
    }

    private func requiredFlag(_ object: Object, kind: String) throws -> Bool {
        guard let value = object["required"] else { return false }
        guard let flag = RequestImport.boolean(value) else { throw Problem("The OpenAPI \(kind) required flag must be true or false.") }
        return flag
    }
}
