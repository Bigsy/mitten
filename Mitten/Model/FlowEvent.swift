import Foundation

struct Header: Codable, Equatable, Sendable {
    let name: String
    let value: String

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    init(from decoder: Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        name = try pair.decode(String.self)
        value = try pair.decode(String.self)
        guard pair.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: pair, debugDescription: "Expected a header pair")
        }
    }

    func encode(to encoder: Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(name)
        try pair.encode(value)
    }
}

struct BodyPreview: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case text, empty, binary, unavailable, released
    }

    static let limit = 64 * 1024

    var kind: Kind
    var text: String? = nil
    var truncated: Bool? = nil
    var mime: String? = nil
    var byteCount: Int? = nil
    // Explicit engine attestation: complete text whose UTF-8 bytes equal the wire body.
    var replayUTF8: Bool? = nil
    /// The selected Content-Type when the message may lack its full headers: a stream preview or
    /// a buffered preview with duplicate declarations.
    var contentType: String? = nil

    var size: Int { text?.utf8.count ?? 0 }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Body revisions preserve the Unicode scalar spelling that was captured.
        lhs.kind == rhs.kind && lhs.truncated == rhs.truncated && lhs.mime == rhs.mime
            && lhs.byteCount == rhs.byteCount && lhs.replayUTF8 == rhs.replayUTF8 && lhs.contentType == rhs.contentType
            && sameText(lhs.text, rhs.text)
    }

    private static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        guard var lhs, var rhs else { return lhs == nil && rhs == nil }
        return lhs.withUTF8 { left in
            rhs.withUTF8 { right in
                left.count == right.count && (left.baseAddress == right.baseAddress || left.elementsEqual(right))
            }
        }
    }

    var label: String? {
        switch kind {
        case .text: truncated == true ? "Preview truncated" : nil
        case .empty: "Empty body"
        case .binary: "Binary body" + (byteCount.map { " · \($0.formatted()) bytes" } ?? "")
        case .unavailable: "Body preview unavailable"
        case .released: "Preview released"
        }
    }
}

struct MessageSnapshot: Codable, Equatable, Sendable {
    enum HARBody: String, Codable, Sendable {
        case absent, empty, text, base64, unsupported

        var note: String {
            switch self {
            case .absent: "No body representation supplied in the HAR."
            case .empty: "Empty HAR representation · wire completeness unknown"
            case .text, .base64: "HAR body representation · wire completeness unknown"
            case .unsupported: "HAR body representation unavailable · unsupported encoding"
            }
        }
    }

    var headers: [Header]? = nil
    var body: BodyPreview? = nil
    var headersTruncated: Bool? = nil
    /// Trailer fields sent after the body, such as gRPC's grpc-status, bounded as headers are.
    var trailers: [Header]? = nil
    var trailersTruncated: Bool? = nil
    var replayUnsupported: String? = nil
    /// The body kept on disk, from a stored event, local send or imported v2 capture.
    @Boxed var stored: StoredBody? = nil
    /// The first chunks of a streamed body, from `preview` events: shown while the body arrives and until
    /// its complete body loads. Kept apart from `body`, so HAR export, replay and mocks see exactly what
    /// they saw before streamed bodies had previews. Kept separately in v2 captures.
    @Boxed var streamPreview: BodyPreview? = nil
    /// For HAR messages, storage and previews describe a supplied representation. Only the
    /// archive's separate bodySize field can describe its reported wire size.
    var harBody: HARBody? = nil
    var harWireBytes: Int64? = nil

    var effectiveStreamPreview: BodyPreview? {
        guard let stream = streamPreview else { return nil }
        if let body, body.kind != .unavailable || stream.kind == .unavailable { return nil }
        return stream
    }

    var retainedPreview: BodyPreview? { effectiveStreamPreview ?? body }

    mutating func merge(_ latest: Self?) {
        guard let latest else { return }
        if let headers = latest.headers {
            self.headers = headers
            headersTruncated = latest.headersTruncated
        }
        if let trailers = latest.trailers {
            self.trailers = trailers
            trailersTruncated = latest.trailersTruncated
        }
        body = latest.body ?? body
        replayUnsupported = latest.replayUnsupported ?? replayUnsupported
        streamPreview = latest.streamPreview ?? streamPreview
        // A preview can arrive after its stored record; it never replaces the record.
        stored = latest.stored ?? stored
    }
}

