import Foundation

struct TargetLabel: Codable, Equatable, Sendable {
    let name: String
    let pid: Int32
    var appIdentity: String? = nil
    /// Capture everything: the verified executable path, and whether it is an Apple system process.
    var path: String? = nil
    var system: Bool? = nil

    var processName: String? { path?.split(separator: "/").last.map(String.init) }
}

/// A connection the engine relayed without decrypting it: one row per connection (capture everything).
struct FlowTunnel: Codable, Equatable, Sendable {
    static let states: Set<String> = ["open", "closed", "error"]
    /// The domain key: the TLS SNI, else the destination address.
    var key: String
    var port: Int?
    var sni: String?
    var alpn: [String]?
    /// Relay bytes, TLS records included: from the app, and to it.
    var sent: Int64 = 0
    var received: Int64 = 0
    /// open, closed or error. An open tunnel in a stopped or saved capture is also interrupted: Ended.
    var state = "open"
    /// Where the app was connecting, as the extension gave it, and the engine's own upstream socket.
    var destination: String? = nil
    var upstreamLocal: String? = nil
    var upstreamRemote: String? = nil
}

struct TrafficFlow: Codable, Identifiable, Equatable, Sendable {
    static let noteByteLimit = 2 * 1024

    struct NativeTunnel: Equatable, Sendable {
        let session: String
        let origin: FlowEvent.Origin?
    }

    struct DevelopmentMockEvidence: Equatable, Sendable {
        let session: String
        let binding: String
    }

    struct RuleExecutable: Equatable, Sendable {
        let session: String
        let path: String
    }

    let id: String
    var method: String?
    var mocked: Bool?
    var methodTruncated = false
    var url: String?
    var urlTruncated = false
    var copyableURL: String? { urlTruncated ? nil : url }
    var started: Double?
    var ended: Double?
    var status: Int?
    var statusReason: String?
    var error: String?
    var interrupted = false
    var request = MessageSnapshot()
    var response = MessageSnapshot()
    var origin: TargetLabel?
    var source: String? = nil
    var isLocallySent = false
    var replayOf: String?
    var appScope: TrafficScope?
    var domainScope: TrafficScope?
    @Boxed var tunnel: FlowTunnel? = nil
    @Boxed var nativeTunnel: NativeTunnel? = nil
    @Boxed var developmentMock: DevelopmentMockEvidence? = nil
    var anyAppRuleSession: String? = nil
    var anyAppResponseBreakpointSession: String? = nil
    @Boxed var mapRemoteEvidence: DevelopmentMockEvidence? = nil
    var anyAppMapRemoteSession: String? = nil
    private(set) var anyAppSimulationSession: String? = nil
    @Boxed var ruleExecutable: RuleExecutable? = nil
    var mappedOrigin: String? = nil
    var mappedPath: String? = nil
    @Boxed private(set) var ruleDecisions: RuleDecisions? = nil
    // Only the fixed rule classification belongs in native recordings.
    @Boxed var rewriteEvidence: RewriteEvidence? = nil
    // The settings and outcome are live evidence from the engine.
    @Boxed private(set) var simulationEvidence: NetworkSimulation? = nil
    private(set) var simulationAttempt: Int? = nil
    var destination: String? = nil
    var note: String? = nil
    /// Sticky once any event says so: the request body went upstream while it arrived. Nil when it did not,
    /// so a capture of rows that never streamed is written as before.
    var requestStreamed: Bool? = nil
    @Boxed var webSocket: WebSocketHistory? = nil
    @Boxed var timing: RequestTiming? = nil

    // Native recordings do not carry live rule eligibility or simulation settings.
    private enum CodingKeys: String, CodingKey {
        case id, method, mocked, methodTruncated, url, urlTruncated, started, ended, status
        case statusReason, error, interrupted, request, response, origin, source, isLocallySent, replayOf, appScope, domainScope, tunnel, note
        case requestStreamed, ruleDecisions, webSocket, timing
    }

    func appNames(target: TargetLabel?) -> [String] {
        if appScope == .mitten { return ["Mitten"] }
        return [target?.name, origin?.name].compactMap { $0 }
    }

    var importedFromHAR: Bool { request.harBody != nil || response.harBody != nil }
    var missingHARResponse: Bool { importedFromHAR && status == nil }
    var canAttachWebSocketHistory: Bool {
        status == 101 && tunnel == nil && !isLocallySent && replayOf == nil && !importedFromHAR
    }

