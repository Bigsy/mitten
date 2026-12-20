import Foundation
import Observation

enum AppIconSource: Equatable, Sendable {
    case bundle(id: String, capturedPath: String?)
    case terminal
    case mitten
    case fallback
}

/// Identity is independent of the displayed label and of a process's current PID.
struct TrafficScope: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable { case all, app, domain }
    let kind: Kind
    let key: String
    let title: String
    /// Used only for presentation. Capture files already retain the executable path on the origin.
    private var bundlePath: String? = nil

    enum CodingKeys: String, CodingKey { case kind, key, title }

    init(kind: Kind, key: String, title: String) {
        self.kind = kind
        self.key = key
        self.title = title
    }

    static let all = Self(kind: .all, key: "", title: "All Traffic")
    static let mitten = Self(kind: .app, key: "mitten:composer", title: "Mitten")
    var id: String { kind.rawValue + ":" + key }
    var canPin: Bool { kind != .all && !(kind == .app && key.hasPrefix("process:")) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.kind == rhs.kind && lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(kind); hasher.combine(key) }

    static func app(_ target: TargetLabel) -> Self {
        Self(kind: .app, key: target.appIdentity ?? "process:\(target.pid):\(target.name)", title: target.name)
            .withIconPath(from: target)
    }

    func withIconPath(from target: TargetLabel?) -> Self {
        guard kind == .app, key.hasPrefix("bundle:"), let target, target.appIdentity == key else { return self }
        var scope = self
        scope.bundlePath = target.path.flatMap(AppIdentity.outermostBundle)
        return scope
    }

    var appIcon: AppIconSource {
        if self == .mitten { return .mitten }
        guard kind == .app else { return .fallback }
        if key.hasPrefix("path:") { return .terminal }
        if key.hasPrefix("bundle:"), key.count > "bundle:".count {
            return .bundle(id: String(key.dropFirst("bundle:".count)), capturedPath: bundlePath)
        }
        return .fallback
    }

    static func domain(_ url: String?) -> Self? {
        guard let url, let components = URLComponents(string: url), let host = components.host, !host.isEmpty else { return nil }
        // Ports belong to requests, not domains. A DNS trailing dot is equivalent. The key is the one the
        // engine and HTTPS grants use (AppIdentity.domainKey, capture everything), from the encoded host so
        // an IDN keeps its A-labels; anything that is not a valid name keeps its lowercased text.
        var key = host.lowercased()
        if key.hasSuffix(".") { key.removeLast() }
        key = components.encodedHost.flatMap(AppIdentity.domainKey) ?? key
        guard !key.isEmpty else { return nil }
        return Self(kind: .domain, key: key, title: key)
    }

    /// Captures saved by v0.1.1 and earlier, and older pins, can name a domain in its URL's own host spelling.
    var restored: Self {
        guard kind == .domain, let canonical = AppIdentity.domainKey(key), canonical != key else { return self }
        return Self(kind: kind, key: canonical, title: title == key ? canonical : title)
    }

    func matches(_ flow: TrafficFlow) -> Bool {
        switch kind {
        case .all: true
        case .app: flow.appScope == self
        case .domain: flow.domainScope == self
        }
    }
}

struct TrafficScopeEntry: Identifiable, Equatable {
    let scope: TrafficScope
    var count: Int
    var id: String { scope.id }
}

@Observable
final class TrafficPins {
    // Older versions distinguish the saved spellings of a domain.
    private var saved: [TrafficScope]
    var entries: [TrafficScope] {
        var seen = Set<TrafficScope>()
        return saved.map(\.restored).filter { seen.insert($0).inserted }
    }
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "trafficSidebarPins.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decoded = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([TrafficScope].self, from: $0) } ?? []
        saved = decoded.filter(\.canPin)
    }

    func contains(_ scope: TrafficScope) -> Bool { saved.contains { $0.restored == scope } }

    func toggle(_ scope: TrafficScope) {
        guard scope.canPin else { return }
        if contains(scope) { saved.removeAll { $0.restored == scope } }
        else { saved.append(scope) }
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.key) }
    }
}
