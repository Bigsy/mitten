import Foundation

/// What the table shows for one flow. Rows never change, so the store, the filtered rows and the table share one
/// object per flow. Rebuilding a list of thousands of them in every batch then copies pointers.
final class TrafficRow: Identifiable, Equatable, Sendable {
    let id: String
    let arrival: Int
    let method: String
    let host: String
    let path: String
    let appName: String
    let appIcon: AppIconSource
    let appHelp: String
    let status: String
    let statusDescription: String?
    let started: Double?
    let ended: Double?
    let duration: String
    let openTunnelStarted: Double?
    let size: String
    let bytes: Int64?
    let requestBytes: Int64?
    let responseBytes: Int64?
    let sizeHelp: String
    let transport: String?
    let destination: String?
    let tools: String?
    let ruleDecision: RuleDecision?
    let simulationDetail: String?
    let note: String?
    let pending: Bool
    let statusCode: Int?
    let errored: Bool
    let mocked: Bool
    let milliseconds: Double?
    /// The domain scope key, so the row's host colour matches the sidebar's dot.
    let hostKey: String
    let accessibilityName: String

    /// Compares every stored field. TrafficPerformanceTests lists them, so a new field cannot be left out.
    static func == (lhs: TrafficRow, rhs: TrafficRow) -> Bool {
        if lhs === rhs { return true }
        return lhs.id == rhs.id && lhs.arrival == rhs.arrival && lhs.method == rhs.method && lhs.host == rhs.host
            && lhs.path == rhs.path && lhs.appName == rhs.appName && lhs.appIcon == rhs.appIcon
            && lhs.appHelp == rhs.appHelp && lhs.status == rhs.status && lhs.statusDescription == rhs.statusDescription
            && lhs.started == rhs.started && lhs.ended == rhs.ended && lhs.duration == rhs.duration
            && lhs.openTunnelStarted == rhs.openTunnelStarted && lhs.size == rhs.size && lhs.bytes == rhs.bytes
            && lhs.requestBytes == rhs.requestBytes && lhs.responseBytes == rhs.responseBytes
            && lhs.sizeHelp == rhs.sizeHelp && lhs.transport == rhs.transport && lhs.destination == rhs.destination
            && lhs.tools == rhs.tools && lhs.ruleDecision == rhs.ruleDecision
            && lhs.simulationDetail == rhs.simulationDetail && lhs.note == rhs.note && lhs.pending == rhs.pending
            && lhs.statusCode == rhs.statusCode && lhs.errored == rhs.errored && lhs.mocked == rhs.mocked
            && lhs.milliseconds == rhs.milliseconds && lhs.hostKey == rhs.hostKey
            && lhs.accessibilityName == rhs.accessibilityName
    }

    var hostname: String? { host == "—" ? nil : URLComponents(string: "https://" + host)?.host }
    var urlPath: String? {
        let value = path.prefix { $0 != "?" && $0 != "#" }
        return value.isEmpty ? nil : String(value)
    }
    var urlQuery: String? {
        let pathAndQuery = path.prefix { $0 != "#" }
        guard let separator = pathAndQuery.firstIndex(of: "?") else { return nil }
        let query = pathAndQuery[pathAndQuery.index(after: separator)...]
        return query.isEmpty ? nil : String(query)
    }

