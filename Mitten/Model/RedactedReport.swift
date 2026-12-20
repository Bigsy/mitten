import Foundation

/// A diagnostic document contains only the evidence enumerated here. The file and its viewer
/// share this value; neither is given a TrafficFlow or a body reader.
struct RedactedReport: Equatable, Sendable, Codable {
    enum Format: String, Codable, Sendable {
        case redactedReport = "com.hedworth.mitten.redacted-report"
    }

    static let formatIdentifier = Format.redactedReport.rawValue
    static let currentVersion = 1
    static let rowLimit = 5_000

    enum Scope: String, Codable, Sendable { case selection, filtered }
    enum Kind: String, Codable, Sendable { case http, webSocket, opaque }
    enum Method: String, Codable, Sendable {
        case get = "GET", head = "HEAD", post = "POST", put = "PUT", delete = "DELETE"
        case connect = "CONNECT", options = "OPTIONS", trace = "TRACE", patch = "PATCH"
        case other, unknown, notApplicable
    }
    enum Outcome: String, Codable, Sendable {
        case response, error, interrupted, pending, unknown, active, closed, ended
    }
    enum Endpoint: String, Codable, Sendable { case grouped, missing, truncated, unsupported, notApplicable }

    enum CountBucket: String, Codable, Sendable {
        case unknown, zero, one, twoToFive, sixToTwenty, twentyOneToHundred, overHundred

        fileprivate init(_ value: Int?) {
            guard let value, value >= 0 else { self = .unknown; return }
            switch value {
            case 0: self = .zero
            case 1: self = .one
            case 2...5: self = .twoToFive
            case 6...20: self = .sixToTwenty
            case 21...100: self = .twentyOneToHundred
            default: self = .overHundred
            }
        }
    }

    enum SizeBucket: String, Codable, Sendable {
        case unknown, zero, under1KiB, under16KiB, under256KiB, under1MiB, oneMiBOrMore

        fileprivate init(_ value: Int64?) {
            guard let value, value >= 0 else { self = .unknown; return }
            switch value {
            case 0: self = .zero
            case 1..<1024: self = .under1KiB
            case 1024..<16384: self = .under16KiB
            case 16384..<262144: self = .under256KiB
            case 262144..<1048576: self = .under1MiB
            default: self = .oneMiBOrMore
            }
        }
    }

    enum ElapsedBucket: String, Codable, Sendable {
        case unknown, under10ms, under100ms, under1s, under10s, tenSecondsOrMore

        fileprivate init(_ milliseconds: Double?) {
            guard let milliseconds, milliseconds.isFinite, milliseconds >= 0 else { self = .unknown; return }
            switch milliseconds {
            case 0..<10: self = .under10ms
            case 10..<100: self = .under100ms
            case 100..<1000: self = .under1s
            case 1000..<10000: self = .under10s
            default: self = .tenSecondsOrMore
            }
        }
    }

    enum FieldState: String, Codable, Sendable { case complete, truncated, missing }
    struct FieldCount: Codable, Equatable, Sendable {
        let state: FieldState
        let count: CountBucket

        fileprivate init(_ headers: [Header]?, truncated: Bool?) {
            state = truncated == true ? .truncated : (headers == nil ? .missing : .complete)
            count = CountBucket(headers?.count)
        }

        fileprivate var isValid: Bool {
            switch state {
            case .complete: count != .unknown
            case .missing: count == .unknown
            case .truncated: true
            }
        }
    }

    enum Preview: String, Codable, Sendable {
        case missing, empty, text, binary, unavailable, released
        case streamText, streamBinary, streamUnavailable
    }
    enum HARRepresentation: String, Codable, Sendable { case absent, empty, text, base64, unsupported }
    enum Storage: String, Codable, Sendable { case notRecorded, complete, partial, unavailable, released }
    enum SizeBasis: String, Codable, Sendable { case unknown, reported, storedComplete, storedPrefix }

    struct Body: Codable, Equatable, Sendable {
        let preview: Preview
        let previewTruncated: Bool
        let harRepresentation: HARRepresentation?
        let storage: Storage
        let size: SizeBucket
        let sizeBasis: SizeBasis

