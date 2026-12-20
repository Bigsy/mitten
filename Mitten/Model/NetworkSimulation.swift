import Foundation

/// The fixed settings copied into a saved rule, published to the engine, and observed on an exchange.
struct NetworkSimulation: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable { case shape, timeout, offline, drop }

    static let millisecondsRange = 1...30_000
    static let bytesPerSecondRange = 1_024...104_857_600
    static let attemptLimitRange = 1...1_000

    let mode: Mode
    let latencyMs: Int?
    let uploadBytesPerSecond: Int?
    let downloadBytesPerSecond: Int?
    let timeoutMs: Int?
    let attemptLimit: Int?

    init(mode: Mode, latencyMs: Int? = nil, uploadBytesPerSecond: Int? = nil,
         downloadBytesPerSecond: Int? = nil, timeoutMs: Int? = nil, attemptLimit: Int? = nil) {
        self.mode = mode
        self.latencyMs = latencyMs
        self.uploadBytesPerSecond = uploadBytesPerSecond
        self.downloadBytesPerSecond = downloadBytesPerSecond
        self.timeoutMs = timeoutMs
        self.attemptLimit = attemptLimit
    }

    func validate() throws {
        guard latencyMs.map(Self.millisecondsRange.contains) ?? true,
              timeoutMs.map(Self.millisecondsRange.contains) ?? true else {
            throw ReplayProblem(message: "Enter a delay from 1 to 30,000 ms.")
        }
        guard uploadBytesPerSecond.map(Self.bytesPerSecondRange.contains) ?? true,
              downloadBytesPerSecond.map(Self.bytesPerSecondRange.contains) ?? true else {
            throw ReplayProblem(message: "Enter a rate from 1,024 to 104,857,600 bytes per second.")
        }
        if let attemptLimit {
            guard mode != .shape, Self.attemptLimitRange.contains(attemptLimit) else {
                throw ReplayProblem(message: "Failure modes support a limit from 1 to 1,000 matching requests.")
            }
        }
        let hasShaping = latencyMs != nil || uploadBytesPerSecond != nil || downloadBytesPerSecond != nil
        switch mode {
        case .shape:
            guard hasShaping, timeoutMs == nil else {
                throw ReplayProblem(message: "Set a latency, an upload limit or a download limit.")
            }
        case .timeout:
            guard !hasShaping, timeoutMs != nil else {
                throw ReplayProblem(message: "Set the time to wait before closing the request.")
            }
        case .offline, .drop:
            guard !hasShaping, timeoutMs == nil else {
                throw ReplayProblem(message: "Clear the timing and rate values for this mode.")
            }
        }
    }

    /// Match the fixed observation to the operation that could have produced it.
    func matches(_ outcome: RuleDecision.Outcome) -> Bool {
        switch outcome {
        case .simulated: mode == .shape
        case .timedOut: mode == .timeout
        case .offline: mode == .offline
        case .dropped: mode == .drop
        case .cancelled, .unavailable: true
        case .passedThrough: attemptLimit != nil
        default: false
        }
    }

    func matchesAttempt(_ field: AttemptField?, outcome: RuleDecision.Outcome) -> Bool {
        guard let attemptLimit else { return field == nil && outcome != .passedThrough }
        guard Self.attemptLimitRange.contains(attemptLimit), let attempt = field?.value else { return false }
        if outcome == .passedThrough { return attempt == attemptLimit + 1 }
        return (1...attemptLimit).contains(attempt)
    }

    private enum CodingKeys: String, CodingKey {
        case mode, latencyMs, uploadBytesPerSecond, downloadBytesPerSecond, timeoutMs, attemptLimit
    }

    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.allKeys.count == values.allKeys.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown simulation settings."))
        }
        func number(_ key: CodingKeys) throws -> Int? {
            if values.contains(key) { return try values.decode(Int.self, forKey: key) }
            return nil
        }
        self.init(mode: try values.decode(Mode.self, forKey: .mode),
                  latencyMs: try number(.latencyMs), uploadBytesPerSecond: try number(.uploadBytesPerSecond),
                  downloadBytesPerSecond: try number(.downloadBytesPerSecond), timeoutMs: try number(.timeoutMs),
                  attemptLimit: try number(.attemptLimit))
        try validate()
    }

    /// A damaged optional field should never invalidate the traffic event.
    struct EventField: Codable, Sendable {
        let value: NetworkSimulation?

        init(_ value: NetworkSimulation) { self.value = value }
        init(from decoder: Decoder) { value = try? NetworkSimulation(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }

    /// A malformed attempt suppresses the observation without discarding the traffic event.
    struct AttemptField: Codable, Sendable {
        let value: Int?

        init(_ value: Int) { self.value = value }
        fileprivate init() { value = nil }
        init(from decoder: Decoder) { value = try? decoder.singleValueContainer().decode(Int.self) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }
}

extension KeyedDecodingContainer {
    // Synthesized optional decoding normally treats null like an omitted key. Preserve a damaged
    // attempt field so an unlimited rule cannot mistakenly accept evidence containing explicit null.
    func decodeIfPresent(_ type: NetworkSimulation.AttemptField.Type, forKey key: Key) throws -> NetworkSimulation.AttemptField? {
        guard contains(key) else { return nil }
        return (try? decode(type, forKey: key)) ?? .init()
    }
}

struct NetworkSimulationProfile: Codable, Equatable, Identifiable, Sendable {
    static let limit = 64
    static let storageKey = "networkSimulationProfiles.v1"

    let id: UUID
    let name: String
    let simulation: NetworkSimulation

    static func validName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count)
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func load(from defaults: UserDefaults) -> [Self] {
        guard let data = defaults.data(forKey: storageKey), data.count <= 32 * 1024,
              let profiles = try? JSONDecoder().decode([Self].self, from: data),
              profiles.count <= limit, Set(profiles.map(\.id)).count == profiles.count,
              profiles.allSatisfy({ validName($0.name) }) else { return [] }
        let sorted = profiles.sorted { $0.name.caseInsensitiveCompare($1.name) == .orderedAscending }
        guard !zip(sorted, sorted.dropFirst()).contains(where: {
            $0.name.caseInsensitiveCompare($1.name) == .orderedSame
        }) else { return [] }
        return sorted
    }
}