    var isPending: Bool {
        // A tunnel has no status: it is pending while open.
        if let tunnel { return tunnel.state == "open" && !interrupted }
        return status == nil && error == nil && !interrupted && !missingHARResponse
    }
    var isFailed: Bool { (status.map { (400...599).contains($0) } ?? false) || error != nil }
    var streamPreviewSize: Int { (request.streamPreview?.size ?? 0) + (response.streamPreview?.size ?? 0) }
    /// The exchange broke rather than answered: a transport error, or an interruption before any status.
    /// A tunnel that was still open when capture stopped ended normally.
    var isErrored: Bool { error != nil || (status == nil && interrupted && tunnel == nil) }
    var wallElapsedSeconds: Double? {
        guard let started, let ended, started.isFinite, ended.isFinite, ended >= started else { return nil }
        let elapsed = ended - started
        return (elapsed * 1000).isFinite ? elapsed : nil
    }
    var milliseconds: Double? { wallElapsedSeconds.map { $0 * 1000 } }
    var duration: String {
        guard let milliseconds else { return "—" }
        return "\(milliseconds.formatted(.number.precision(.fractionLength(0)))) ms"
    }
    var statusText: String {
        if let tunnel {
            switch tunnel.state {
            case "closed": return "Closed"
            case "error": return "Error"
            default: return interrupted ? "Ended" : "Active"
            }
        }
        if let status { return String(status) }
        if missingHARResponse { return "No response" }
        if error != nil { return "Error" }
        if interrupted { return "Interrupted" }
        return "…"
    }
    var detailStatus: String {
        if let status, let statusReason, !statusReason.isEmpty { return "\(status) \(statusReason)" }
        return statusText
    }
    var hasPreparedMock: Bool {
        guard let ruleDecisions else { return mocked == true }
        return ruleDecisions.request?.outcome == .prepared
    }
    var urlParts: (host: String, path: String) {
        guard let url else { return ("—", "") }
        let value = url.range(of: "://").map { url[$0.upperBound...] } ?? url[...]
        guard let split = value.firstIndex(where: { "/?#".contains($0) }) else { return (String(value), "") }
        return (String(value[..<split]), String(value[split...]))
    }

    func canSeedAnyAppBreakpoint(_ phase: PausePhase, in session: String?) -> Bool {
        guard let session else { return false }
        switch phase {
        case .request: return anyAppRuleSession == session
        case .response: return anyAppResponseBreakpointSession == session
        }
    }

    func ruleExecutablePath(in session: String?) -> String? {
        guard let ruleExecutable, ruleExecutable.session == session else { return nil }
        return ruleExecutable.path
    }

    func canSeedSimulation(in session: String?) -> Bool {
        guard let session, anyAppSimulationSession == session, tunnel == nil, webSocket == nil, status != 101,
              !isLocallySent, replayOf == nil, !importedFromHAR,
              let method, !methodTruncated, method.caseInsensitiveCompare("CONNECT") != .orderedSame,
              method.utf8.count <= MessageLimits.method, Header.isToken(method),
              let url = copyableURL, url.utf8.count <= MessageLimits.url else { return false }
        return SavedRule.Match.validExactURL(url)
    }

    mutating func apply(_ event: FlowEvent, origin: TargetLabel?) {
        if event.source == "proxyListener" { source = "proxyListener" }
        recordRuleDecision(event)
        if event.anyAppMockEligible == true { anyAppRuleSession = event.sessionID }
        if event.anyAppResponseBreakpointEligible == true { anyAppResponseBreakpointSession = event.sessionID }
        if let binding = event.developmentMockBinding {
            developmentMock = DevelopmentMockEvidence(session: event.sessionID, binding: binding)
        }
        if let binding = event.mapRemoteBinding {
            mapRemoteEvidence = DevelopmentMockEvidence(session: event.sessionID, binding: binding)
        }
        if event.anyAppMapRemoteEligible == true { anyAppMapRemoteSession = event.sessionID }
        if event.type == .request, event.anyAppSimulationEligible == true { anyAppSimulationSession = event.sessionID }
        if let path = event.ruleExecutablePath, SavedRule.validExecutablePath(path) {
            ruleExecutable = .init(session: event.sessionID, path: path)
        }
        mappedOrigin = event.mappedOrigin ?? mappedOrigin
        mappedPath = event.mappedPath ?? mappedPath
        destination = event.destination ?? destination
        mocked = event.mocked ?? mocked
        if event.requestStreamed == true { requestStreamed = true }
        method = event.method ?? method
        methodTruncated = event.methodTruncated ?? methodTruncated
        if let candidate = event.url {
            let truncated = event.urlTruncated == true
            if !truncated || url == nil || (urlTruncated && candidate.utf8.count > (url?.utf8.count ?? 0)) {
                url = candidate
                urlTruncated = truncated
            }
        }
        started = event.started ?? started
        self.origin = origin ?? self.origin
        request.merge(event.request)
        response.merge(event.response)
        if event.type == .response || event.type == .error {
            ended = event.ended ?? ended
            status = event.status ?? status
            statusReason = event.statusReason ?? statusReason
            error = event.reason ?? error
            if event.type == .response, tunnel == nil, !isLocallySent, !importedFromHAR,
               let observed = event.timing, observed.hasEvidence, timing == nil {
                timing = observed
            }
        }
    }

