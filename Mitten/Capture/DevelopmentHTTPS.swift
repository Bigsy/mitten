import CryptoKit
import Darwin
import Foundation
import Security

enum HTTPSInspectionTarget: Equatable, Sendable {
    case app(PolicyGrant)
    case domain(String)

    static func app(path: String, identity: String) throws -> Self {
        guard AppIdentity.canonical(path) == path, AppIdentity.resolve(path: path).identity == identity else {
            throw ReplayProblem(message: "Mitten could not verify this executable’s location. Make a fresh connection and try again.")
        }
        let root = identity.hasPrefix("bundle:") ? AppIdentity.outermostBundle(path) : nil
        guard let binding = AppIdentity.binding(of: URL(fileURLWithPath: root ?? path), allowApplePlatform: true) else {
            throw ReplayProblem(message: "Mitten could not validate the executable’s signing identity. You can review inspection for its domain.")
        }
        return .app(PolicyGrant(app: identity, roots: root.map { [$0] },
                                executable: root == nil ? path : nil, binding: binding))
    }
}

struct HTTPSInspection: Codable, Equatable, Sendable {
    var apps: [PolicyGrant] = []
    var domains: [String] = []

    mutating func set(_ target: HTTPSInspectionTarget, enabled: Bool) {
        switch target {
        case .app(let grant):
            apps.removeAll { $0.app == grant.app }
            if enabled { apps.append(grant) }
        case .domain(let domain):
            domains.removeAll { $0 == domain }
            if enabled { domains.append(domain) }
        }
    }
}

struct DevelopmentAppGrant: Codable, Equatable, Identifiable, Sendable {
    var id: String { evidence.app }
    let title: String
    let evidence: PolicyGrant

    init(target: TargetLabel) throws {
        guard let path = target.path, AppIdentity.canonical(path) == path, !AppIdentity.isSystem(path),
              let root = AppIdentity.outermostBundle(path), let app = target.appIdentity else {
            throw ReplayProblem(message: "Choose a captured request from a signed development app bundle.")
        }
        try self.init(root: root, app: app, title: target.name)
    }

    init(bundleURL: URL) throws {
        guard let root = AppIdentity.canonical(bundleURL.path), root.hasSuffix(".app"),
              let bundle = Bundle(url: URL(fileURLWithPath: root)), let identifier = bundle.bundleIdentifier else {
            throw ReplayProblem(message: "Choose a signed development app bundle.")
        }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? bundleURL.deletingPathExtension().lastPathComponent
        try self.init(root: root, app: "bundle:" + identifier, title: name)
    }

    private init(root: String, app: String, title: String) throws {
        guard let signed = AppIdentity.signedDevelopmentCode(at: root, app: app) else {
            throw ReplayProblem(message: "This app must be signed with a team and declare MittenDevelopmentClient in its signed Info.plist.")
        }
        self.title = title
        evidence = PolicyGrant(app: app, roots: [root], binding: signed.team, developmentCode: signed.code)
    }

    /// A new location or signed build needs a new grant.
    var isAvailable: Bool {
        guard let roots = evidence.roots, roots.count == 1, let root = roots.first,
              let signed = AppIdentity.signedDevelopmentCode(at: root, app: id) else { return false }
        return signed.team == evidence.binding && signed.code == evidence.developmentCode
    }
}

struct DevelopmentHTTPSGrants: Codable, Sendable {
    static let key = "httpsEnablement.v2"
    var apps: [DevelopmentAppGrant] = []
    var services: [DevelopmentServiceGrant]? = nil
    var localhost: [DevelopmentLocalhostGrant]? = nil
    var inspection: HTTPSInspection? = nil
    /// Localhost ports to capture for every client, in ascending order.
    var watchedPorts: [UInt16]? = nil

