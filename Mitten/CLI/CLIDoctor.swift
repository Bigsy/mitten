import Foundation
import CoreFoundation

/// Advice is client-owned text derived from one ordinary status/show reply.
/// No probes, file/body reads, grant expansion, or traffic-supplied advice.
enum CLIDoctor {
    struct InvalidReply: Error {}

    struct Output: Encodable {
        let version = 1
        let scope: CLIStatus?
        let rows: [CLIRow]
        let truncated = false
        let diagnostics: [Diagnostic]
        var clientPlan: CLIClientPlan.Output? = nil
    }

    struct Diagnostic: Encodable, Equatable {
        let code: Code
        let guidance: String

        init(code: Code, row: CLIRow? = nil, listener: Bool = false) {
            self.code = code
            guidance = row.map { code.guidance(for: $0) } ?? (listener ? code.listenerGuidance : code.guidance)
        }

        enum CodingKeys: CodingKey { case code, guidance }
        func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(code, forKey: .code)
            try values.encode(guidance, forKey: .guidance)
        }
    }

    enum Code: String, Encodable, CaseIterable {
        case readOnly, captureControl, live, paused, ready, starting, stopping, stopped, captureFailed
        case offlineParcel, hostApproved, hostNotApproved, hostApprovalUnknown, loopbackChecks, markedRuns
        case historicalClientTLS, historicalUpstreamTLS
        case pending, decoded, failed, opaque, opaqueClosed, opaqueError

        var guidance: String {
            switch self {
            case .readOnly:
                "CLI sharing is read-only. HTTPS inspection requires separate approval."
            case .captureControl:
                "This grant controls one capture. HTTPS inspection requires separate approval."
            case .live:
                "Sharing includes only new matching requests. Earlier rows and local replays are excluded. Status alone cannot establish whether a request was sent."
            case .paused:
                "New rows are paused. Routing continues and admitted requests can finish. Resume in Mitten when ready."
            case .ready:
                "Capture has not started. Use the separately approved capture control only when intended."
            case .starting:
                "Capture is starting. Wait for Live in Mitten before inspecting a request."
            case .stopping:
                "Capture is stopping and flow reads have ended. Check Mitten for the outcome."
            case .stopped:
                "Capture stopped and flow reads have ended. A new capture requires fresh approval in Mitten."
            case .captureFailed:
                "Capture control ended without confirmed success. Check Mitten before taking further action."
            case .offlineParcel:
                "This is the offline Parcel sample. Use flows list to inspect it. Current traffic, trust and HTTPS approval are unknown."
            case .hostApproved:
                "Exact-host inspection is currently approved. Client trust, app eligibility and existing-connection inspection are not established by this reply."
            case .hostNotApproved:
                "The exact host has no current approval. Whether an app or endpoint approval covers this connection is unknown. Review HTTPS access in Mitten."
            case .hostApprovalUnknown:
                "Exact-host inspection approval was not reported. App or endpoint eligibility is also unknown here. Review HTTPS access in Mitten."
            case .loopbackChecks:
                "For missing Loopback rows, check the project origin, client routing and CA, HTTP/1.1, and method, body and framing limits."
            case .markedRuns:
                "This grant exposes marked-run metadata only. Check the origin and X-Mitten-Run marker. Use runs begin, runs end and flows list --run."
            case .historicalClientTLS:
                "A client-side TLS failure was reported for this host during sharing. It does not identify this row or establish a current failure or cause. Review client CA trust or pinning with the developer."
            case .historicalUpstreamTLS:
                "An upstream TLS failure was reported for this host during sharing. It does not identify this row or establish a current failure or cause. Review the upstream TLS setup with the developer."
            case .pending:
                "This request has no final result yet. Check again under the same grant without resending it."
            case .decoded:
                "Check the HTTP status. A decoded response does not imply success or reveal withheld fields."
            case .failed:
                "The exchange failed or was interrupted. Its cause and any HTTP outcome are unknown."
            case .opaque:
                "The open TLS tunnel has no decoded HTTP details. Review inspection approval and client trust in Mitten. The client may need to open a fresh connection."
            case .opaqueClosed:
                "The TLS tunnel closed without decoded HTTP evidence. Closure alone does not establish a failed request."
            case .opaqueError:
                "The TLS tunnel records an error without decoded HTTP evidence. Its cause and any HTTP outcome are unknown."
            }
        }

        // A listener has no verified application identity. Do not suggest an
        // app grant or infer a port, upstream reachability or client trust.
        fileprivate var listenerGuidance: String {
            switch self {
            case .live:
                "Only new matching HTTPS traffic is shared. For missing rows check the client's proxy address, authentication and bypass list. Find this run's settings in Capture → Proxy Listener."
            case .hostApproved:
                "Exact host approved. Check that the CONNECT host and TLS server name (SNI) both match it and that the client trusts Mitten’s CA. Retry on a fresh connection."
            case .hostNotApproved:
                "This host has no active inspection approval. Review the exact domain in Mitten. App approvals do not apply to proxy clients."
            case .hostApprovalUnknown:
                "Exact host approval is unknown. Review the domain in Mitten. App approvals do not apply to proxy clients."
            case .captureFailed:
                "The listener did not confirm success. Check the last error and port availability in Mitten before approving another run."
            case .stopped:
                "The listener stopped. Remove the temporary proxy settings from the client before retrying directly. A new run needs fresh approval and credentials."
            default:
                guidance
            }
        }

        /// A finite set of local variants, using only the already shared flags.
        /// Flags do not establish delivery, rule identity or a failed match.
        fileprivate func guidance(for row: CLIRow) -> String {
            guard [.pending, .decoded, .failed].contains(self),
                  row.mocked || row.mapped || row.streamed else { return guidance }
            var text = switch self {
            case .pending: "No final result yet. Recheck this grant without resending."
            case .decoded: "Check HTTP status; a decoded reply does not imply success."
            default: "Failed or interrupted; cause and HTTP outcome unknown."
            }
            let flags: String? = switch (row.mocked, row.mapped) {
            case (true, true): "Mock and map flags set."
            case (true, false): "Mock flag set."
            case (false, true): "Map flag set."
            default: nil
            }
            if let flags {
                text += " " + flags + " Original service response unproven; error field unavailable even if enabled."
            }
            if row.streamed {
                text += " Streamed uploads may bypass mocks and request holds; maps and response holds may still apply."
            }
            return text
        }
    }

    /// Reject unknown and null wire fields before Codable can discard them. This
    /// validator is used only by doctor; existing command decoders stay compatible.
    static func validateWireReply(_ data: Data) throws {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw InvalidReply() }
        try keys(root, required: ["version", "rows", "truncated"], optional: ["scope", "error"])
        if let scope = root["scope"] {
            guard let scope = scope as? [String: Any] else { throw InvalidReply() }
            try keys(scope, required: ["host", "state", "session", "mode", "expiresIn"],
                     optional: ["field", "tlsFailure", "hostInspectionActive", "runOrigin", "captureControl"])
        }
        guard let rows = root["rows"] as? [[String: Any]], rows.count <= 1 else { throw InvalidReply() }
        for row in rows {
            try keys(row, required: ["id", "method", "state", "mocked", "mapped", "streamed", "sequence"],
                     optional: ["status", "milliseconds", "app", "replayOf"])
        }
        // JSONSerialization and JSONDecoder can both discard duplicate keys.
        // Reuse the existing bounded in-memory parser to reject those too.
        do {
            var json = HARJSON(preview: String(decoding: data, as: UTF8.self))
            try json.object(Set(root.keys)) { json, key in
                if key == "scope", let scope = root[key] as? [String: Any] {
                    try json.object(Set(scope.keys)) { try $0.skipValue(); _ = $1 }
                } else if key == "rows" {
                    try json.array { json in
                        try json.object(["id", "method", "state", "mocked", "mapped", "streamed", "sequence",
                                         "status", "milliseconds", "app", "replayOf"]) { try $0.skipValue(); _ = $1 }
                    }
                } else { try json.skipValue() }
            }
            try json.verifyEnd()
        } catch { throw InvalidReply() }
    }

    private static func keys(_ object: [String: Any], required: Set<String>, optional: Set<String>) throws {
        let actual = Set(object.keys)
        guard required.isSubset(of: actual), actual.isSubset(of: required.union(optional)),
              !object.values.contains(where: { $0 is NSNull }) else { throw InvalidReply() }
    }

    static func validate(_ reply: CLIReply, id: String?) throws {
        guard reply.version == 1, reply.cursor == nil, reply.value == nil, !reply.truncated,
              reply.run == nil, reply.operation == nil, reply.offer == nil else { throw InvalidReply() }
        if reply.error != nil {
            guard reply.scope == nil, reply.rows.isEmpty,
                  reply.error != "notFound" || id != nil else { throw InvalidReply() }
            return
        }
        guard let scope = reply.scope, validID(scope.session),
              scope.host.utf8.count <= 254, scope.host.utf8.allSatisfy({ $0 < 128 }),
              AppIdentity.domainKey(scope.host) == scope.host,
              (0...300).contains(scope.expiresIn), scope.field == nil || scope.field == "error",
              scope.tlsFailure == nil || scope.tlsFailure == "clientTLS" || scope.tlsFailure == "serverTLS",
              scope.captureControl != false else { throw InvalidReply() }

        switch scope.mode {
        case "allApps", "proxyListener":
            guard scope.runOrigin == nil else { throw InvalidReply() }
            let inspecting = ["live", "paused"].contains(scope.state)
            guard inspecting || (scope.captureControl == true &&
                    ["ready", "starting", "stopping", "stopped", "failed"].contains(scope.state)),
                  inspecting || (id == nil && scope.hostInspectionActive == nil && scope.tlsFailure == nil) else {
                throw InvalidReply()
            }
        case "project":
            guard ["live", "paused"].contains(scope.state), scope.captureControl == nil, scope.hostInspectionActive == nil else {
                throw InvalidReply()
            }
            if let origin = scope.runOrigin {
                let prefix = "https://127.0.0.1:"
                guard id == nil, scope.host == "127.0.0.1", scope.field == nil, scope.tlsFailure == nil,
                      origin.hasPrefix(prefix), let port = Int(origin.dropFirst(prefix.count)),
                      (1...65535).contains(port), origin == prefix + String(port) else { throw InvalidReply() }
            }
        case "parcel":
            guard scope.state == "offline", scope.captureControl == nil,
                  scope.hostInspectionActive == nil, scope.tlsFailure == nil, scope.runOrigin == nil else {
                throw InvalidReply()
            }
        default: throw InvalidReply()
        }

        guard let id else {
            guard reply.rows.isEmpty else { throw InvalidReply() }
            return
        }
        guard validID(id), reply.rows.count == 1, let row = reply.rows.first,
              row.id == id, row.sequence > 0, CLIRow.filterMethods.contains(row.method),
              row.milliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              row.status.map({ (100...999).contains($0) }) ?? true,
              row.replayOf.map({ validID($0) && $0 != id && scope.mode == "parcel" }) ?? true else {
            throw InvalidReply()
        }
        switch row.state {
        case "opaque", "opaqueClosed", "opaqueError":
            guard scope.mode != "parcel", row.method == "TLS", row.status == nil,
                  !row.mocked, !row.mapped, !row.streamed,
                  row.state != "opaque" || row.milliseconds == nil else { throw InvalidReply() }
        case "pending":
            guard scope.mode != "parcel", row.method != "TLS", row.status == nil,
                  row.milliseconds == nil else { throw InvalidReply() }
        case "decoded":
            guard row.method != "TLS", row.status != nil else { throw InvalidReply() }
        case "failed":
            guard row.method != "TLS" else { throw InvalidReply() }
        default: throw InvalidReply()
        }
    }

    /// Call only after validate. Output omits app labels and other row aliases.
    static func explain(_ reply: CLIReply) -> Output {
        guard let scope = reply.scope else { return Output(scope: nil, rows: [], diagnostics: []) }
        var codes: [Code] = [scope.captureControl == true ? .captureControl : .readOnly]
        let state: Code = switch scope.state {
        case "live": .live
        case "paused": .paused
        case "ready": .ready
        case "starting": .starting
        case "stopping": .stopping
        case "stopped": .stopped
        case "failed": .captureFailed
        default: .offlineParcel
        }
        codes.append(state)
        if scope.supportsCaptureControl, ["live", "paused"].contains(scope.state) {
            codes.append(scope.hostInspectionActive.map { $0 ? .hostApproved : .hostNotApproved } ?? .hostApprovalUnknown)
        }
        if scope.mode == "project" {
            codes.append(.loopbackChecks)
            if scope.runOrigin != nil { codes.append(.markedRuns) }
        }
        if let failure = scope.tlsFailure {
            codes.append(failure == "clientTLS" ? .historicalClientTLS : .historicalUpstreamTLS)
        }
        var rows = reply.rows
        var diagnostics = codes.map { Diagnostic(code: $0, listener: scope.mode == "proxyListener") }
        for index in rows.indices {
            rows[index] = CLIRow(id: rows[index].id, method: rows[index].method, state: rows[index].state,
                                status: rows[index].status, milliseconds: rows[index].milliseconds, app: nil,
                                mocked: rows[index].mocked, mapped: rows[index].mapped,
                                streamed: rows[index].streamed, sequence: rows[index].sequence)
            if let code = Code(rawValue: rows[index].state) {
                diagnostics.append(Diagnostic(code: code, row: rows[index]))
            }
        }
        return Output(scope: scope, rows: rows, diagnostics: diagnostics)
    }

    private static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
        }
    }
}

