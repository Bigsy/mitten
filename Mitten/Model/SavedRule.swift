import Darwin
import Foundation

struct SavedRule: Codable, Identifiable, Sendable {
    enum Scope: String, Codable, Sendable { case anyApp, appPath }

    enum Scheme: String, Codable, Sendable {
        case http, https

        var defaultPort: UInt16 { self == .https ? 443 : 80 }
    }

    enum Match: Codable, Sendable {
        // Keep the captured spelling. The engine compares the method and original URL as UTF-8.
        case exact(method: String, url: String)
        case pattern(method: String? = nil, scheme: Scheme? = nil, host: String, port: Int? = nil, path: String)

        func matchesExactly(method: String, url: String) -> Bool {
            guard case .exact(let savedMethod, let savedURL) = self else { return false }
            return savedMethod.utf8.elementsEqual(method.utf8) && savedURL.utf8.elementsEqual(url.utf8)
        }

        static func canonicalRuleHost(_ value: String) -> String? {
            guard value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            guard value.hasPrefix("*.") else { return AppIdentity.domainKey(value) }
            guard let suffix = AppIdentity.domainKey(String(value.dropFirst(2))), isWildcardDomain(suffix) else { return nil }
            return "*." + suffix
        }

        private static func isWildcardDomain(_ host: String) -> Bool {
            var address = in_addr()
            return !host.hasPrefix("[") && inet_pton(AF_INET, host, &address) != 1
        }

        /// Compare a canonical rule host (literal or wildcard) to a canonical request host.
        static func matchesHost(_ host: String, key: String) -> Bool {
            host.hasPrefix("*.") ? isWildcardDomain(key) && key.hasSuffix(host.dropFirst()) : key == host
        }

