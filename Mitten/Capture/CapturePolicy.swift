import Foundation

/// One identity in a capture policy, with the evidence it was approved with: the bundle roots for a
/// bundle identity or the executable for a path identity, and the binding (the validated team ID when
/// HTTPS was enabled, or `unsigned`), which is saved with the grant and never re-resolved.
struct PolicyGrant: Codable, Equatable, Sendable {
    struct DevelopmentCode: Codable, Equatable, Sendable {
        let path: String
        let cdHash: String
    }

    let app: String
    var roots: [String]? = nil
    var executable: String? = nil
    let binding: String
    var developmentCode: DevelopmentCode? = nil
}

/// One revision of the capture policy. Revision 1 goes to the
/// engine in policy.json and its routing part to the extension in routing.json; later revisions go by
/// setPolicy. The engine, the helper and the extension each enforce the same limits.
struct CapturePolicyDocument: Codable, Equatable, Sendable {
    static let identityLimit = 256
    static let rootLimit = 64
    static let domainLimit = 512
    static let watchedPortLimit = 32
    static let routingLimit = 64 * 1024

    var revision: Int
    var apps: [PolicyGrant] = []
    var httpsApps: [String] = []
    var httpsDomains: [String] = []
    var system = false
    var paused = false
    /// Enables production inspection grants and code-bound rules for opted-in development clients.
    var development: Bool? = nil
    var httpsServices: [DevelopmentServiceGrant]? = nil
    var inspectionApps: [PolicyGrant]? = nil
    /// One explicitly selected localhost TCP port per approved app identity.
    var localhostPorts: [String: UInt16]? = nil
    /// Engine only, while the capture CA is trusted.
    var localhostHTTPS: Bool? = nil
    /// Localhost TCP ports captured for every client, in ascending order.
    var watchedPorts: [UInt16]? = nil

    var localhostRoutes: [LocalhostRoute] {
        apps.compactMap { entry in
            guard let port = localhostPorts?[entry.app], let code = entry.developmentCode else { return nil }
            return LocalhostRoute(app: entry.app, path: code.path, team: entry.binding, cdHash: code.cdHash, port: port)
        }
    }

    struct LocalhostRoute: Encodable {
        let app: String
        let path: String
        let team: String
        let cdHash: String
        let port: UInt16
    }

    static func empty(revision: Int = 1) -> Self { Self(revision: revision) }

    /// Changing the approved build for one scope never transfers the other scope to it.
    mutating func approveDevelopmentIdentity(_ grant: PolicyGrant) {
        if let index = apps.firstIndex(where: { $0.app == grant.app }) {
            guard apps[index] != grant else { return }
            httpsApps.removeAll { $0 == grant.app }
            removeLocalhostPort(for: grant.app)
            apps[index] = grant
        } else {
            apps.append(grant)
        }
    }

    /// While the capture CA is untrusted: no HTTPS apps, services, inspection or domains, and no localhost HTTPS.
    mutating func suspendHTTPS() {
        httpsApps = []
        httpsServices = nil
        inspectionApps = nil
        httpsDomains = []
        localhostHTTPS = nil
    }

    mutating func removeLocalhostPort(for app: String) {
        localhostPorts?[app] = nil
        if localhostPorts?.isEmpty == true { localhostPorts = nil }
    }

    /// Watches a port or stops watching it, keeping the order. No ports leaves nil, as before any was watched.
    static func setting(_ port: UInt16, watched: Bool, in ports: [UInt16]?) -> [UInt16]? {
        var ports = Set(ports ?? [])
        if watched { ports.insert(port) } else { ports.remove(port) }
        return ports.isEmpty ? nil : ports.sorted()
    }

    func mockGrant(for app: String, localhostPort: UInt16?) -> PolicyGrant? {
        let authorized = localhostPort.map { localhostPorts?[app] == $0 } ?? httpsApps.contains(app)
        return authorized ? apps.first { $0.app == app } : nil
    }

