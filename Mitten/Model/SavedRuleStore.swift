import CryptoKit
import Foundation

/// Versioned metadata for the app-owned body store. The engine receives a separate snapshot.
final class SavedRuleStore: @unchecked Sendable {
    enum StoreError: Error, Equatable {
        case unsupportedVersion(Int)
        case duplicateID
        case invalidPhases
        case invalidAddressCache
        case invalidLocalhostPort
        case invalidScope
    }

    private struct Document: Codable {
        let version: Int
        let usesKey: Bool?
        let rules: [SavedRule]
        let groups: [SavedRuleGroup]?
    }

    let bodies: SavedMockBodyStore

    convenience init() throws {
        #if DEBUG
        let debug = Self.debugStorage
        try self.init(supportDirectory: debug.root, keys: debug.keys)
        #else
        self.init(bodies: try SavedMockBodyStore.production(validate: Self.index))
        #endif
    }

    init(supportDirectory: URL, keys: any SavedMockBodyKeyProvider,
         checkpoint: @escaping (SavedMockBodyStore.Checkpoint) throws -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        bodies = try SavedMockBodyStore(supportDirectory: supportDirectory, keys: keys, checkpoint: checkpoint,
                                        validate: Self.index)
    }

    private init(bodies: SavedMockBodyStore) {
        self.bodies = bodies
    }

    #if DEBUG
    private static let debugStorage = (
        root: FileManager.default.temporaryDirectory.appending(path: "mitten-debug-rules-\(UUID())"),
        keys: ScratchRuleKey()
    )
    #endif

    private static func document(_ data: Data) throws -> Document {
        // Codable can accept duplicate keys. Check the rule list and its new condition fields
        // against the original bytes before either version validation or loading a rule.
        try validateConditionKeys(in: data)
        let document = try JSONDecoder().decode(Document.self, from: data)
        let groups = document.groups ?? []
        guard document.version == version(for: document.rules, groups: groups),
              document.version == 6 || document.version == 7 || document.groups == nil else {
            throw StoreError.unsupportedVersion(document.version)
        }
        try validate(document.rules)
        try SavedRuleGroup.validate(groups)
        guard document.usesKey != nil else { throw SavedMockBodyStore.Failure.invalidSnapshot }
        return document
    }

    private static func validateConditionKeys(in data: Data) throws {
        guard let text = String(data: data, encoding: .utf8) else { throw SavedMockBodyStore.Failure.invalidSnapshot }
        var json = HARJSON(preview: text)
        try json.acceptBOM()
        try json.object(["version", "usesKey", "groups", "rules"]) { json, field in
            guard field == "rules" else { try json.skipValue(); return }
            try json.array { json in
                try json.object(["id", "app", "scope", "executablePath", "localhostPort", "match", "action", "cachedAddresses", "conditions"]) { json, field in
                    guard field == "conditions" else { try json.skipValue(); return }
                    try json.object(["mode", "items"]) { json, field in
                        guard field == "items" else { try json.skipValue(); return }
                        try json.array { json in
                            try json.object(["source", "name", "comparison", "value"]) { json, _ in try json.skipValue() }
                        }
                    }
                }
            }
        }
        try json.verifyEnd()
    }

    private static func index(_ data: Data) throws -> SavedMockBodyStore.Index {
        let document = try document(data)
        let mocks = document.rules.compactMap { $0.action.mockReply }
        return .init(ruleCount: document.rules.count, usesKey: document.usesKey ?? false,
                     bodies: mocks.compactMap(\.bodyFile))
    }

    func rules(in snapshot: SavedMockBodyStore.Snapshot) throws -> [SavedRule] {
        guard let data = snapshot.data else { return [] }
        return try Self.document(data).rules
    }

    func groups(in snapshot: SavedMockBodyStore.Snapshot) throws -> [SavedRuleGroup] {
        guard let data = snapshot.data else { return [] }
        return try Self.document(data).groups ?? []
    }

    func recover() throws -> SavedMockBodyStore.Snapshot {
        try bodies.recover()
    }

    @discardableResult
    func save(_ rules: [SavedRule], basedOn snapshot: SavedMockBodyStore.Snapshot,
              installing drafts: [SavedMockBodyStore.Draft] = [],
              groups replacementGroups: [SavedRuleGroup]? = nil) throws -> SavedMockBodyStore.Snapshot {
        try Self.validate(rules)
        let previousGroups = try groups(in: snapshot)
        let groups = replacementGroups ?? previousGroups
        try SavedRuleGroup.validate(groups)
        if replacementGroups != nil {
            let ruleIDs = Set(rules.map(\.id))
            guard groups.allSatisfy({ previousGroups.contains($0) || $0.memberIDs.isSubset(of: ruleIDs) }) else {
                throw ReplayProblem(message: "Remove missing rules from the group before saving it.")
            }
        }
        let usesKey = snapshot.index.usesKey || rules.contains { $0.action.mockReply?.bodyFile != nil }
        let data = try JSONEncoder().encode(Document(version: Self.version(for: rules, groups: groups), usesKey: usesKey,
            rules: rules, groups: groups.isEmpty ? nil : groups))
        return try bodies.commit(data, basedOn: snapshot.revision, installing: drafts)
    }