        static func requestParts(_ url: String) -> (scheme: Scheme, host: String, port: Int?, path: String)? {
            guard validExactURL(url),
                  let target = url.wholeMatch(of: #/(https?)://(\[[^\[\]/?#]+\]|[^:\[\]/?#]+)(?::([0-9]+))?([/?].*)?/#.matchingSemantics(.unicodeScalar)),
                  let scheme = Scheme(rawValue: String(target.1)) else { return nil }
            let host = String(target.2)
            let port = target.3.flatMap { Int($0.drop(while: { $0 == "0" })) }
            let path = target.4.map { String(decoding: $0.utf8.prefix { $0 != 63 }, as: UTF8.self) } ?? ""
            return (scheme, host, port, path.isEmpty ? "/" : path)
        }

        func matches(method: String, url: String) -> Bool {
            guard case .pattern(let savedMethod, let savedScheme, let host, let port, let path) = self else {
                return matchesExactly(method: method, url: url)
            }
            guard savedMethod == nil || savedMethod?.utf8.elementsEqual(method.utf8) == true,
                  let parts = Self.requestParts(url), savedScheme == nil || savedScheme == parts.scheme,
                  (parts.port ?? Int(parts.scheme.defaultPort)) == (port ?? Int(parts.scheme.defaultPort)),
                  let key = AppIdentity.domainKey(parts.host) else { return false }
            guard Self.matchesHost(host, key: key) else { return false }
            let actual = parts.path.utf8
            return path.utf8.last == 42 ? actual.starts(with: path.utf8.dropLast()) : actual.elementsEqual(path.utf8)
        }

        var priority: (Int, Int, Int, Int, Int) {
            switch self {
            case .exact: return (1, 1, 0, 0, 0)
            case .pattern(_, _, let host, let port, let path):
                let wildcard = host.hasPrefix("*.")
                let literalPathBytes = path.utf8.count - (path.utf8.last == 42 ? 1 : 0)
                return (0, wildcard ? 0 : 1, wildcard ? host.utf8.count : 0, port == nil ? 0 : 1, literalPathBytes)
            }
        }

        /// Scheme, host and port: where the rule applies. A remembered destination is cleared when it changes.
        /// An exact URL that does not parse gives empty strings, as the mock editor's fields show it.
        var route: (scheme: String?, host: String?, port: Int?) {
            switch self {
            case .exact(_, let url):
                let parsed = URLComponents(string: url)
                return (parsed?.scheme ?? "", parsed?.encodedHost ?? "", parsed?.port)
            case .pattern(_, let scheme, let host, let port, _):
                return (scheme?.rawValue, host, port)
            }
        }

        /// The engine's valid_exact_rule_url (Engine/mitten_events.py): http or https, a host or a bracketed IPv6
        /// address, an optional port from 1 to 65535, and no space, control character or fragment. The engine refuses
        /// a whole rule set over one URL it rejects, so the mock editor checks here before saving. Loading does not,
        /// so a file saved before this check still opens. Tests/Vectors/exact-rule-urls.json holds both sides to it.
        static func validExactURL(_ url: String) -> Bool {
            let scalars = Array(url.unicodeScalars)
            guard !scalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || $0 == "#" }),
                  let scheme = ["http://", "https://"].first(where: { scalars.starts(with: $0.unicodeScalars) })
            else { return false }
            let authority = scalars.dropFirst(scheme.unicodeScalars.count).prefix { $0 != "/" && $0 != "?" }
            let bracketed = authority.first == "["
            let host: ArraySlice<Unicode.Scalar>
            let rest: ArraySlice<Unicode.Scalar>
            if bracketed {
                guard let close = authority.firstIndex(of: "]") else { return false }
                host = authority[(authority.startIndex + 1)..<close]
                rest = authority[(close + 1)...]
            } else {
                host = authority.prefix { $0 != ":" }
                rest = authority[host.endIndex...]
            }
            guard !host.isEmpty, !host.contains("["), !host.contains("]") else { return false }
            if !rest.isEmpty {
                // Leading zeros are allowed, as long as what is left is a port from 1 to 65535.
                let digits = rest.dropFirst()
                let value = digits.drop { $0 == "0" }
                guard rest.first == ":", !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }),
                      (1...5).contains(value.count),
                      value.reduce(0, { $0 * 10 + Int($1.value - 48) }) <= 65535 else { return false }
            }
            return bracketed ? validIPv6(host) : validHost(host)
        }

        /// The engine's pattern path check (RuleMatch.parse): a leading /, no space, control character, ? or #, and
        /// * only at the end, where it makes the rest a prefix. As with validExactURL, the mock editor checks before
        /// saving and loading does not. Tests/Vectors/pattern-rules.json holds both sides to it.
        static func validPatternPath(_ path: String) -> Bool {
            let scalars = Array(path.unicodeScalars)
            return scalars.first == "/" && !scalars.dropLast().contains("*")
                && !scalars.contains { $0.value <= 0x20 || $0.value == 0x7F || $0 == "#" || $0 == "?" }
        }

        /// An address, then an optional zone: unreserved characters, or %25 and the URI spelling with escapes.
        private static func validIPv6(_ text: ArraySlice<Unicode.Scalar>) -> Bool {
            let parts = String(String.UnicodeScalarView(text)).split(separator: "%", maxSplits: 1,
                                                                      omittingEmptySubsequences: false)
            if parts.count == 2 {
                let zone = parts[1]
                guard zone.wholeMatch(of: #/[A-Za-z0-9_.~-]+/#) != nil
                    || (zone.hasPrefix("25") && zone.dropFirst(2).wholeMatch(of: #/(?:[A-Za-z0-9_.~-]|%[0-9A-Fa-f]{2})+/#) != nil)
                else { return false }
            }
            var address = in6_addr()
            return inet_pton(AF_INET6, String(parts[0]), &address) == 1
        }

        /// A URI reg-name kept as captured: escapes and visible Unicode, with a zero-width joiner only where IDNA
        /// allows it.
        private static func validHost(_ host: ArraySlice<Unicode.Scalar>) -> Bool {
            var index = host.startIndex
            while index < host.endIndex {
                let scalar = host[index]
                if scalar == "%" {
                    guard index + 3 <= host.endIndex,
                          host[(index + 1)...(index + 2)].allSatisfy(\.properties.isASCIIHexDigit) else { return false }
                    index += 3
                    continue
                }
                guard scalar.isASCII ? isLDH(scalar) || "_.~!$&'()*+,;=".unicodeScalars.contains(scalar)
                                     : !scalar.properties.isWhitespace else { return false }
                index += 1
            }
            // Python's str.isprintable, which the engine checks first.
            let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .surrogate, .privateUse, .unassigned,
                                                       .lineSeparator, .paragraphSeparator, .spaceSeparator]
            let unprintable = host.filter { hidden.contains($0.properties.generalCategory) }
            if unprintable.isEmpty { return true }
            guard unprintable.allSatisfy(joiners.contains) else { return false }
            return validJoinerLabels(host)
        }

        private static let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

        /// Each label with a zero-width joiner, unescaped, must be a valid IDNA label. The engine checks it with IDNA
        /// 2008 under STD3 rules; Foundation's UTS 46 applies the same contextual joiner rule and the hyphen and
        /// length checks, but could accept a code point IDNA 2008 disallows.
        private static func validJoinerLabels(_ host: ArraySlice<Unicode.Scalar>) -> Bool {
            guard let decoded = String(String.UnicodeScalarView(host)).removingPercentEncoding,
                  decoded.unicodeScalars.count <= 4 * 253 else { return false }
            let separators: Set<Unicode.Scalar> = [".", "\u{3002}", "\u{FF0E}", "\u{FF61}"]
            return decoded.unicodeScalars.split(omittingEmptySubsequences: false, whereSeparator: separators.contains)
                .allSatisfy { label in
                    guard label.contains(where: joiners.contains) else { return true }
                    guard label.count <= 4 * 63, label.allSatisfy({ !$0.isASCII || isLDH($0) }),
                          let encoded = NSURL(string: "https://" + String(String.UnicodeScalarView(label)) + "/")?.host
                    else { return false }
                    return encoded.utf8.count <= 63 && encoded.unicodeScalars.allSatisfy(isLDH)
                }
        }

        private static func isLDH(_ scalar: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "-"
        }
    }

    enum Action: Codable, Sendable {
        case mock(reply: ResponseMock.Reply)
        case breakpoint(phases: [PausePhase])
        case mapRemote(origin: MapRemoteOrigin, destinationPath: MapRemotePath? = nil)
        case rewrite(RewriteEdit)
        case simulation(NetworkSimulation)
    }

    static let addressLimit = 8

    let id: UUID
    // The capture identity key shared by TargetLabel.appIdentity and PolicyGrant.app.
    let app: String?
    let scope: Scope?
    var isAnyApp: Bool { scope == .anyApp }
    var isWebScoped: Bool { scope != nil }
    let executablePath: String?
    var scopeTitle: String? { isAnyApp ? "Any App" : executablePath }
    /// Nil for an ordinary web route. A local mock stays bound to its approved port when edited.
    let localhostPort: UInt16?
    var match: Match
    var action: Action
    var conditions: RuleConditions?
    private(set) var cachedAddresses: [String] = []
    // In-memory intent only. Activation requires a separate engine acknowledgement.
    var enabled = false
    /// A new series separates counted activations even when intermediate edits never reach the engine.
    private(set) var attemptSeries: UUID? = nil

    private enum CodingKeys: String, CodingKey {
        case id, app, scope, executablePath, localhostPort, match, action, conditions, cachedAddresses
    }

    init(id: UUID = UUID(), app: String, localhostPort: UInt16? = nil, match: Match, action: Action, conditions: RuleConditions? = nil) {
        self.id = id
        self.app = app
        scope = nil
        executablePath = nil
        self.localhostPort = localhostPort
        self.match = match
        self.action = action
        self.conditions = conditions
    }

    init(id: UUID = UUID(), anyAppMatch match: Match, action: Action, conditions: RuleConditions? = nil) {
        self.id = id
        app = nil
        scope = .anyApp
        executablePath = nil
        localhostPort = nil
        self.match = match
        self.action = action
        self.conditions = conditions
    }

    init(id: UUID = UUID(), executablePath: String, match: Match, action: Action, conditions: RuleConditions? = nil) {
        self.id = id
        app = nil
        scope = .appPath
        self.executablePath = executablePath
        localhostPort = nil
        self.match = match
        self.action = action
        self.conditions = conditions
    }

    /// Call after setting a rule's enabled intent and settings, using its previous saved version if available.
    mutating func updateAttemptSeries(from previous: SavedRule?) {
        guard enabled, action.simulation?.attemptLimit != nil else {
            attemptSeries = nil
            return
        }
        if let previous, previous.enabled, previous.id == id, let existing = previous.attemptSeries {
            let confirmation = SavedRuleConfirmation(saved: self, active: previous)
            if !confirmation.scopeChanged && !confirmation.matchChanged && !confirmation.actionChanged && !confirmation.conditionsChanged {
                attemptSeries = existing
                return
            }
        }
        attemptSeries = UUID()
    }

    func validateConditions() throws {
        guard let conditions else { return }
        try conditions.validate()
        if case .mapRemote = action {
            throw ReplayProblem(message: "Map Remote does not support request conditions.")
        }
        if action.simulation?.uploadBytesPerSecond != nil, conditions.items.contains(where: { $0.source == .json }) {
            throw ReplayProblem(message: "JSON body conditions are unavailable with upload rate limits.")
        }
    }

    static func validExecutablePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 4096 && !path.utf8.contains(0)
            && path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            && path != "/"
    }

    func matchesWebScope(executable: String?) -> Bool {
        guard let executable else { return isAnyApp }
        return scope == .appPath && executablePath?.utf8.elementsEqual(executable.utf8) == true
    }

    /// Record the original destination from an HTTP event, including its port.
    mutating func rememberDestination(_ address: String) {
        guard !isWebScoped, case .mock = action else { return }
        cachedAddresses.removeAll { $0 == address }
        cachedAddresses.insert(address, at: 0)
        if cachedAddresses.count > Self.addressLimit { cachedAddresses.removeLast() }
    }

    mutating func clearDestinations() {
        cachedAddresses.removeAll()
    }

    static func localhostPort(for destination: String?) -> UInt16? {
        guard let destination, let colon = destination.lastIndex(of: ":"),
              ["127.0.0.1", "[::1]"].contains(String(destination[..<colon])),
              let port = UInt16(destination[destination.index(after: colon)...]), port > 0 else { return nil }
        return port
    }
}