    init(_ flow: TrafficFlow, target: TargetLabel?, arrival: Int = 0) {
        id = flow.id
        self.arrival = arrival
        method = flow.method ?? "—"
        let parts = flow.urlParts
        host = parts.host
        path = parts.path
        appName = flow.replayOf != nil ? "Replay" : (flow.isLocallySent ? "Mitten" : (flow.origin?.name ?? target?.name ?? "—"))
        if flow.replayOf != nil { appIcon = .fallback }
        else if flow.isLocallySent { appIcon = .mitten }
        else { appIcon = (flow.origin ?? target).map(TrafficScope.app)?.appIcon ?? flow.appScope?.appIcon ?? .fallback }
        let process = flow.origin?.processName ?? flow.origin?.name
        if !flow.isLocallySent, let process, process != appName { appHelp = "\(appName) · \(process)" }
        else { appHelp = appName }
        requestBytes = flow.tunnel == nil ? Self.bodyBytes(flow.request) : nil
        responseBytes = flow.tunnel == nil ? Self.bodyBytes(flow.response) : nil
        if let tunnel = flow.tunnel {
            let (total, overflow) = tunnel.sent.addingReportingOverflow(tunnel.received)
            bytes = overflow ? .max : total
            sizeHelp = "Sent \(tunnel.sent.formatted()) B · Received \(tunnel.received.formatted()) B"
        } else {
            if let sent = requestBytes, let received = responseBytes {
                let (total, overflow) = sent.addingReportingOverflow(received)
                bytes = overflow ? .max : total
            } else {
                bytes = nil
            }
            sizeHelp = "Request body: \(requestBytes.map(Self.byteCount) ?? "unknown") · Response body: \(responseBytes.map(Self.byteCount) ?? "unknown")"
        }
        size = bytes.map(Self.byteCount) ?? "—"
        openTunnelStarted = flow.tunnel != nil && flow.isPending ? flow.started : nil
        status = flow.ruleDecisions == nil && flow.mocked == true ? "\(flow.statusText) · Mock" : flow.statusText
        statusDescription = flow.status == nil ? (flow.statusText == "…" ? nil : flow.statusText) : flow.statusReason
        started = flow.started
        ended = flow.ended
        if flow.tunnel != nil {
            transport = flow.method == "TLS" ? "TLS tunnel" : "TCP"
        } else if let url = flow.url, let separator = url.range(of: "://") {
            transport = url[..<separator.lowerBound].uppercased()
        } else {
            transport = nil
        }
        destination = flow.tunnel?.destination ?? flow.destination
        var appliedTools: [String] = []
        if flow.replayOf != nil { appliedTools.append("Replay") }
        var ruleSummaries: [String] = []
        let simulation = flow.ruleDecisions?.request.flatMap { $0.action == .simulation ? $0 : nil }
        let simulationSummary = simulation.map { decision in
            [decision.outcomeTitle, flow.simulationEvidence?.settingsTitle,
             flow.simulationEvidence?.attemptTitle(flow.simulationAttempt)].compactMap { $0 }.joined(separator: " · ")
        }
        simulationDetail = simulation?.outcome == .unavailable ? nil : simulationSummary
        if let decisions = flow.ruleDecisions {
            if let request = decisions.request { ruleSummaries.append(simulationSummary ?? request.summary) }
            if let response = decisions.response { ruleSummaries.append(response.summary) }
        } else {
            if flow.mocked == true { appliedTools.append("Mock") }
            if flow.mappedOrigin != nil { appliedTools.append("Map Remote") }
        }
        ruleDecision = flow.ruleDecisions?.response ?? (simulation == nil ? flow.ruleDecisions?.request : nil)
        appliedTools.append(contentsOf: ruleSummaries)
        tools = appliedTools.isEmpty ? nil : appliedTools.joined(separator: " · ")
        note = flow.note
        duration = flow.duration
        // An open tunnel reads Active: the pending badge and spoken "Pending" are for requests awaiting a response.
        pending = flow.isPending && flow.tunnel == nil
        statusCode = flow.status
        errored = flow.isErrored
        mocked = flow.hasPreparedMock
        milliseconds = flow.milliseconds
        hostKey = flow.domainScope?.key ?? parts.host
        // Scalars, not Characters, so one huge combining cluster can't carry the whole URL into the label.
        let address = String(String.UnicodeScalarView(host.unicodeScalars.prefix(256)))
            + String(String.UnicodeScalarView(path.unicodeScalars.prefix(256)))
        let ruleDescription = ruleSummaries.isEmpty ? "" : ", " + ruleSummaries.joined(separator: ", ")
        accessibilityName = "\(flow.method ?? "Unknown method"), \(address), \(pending ? "Pending" : status), \(duration)\(ruleDescription)"
    }

    /// Whether an update from `previous` to `flow` changed a field that `init` reads, so the row must be
    /// rebuilt. A new column that reads a field an event can change adds that field here.
    static func needsRefresh(from previous: TrafficFlow?, to flow: TrafficFlow) -> Bool {
        previous?.status != flow.status || previous?.error != flow.error
            || previous?.mocked != flow.mocked || previous?.ended != flow.ended || previous?.method != flow.method
            || previous?.url != flow.url || previous?.origin != flow.origin || previous?.statusReason != flow.statusReason
            || previous?.destination != flow.destination || previous?.mappedOrigin != flow.mappedOrigin
            || previous?.ruleDecisions != flow.ruleDecisions
            || previous?.simulationEvidence != flow.simulationEvidence
            || previous?.simulationAttempt != flow.simulationAttempt
            || previous?.tunnel != flow.tunnel || previous?.interrupted != flow.interrupted
            || previous.flatMap({ Self.bodyBytes($0.request) }) != Self.bodyBytes(flow.request)
            || previous.flatMap({ Self.bodyBytes($0.response) }) != Self.bodyBytes(flow.response)
    }

    static func bodyBytes(_ message: MessageSnapshot) -> Int64? {
        if message.harBody != nil { return message.harWireBytes }
        if let count = message.body?.byteCount { return Int64(count) }
        if message.body?.kind == .empty { return 0 }
        if let stored = message.stored, stored.complete { return Int64(stored.bytes) }
        return nil
    }

    static func byteCount(_ bytes: Int64) -> String {
        ByteSize.text(bytes, compactBytes: true)
    }
}