    private static func version(for rules: [SavedRule], groups: [SavedRuleGroup]) -> Int {
        if rules.contains(where: { $0.conditions != nil }) { return 7 }
        if !groups.isEmpty { return 6 }
        if rules.contains(where: { $0.action.simulation?.attemptLimit != nil }) { return 5 }
        for rule in rules {
            if case .mapRemote = rule.action, case .pattern = rule.match { return 4 }
        }
        return rules.contains { $0.action.simulation != nil } ? 3 : 2
    }

    private static func validate(_ rules: [SavedRule]) throws {
        guard rules.count <= SavedMockBodyStore.ruleLimit else {
            throw ReplayProblem(message: "Remove a saved rule before adding another. Mitten allows 64 rules.")
        }
        guard Set(rules.map(\.id)).count == rules.count else { throw StoreError.duplicateID }
        for rule in rules {
            try rule.validateConditions()
            if rule.isWebScoped {
                guard rule.app == nil, rule.localhostPort == nil, rule.cachedAddresses.isEmpty else {
                    throw StoreError.invalidScope
                }
            } else if rule.app?.isEmpty != false {
                throw StoreError.invalidScope
            }
            guard (rule.scope == .appPath) == (rule.executablePath != nil),
                  rule.executablePath.map(SavedRule.validExecutablePath) ?? true else { throw StoreError.invalidScope }
            guard rule.localhostPort != 0 else { throw StoreError.invalidLocalhostPort }
            if case .pattern(_, _, let host, _, _) = rule.match, SavedRule.Match.canonicalRuleHost(host) != host {
                throw ReplayProblem(message: "Enter a host or a wildcard such as *.example.test.")
            }
            switch rule.action {
            case .breakpoint(let phases):
                guard !phases.isEmpty, Set(phases).count == phases.count else { throw StoreError.invalidPhases }
            case .mock(let reply):
                let method: String?
                switch rule.match {
                case .exact(let value, _), .pattern(.some(let value), _, _, _, _): method = value
                case .pattern: method = nil
                }
                try ResponseMock.validate(reply, method: method)
            case .mapRemote(let destination, _):
                guard rule.isWebScoped || rule.localhostPort != nil, rule.cachedAddresses.isEmpty else {
                    throw ReplayProblem(message: "Use Map Remote with Any App, an executable or an approved localhost port, and clear any cached addresses.")
                }
                try MapRemoteOrigin.validate(match: rule.match, port: rule.localhostPort, destination: destination)
            case .rewrite(let edit):
                guard rule.isWebScoped else { throw StoreError.invalidScope }
                try edit.validate()
                try validateWebMatch(rule.match)
            case .simulation(let settings):
                guard rule.isWebScoped else { throw StoreError.invalidScope }
                try settings.validate()
                try validateWebMatch(rule.match)
            }
            let addresses = rule.cachedAddresses
            guard addresses.count <= SavedRule.addressLimit, Set(addresses).count == addresses.count else {
                throw StoreError.invalidAddressCache
            }
        }
    }

    private static func validateWebMatch(_ match: SavedRule.Match) throws {
        func validMethod(_ method: String) -> Bool {
            method.utf8.count <= MessageLimits.method && Header.isToken(method)
        }

        switch match {
        case .exact(let method, let url):
            guard validMethod(method), url.utf8.count <= MessageLimits.url, SavedRule.Match.validExactURL(url) else {
                throw ReplayProblem(message: "Enter a method and a complete HTTP or HTTPS URL.")
            }
        case .pattern(let method, _, _, let port, let path):
            guard method.map(validMethod) ?? true, port.map({ (1...65535).contains($0) }) ?? true,
                  path.utf8.count <= MessageLimits.url, SavedRule.Match.validPatternPath(path) else {
                throw ReplayProblem(message: "Enter a valid host and path match for the rule.")
            }
        }
    }
}

#if DEBUG
/// Debug uses a process-private scratch store. Tests can retain this provider across store reopen.
final class ScratchRuleKey: SavedMockBodyKeyProvider {
    private let key = SymmetricKey(size: .bits256)
    func load() -> SymmetricKey? { key }
    func create() -> SymmetricKey { key }
}
#endif
