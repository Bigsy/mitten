import Foundation

/// A constant-size snapshot for one fresh listener CONNECT. The marker is issued
/// by the app, never supplied by the test or derived from a URL or row ID.
@MainActor
final class CLIClientObservation {
    let marker = UUID().uuidString
    private let origin: ClientSetup.Origin
    private var source: String?
    private var earlyResponse: CLIClientCheck?
    private(set) var result: CLIClientCheck

    init(id: String, origin: ClientSetup.Origin) {
        self.origin = origin
        result = CLIClientCheck(id: id, state: "unobserved")
    }

    func lostInput() {
        guard result.state != "ambiguous" else { return }
        result = CLIClientCheck(id: result.id, state: "incomplete")
    }

    func removed(_ id: String) {
        if source == id { lostInput() }
    }

    func observe(_ flow: TrafficFlow, event: FlowEvent, inserted: Bool) {
        guard result.state != "ambiguous", result.state != "incomplete",
              !flow.isLocallySent, flow.replayOf == nil, !flow.importedFromHAR else { return }
        // Body-only updates carry no connection fields. Require a marked
        // envelope on admission and again for any terminal HTTP evidence.
        if source == flow.id, !inserted, event.type == .request, event.request?.body != nil,
           event.url == nil, event.clientRunMarker == nil, var response = earlyResponse {
            response.streamed = flow.requestStreamed == true
            result = response
            earlyResponse = nil
            return
        }
        guard event.clientRunMarker == marker else {
            if source == flow.id && (event.type == .response || event.type == .error) { lostInput() }
            return
        }
        guard event.source == "proxyListener", event.destination == "\(origin.host):\(origin.port)" else {
            lostInput()
            return
        }
        if let source, source != flow.id {
            result = CLIClientCheck(id: result.id, state: "ambiguous")
            return
        }
        if event.type == .tunnel {
            // A provisional raw TCP row may disappear during classification.
            guard event.protocol == "tls" else { return }
            guard source == nil || result.state == "opaque" else { lostInput(); return }
            source = flow.id
            result = CLIClientCheck(id: result.id, state: "opaque")
            return
        }
        guard flow.tunnel == nil, event.urlTruncated != true, let url = event.url,
              url.hasPrefix("https://"),
              let authority = url.dropFirst(8).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first,
              ClientSetup.Origin("https://" + authority) == origin else { lostInput(); return }

        if source == nil {
            guard inserted, event.type == .request else { lostInput(); return }
            source = flow.id
            result = CLIClientCheck(id: result.id, state: "pending")
            return
        }
        guard !inserted, result.state == "pending" else { lostInput(); return }
        switch event.type {
        case .error:
            earlyResponse = nil
            result = CLIClientCheck(id: result.id, state: "failed")
        case .response:
            guard let status = event.status, (100...599).contains(status), !flow.isErrored,
                  earlyResponse == nil else { lostInput(); return }
            let decoded = CLIClientCheck(id: result.id, state: "decoded", status: status, mocked: flow.mocked == true,
                                         mapped: flow.mappedOrigin != nil, streamed: flow.requestStreamed == true)
            // A chunked upload can switch to streaming after its request head.
            // Wait for the body completion before reporting a negative flag.
            if flow.request.body == nil && flow.requestStreamed != true { earlyResponse = decoded }
            else { result = decoded }
        default: break
        }
    }
}

/// Keep proxy settings, marker, observed URL and engine identity off stdout.
struct CLIClientCheckOutput: Encodable {
    struct Evidence: Encodable {
        let id: String
        let origin: String
        let runtime: String
        let state: String
        let status: Int?
        let mocked: Bool?
        let mapped: Bool?
        let streamed: Bool?
    }
    let version = 1
    let scope: CLIStatus
    let rows: [CLIRow] = []
    let truncated = false
    let clientCheck: Evidence

    init(scope: CLIStatus, receipt: CLISetupReceipt, check: CLIClientCheck) {
        self.scope = scope
        clientCheck = Evidence(id: check.id, origin: receipt.origin, runtime: receipt.runtime, state: check.state,
                               status: check.status, mocked: check.mocked, mapped: check.mapped, streamed: check.streamed)
    }
}
