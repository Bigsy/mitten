import Foundation

/// An engine observation. It carries only the saved rule's identity and fixed classifications.
struct RuleDecision: Codable, Equatable, Sendable {
    enum Scope: String, Codable, CaseIterable, Sendable {
        case development, executable, anyApp
    }

    enum Match: String, Codable, CaseIterable, Sendable {
        case exactURL, hostPath, hostPrefix, wildcardPath, wildcardPrefix
    }

    enum Action: String, Codable, Sendable {
        case mock, mapRemote, breakpoint, rewrite, simulation
    }

    enum Outcome: String, Codable, CaseIterable, Sendable {
        case prepared, unavailable
        case routed, rejected, failed
        case held, continued, aborted, timedOut, revoked, clientClosed, stopped, stoppedAborted
        case rewritten, skipped
        case simulated, offline, dropped, cancelled, passedThrough
    }

    let id: UUID
    let scope: Scope
    let match: Match
    let action: Action
    let phase: PausePhase
    let outcome: Outcome

    /// A conservative encoded bound including the per-phase key in a native capture.
    static let captureByteLimit = 176

    var isValid: Bool {
        if action == .simulation {
            return phase == .request && scope != .development
                && [.simulated, .timedOut, .offline, .dropped, .cancelled, .unavailable, .passedThrough].contains(outcome)
        }
        switch outcome {
        case .rewritten, .skipped: return action == .rewrite && scope != .development
        case .prepared, .unavailable:
            return action == .mock && phase == .request
        case .routed, .rejected, .failed:
            return action == .mapRemote && phase == .request
        case .held, .continued, .aborted, .timedOut, .revoked, .clientClosed, .stopped, .stoppedAborted:
            return action == .breakpoint
        case .simulated, .offline, .dropped, .cancelled, .passedThrough:
            return false
        }
    }

    func follows(_ previous: Self) -> Bool {
        guard previous.id == id, previous.scope == scope, previous.match == match,
              previous.action == action, previous.phase == phase else { return false }
        if action == .simulation {
            return previous.outcome == .simulated && (outcome == .cancelled || outcome == .unavailable)
        }
        if previous.outcome == .routed { return outcome == .failed }
        return previous.outcome == .held && outcome != .held
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, scope, match, action, phase, outcome
    }

    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(id: UUID, scope: Scope, match: Match, action: Action, phase: PausePhase, outcome: Outcome) {
        self.id = id
        self.scope = scope
        self.match = match
        self.action = action
        self.phase = phase
        self.outcome = outcome
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.allKeys.count == CodingKeys.allCases.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid rule decision fields."))
        }
        let rawID = try values.decode(String.self, forKey: .id)
        guard rawID.utf8.count == 36, let id = UUID(uuidString: rawID) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "Invalid rule ID.")
        }
        self.init(id: id,
                  scope: try values.decode(Scope.self, forKey: .scope),
                  match: try values.decode(Match.self, forKey: .match),
                  action: try values.decode(Action.self, forKey: .action),
                  phase: try values.decode(PausePhase.self, forKey: .phase),
                  outcome: try values.decode(Outcome.self, forKey: .outcome))
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid rule decision outcome."))
        }
    }

    /// A damaged optional field should never invalidate an otherwise usable live frame.
    struct EventField: Codable, Sendable {
        let decision: RuleDecision?

        init(_ decision: RuleDecision) { self.decision = decision }
        init(from decoder: Decoder) { decision = try? RuleDecision(from: decoder) }
        func encode(to encoder: Encoder) throws { try decision.encode(to: encoder) }
    }
}

struct RuleDecisions: Codable, Equatable, Sendable {
    private(set) var request: RuleDecision?
    private(set) var response: RuleDecision?

    var isValid: Bool {
        (request != nil || response != nil)
            && (request.map { $0.isValid && $0.phase == .request } ?? true)
            && (response.map { $0.isValid && $0.phase == .response } ?? true)
    }

    var retainedBytes: Int {
        18 + ((request == nil ? 0 : 1) + (response == nil ? 0 : 1)) * RuleDecision.captureByteLimit
    }

    mutating func record(_ decision: RuleDecision) -> Bool {
        let slot = decision.phase == .request ? \Self.request : \Self.response
        if let previous = self[keyPath: slot], !decision.follows(previous) { return false }
        self[keyPath: slot] = decision
        return true
    }

    mutating func removeSimulation() {
        if request?.action == .simulation { request = nil }
    }
}

/// Exact recent eviction history for rule-bearing observations. The index tracks the
/// last slot for each ID, so an older duplicate can age out without forgetting a later eviction.
struct RuleEvictions {
    private let limit: Int
    private var latestSlot: [String: Int] = [:]
    private var order: [String] = []
    private var oldest = 0

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    mutating func insert(_ id: String) {
        if order.isEmpty {
            order.reserveCapacity(limit)
            latestSlot.reserveCapacity(limit)
        }
        let slot: Int
        if order.count < limit {
            slot = order.count
            order.append(id)
        } else {
            slot = oldest
            let expired = order[slot]
            if latestSlot[expired] == slot { latestSlot[expired] = nil }
            order[slot] = id
            oldest = (oldest + 1) % limit
        }
        latestSlot[id] = slot
    }

    func contains(_ id: String) -> Bool { latestSlot[id] != nil }

    mutating func removeAll() {
        latestSlot.removeAll()
        order.removeAll()
        oldest = 0
    }
}