        fileprivate init(_ message: MessageSnapshot) {
            let retained = message.retainedPreview
            // A HAR representation is not an attestation about the complete wire body; keep
            // that provenance separate even when the source preview has since been released.
            switch message.harBody {
            case .absent?: harRepresentation = .absent
            case .empty?: harRepresentation = .empty
            case .text?: harRepresentation = .text
            case .base64?: harRepresentation = .base64
            case .unsupported?: harRepresentation = .unsupported
            case nil: harRepresentation = nil
            }
            if let stream = message.effectiveStreamPreview {
                switch stream.kind {
                case .text: preview = .streamText
                case .binary: preview = .streamBinary
                default: preview = .streamUnavailable
                }
                previewTruncated = true
            } else if let retained {
                switch retained.kind {
                case .empty: preview = .empty
                case .text: preview = .text
                case .binary: preview = .binary
                case .unavailable: preview = .unavailable
                case .released: preview = .released
                }
                previewTruncated = retained.kind != .empty && retained.truncated == true
            } else {
                preview = .missing
                previewTruncated = false
            }

            if let stored = message.stored {
                if stored.released == true { storage = .released }
                else if stored.bytes <= 0 { storage = .unavailable }
                else { storage = stored.complete ? .complete : .partial }
            } else {
                storage = .notRecorded
            }

            if message.harBody != nil {
                size = SizeBucket(message.harWireBytes)
                sizeBasis = size == .unknown ? .unknown : .reported
            } else if retained?.kind == .empty {
                size = .zero
                sizeBasis = .reported
            } else if let count = retained?.byteCount, count >= 0 {
                size = SizeBucket(Int64(count))
                sizeBasis = .reported
            } else if let stored = message.stored, storage == .complete || storage == .partial {
                size = SizeBucket(Int64(stored.bytes))
                sizeBasis = storage == .complete ? .storedComplete : .storedPrefix
            } else {
                size = .unknown
                sizeBasis = .unknown
            }
        }

        fileprivate var isValid: Bool {
            guard (size == .unknown) == (sizeBasis == .unknown) else { return false }
            if sizeBasis == .storedComplete || sizeBasis == .storedPrefix {
                guard harRepresentation == nil, size != .zero,
                      storage == (sizeBasis == .storedComplete ? .complete : .partial) else { return false }
            }
            if harRepresentation == nil {
                if preview == .empty, size != .zero || sizeBasis != .reported { return false }
                if preview == .missing, sizeBasis == .reported { return false }
                if storage == .complete || storage == .partial, size == .unknown { return false }
            }
            switch preview {
            case .missing, .empty:
                return !previewTruncated
            case .streamText, .streamBinary, .streamUnavailable:
                return previewTruncated
            default:
                return true
            }
        }
    }

    struct Message: Codable, Equatable, Sendable {
        let headers: FieldCount
        let trailers: FieldCount
        let body: Body

        fileprivate init(_ message: MessageSnapshot) {
            headers = FieldCount(message.headers, truncated: message.headersTruncated)
            trailers = FieldCount(message.trailers, truncated: message.trailersTruncated)
            body = Body(message)
        }

        fileprivate var isValid: Bool { headers.isValid && trailers.isValid && body.isValid }
    }

    enum WebSocketState: String, Codable, Sendable { case unknown, active, closed, ended }
    struct WebSocket: Codable, Equatable, Sendable {
        let state: WebSocketState
        let retainedMessages: CountBucket
        let omittedMessages: CountBucket
        let payloadTruncated: Bool

        fileprivate init(_ flow: TrafficFlow) {
            guard let history = flow.webSocket else {
                state = .unknown
                retainedMessages = .unknown
                omittedMessages = .unknown
                payloadTruncated = false
                return
            }
            state = history.closed != nil ? .closed : (history.ended || flow.interrupted ? .ended : .active)
            retainedMessages = CountBucket(history.messages.count)
            omittedMessages = CountBucket(history.omitted)
            payloadTruncated = history.messages.contains(where: \.isTruncated)
        }

        fileprivate var isValid: Bool {
            if state == .unknown {
                return retainedMessages == .unknown && omittedMessages == .unknown && !payloadTruncated
            }
            return retainedMessages != .unknown && omittedMessages != .unknown
                && (retainedMessages != .zero || !payloadTruncated)
        }
    }

    struct Opaque: Codable, Equatable, Sendable {
        let sent: SizeBucket
        let received: SizeBucket

        fileprivate init(_ tunnel: FlowTunnel) {
            sent = SizeBucket(tunnel.sent)
            received = SizeBucket(tunnel.received)
        }
    }

    struct Row: Codable, Equatable, Sendable, Identifiable {
        let ordinal: Int
        let kind: Kind
        let method: Method
        let status: Int?
        let outcome: Outcome
        let endpoint: Endpoint
        let endpointGroup: Int?
        let queryCount: CountBucket
        let elapsed: ElapsedBucket
        let notePresent: Bool
        let request: Message?
        let response: Message?
        let webSocket: WebSocket?
        let opaque: Opaque?