/// A reusable selection of saved rule IDs, independent of activation and precedence.
struct SavedRuleGroup: Codable, Equatable, Identifiable, Sendable {
    static let limit = 64

    let id: UUID
    let name: String
    let memberIDs: Set<UUID>

    init(id: UUID = UUID(), name: String, memberIDs: Set<UUID>) {
        self.id = id
        self.name = name
        self.memberIDs = memberIDs
    }

    private enum CodingKeys: String, CodingKey { case id, name, memberIDs }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let members = try values.decode([UUID].self, forKey: .memberIDs)
        guard members.count <= SavedMockBodyStore.ruleLimit, Set(members).count == members.count else {
            throw DecodingError.dataCorruptedError(forKey: .memberIDs, in: values,
                debugDescription: "Rule group contains too many or duplicate member IDs.")
        }
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        memberIDs = Set(members)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(memberIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .memberIDs)
    }

    /// A stored group may contain IDs of deleted rules. The editor validates those against the
    /// current rules separately, so deletion never silently changes a reusable scenario.
    static func validate(_ groups: [Self]) throws {
        guard groups.count <= limit else {
            throw ReplayProblem(message: "Remove a saved rule group before adding another. Mitten allows 64 groups.")
        }
        guard Set(groups.map(\.id)).count == groups.count else {
            throw ReplayProblem(message: "Saved rule group IDs must be unique.")
        }
        guard groups.allSatisfy({ NetworkSimulationProfile.validName($0.name) }) else {
            throw ReplayProblem(message: "Enter a group name of 1–64 UTF-8 bytes without control characters or surrounding whitespace.")
        }
        let sorted = groups.sorted { $0.name.caseInsensitiveCompare($1.name) == .orderedAscending }
        guard !zip(sorted, sorted.dropFirst()).contains(where: {
            $0.name.caseInsensitiveCompare($1.name) == .orderedSame
        }) else {
            throw ReplayProblem(message: "A saved rule group already has this name.")
        }
        guard groups.allSatisfy({ $0.memberIDs.count <= SavedMockBodyStore.ruleLimit }) else {
            throw ReplayProblem(message: "Mitten allows up to 64 members in each rule group.")
        }
    }
}

