import Foundation

/// Only the affected value travels with a rewrite. The inspector releases this with
/// previews. A saved flow retains its RuleDecision, never these original values.
struct RewriteEvidence: Codable, Equatable, Sendable {
    let phase: PausePhase
    let kind: RewriteEdit.Kind
    let name: String
    var before: String?
    var after: String?
    var reason: String?

    var size: Int {
        name.utf8.count + (before?.utf8.count ?? 0) + (after?.utf8.count ?? 0) + (reason?.utf8.count ?? 0)
    }

    func matches(_ decision: RuleDecision) -> Bool {
        guard decision.action == .rewrite, phase == decision.phase,
              kind != .query || phase == .request, kind != .status || phase == .response,
              name.utf8.count <= 4096, kind == .status || !name.isEmpty else { return false }
        if decision.outcome == .skipped {
            guard let reason else { return false }
            return before == nil && after == nil && (1...64).contains(reason.utf8.count)
        }
        guard decision.outcome == .rewritten, reason == nil, before != nil || after != nil,
              (before?.utf8.count ?? 0) <= BodyPreview.limit,
              (after?.utf8.count ?? 0) <= BodyPreview.limit else { return false }
        return true
    }

    /// A malformed optional detail must not discard the rest of a traffic frame.
    struct EventField: Codable, Sendable {
        let value: RewriteEvidence?

        init(_ value: RewriteEvidence) { self.value = value }
        init(from decoder: Decoder) { value = try? RewriteEvidence(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }
}
