import Foundation

extension RuleDecision {
    static func shortID(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }
    var shortID: String { Self.shortID(id) }
    var phaseTitle: String { phase == .request ? "Request" : "Response" }

    var scopeTitle: String {
        switch scope {
        case .development: return "Development App"
        case .executable: return "This Executable"
        case .anyApp: return "Any App"
        }
    }

    var matchTitle: String {
        switch match {
        case .exactURL: return "Exact URL"
        case .hostPath: return "Host and exact path"
        case .hostPrefix: return "Host and path prefix"
        case .wildcardPath: return "Wildcard host and exact path"
        case .wildcardPrefix: return "Wildcard host and path prefix"
        }
    }

    var outcomeTitle: String {
        switch outcome {
        case .rewritten: return "Rewrite applied"
        case .skipped: return "Rewrite skipped"
        case .prepared: return "Mock response prepared"
        case .unavailable: return action == .simulation ? "Simulation unavailable" : "Mock response unavailable"
        case .routed: return "Map Remote rewrite installed"
        case .rejected: return "Map Remote rejected"
        case .failed: return "Mapped exchange failed"
        case .held: return "Breakpoint hold recorded"
        case .continued: return "Breakpoint continued"
        case .aborted: return "Breakpoint aborted"
        case .timedOut: return action == .simulation ? "Simulated timeout" : "Breakpoint timed out"
        case .revoked: return "Breakpoint revoked"
        case .clientClosed: return "Breakpoint ended when the client closed"
        case .stopped: return "Breakpoint released at Stop"
        case .stoppedAborted: return "Breakpoint aborted at Stop"
        case .simulated: return "Network simulation applied"
        case .offline: return "Simulated offline"
        case .dropped: return "Simulated connection drop"
        case .cancelled: return "Simulation cancelled"
        case .passedThrough: return "Simulation limit reached · passed through"
        }
    }

    var summary: String { "\(phaseTitle) · \(outcomeTitle) · \(shortID)" }

    var symbol: String {
        if action == .simulation { return Self.simulationSymbol }
        switch outcome {
        case .unavailable, .rejected, .failed, .skipped: return "exclamationmark.circle"
        default: return "list.bullet.rectangle"
        }
    }

    static var simulationSymbol: String { "gauge.with.dots.needle.33percent" }
}
