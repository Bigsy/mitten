import CoreFoundation
import Foundation

/// This closed codec is used only on saved listeners and saved client commands.
enum CLISavedWire {
    struct InvalidMessage: Error {}
    static let states: Set<String> = ["decoded", "failed", "interrupted", "opaqueEnded", "opaqueClosed", "opaqueError"]
    private static let requestKeys: Set<String> = ["version", "action", "ids", "limit", "status", "method", "state",
                                                  "flag", "cursor", "field", "runID", "timeoutSeconds", "operationID",
                                                  "setupOrigin", "setupRuntime"]

    static func decodeRequest(_ data: Data) throws -> CLIRequest {
        do {
            guard data.count <= 4096 else { throw InvalidMessage() }
            let root = try object(data)
            try keys(root, required: ["version", "action", "ids", "limit"], optional: requestKeys)
            try strings(root, ["action", "status", "method", "state", "flag", "field", "runID", "operationID",
                               "setupOrigin", "setupRuntime"])
            for key in ["version", "limit", "cursor", "timeoutSeconds"] where root[key] != nil {
                try number(root[key], integer: true)
            }
            guard root["ids"] is [String] else { throw InvalidMessage() }
            try uniqueKeys(data, rootKeys: requestKeys)
            let request = try JSONDecoder().decode(CLIRequest.self, from: data)
            if request.action.hasPrefix("saved") {
                let allowed: Set<String> = request.action == "savedList"
                    ? ["version", "action", "ids", "limit", "status", "method", "state"]
                    : ["version", "action", "ids", "limit"]
                guard Set(root.keys).isSubset(of: allowed), valid(request) else { throw InvalidMessage() }
            }
            // Well-shaped legacy envelopes reach the adapter's fixed denial, never a source handler.
            return request
        } catch { throw InvalidMessage() }
    }

    static func valid(_ request: CLIRequest) -> Bool {
        guard request.version == 1, request.setupOrigin == nil, request.setupRuntime == nil,
              request.flag == nil, request.cursor == nil, request.field == nil,
              request.runID == nil, request.timeoutSeconds == nil, request.operationID == nil else { return false }
        switch request.action {
        case "savedList":
            return request.ids.isEmpty && (1...100).contains(request.limit) &&
                (request.status.map(validStatus) ?? true) &&
                (request.method.map(CLIRow.filterMethods.contains) ?? true) &&
                (request.state.map(states.contains) ?? true)
        case "savedStatus", "savedShow", "savedDiff":
            let count = request.action == "savedStatus" ? 0 : request.action == "savedShow" ? 1 : 2
            return request.ids.count == count && request.ids.allSatisfy({ uuid($0) != nil }) &&
                request.limit == 20 && request.status == nil && request.method == nil && request.state == nil
        default: return false
        }
    }

    static func validStatus(_ input: String) -> Bool {
        guard input.utf8.count == 3 else { return false }
        if input.hasSuffix("xx") { return ["1xx", "2xx", "3xx", "4xx", "5xx"].contains(input) }
        return input.utf8.allSatisfy({ (48...57).contains($0) }) && Int(input).map { (100...599).contains($0) } == true
    }

    static func matches(_ row: CLISavedRow, request: CLIRequest) -> Bool {
        guard request.method == nil || request.method == row.method,
              request.state == nil || request.state == row.state else { return false }
        guard let status = request.status else { return true }
        guard let code = row.status else { return false }
        return status == String(code) || status == "\(code / 100)xx"
    }

    static func uuid(_ value: String) -> UUID? {
        value.utf8.count == 36 ? UUID(uuidString: value) : nil
    }