/// Where a breakpoint holds a flow: before its request goes upstream, or before its response reaches the client.
enum PausePhase: String, Codable, Sendable {
    case request, response
}

struct BreakpointMessage: Codable, Equatable, Sendable {
    let method: String
    let url: String
    var status: Int? = nil
    var headers: [Header]? = nil
    var body: String? = nil
    var bodyProblem: String? = nil
    var problem: String? = nil
}

struct BreakpointHold: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let session: String
        let flow: String
        let phase: PausePhase
    }

    let id: ID
    let message: BreakpointMessage
    let expires: Double
}

struct BreakpointEdits: Encodable, Sendable {
    var method: String? = nil
    var url: String? = nil
    var status: Int? = nil
    let headers: [Header]
    var body: String? = nil
}

enum BreakpointAction {
    case resume(BreakpointEdits?)
    case abort
}

/// Observed timestamps for one HTTP exchange, in Unix seconds. Missing milestones carry no evidence.
struct RequestTiming: Codable, Equatable, Sendable {
    enum Connection: String, Codable, Sendable {
        case new, reused
    }

    let requestEnd: Double?
    let responseStart: Double?
    let responseEnd: Double?
    let connectStart: Double?
    let tcpEstablished: Double?
    let tlsEstablished: Double?
    let connection: Connection?
    /// Whether the observed upstream socket used TLS, independent of the client URL scheme.
    let upstreamTLS: Bool?

    init(requestEnd: Double? = nil, responseStart: Double? = nil, responseEnd: Double? = nil,
         connectStart: Double? = nil, tcpEstablished: Double? = nil, tlsEstablished: Double? = nil,
         connection: Connection? = nil, upstreamTLS: Bool? = nil) {
        self.requestEnd = Self.timestamp(requestEnd)
        self.responseStart = Self.timestamp(responseStart)
        self.responseEnd = Self.timestamp(responseEnd)
        self.connectStart = Self.timestamp(connectStart)
        self.tcpEstablished = Self.timestamp(tcpEstablished)
        self.tlsEstablished = Self.timestamp(tlsEstablished)
        self.connection = connection
        self.upstreamTLS = upstreamTLS
    }

    // Optional evidence must never invalidate an otherwise usable event or recording. Discard
    // malformed fields independently and ignore future, unrecognized connection classifications.
    init(from decoder: Decoder) {
        let fields = try? decoder.container(keyedBy: CodingKeys.self)
        self.init(requestEnd: try? fields?.decode(Double.self, forKey: .requestEnd),
                  responseStart: try? fields?.decode(Double.self, forKey: .responseStart),
                  responseEnd: try? fields?.decode(Double.self, forKey: .responseEnd),
                  connectStart: try? fields?.decode(Double.self, forKey: .connectStart),
                  tcpEstablished: try? fields?.decode(Double.self, forKey: .tcpEstablished),
                  tlsEstablished: try? fields?.decode(Double.self, forKey: .tlsEstablished),
                  connection: try? fields?.decode(Connection.self, forKey: .connection),
                  upstreamTLS: try? fields?.decode(Bool.self, forKey: .upstreamTLS))
    }

    private static func timestamp(_ value: Double?) -> Double? {
        value.flatMap { (0..<253_402_300_800).contains($0) ? $0 : nil }
    }

    private var milestoneCount: Int {
        [requestEnd, responseStart, responseEnd, connectStart, tcpEstablished, tlsEstablished]
            .compactMap { $0 }.count
    }

    var hasEvidence: Bool { milestoneCount > 0 || connection != nil || upstreamTLS != nil }
    /// Bounded metadata charge, including JSON field names and timestamp representations.
    var retainedBytes: Int {
        16 + milestoneCount * 48 + (connection == nil ? 0 : 24) + (upstreamTLS == nil ? 0 : 24)
    }
}