    @discardableResult
    mutating func recordRuleDecision(_ event: FlowEvent) -> Bool {
        guard let decision = event.observedRuleDecision, tunnel == nil, !isLocallySent, replayOf == nil, !importedFromHAR else {
            return false
        }
        let settings = decision.action == .simulation ? event.simulationEvidence?.value : nil
        if let settings {
            guard webSocket == nil, status != 101, event.status != 101,
                  simulationEvidence.map({ $0 == settings && simulationAttempt == event.simulationAttempt?.value }) ?? true else {
                return false
            }
        }
        var decisions = ruleDecisions ?? RuleDecisions()
        guard decisions.record(decision) else { return false }
        ruleDecisions = decisions
        if let evidence = event.rewriteEvidence?.value, evidence.matches(decision) {
            rewriteEvidence = evidence
        }
        if let settings {
            simulationEvidence = settings
            simulationAttempt = event.simulationAttempt?.value
        }
        return true
    }

    mutating func discardLiveSimulation() {
        simulationEvidence = nil
        simulationAttempt = nil
        anyAppSimulationSession = nil
        guard ruleDecisions?.request?.action == .simulation else { return }
        ruleDecisions?.removeSimulation()
        if ruleDecisions?.response == nil { ruleDecisions = nil }
    }

    /// A tunnel event: the row is the connection, with its counters and state.
    mutating func applyTunnel(_ event: FlowEvent, origin: TargetLabel?) {
        if event.source == "proxyListener" { source = "proxyListener" }
        let tls = event.`protocol` == "tls"
        var tunnel = self.tunnel ?? FlowTunnel(key: event.key ?? "")
        if let key = event.key, !key.isEmpty { tunnel.key = key }
        tunnel.port = event.port ?? tunnel.port
        tunnel.sni = event.sni ?? tunnel.sni
        tunnel.alpn = event.alpn ?? tunnel.alpn
        tunnel.sent = max(tunnel.sent, event.sent ?? 0)
        tunnel.received = max(tunnel.received, event.received ?? 0)
        tunnel.destination = event.destination ?? tunnel.destination
        tunnel.upstreamLocal = event.upstream?.local ?? tunnel.upstreamLocal
        tunnel.upstreamRemote = event.upstream?.remote ?? tunnel.upstreamRemote
        let classified = event.state == "classified" && tunnel.state == "open"
        if method == nil || classified { method = tls ? "TLS" : "TCP" }
        if (url == nil || classified), !tunnel.key.isEmpty {
            url = (tls ? "https://" : "tcp://") + tunnel.key + (tunnel.port.map { ":\($0)" } ?? "")
        }
        started = started ?? event.started
        self.origin = origin ?? self.origin
        // A late update never reopens a closed connection.
        if tunnel.state == "open" {
            switch event.state {
            case "closed":
                tunnel.state = "closed"
                ended = event.ended ?? ended
            case "error":
                tunnel.state = "error"
                ended = event.ended ?? ended
                error = event.reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Connection failed"
            default:
                break
            }
        }
        self.tunnel = tunnel
    }
}

/// The recorded phase intervals on the exchange's wall clock. Connection setup and
/// reading a request can overlap, so elapsed time is reconciled against the union of spans.
struct RequestTimingWaterfall: Equatable, Sendable {
    enum Phase: String, CaseIterable, Sendable {
        case tcpConnect, tlsHandshake, requestRead, wait, responseTransfer
    }

    enum Measurement: Equatable, Sendable {
        case measured(ClosedRange<Double>, beganBeforeStart: Bool)
        case unknown
        case reused
        case notUsed
        case beforeStart
        case overlapping

        var span: ClosedRange<Double>? {
            guard case .measured(let span, _) = self else { return nil }
            return span
        }
    }