        var id: Int { ordinal }
    }

    let format: Format
    let version: Int
    let scope: Scope
    let rows: [Row]

    init(scope: Scope, rows: [Row]) {
        format = .redactedReport
        version = Self.currentVersion
        self.scope = scope
        self.rows = rows
    }

    enum Error: LocalizedError, Equatable {
        case empty, tooManyRows, invalid

        var errorDescription: String? {
            switch self {
            case .empty: "There are no traffic rows for this report."
            case .tooManyRows: "A redacted report can contain up to 5,000 traffic rows."
            case .invalid: "The redacted report is invalid."
            }
        }
    }

    /// Call from cancellable off-main work with a frozen source array. Only endpoint equivalence
    /// uses transient source text; these keys are discarded before returning the typed document.
    static func project(_ flows: [TrafficFlow], scope: Scope) throws -> Self {
        try checkRowCount(flows.count, scope: scope)
        var groups: [Data: Int] = [:]
        var rows: [Row] = []
        rows.reserveCapacity(flows.count)
        for flow in flows {
            try Task.checkCancellation()
            let ordinal = rows.count + 1
            let elapsed = ElapsedBucket(flow.milliseconds)
            let notePresent = flow.note?.isEmpty == false
            if let tunnel = flow.tunnel {
                let outcome: Outcome
                switch tunnel.state {
                case "open": outcome = flow.interrupted ? .ended : .active
                case "closed": outcome = .closed
                case "error": outcome = .error
                default: outcome = .unknown
                }
                rows.append(Row(ordinal: ordinal, kind: .opaque, method: .notApplicable,
                                status: nil, outcome: outcome, endpoint: .notApplicable,
                                endpointGroup: nil, queryCount: .unknown, elapsed: elapsed,
                                notePresent: notePresent, request: nil, response: nil,
                                webSocket: nil, opaque: Opaque(tunnel)))
                continue
            }
            let kind: Kind = isWebSocket(flow) ? .webSocket : .http
            let status = flow.status.flatMap { (100...599).contains($0) ? $0 : nil }
            let outcome: Outcome
            if flow.error != nil { outcome = .error }
            else if flow.interrupted { outcome = .interrupted }
            else if status != nil { outcome = .response }
            else if flow.status == nil, !flow.missingHARResponse, flow.ended == nil, flow.started?.isFinite == true {
                outcome = .pending
            } else { outcome = .unknown }

            let target = endpoint(for: flow, groups: &groups)
            rows.append(Row(ordinal: ordinal, kind: kind, method: method(for: flow), status: status,
                            outcome: outcome, endpoint: target.state, endpointGroup: target.group,
                            queryCount: target.query, elapsed: elapsed, notePresent: notePresent,
                            request: Message(flow.request), response: Message(flow.response),
                            webSocket: kind == .webSocket ? WebSocket(flow) : nil, opaque: nil))
        }
        let report = Self(scope: scope, rows: rows)
        try report.validate()
        try Task.checkCancellation()
        return report
    }

    /// An actual retained history is conclusive. Otherwise HTTP 101 needs WebSocket
    /// evidence, and an explicit response Upgrade takes precedence over a request or URL.
    private static func isWebSocket(_ flow: TrafficFlow) -> Bool {
        if flow.webSocket != nil { return true }
        guard flow.status == 101, TrafficProtocolFilter.webSocket.matches(flow),
              flow.response.headersTruncated != true else { return false }
        switch upgradeEvidence(flow.response.headers) {
        case .webSocket: return true
        case .otherOrMixed: return false
        case .absent: break
        }
        // Sec-WebSocket-Accept is response-side evidence even if Upgrade is absent from
        // the stored fields. Otherwise avoid inferring a protocol from incomplete or mixed requests.
        if flow.response.headers?.contains(where: { $0.name.caseInsensitiveCompare("Sec-WebSocket-Accept") == .orderedSame }) == true {
            return true
        }
        return flow.request.headersTruncated != true && !flow.urlTruncated
            && upgradeEvidence(flow.request.headers) != .otherOrMixed
    }

    private enum UpgradeEvidence: Equatable { case absent, webSocket, otherOrMixed }

