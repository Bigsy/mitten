import Foundation

/// Only an explicitly approved setup endpoint emits this receipt. It is never
/// part of the legacy CLIReply, even for status on a live listener.
struct CLISetupReceipt: Codable, Equatable, Sendable {
    let origin: String
    let runtime: String
    let port: Int
    let requiresPassword: Bool
    let publicCASHA256: String
}

struct CLISetupReply: Codable, Sendable {
    var version = 1
    var error: String? = nil
    var scope: CLIStatus? = nil
    var clientSetup: CLISetupReceipt? = nil
    var clientMarker: String? = nil
    var clientCheck: CLIClientCheck? = nil
}

struct CLIClientCheck: Codable, Sendable, Equatable {
    let id: String
    let state: String
    var status: Int? = nil
    var mocked: Bool? = nil
    var mapped: Bool? = nil
    var streamed: Bool? = nil
}

enum CLISetupWire {
    struct InvalidMessage: Error {}

    private static let baseRequestKeys: Set<String> = ["version", "action", "ids", "limit"]
    private static let planRequestKeys = baseRequestKeys.union(["setupOrigin", "setupRuntime"])
    private static let observeRequestKeys = planRequestKeys.union(["runID"])
    private static let checkRequestKeys = baseRequestKeys.union(["runID"])

    static func valid(_ request: CLIRequest, allowsClientChecks: Bool = false) -> Bool {
        requestKeys(for: request, allowsClientChecks: allowsClientChecks) != nil
    }

    private static func requestKeys(for request: CLIRequest, allowsClientChecks: Bool) -> Set<String>? {
        guard request.version == 1, request.ids.isEmpty, request.limit == 20,
              request.method == nil, request.status == nil, request.state == nil,
              request.flag == nil, request.cursor == nil, request.field == nil,
              request.operationID == nil, request.timeoutSeconds == nil else { return nil }
        switch request.action {
        case "clientSetupPlan", "clientSetupObserve":
            guard let raw = request.setupOrigin, canonicalOrigin(raw) != nil,
                  let runtime = request.setupRuntime, ClientSetup.Runtime(rawValue: runtime) != nil
            else { return nil }
            if request.action == "clientSetupPlan" {
                return request.runID == nil ? planRequestKeys : nil
            }
            guard allowsClientChecks, canonicalUUID(request.runID) else { return nil }
            return observeRequestKeys
        case "clientCheck":
            guard allowsClientChecks, canonicalUUID(request.runID),
                  request.setupOrigin == nil, request.setupRuntime == nil else { return nil }
            return checkRequestKeys
        default: return nil
        }
    }

    static func decodeRequest(_ data: Data, allowsClientChecks: Bool = false) throws -> CLIRequest {
        do {
            guard data.count <= 4096 else { throw InvalidMessage() }
            let request = try JSONDecoder().decode(CLIRequest.self, from: data)
            guard let keys = requestKeys(for: request, allowsClientChecks: allowsClientChecks) else { throw InvalidMessage() }
            try checkKeys(data, keys: keys)
            return request
        } catch { throw InvalidMessage() }
    }

    private static func canonicalOrigin(_ raw: String) -> ClientSetup.Origin? {
        guard let origin = ClientSetup.Origin(raw), !origin.isIP, origin.url == raw else { return nil }
        return origin
    }

    private static func canonicalUUID(_ raw: String?) -> Bool {
        guard let raw, let uuid = UUID(uuidString: raw) else { return false }
        return uuid.uuidString == raw
    }

