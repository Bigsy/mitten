import Foundation

/// What a saved rule can be built from for one inspected row: the app and localhost port the engine bound the
/// row to, and its exact method and URL. The row's evidence must come from the current capture, and a rule is
/// offered only while the app's current grant carries the code hash the engine bound the row to: a different
/// build of the app must be approved again before its traffic seeds a rule.
struct FlowRuleContext {
    let app: String
    let appTitle: String
    let localhostPort: UInt16?
    let method: String
    let url: String
    /// False when the engine cut the method short. An exact match needs the whole method.
    let methodComplete: Bool
    /// The app's current grant is the one the engine bound this row to.
    let granted: Bool

    /// `grant` looks up the app's current grant for a localhost port, or for HTTPS when the port is nil.
    init?(flow: TrafficFlow, evidence: TrafficFlow.DevelopmentMockEvidence?, session: String?,
          grant: (_ app: String, _ localhostPort: UInt16?) -> PolicyGrant?) {
        guard let evidence, evidence.session == session, let app = flow.origin?.appIdentity,
              let method = flow.method, let url = flow.copyableURL else { return nil }
        self.app = app
        appTitle = flow.origin?.name ?? app
        localhostPort = SavedRule.localhostPort(for: flow.destination)
        self.method = method
        self.url = url
        methodComplete = !flow.methodTruncated
        granted = grant(app, localhostPort)?.developmentCode?.cdHash == evidence.binding
    }

    @MainActor
    init?(flow: TrafficFlow, evidence: TrafficFlow.DevelopmentMockEvidence?, capture: CaptureSession) {
        self.init(flow: flow, evidence: evidence, session: capture.store.sessionID) {
            capture.ruleGrant(for: $0, localhostPort: $1)
        }
    }

    var match: SavedRule.Match { .exact(method: method, url: url) }

    /// The saved rules for this app and port that match the row's request target.
    func matching(_ rules: [SavedRule]) -> [SavedRule] {
        rules.filter { rule in
            rule.app == app && rule.localhostPort == localhostPort
                && rule.match.matches(method: method, url: url)
        }
    }
}