struct FlowEvent: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case ready, request, response, error, diagnostic, projectTrace
        // The engine control channel. These never become traffic rows.
        case paused, released, answer
        // Complete bodies the engine has finished writing to the spool.
        case stored
        // The start of a streamed body, sent while it is still arriving. It never ends a flow.
        case preview
        // A TCP connection the engine relays without decrypting (capture everything): a tunnel row.
        case tunnel
        // Messages after an HTTP upgrade, and the transient controls for one connection.
        case websocket, websocketControl
    }

    /// Who made a connection, as the extension verified it (capture everything).
    struct Origin: Codable, Equatable, Sendable {
        var pid: Int32? = nil
        var pidVersion: UInt32? = nil
        var path: String? = nil
        var signingID: String? = nil
        var team: String? = nil
        var grant: String? = nil
        var policyRevision: Int? = nil
        var flowID: String? = nil
    }

    /// The engine's own upstream socket, once connected.
    struct Upstream: Codable, Equatable, Sendable {
        let local: String
        let remote: String
    }

    var v = 1
    let sessionID: String
    let type: Kind
    var flowID: String? = nil
    var method: String? = nil
    var methodTruncated: Bool? = nil
    var url: String? = nil
    var urlTruncated: Bool? = nil
    var started: Double? = nil
    var ended: Double? = nil
    var status: Int? = nil
    var statusReason: String? = nil
    var reason: String? = nil
    var request: MessageSnapshot? = nil
    var response: MessageSnapshot? = nil
    var category: String? = nil
    var host: String? = nil
    var developmentMockBinding: String? = nil
    /// Wire name established by saved mocks. Request breakpoints use the same routing evidence.
    var anyAppMockEligible: Bool? = nil
    var anyAppResponseBreakpointEligible: Bool? = nil
    var mapRemoteBinding: String? = nil
    var anyAppMapRemoteEligible: Bool? = nil
    var anyAppSimulationEligible: Bool? = nil
    var ruleExecutablePath: String? = nil
    var mappedOrigin: String? = nil
    var mappedPath: String? = nil
    var mocked: Bool? = nil
    var ruleDecision: RuleDecision.EventField? = nil
    var rewriteEvidence: RewriteEvidence.EventField? = nil
    var simulationEvidence: NetworkSimulation.EventField? = nil
    var simulationAttempt: NetworkSimulation.AttemptField? = nil
    /// The engine forwarded the request body while it was still arriving, bypassing request breakpoints and mocks.
    /// Set on the completion `request` event and the `error` event, and on the headers event when already known.
    var requestStreamed: Bool? = nil
    // An answer carries the command's ID, or none when the engine could not read one.
    var id: String? = nil
    var ok: Bool? = nil
    var error: String? = nil
    var phase: PausePhase? = nil
    var expires: Double? = nil
    var hold: BreakpointMessage? = nil
    // `ready`: the spool protocol the engine is writing, absent when it keeps previews only.
    var spool: Int? = nil
    // `ready`: the provider confirmed it understands scoped localhost routes.
    var scopedLocalhost: Bool? = nil
    // `ready`: the provider confirmed it can route watched localhost ports.
    var watchedPorts: Bool? = nil
    // `ready`: explicit local project mode and its bound ingress port.
    var mode: String? = nil
    var listenerPort: UInt16? = nil
    var projectConnection: String? = nil
    var projectPeer: String? = nil
    // `stored`: at most 64 bodies.
    var bodies: [StoredRecord]? = nil
    // Capture everything: every flow event's origin and destination; tunnel rows' fields.
    var origin: Origin? = nil
    var source: String? = nil
    /// Ephemeral correlation from an admitted proxy listener CONNECT.
    var clientRunMarker: String? = nil
    var peer: String? = nil
    var destination: String? = nil
    var upstream: Upstream? = nil
    var state: String? = nil
    var `protocol`: String? = nil
    var key: String? = nil
    var port: Int? = nil
    var sni: String? = nil
    var alpn: [String]? = nil
    var sent: Int64? = nil
    var received: Int64? = nil
    var webSocket: WebSocketEvent? = nil
    var timing: RequestTiming? = nil
    var streamWindow: StreamWindow? = nil
    var streamEnd: StreamEnd? = nil
    #if DEBUG
    var fixtureOrdinal: Int? = nil
    #endif

    var observedRuleDecision: RuleDecision? {
        guard let decision = ruleDecision?.decision, decision.isValid else { return nil }
        let valid: Bool
        switch decision.action {
        case .simulation:
            guard let settings = simulationEvidence?.value, (try? settings.validate()) != nil,
                  settings.matches(decision.outcome),
                  settings.matchesAttempt(simulationAttempt, outcome: decision.outcome) else { return nil }
            switch decision.outcome {
            case .offline:
                valid = type == .response && status == 503
            case .timedOut, .dropped:
                valid = type == .error
            default:
                valid = type == .request || type == .response || type == .error
            }
        case .rewrite:
            valid = type == (decision.phase == .request ? .request : .response)
        case .mock:
            valid = type == .response || type == .error
        case .mapRemote:
            valid = type == .error || (decision.outcome != .failed && (type == .request || type == .response))
        case .breakpoint:
            valid = phase == decision.phase && type == (decision.outcome == .held ? .paused : .released)
        }
        return valid ? decision : nil
    }

    var isValid: Bool {
        guard v == 1 else { return false }
        if let streamWindow, type != .preview || !streamWindow.isValid { return false }
        if let streamEnd, (type != .response && type != .error) || !streamEnd.isValid { return false }
        if type == .ready || type == .diagnostic { return true }
        if type == .projectTrace {
            return category?.isEmpty == false && (category?.utf8.count ?? 0) <= 40
                && projectConnection?.isEmpty == false && (projectConnection?.utf8.count ?? 0) <= 80
        }
        if type == .answer {
            guard let ok else { return false }
            guard let id else { return !ok }
            return !id.isEmpty && id.utf8.count <= 128
        }
        if type == .stored {
            guard let bodies, (1...64).contains(bodies.count) else { return false }
            return bodies.allSatisfy(\.isValid)
        }
        guard let flowID, !flowID.isEmpty, flowID.utf8.count <= MessageLimits.flowID else { return false }
        if type == .websocket { return webSocket?.isValid == true }
        if type == .websocketControl {
            switch state {
            case "armed", "idle": return webSocket == nil && expires == nil
            case "held":
                return webSocket?.isData == true && webSocket?.isValid == true
                    && expires.map(WebSocketEvent.isValidTimestamp) == true
            default: return false
            }
        }
        for snapshot in [request, response].compactMap({ $0 }) {
            if let body = snapshot.body, body.size > BodyPreview.limit
                || (body.kind == .text) != (body.text != nil) {
                return false
            }
            if let headers = snapshot.headers,
               headers.count > MessageLimits.headerCount
                || headers.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count }) > MessageLimits.headerBytes {
                return false
            }
        }
        switch type {
        case .response: return status.map { (100...999).contains($0) } ?? false
        case .error: return reason?.isEmpty == false
        case .paused: return phase != nil
        case .released: return phase != nil && reason?.isEmpty == false
        case .tunnel:
            return ["open", "classified", "discard", "update", "closed", "error"].contains(state ?? "") && (sent ?? 0) >= 0 && (received ?? 0) >= 0
                && (key?.utf8.count ?? 0) <= 1024 && (alpn?.count ?? 0) <= 16
        case .preview:
            // The start of a body: text, binary, or not decodable yet. Never empty or released.
            let bodies = [request?.body, response?.body].compactMap { $0 }
            return (streamWindow != nil || !bodies.isEmpty) && bodies.allSatisfy { [.text, .binary, .unavailable].contains($0.kind) }
        default: return true
        }
    }
}