    static func validate(_ reply: CLISetupReply, for request: CLIRequest) throws {
        guard valid(request, allowsClientChecks: true), reply.version == 1 else { throw InvalidMessage() }
        if let error = reply.error {
            guard reply.scope == nil, reply.clientSetup == nil, reply.clientMarker == nil, reply.clientCheck == nil,
                  ["denied", "expired", "staleSession", "invalidRequest", "unsupportedVersion"].contains(error)
            else { throw InvalidMessage() }
            return
        }
        guard let scope = reply.scope, let receipt = reply.clientSetup,
              let origin = canonicalOrigin(receipt.origin), origin.host == scope.host,
              ClientSetup.Runtime(rawValue: receipt.runtime) != nil,
              scope.mode == "proxyListener", scope.state == "live", scope.hostInspectionActive == true,
              scope.session.utf8.count == 36, UUID(uuidString: scope.session) != nil,
              (1...300).contains(scope.expiresIn),
              scope.captureControl == nil, scope.field == nil, scope.runOrigin == nil, scope.tlsFailure == nil,
              CaptureSession.validListenerPort(receipt.port),
              receipt.publicCASHA256.utf8.count == 64,
              receipt.publicCASHA256.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) })
        else { throw InvalidMessage() }

        if request.action == "clientCheck" {
            guard reply.clientMarker == nil, let check = reply.clientCheck, check.id == request.runID,
                  valid(check) else { throw InvalidMessage() }
        } else {
            guard receipt.origin == request.setupOrigin, receipt.runtime == request.setupRuntime,
                  reply.clientCheck == nil else { throw InvalidMessage() }
            if request.action == "clientSetupObserve" {
                guard canonicalUUID(reply.clientMarker), reply.clientMarker != request.runID else { throw InvalidMessage() }
            } else {
                guard reply.clientMarker == nil else { throw InvalidMessage() }
            }
        }
    }

    private static func valid(_ check: CLIClientCheck) -> Bool {
        switch check.state {
        case "decoded":
            return check.status.map { (100...599).contains($0) } == true &&
                check.mocked != nil && check.mapped != nil && check.streamed != nil
        case "unobserved", "pending", "ambiguous", "incomplete", "opaque", "failed":
            return check.status == nil && check.mocked == nil && check.mapped == nil && check.streamed == nil
        default: return false
        }
    }

    static func decodeReply(_ data: Data, for request: CLIRequest) throws -> CLISetupReply {
        do {
            guard data.count <= 4096 else { throw InvalidMessage() }
            let reply = try JSONDecoder().decode(CLISetupReply.self, from: data)
            try validate(reply, for: request)
            if reply.error != nil {
                // The standard error envelope lets legacy clients recognize a
                // denial. A successful setup response has its own closed shape.
                try checkKeys(data, keys: ["version", "error", "rows", "truncated"])
                let failure = try JSONDecoder().decode(CLIReply.self, from: data)
                guard failure.rows.isEmpty, !failure.truncated else { throw InvalidMessage() }
            } else {
                var keys: Set<String> = ["version", "scope", "clientSetup"]
                var nested: [String: Set<String>] = [
                    "scope": ["host", "state", "session", "mode", "expiresIn", "hostInspectionActive"],
                    "clientSetup": ["origin", "runtime", "port", "requiresPassword", "publicCASHA256"]
                ]
                if reply.clientMarker != nil {
                    keys.insert("clientMarker")
                }
                if let check = reply.clientCheck {
                    keys.insert("clientCheck")
                    nested["clientCheck"] = check.state == "decoded"
                        ? ["id", "state", "status", "mocked", "mapped", "streamed"]
                        : ["id", "state"]
                }
                try checkKeys(data, keys: keys, nested: nested)
            }
            return reply
        } catch { throw InvalidMessage() }
    }

    /// Codable checks scalar types but ignores unknown fields and duplicate keys.
    /// Check the entire original, bounded frame before accepting either shape.
    private static func checkKeys(_ data: Data, keys: Set<String>, nested: [String: Set<String>] = [:]) throws {
        guard data.count <= 4096, let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == keys else { throw InvalidMessage() }
        var json = HARJSON(preview: String(decoding: data, as: UTF8.self))
        try json.object(keys) { json, key in
            if let fields = nested[key] {
                guard let object = root[key] as? [String: Any], Set(object.keys) == fields else { throw InvalidMessage() }
                try json.object(fields) { json, _ in try json.skipValue() }
            } else { try json.skipValue() }
        }
        try json.verifyEnd()
    }
}