    init(defaults: UserDefaults) {
        guard let data = defaults.data(forKey: Self.key), data.count <= EngineControl.commandLimit,
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.apps.count <= CapturePolicyDocument.identityLimit else { return }
        var seen = Set<String>()
        apps = saved.apps.filter { seen.insert($0.id).inserted }
        var serviceKeys = Set<String>()
        services = saved.services?.filter { $0.isValid && serviceKeys.insert($0.domain).inserted }
        if let candidate = saved.inspection, (try? Self.inspectionPolicy(candidate).validate()) != nil {
            inspection = candidate
        }
        let ports = Set(saved.watchedPorts ?? []).subtracting([0]).sorted()
        watchedPorts = ports.isEmpty || ports.count > CapturePolicyDocument.watchedPortLimit ? nil : ports
        var localhostApps = Set<String>()
        let remote = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0.evidence) })
        localhost = saved.localhost?.filter { grant in
            grant.port > 0 && (remote[grant.id] == nil || remote[grant.id] == grant.client.evidence)
                && localhostApps.insert(grant.id).inserted
        }
    }

    func save(to defaults: UserDefaults) throws {
        try defaults.set(encoded(), forKey: Self.key)
    }

    func validate() throws {
        _ = try encoded()
        if let inspection { try Self.inspectionPolicy(inspection).validate() }
    }

    private static func inspectionPolicy(_ inspection: HTTPSInspection) -> CapturePolicyDocument {
        var policy = CapturePolicyDocument.empty()
        policy.development = true
        policy.inspectionApps = inspection.apps
        policy.httpsDomains = inspection.domains
        return policy
    }

    private func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard apps.count <= CapturePolicyDocument.identityLimit,
              (localhost?.count ?? 0) <= CapturePolicyDocument.identityLimit,
              (services?.count ?? 0) <= CapturePolicyDocument.domainLimit,
              (watchedPorts?.count ?? 0) <= CapturePolicyDocument.watchedPortLimit,
              data.count <= EngineControl.commandLimit else {
            throw ReplayProblem(message: "The saved development grants exceed the size limit.")
        }
        return data
    }

    mutating func approveHTTPS(_ grant: DevelopmentAppGrant) {
        apps.removeAll { $0.id == grant.id }
        apps.append(grant)
        localhost?.removeAll { $0.id == grant.id && $0.client.evidence != grant.evidence }
    }

    mutating func approveLocalhost(_ grant: DevelopmentLocalhostGrant) {
        apps.removeAll { $0.id == grant.id && $0.evidence != grant.client.evidence }
        localhost = (localhost ?? []).filter { $0.id != grant.id } + [grant]
    }

    func policy(available: (DevelopmentAppGrant) -> Bool = { $0.isAvailable }) -> CapturePolicyDocument {
        var policy = CapturePolicyDocument.empty()
        policy.development = true
        policy.apps = apps.filter(available).map(\.evidence)
        policy.httpsApps = policy.apps.map(\.app)
        policy.httpsServices = services
        policy.inspectionApps = inspection?.apps
        policy.httpsDomains = inspection?.domains ?? []
        policy.watchedPorts = watchedPorts
        for grant in localhost ?? [] where available(grant.client) {
            policy.approveDevelopmentIdentity(grant.client.evidence)
            if policy.localhostPorts == nil { policy.localhostPorts = [:] }
            policy.localhostPorts?[grant.id] = grant.port
        }
        return policy
    }
}

struct DevelopmentLocalhostGrant: Codable, Equatable, Identifiable, Sendable {
    let client: DevelopmentAppGrant
    let port: UInt16
    var id: String { client.id }
}

struct GuidedHTTPSCandidate: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case app(TargetLabel, FlowEvent.Origin)
        case service(domain: String, endpoint: String)
    }

    let session: String
    let flowID: String
    let target: Target

    var scope: TrafficScope {
        switch target {
        case .app(let label, _): TrafficScope.app(label)
        case .service(let domain, _): TrafficScope(kind: .domain, key: domain, title: domain)
        }
    }

    static func app(from flow: TrafficFlow, session: String) -> Self? {
        guard isLiveTLS(flow, session: session), let label = flow.origin, label.system != true,
              let origin = flow.nativeTunnel?.origin, let path = origin.path, path == label.path,
              origin.pid == label.pid, origin.pidVersion != nil, label.appIdentity?.hasPrefix("bundle:") == true,
              AppIdentity.outermostBundle(path) != nil else { return nil }
        return Self(session: session, flowID: flow.id, target: .app(label, origin))
    }

    static func service(from flow: TrafficFlow, session: String) -> Self? {
        guard isLiveTLS(flow, session: session), let tunnel = flow.tunnel,
              let path = flow.nativeTunnel?.origin?.path, !AppIdentity.isSystem(path),
              let sni = tunnel.sni, sni.utf8.allSatisfy({ $0 < 128 }), let domain = AppIdentity.domainKey(sni),
              domain == tunnel.key, let endpoint = tunnel.destination,
              let url = DevelopmentServiceGrant.approvalURL(domain: domain, endpoint: endpoint),
              tunnel.port == url.port else { return nil }
        return Self(session: session, flowID: flow.id, target: .service(domain: domain, endpoint: endpoint))
    }

    static func isLiveTLS(_ flow: TrafficFlow, session: String) -> Bool {
        flow.nativeTunnel?.session == session && flow.method == "TLS" && flow.tunnel != nil &&
            !flow.interrupted && !flow.isLocallySent
    }

    func resolveApp() throws -> DevelopmentAppGrant {
        guard case .app(let label, _) = target else { throw ReplayProblem(message: "Select an app’s TLS connection.") }
        let grant = try DevelopmentAppGrant(target: label)
        guard verifiesApp(grant) else {
            throw ReplayProblem(message: "Select a fresh TLS connection from the app’s signed main executable, or choose the development app explicitly.")
        }
        return grant
    }

    func verifiesApp(_ grant: DevelopmentAppGrant,
                     runningHash: (FlowEvent.Origin) -> String? = ProcessCatalog.runningCodeHash) -> Bool {
        guard case .app(let label, let origin) = target, grant.id == label.appIdentity,
              let code = grant.evidence.developmentCode, origin.path == code.path else { return false }
        return runningHash(origin) == code.cdHash
    }
}