extension SavedRule.Action {
    var mockReply: ResponseMock.Reply? {
        if case .mock(let reply) = self { return reply }
        return nil
    }

    var simulation: NetworkSimulation? {
        if case .simulation(let settings) = self { return settings }
        return nil
    }
}

/// Published rules retain the saved version the engine last acknowledged.
struct SavedRuleConfirmation {
    let isCurrent: Bool
    let scopeChanged: Bool
    let matchChanged: Bool
    let conditionsChanged: Bool
    let actionChanged: Bool
    let bodyChanged: Bool
    let attemptSeriesChanged: Bool

    init(saved: SavedRule, active: SavedRule) {
        scopeChanged = !Self.sameBytes(saved.app, active.app) || saved.scope != active.scope
            || !Self.sameBytes(saved.executablePath, active.executablePath) || saved.localhostPort != active.localhostPort
        matchChanged = !Self.sameMatch(saved.match, active.match)
        conditionsChanged = saved.conditions != active.conditions
        actionChanged = !Self.sameActionSettings(saved, active)
        bodyChanged = saved.action.mockReply?.bodyFile != active.action.mockReply?.bodyFile
            || !Self.sameBytes(saved.action.mockReply?.body, active.action.mockReply?.body)
        attemptSeriesChanged = saved.action.simulation?.attemptLimit != nil && saved.attemptSeries != active.attemptSeries
        isCurrent = saved.enabled && !scopeChanged && !matchChanged && !conditionsChanged && !actionChanged && !bodyChanged && !attemptSeriesChanged
    }