    struct Lane: Equatable, Sendable, Identifiable {
        let phase: Phase
        let measurement: Measurement
        var id: Phase { phase }
    }

    let elapsed: Double?
    let connection: RequestTiming.Connection?
    let lanes: [Lane]
    /// Unclassified stretches within the exchange, expressed in seconds since its start.
    /// Nil means the wall interval itself is unavailable.
    let gaps: [ClosedRange<Double>]?

    var unattributed: Double? {
        gaps?.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    init(_ flow: TrafficFlow) {
        let timing = flow.tunnel == nil && !flow.isLocallySent && flow.replayOf == nil && !flow.importedFromHAR
            ? flow.timing : nil
        connection = timing?.connection
        let reused = timing?.connection == .reused
        let tcpWithoutSpan: Measurement = reused ? .reused : .unknown
        let tlsWithoutSpan: Measurement
        switch timing?.upstreamTLS {
        case false?: tlsWithoutSpan = .notUsed
        case true? where reused: tlsWithoutSpan = .reused
        default: tlsWithoutSpan = .unknown
        }
        guard let start = flow.started, let end = flow.ended, let total = flow.wallElapsedSeconds else {
            elapsed = nil
            lanes = [Lane(phase: .tcpConnect, measurement: tcpWithoutSpan),
                     Lane(phase: .tlsHandshake, measurement: tlsWithoutSpan),
                     Lane(phase: .requestRead, measurement: .unknown),
                     Lane(phase: .wait, measurement: .unknown),
                     Lane(phase: .responseTransfer, measurement: .unknown)]
            gaps = nil
            return
        }
        elapsed = total

        // Request and response milestones describe this exchange itself. A stamp outside
        // its elapsed interval does not measure a phase of the selected exchange.
        func within(_ value: Double?) -> Double? {
            value.flatMap { (start...end).contains($0) ? $0 : nil }
        }
        func measure(_ from: Double?, _ to: Double?) -> Measurement {
            guard let from = within(from), let to = within(to), from <= to else { return .unknown }
            return .measured((from - start)...(to - start), beganBeforeStart: false)
        }
        // Upstream setup precedes the response, even if it overlaps the request read.
        // An inconsistent sequence cannot establish the duration of any setup lane.
        let tlsEnd = timing?.upstreamTLS == false ? nil : timing?.tlsEstablished
        let setupMilestones = [timing?.connectStart, timing?.tcpEstablished, tlsEnd].compactMap { $0 }
        let setupDeadline = min(end, timing?.responseStart ?? end, timing?.responseEnd ?? end)
        let setupOrdered = setupMilestones == setupMilestones.sorted()
            && setupMilestones.allSatisfy { $0 <= setupDeadline }
        func setup(_ from: Double?, _ to: Double?, fallback: Measurement) -> Measurement {
            guard !reused, fallback == .unknown, setupOrdered,
                  let from, let to, from <= to, to <= end else { return fallback }
            if from < start, to <= start { return .beforeStart }
            return .measured((max(from, start) - start)...(to - start), beganBeforeStart: from < start)
        }
        let wait: Measurement
        if let requestEnd = within(timing?.requestEnd), let responseStart = within(timing?.responseStart),
           responseStart < requestEnd {
            // An early response can arrive while the request body is still being read.
            wait = .overlapping
        } else {
            wait = measure(timing?.requestEnd, timing?.responseStart)
        }
        lanes = [Lane(phase: .tcpConnect, measurement: setup(timing?.connectStart, timing?.tcpEstablished,
                                                              fallback: tcpWithoutSpan)),
                 Lane(phase: .tlsHandshake, measurement: setup(timing?.tcpEstablished, tlsEnd,
                                                                fallback: tlsWithoutSpan)),
                 Lane(phase: .requestRead, measurement: measure(start, timing?.requestEnd)),
                 Lane(phase: .wait, measurement: wait),
                 Lane(phase: .responseTransfer, measurement: measure(timing?.responseStart, timing?.responseEnd))]

        var uncovered: [ClosedRange<Double>] = []
        var cursor: Double = 0
        let spans = lanes.compactMap { $0.measurement.span }.sorted { $0.lowerBound < $1.lowerBound }
        for span in spans where span.lowerBound < span.upperBound {
            if span.lowerBound > cursor { uncovered.append(cursor...span.lowerBound) }
            cursor = max(cursor, span.upperBound)
        }
        if cursor < total { uncovered.append(cursor...total) }
        gaps = uncovered
    }
}