enum GuidedHTTPSGrant: Equatable, Sendable {
    case app(DevelopmentAppGrant)
    case service(DevelopmentServiceGrant)

    var title: String {
        switch self {
        case .app(let grant): grant.title
        case .service(let grant): grant.domain
        }
    }

    func matches(_ event: FlowEvent) -> Bool {
        guard event.type == .request, event.urlTruncated != true, let url = event.url,
              let authority = URLComponents(string: url), authority.scheme == "https", authority.host != nil else { return false }
        switch self {
        case .app(let grant):
            guard let code = grant.evidence.developmentCode, let origin = event.origin,
                  origin.path == code.path else { return false }
            return event.developmentMockBinding == code.cdHash || ProcessCatalog.runningCodeHash(for: origin) == code.cdHash
        case .service(let grant):
            guard let host = authority.encodedHost, AppIdentity.domainKey(host) == grant.domain,
                  event.destination == grant.endpoint,
                  let approval = DevelopmentServiceGrant.approvalURL(domain: grant.domain, endpoint: grant.endpoint) else { return false }
            return (authority.port ?? 443) == approval.port
        }
    }
}

/// The service responds to HEAD /.well-known/mitten-https with 204 and
/// X-Mitten-Allow-HTTPS: 1, over its ordinarily trusted HTTPS connection.
struct DevelopmentServiceGrant: Codable, Equatable, Identifiable, Sendable {
    let domain: String
    let endpoint: String
    let leafSHA256: String
    var id: String { domain }

    var isValid: Bool {
        Self.approvalURL(domain: domain, endpoint: endpoint) != nil
            && leafSHA256.isLowercaseSHA256
    }

    static func approvalURL(domain: String, endpoint: String) -> URL? {
        guard domain.utf8.allSatisfy({ $0 < 128 }), AppIdentity.domainKey(domain) == domain,
              let parsed = URLComponents(string: "https://" + endpoint),
              let host = parsed.encodedHost, let port = parsed.port, (1...65535).contains(port),
              let key = AppIdentity.domainKey(host), endpoint == "\(key):\(port)" else { return nil }
        var ipv4 = in_addr()
        guard key.hasPrefix("[") || inet_pton(AF_INET, key, &ipv4) == 1 else { return nil }
        return URL(string: "https://\(domain):\(port)/.well-known/mitten-https")
    }

    static func approve(domain: String, endpoint: String) async throws -> Self {
        guard let url = approvalURL(domain: domain, endpoint: endpoint) else {
            throw ReplayProblem(message: "Select a TLS tunnel with a valid server name and IP destination.")
        }
        let verifier = ServiceConsentVerifier()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        let session = URLSession(configuration: configuration, delegate: verifier, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 204,
              http.value(forHTTPHeaderField: "X-Mitten-Allow-HTTPS") == "1",
              let fingerprint = verifier.fingerprint, verifier.endpoint == endpoint else {
            throw ReplayProblem(message: "The service did not confirm development HTTPS access.")
        }
        return Self(domain: domain, endpoint: endpoint, leafSHA256: fingerprint)
    }
}

private final class ServiceConsentVerifier: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var leaf: String?
    private var remoteEndpoint: String?
    var fingerprint: String? { lock.withLock { leaf } }
    var endpoint: String? { lock.withLock { remoteEndpoint } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(certificate) as Data
        lock.withLock { leaf = SHA256.hash(data: der).hex() }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.transactionMetrics.count == 1, let transaction = metrics.transactionMetrics.first,
              !transaction.isProxyConnection, transaction.resourceFetchType == .networkLoad,
              let address = transaction.remoteAddress, let host = AppIdentity.domainKey(address),
              let port = transaction.remotePort else { return }
        lock.withLock { remoteEndpoint = "\(host):\(port)" }
    }
}