    static func validateReply(_ data: Data, for request: CLIRequest) throws -> CLISavedReply {
        do {
            guard valid(request), data.count <= 256 * 1024 else { throw InvalidMessage() }
            let root = try object(data)
            if root["error"] != nil {
                try keys(root, required: ["version", "error", "rows", "truncated"])
                try strings(root, ["error"])
            } else {
                try keys(root, required: ["version", "scope", "rows", "truncated"])
                guard let scope = root["scope"] as? [String: Any] else { throw InvalidMessage() }
                try keys(scope, required: ["host", "state", "session", "mode", "expiresIn"])
                try strings(scope, ["host", "state", "session", "mode"])
                try number(scope["expiresIn"], integer: true)
            }
            try number(root["version"], integer: true)
            guard let truncated = root["truncated"] as? NSNumber,
                  CFGetTypeID(truncated) == CFBooleanGetTypeID(),
                  let rows = root["rows"] as? [[String: Any]], rows.count <= 100 else { throw InvalidMessage() }
            for row in rows {
                try keys(row, required: ["id", "method", "state", "sequence"], optional: ["status", "milliseconds"])
                try strings(row, ["id", "method", "state"])
                try number(row["sequence"], integer: true)
                if let status = row["status"] { try number(status, integer: true) }
                if let elapsed = row["milliseconds"] { try number(elapsed, integer: false) }
            }
            try uniqueKeys(data, rootKeys: Set(root.keys))
            let reply = try JSONDecoder().decode(CLISavedReply.self, from: data)
            guard reply.version == 1 else { throw InvalidMessage() }
            if let error = reply.error {
                guard ["denied", "expired", "staleSession", "notFound", "invalidRequest", "unsupportedVersion", "oversized"].contains(error),
                      reply.scope == nil, reply.rows.isEmpty, !reply.truncated,
                      error != "notFound" || ["savedShow", "savedDiff"].contains(request.action) else { throw InvalidMessage() }
                return reply
            }
            guard let scope = reply.scope, CLISavedHost.canonical(scope.host) == scope.host,
                  scope.state == "offline", scope.mode == "savedCapture", uuid(scope.session) != nil,
                  (0...300).contains(scope.expiresIn), reply.rows.allSatisfy(validRow) else { throw InvalidMessage() }
            switch request.action {
            case "savedStatus":
                guard reply.rows.isEmpty, !reply.truncated else { throw InvalidMessage() }
            case "savedList":
                guard reply.rows.count <= request.limit, !reply.truncated || reply.rows.count == request.limit,
                      !reply.truncated || (reply.rows.last?.sequence ?? 0) > 1,
                      reply.rows.allSatisfy({ matches($0, request: request) }),
                      Set(reply.rows.compactMap { uuid($0.id) }).count == reply.rows.count,
                      Set(reply.rows.map(\.sequence)).count == reply.rows.count,
                      zip(reply.rows, reply.rows.dropFirst()).allSatisfy({ $0.sequence > $1.sequence }) else {
                    throw InvalidMessage()
                }
                if request.status == nil && request.method == nil && request.state == nil {
                    guard zip(reply.rows, reply.rows.dropFirst()).allSatisfy({ $0.sequence == $1.sequence + 1 }),
                          reply.truncated == ((reply.rows.last?.sequence ?? 0) > 1) else { throw InvalidMessage() }
                }
            case "savedShow", "savedDiff":
                guard reply.rows.count == request.ids.count, !reply.truncated,
                      zip(reply.rows, request.ids).allSatisfy({ uuid($0.id) == uuid($1) }) else { throw InvalidMessage() }
                if request.ids.count == 2 {
                    let sameID = uuid(request.ids[0]) == uuid(request.ids[1])
                    guard sameID ? reply.rows[0] == reply.rows[1] : reply.rows[0].sequence != reply.rows[1].sequence else {
                        throw InvalidMessage()
                    }
                }
            default: throw InvalidMessage()
            }
            return reply
        } catch { throw InvalidMessage() }
    }

    private static func validRow(_ row: CLISavedRow) -> Bool {
        guard uuid(row.id) != nil, (1...5000).contains(row.sequence), CLIRow.filterMethods.contains(row.method),
              states.contains(row.state), row.status.map({ (100...999).contains($0) }) ?? true,
              row.milliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true else { return false }
        switch row.state {
        case "opaqueEnded", "opaqueClosed", "opaqueError":
            return row.method == "TLS" && row.status == nil && (row.state != "opaqueEnded" || row.milliseconds == nil)
        case "decoded": return row.method != "TLS" && row.status != nil
        case "interrupted": return row.method != "TLS" && row.milliseconds == nil
        case "failed": return row.method != "TLS"
        default: return false
        }
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw InvalidMessage() }
        return object
    }

    private static func keys(_ object: [String: Any], required: Set<String>, optional: Set<String> = []) throws {
        let actual = Set(object.keys)
        guard required.isSubset(of: actual), actual.isSubset(of: required.union(optional)),
              !object.values.contains(where: { $0 is NSNull }) else { throw InvalidMessage() }
    }

    private static func strings(_ object: [String: Any], _ names: [String]) throws {
        for name in names where object[name] != nil {
            guard object[name] is String else { throw InvalidMessage() }
        }
    }

    private static func number(_ value: Any?, integer: Bool) throws {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, !integer || value.doubleValue.rounded() == value.doubleValue else { throw InvalidMessage() }
    }

    private static func uniqueKeys(_ data: Data, rootKeys: Set<String>) throws {
        // In-memory only. HARJSON rejects escaped duplicate keys before Codable discards them.
        var json = HARJSON(preview: String(decoding: data, as: UTF8.self))
        try json.object(rootKeys) { json, key in
            if key == "scope" {
                try json.object(["host", "state", "session", "mode", "expiresIn"]) { try $0.skipValue(); _ = $1 }
            } else if key == "rows" {
                try json.array { json in
                    try json.object(["id", "method", "state", "sequence", "status", "milliseconds"]) { try $0.skipValue(); _ = $1 }
                }
            } else { try json.skipValue() }
        }
        try json.verifyEnd()
    }
}