    private static func upgradeEvidence(_ headers: [Header]?) -> UpgradeEvidence {
        var evidence = UpgradeEvidence.absent
        for header in headers ?? [] where header.name.caseInsensitiveCompare("Upgrade") == .orderedSame {
            let protocols = header.value.split(separator: ",", omittingEmptySubsequences: false)
            guard !protocols.isEmpty, protocols.allSatisfy({
                $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("websocket") == .orderedSame
            }) else { return .otherOrMixed }
            evidence = .webSocket
        }
        return evidence
    }

    private static func method(for flow: TrafficFlow) -> Method {
        guard let method = flow.method, !flow.methodTruncated,
              method.utf8.count <= MessageLimits.method, Header.isToken(method) else { return .unknown }
        switch method {
        case "GET": return .get
        case "HEAD": return .head
        case "POST": return .post
        case "PUT": return .put
        case "DELETE": return .delete
        case "CONNECT": return .connect
        case "OPTIONS": return .options
        case "TRACE": return .trace
        case "PATCH": return .patch
        default: return .other
        }
    }

    /// Use byte-for-byte equality of a supported absolute HTTP(S) target with the query removed.
    /// No normalization of path, authority, escaping or case can accidentally conflate two targets.
    private static func endpoint(for flow: TrafficFlow, groups: inout [Data: Int])
        -> (state: Endpoint, group: Int?, query: CountBucket) {
        if flow.urlTruncated { return (.truncated, nil, .unknown) }
        guard let raw = flow.url, !raw.isEmpty else { return (.missing, nil, .unknown) }
        guard raw.utf8.count <= MessageLimits.url, SavedRule.Match.validExactURL(raw),
              let url = URL(string: raw, encodingInvalidCharacters: false),
              url.host != nil, url.user == nil, url.password == nil else { return (.unsupported, nil, .unknown) }
        let bytes = raw.utf8
        let separator = bytes.firstIndex(of: 63) ?? bytes.endIndex
        let key = Data(bytes[..<separator])
        let group = groups[key] ?? groups.count + 1
        groups[key] = group

        // Count nonempty ampersand-delimited query components without decoding any of them.
        var count = 0
        var inComponent = false
        if separator != bytes.endIndex {
            for byte in bytes[bytes.index(after: separator)...] {
                if byte == 38 { inComponent = false }
                else if !inComponent {
                    inComponent = true
                    count += 1
                    if count > 100 { break }
                }
            }
        }
        return (.grouped, group, CountBucket(count))
    }

    private static func checkRowCount(_ count: Int, scope: Scope) throws {
        guard count > 0 else { throw Error.empty }
        guard count <= rowLimit else { throw Error.tooManyRows }
        guard scope != .selection || count == 1 else { throw Error.invalid }
    }

    /// The file layer also enforces canonical encoding and independent byte limits. This check
    /// confines all integers to their contract and rejects contradictory shapes and group labels.
    func validate() throws {
        guard format == .redactedReport, version == Self.currentVersion else { throw Error.invalid }
        try Self.checkRowCount(rows.count, scope: scope)
        var groupCount = 0
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            guard row.ordinal == index + 1, row.status.map({ (100...599).contains($0) }) ?? true else { throw Error.invalid }
            if row.endpoint == .grouped {
                guard let group = row.endpointGroup, (1...groupCount + 1).contains(group),
                      row.queryCount != .unknown else { throw Error.invalid }
                groupCount = max(groupCount, group)
            } else {
                guard row.endpointGroup == nil, row.queryCount == .unknown else { throw Error.invalid }
            }
            if row.kind == .opaque {
                guard row.endpoint == .notApplicable, row.method == .notApplicable,
                      row.status == nil, row.request == nil, row.response == nil,
                      row.webSocket == nil, row.opaque != nil,
                      [.active, .closed, .ended, .error, .unknown].contains(row.outcome) else { throw Error.invalid }
            } else {
                guard row.endpoint != .notApplicable, row.method != .notApplicable, row.opaque == nil,
                      row.request?.isValid == true, row.response?.isValid == true,
                      [.response, .error, .interrupted, .pending, .unknown].contains(row.outcome),
                      row.outcome != .response || row.status != nil,
                      row.outcome != .pending || (row.status == nil && row.elapsed == .unknown),
                      row.outcome != .unknown || row.status == nil else { throw Error.invalid }
                if row.kind == .webSocket {
                    guard row.webSocket?.isValid == true,
                          row.webSocket?.state != .unknown || row.status == 101 else { throw Error.invalid }
                } else {
                    guard row.webSocket == nil else { throw Error.invalid }
                }
            }
        }
    }
}