    private static func sameMatch(_ first: SavedRule.Match, _ second: SavedRule.Match) -> Bool {
        switch (first, second) {
        case (.exact(let method, let url), .exact):
            second.matchesExactly(method: method, url: url)
        case (.pattern(let method, let scheme, let host, let port, let path),
              .pattern(let otherMethod, let otherScheme, let otherHost, let otherPort, let otherPath)):
            sameBytes(method, otherMethod) && scheme == otherScheme && sameBytes(host, otherHost)
                && port == otherPort && sameBytes(path, otherPath)
        default: false
        }
    }

    private static func sameActionSettings(_ first: SavedRule, _ second: SavedRule) -> Bool {
        switch (first.action, second.action) {
        case (.mock(let reply), .mock(let other)):
            reply.status == other.status && (reply.delayMs ?? 0) == (other.delayMs ?? 0)
                && reply.headers.elementsEqual(other.headers, by: {
                    sameBytes($0.name, $1.name) && sameBytes($0.value, $1.value)
                }) && first.cachedAddresses == second.cachedAddresses
        case (.breakpoint(let phases), .breakpoint(let other)):
            phases == other
        case (.mapRemote(let origin, let path), .mapRemote(let otherOrigin, let otherPath)):
            origin == otherOrigin && path == otherPath
        case (.rewrite(let edit), .rewrite(let other)):
            edit == other
        case (.simulation(let profile), .simulation(let other)):
            profile == other
        default: false
        }
    }

    private static func sameBytes(_ first: String?, _ second: String?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return first.utf8.elementsEqual(second.utf8)
    }
}