    struct Problem: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    func validate() throws {
        guard revision >= 1, apps.count <= Self.identityLimit, httpsDomains.count <= Self.domainLimit else {
            throw Problem(message: "The policy has more identities or domains than Mitten allows.")
        }
        let identities = Set(apps.map(\.app))
        guard identities.count == apps.count, Set(httpsApps).count == httpsApps.count,
              httpsApps.allSatisfy(identities.contains) else {
            throw Problem(message: "Every app with HTTPS enabled needs one entry with its evidence.")
        }
        for grant in apps + (inspectionApps ?? []) {
            let bindingValid = grant.binding == "unsigned" || grant.binding == "apple"
                || (grant.binding.utf8.count == 10 && grant.binding.allSatisfy { $0.isASCII && ($0.isNumber || $0.isUppercase) })
            guard bindingValid, (grant.roots?.count ?? 0) <= Self.rootLimit else {
                throw Problem(message: "\(grant.app) has an invalid binding or too many bundle roots.")
            }
        }
        guard httpsDomains.allSatisfy({ AppIdentity.domainKey($0) == $0 }), Set(httpsDomains).count == httpsDomains.count else {
            throw Problem(message: "Domain keys must be normalised, such as api.example.com or [2001:db8::1].")
        }
        if development == true {
            guard apps.filter({ httpsApps.contains($0.app) || localhostPorts?[$0.app] != nil }).allSatisfy({ grant in
                      guard let code = grant.developmentCode, grant.binding != "unsigned", grant.binding != "apple",
                            code.cdHash.isLowercaseHex(length: 40) else { return false }
                      return grant.roots?.contains(where: { code.path.hasPrefix($0 + "/") }) == true
                  }) else {
                throw Problem(message: "Development capture requires an explicitly opted-in signed executable.")
            }
        }
        if let inspectionApps {
            guard development == true, inspectionApps.count <= Self.identityLimit,
                  Set(inspectionApps.map(\.app)).count == inspectionApps.count,
                  inspectionApps.allSatisfy({ $0.developmentCode == nil }) else {
                throw Problem(message: "Each HTTPS inspection app needs one verified identity.")
            }
        }
        if let localhostPorts {
            let routes = localhostRoutes
            guard development == true, routes.count == localhostPorts.count,
                  Set(routes.map(\.path)).count == routes.count,
                  routes.allSatisfy({ $0.port > 0 }) else {
                throw Problem(message: "Each localhost port requires one approved signed executable.")
            }
        }
        if localhostHTTPS != nil, development != true {
            throw Problem(message: "Localhost HTTPS requires a development capture policy.")
        }
        if let watchedPorts {
            guard development == true, !watchedPorts.isEmpty, watchedPorts.count <= Self.watchedPortLimit,
                  watchedPorts[0] > 0, zip(watchedPorts, watchedPorts.dropFirst()).allSatisfy({ $0 < $1 }) else {
                throw Problem(message: "Watch up to \(Self.watchedPortLimit) different localhost ports.")
            }
        }
        if let httpsServices {
            guard development == true, httpsServices.count <= Self.domainLimit,
                  Set(httpsServices.map(\.domain)).count == httpsServices.count,
                  httpsServices.allSatisfy(\.isValid) else {
                throw Problem(message: "Each HTTPS service must have one valid host, endpoint and certificate.")
            }
        }
        guard try routing().count <= Self.routingLimit else {
            throw Problem(message: "The capture routes exceed the \(ByteSize.text(Self.routingLimit)) routing limit.")
        }
    }

    /// The routing part the extension installs: the granted identities with their evidence, and system processes.
    func routing() throws -> Data {
        struct Routing: Encodable {
            let v: Int
            let revision: Int
            let system: Bool
            let grants: [PolicyGrant]
            let localhost: [LocalhostRoute]?
            let watchedPorts: [UInt16]?
        }
        let granted = development == true ? inspectionApps ?? [] : httpsApps.compactMap { app in apps.first { $0.app == app } }
        let localhost = localhostRoutes
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let inspection = development == true && !granted.isEmpty
        let version = watchedPorts != nil ? 4 : inspection ? 3 : (localhost.isEmpty ? 1 : 2)
        return try encoder.encode(Routing(v: version, revision: revision, system: system, grants: granted,
                                          localhost: version == 1 ? nil : localhost, watchedPorts: watchedPorts))
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