enum EventFrame: Sendable {
    case event(FlowEvent)
    case invalid
}

struct FrameReader {
    static let limit = 512 * 1024

    private var partial = Data()
    private var discarding = false
    private let decoder = JSONDecoder()

    mutating func feed(_ bytes: Data) -> [EventFrame] {
        var output: [EventFrame] = []
        consume(bytes) { frame, _ in
            output.append(frame)
            return true
        }
        return output
    }

    mutating func consume(_ bytes: Data, _ accept: (EventFrame, Int) -> Bool) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let newline = bytes[start...].firstIndex(of: 10)
            let end = newline ?? bytes.endIndex
            if !discarding {
                if partial.count + end - start > Self.limit {
                    partial.removeAll(keepingCapacity: false)
                    discarding = true
                    guard accept(.invalid, 1) else { return }
                } else {
                    partial.append(contentsOf: bytes[start..<end])
                }
            }
            guard newline != nil else { break }
            if !discarding {
                let frame: EventFrame
                if let event = try? decoder.decode(FlowEvent.self, from: partial), event.isValid {
                    frame = .event(event)
                } else {
                    frame = .invalid
                }
                let size = partial.count + 1
                partial.removeAll(keepingCapacity: true)
                guard accept(frame, size) else { return }
            }
            discarding = false
            start = end + 1
        }
    }

    var hasIncompleteFrame: Bool { !partial.isEmpty }
}
