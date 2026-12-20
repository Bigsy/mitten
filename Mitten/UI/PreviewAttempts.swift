#if DEBUG
import Foundation

extension PreviewFixture {
    static let attemptRules: SavedRuleList.Fixture = {
        let match = SavedRule.Match.exact(method: "GET", url: "https://api.parcel.test/v1/orders/17")
        var rule = SavedRule(executablePath: parcelPath, match: match,
                             action: .simulation(NetworkSimulation(mode: .offline, attemptLimit: 2)))
        rule.enabled = true
        rule.updateAttemptSeries(from: nil)
        return SavedRuleList.Fixture(saved: [rule], active: [rule])
    }()

    @MainActor
    static func seedAttempts(_ store: FlowStore, session: String, selected: String?) {
        guard store.sessionID == session, let rule = attemptRules.saved.first,
              case .exact(let method, let url) = rule.match, let settings = rule.action.simulation else { return }
        let events: [EventFrame] = (1...3).map { attempt in
            let recovered = attempt == 3
            let decision = RuleDecision(id: rule.id, scope: .executable, match: .exactURL, action: .simulation,
                                        phase: .request, outcome: recovered ? .passedThrough : .offline)
            let started = 1_790_000_000.0 + Double(attempt)
            let text = recovered ? #"{"state":"packed"}"# : #"{"error":"offline"}"#
            let response = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                           body: .init(kind: .text, text: text, truncated: false, mime: "application/json",
                                                       byteCount: text.utf8.count))
            return .event(.init(sessionID: session, type: .response, flowID: "parcel-attempt-\(attempt)",
                                method: method, url: url, started: started, ended: started + (recovered ? 0.044 : 0.002),
                                status: recovered ? 200 : 503, statusReason: recovered ? "OK" : "Service Unavailable",
                                request: .init(headers: [], body: .init(kind: .empty, byteCount: 0)), response: response,
                                anyAppSimulationEligible: true, ruleExecutablePath: parcelPath,
                                ruleDecision: .init(decision), simulationEvidence: .init(settings),
                                simulationAttempt: .init(attempt), origin: .init(pid: target.pid, path: parcelPath)))
        }
        store.apply(events, from: session)
        store.selectedID = selected ?? "parcel-attempt-3"
    }
}
#endif