/// Closed wire contract for the separately consented, one-shot evidence read.
/// Keep this independent of doctor's allowlists and all legacy command decoding.
enum CLIExplain {
    struct InvalidReply: Error {}

    static func validateWireReply(_ data: Data) throws {
        do {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw InvalidReply() }
            if root["error"] != nil {
                try keys(root, required: ["version", "error", "rows", "truncated"])
                guard root["error"] is String else { throw InvalidReply() }
            } else {
                try keys(root, required: ["version", "scope", "rows", "truncated", "explanation"])
                guard let scope = root["scope"] as? [String: Any],
                      let explanation = root["explanation"] as? [String: Any] else { throw InvalidReply() }
                try keys(scope, required: ["host", "state", "session", "mode", "expiresIn"],
                         optional: ["field", "tlsFailure", "hostInspectionActive"])
                try strings(scope, ["host", "state", "session", "mode", "field", "tlsFailure"])
                try number(scope["expiresIn"], integer: true)
                if let active = scope["hostInspectionActive"] { try boolean(active) }
                try keys(explanation, required: ["decisions", "holdQueue"])
                guard let decisions = explanation["decisions"] as? [[String: Any]], decisions.count <= 2,
                      let queue = explanation["holdQueue"] as? [String: Any] else { throw InvalidReply() }
                for decision in decisions {
                    try keys(decision, required: ["phase", "action", "outcome"])
                    try strings(decision, ["phase", "action", "outcome"])
                }
                try keys(queue, required: ["state"], optional: ["phases"])
                guard queue["state"] is String else { throw InvalidReply() }
                if let phases = queue["phases"] {
                    guard let phases = phases as? [String], phases.count <= 2 else { throw InvalidReply() }
                }
            }
            try number(root["version"], integer: true)
            try boolean(root["truncated"])
            guard let rows = root["rows"] as? [[String: Any]], rows.count <= 1 else { throw InvalidReply() }
            for row in rows {
                try keys(row, required: ["id", "method", "state", "mocked", "mapped", "streamed", "sequence"],
                         optional: ["status", "milliseconds"])
                try strings(row, ["id", "method", "state"])
                for flag in ["mocked", "mapped", "streamed"] { try boolean(row[flag]) }
                try number(row["sequence"], integer: true)
                if let status = row["status"] { try number(status, integer: true) }
                if let elapsed = row["milliseconds"] { try number(elapsed, integer: false) }
            }

            // Foundation collapses duplicate keys. The bounded parser checks
            // every object before the transport decodes or emits any payload.
            var json = HARJSON(preview: String(decoding: data, as: UTF8.self))
            try json.object(Set(root.keys)) { json, key in
                switch key {
                case "scope":
                    try json.object(["host", "state", "session", "mode", "expiresIn", "field", "tlsFailure", "hostInspectionActive"]) {
                        try $0.skipValue(); _ = $1
                    }
                case "rows":
                    try json.array { json in
                        try json.object(["id", "method", "state", "mocked", "mapped", "streamed", "sequence", "status", "milliseconds"]) {
                            try $0.skipValue(); _ = $1
                        }
                    }
                case "explanation":
                    // Count the received value, including its original escaping
                    // and internal whitespace, rather than a compact re-encoding.
                    var start = json.offset
                    while start < data.count, [9, 10, 13, 32].contains(data[data.startIndex + start]) { start += 1 }
                    try json.object(["decisions", "holdQueue"]) { json, key in
                        if key == "decisions" {
                            try json.array { json in
                                try json.object(["phase", "action", "outcome"]) { try $0.skipValue(); _ = $1 }
                            }
                        } else {
                            try json.object(["state", "phases"]) { try $0.skipValue(); _ = $1 }
                        }
                    }
                    guard json.offset - start <= 2048 else { throw InvalidReply() }
                default: try json.skipValue()
                }
            }
            try json.verifyEnd()
        } catch { throw InvalidReply() }
    }

    static func validate(_ reply: CLIReply, id: String) throws {
        guard id.utf8.count == 36, UUID(uuidString: id) != nil,
              reply.version == 1, reply.cursor == nil, reply.value == nil, !reply.truncated,
              reply.run == nil, reply.operation == nil, reply.offer == nil else { throw InvalidReply() }
        if let error = reply.error {
            guard reply.scope == nil, reply.rows.isEmpty, reply.explanation == nil,
                  ["denied", "expired", "staleSession", "notFound", "invalidRequest", "unsupportedVersion"].contains(error) else {
                throw InvalidReply()
            }
            return
        }
        guard let scope = reply.scope, scope.mode == "allApps", ["live", "paused"].contains(scope.state),
              scope.captureControl == nil, scope.runOrigin == nil,
              reply.rows.count == 1, let row = reply.rows.first, row.app == nil, row.replayOf == nil,
              let explanation = reply.explanation, explanation.isValid,
              let encoded = try? JSONEncoder().encode(explanation), encoded.count <= 2048,
              row.method != "TLS" || (explanation.decisions.isEmpty && explanation.holdQueue.state == .unavailable) else {
            throw InvalidReply()
        }
        // Reuse the existing canonical host, session and row consistency rules;
        // their raw allowlist remains unchanged and is not used for this action.
        do { try CLIDoctor.validate(reply, id: id) }
        catch { throw InvalidReply() }
    }

    private static func keys(_ object: [String: Any], required: Set<String>, optional: Set<String> = []) throws {
        let actual = Set(object.keys)
        guard required.isSubset(of: actual), actual.isSubset(of: required.union(optional)),
              !object.values.contains(where: { $0 is NSNull }) else { throw InvalidReply() }
    }

    private static func strings(_ object: [String: Any], _ names: [String]) throws {
        for name in names where object[name] != nil {
            guard object[name] is String else { throw InvalidReply() }
        }
    }

    private static func boolean(_ value: Any?) throws {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw InvalidReply() }
    }

    private static func number(_ value: Any?, integer: Bool) throws {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, !integer || value.doubleValue.rounded() == value.doubleValue else { throw InvalidReply() }
    }
}
