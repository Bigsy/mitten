// Activation and proxy setup adapted from mitmproxy_rs v0.12.9 (MIT).
import CryptoKit
import Darwin
import NetworkExtension
import OSLog
import Security
import SystemExtensions

private let log = Logger(subsystem: CodeIdentity.hostID, category: "network extension")

/// A live UI-owned authorization endpoint, created only after Start Capture.
/// Certificate/version subprocesses cannot acquire a permit through ancestry.
final class CaptureAuthorization: @unchecked Sendable {
    /// All Apps: session, rules socket, MITTEN_CAPTURE_SCOPE=all and MITTEN_ROUTING_DIGEST, the SHA-256 of
    /// revision 1's routing file, which can be larger than a permit. The app's permit never names
    /// MITTEN_MEMBERS, the retired PID scope's process list, so a helper that carries one is refused.
    static let managedSetupKey = "MITTEN_REQUIRE_MANAGED_SETUP"
    static let policyKeys = Set(["MITTEN_SESSION_ID", "MITTEN_RULES_SOCKET", "MITTEN_MEMBERS",
                                 "MITTEN_CAPTURE_SCOPE", "MITTEN_ROUTING_DIGEST", managedSetupKey])
    /// The most bytes a permit request can have, its newline included.
    static let requestLimit = 16_384
    /// How long either end of a permit exchange waits for the other.
    static let exchangeTimeout: Duration = .seconds(1)
    let path: String
    private let policy: [String: String]
    private let lock = NSLock()
    private var engine: ProcessIdentity?
    private var stopped = false
    private var resumed = false
    private let listener: Int32
    private let source: DispatchSourceRead

    init(path: String, policy: [String: String]) throws {
        self.path = path
        self.policy = policy
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        listener = descriptor
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        guard UnixSocket.withAddress(path, { bind(descriptor, $0, $1) }) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              listen(descriptor, 4) == 0 else {
            Darwin.close(descriptor)
            unlink(path)
            throw POSIXError(.EIO)
        }
        source = DispatchSource.makeReadSource(fileDescriptor: listener,
            queue: DispatchQueue(label: "Mitten capture authorization"))
        source.setCancelHandler { Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in self?.acceptRequest() }
    }

    func start(engine: ProcessIdentity) {
        let resume = lock.withLock {
            guard !stopped, !resumed else { return false }
            self.engine = engine
            resumed = true
            return true
        }
        if resume { source.resume() }
    }

    func stop() {
        let resume = lock.withLock {
            stopped = true
            engine = nil
            let pending = !resumed
            resumed = true
            return pending
        }
        source.cancel()
        if resume { source.resume() }
        unlink(path)
    }

    deinit { stop() }

    /// For tests: the app checks and writes under one lock hold, through `issue`.
    func permits(_ request: [String: String], helper: ProcessIdentity, currentEngine: ProcessIdentity) -> Bool {
        lock.withLock { allows(request, helper: helper, currentEngine: currentEngine) }
    }

    private func allows(_ request: [String: String], helper: ProcessIdentity, currentEngine: ProcessIdentity) -> Bool {
        !stopped && request == policy && engine?.isSameProcess(as: currentEngine) == true
            && currentEngine.parent == getpid() && helper.parent == currentEngine.id
    }

    @discardableResult
    func issue(_ request: [String: String], helper: ProcessIdentity, currentEngine: ProcessIdentity,
               write: () -> Void) -> Bool {
        lock.withLock {
            guard allows(request, helper: helper, currentEngine: currentEngine) else { return false }
            // Final issuance and Stop's revocation have a single ordering.
            write()
            return true
        }
    }

    private func acceptRequest() {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        Self.configure(client)
        guard let peer = UnixSocket.peerPID(client), let request = Self.readPolicy(client),
              let helper = ProcessCatalog.identity(peer),
              let currentEngine = ProcessCatalog.identity(helper.parent) else { return }
        issue(request, helper: helper, currentEngine: currentEngine) {
            var accepted: UInt8 = 1
            _ = Darwin.write(client, &accepted, 1)
        }
    }

    static func request(path: String, policy: [String: String], host: pid_t) -> Bool {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { return false }
        defer { Darwin.close(client) }
        configure(client)
        guard UnixSocket.withAddress(path, { connect(client, $0, $1) }) == 0,
              UnixSocket.peerPID(client) == host, EmbeddedRedirector.trustedHost(host),
              var bytes = try? JSONSerialization.data(withJSONObject: policy) else { return false }
        bytes.append(10)
        guard bytes.count <= requestLimit,
              bytes.withUnsafeBytes({ Darwin.write(client, $0.baseAddress, $0.count) }) == bytes.count else { return false }
        var accepted: UInt8 = 0
        return Darwin.read(client, &accepted, 1) == 1 && accepted == 1
    }

    private static func configure(_ fd: Int32) {
        var timeout = timeval(tv_sec: Int(exchangeTimeout.components.seconds), tv_usec: 0)
        var yes: Int32 = 1
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Darwin accept() inherits the listener's nonblocking flag. Reads here
        // deliberately wait (with a timeout) while the helper validates the UI.
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
    }

    private static func readPolicy(_ fd: Int32) -> [String: String]? {
        var bytes = Data()
        var byte: UInt8 = 0
        let deadline = ContinuousClock.now + exchangeTimeout
        while bytes.count < requestLimit, ContinuousClock.now < deadline, Darwin.read(fd, &byte, 1) == 1 {
            if byte == 10 { return (try? JSONSerialization.jsonObject(with: bytes)) as? [String: String] }
            bytes.append(byte)
        }
        return nil
    }
}

/// Helper app to install the system extension and set up the transparent proxy.
enum EmbeddedRedirector {
    enum InstallResult: Int32 { case installed = 0, failed, restartRequired, blocked, damaged }

    /// The path mitmproxy_rs's redirector uses for the engine with this PID. The engine launches the helper
    /// with it, and the helper gives it to the extension as the proxy's server address.
    static func redirectorSocket(engine: pid_t) -> String { "/tmp/mitmproxy-\(engine)" }

    /// Standalone setup may activate the extension, but it never configures or starts a proxy.
    static func installOnly() async -> InstallResult {
        let parent = getppid()
        guard parent > 1, let host = ProcessCatalog.identity(parent),
              host.path == Bundle.main.executableURL?.path, trustedHost(parent), getppid() == parent,
              ProcessCatalog.identity(parent).map(host.isSameProcess) == true else { return .failed }

        let lifetime = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        lifetime.setEventHandler { _exit(1) }
        lifetime.resume()
        defer { lifetime.cancel() }
        guard getppid() == parent else { return .failed }
        do {
            _ = try CaptureRuntime.verifyInstallableExtension()
            try await SystemExtensionInstaller.run()
            return .installed
        } catch SystemExtensionInstaller.ActivationError.restartRequired {
            return .restartRequired
        } catch {
            switch SystemExtensionInstaller.category(error) {
            case .policyBlocked: return .blocked
            case .damaged: return .damaged
            case .indeterminate: return .failed
            }
        }
    }

    // Only the engine directly launched by a signed Mitten UI may use this
    // entitled entry point. Environment values alone are not authorization.
    static func authorizedParent(_ engine: pid_t,
                                 lookup: (pid_t) -> ProcessIdentity? = ProcessCatalog.identity,
                                 trustedHost: (pid_t) -> Bool = trustedHost) -> Bool {
        guard let child = lookup(engine), let host = lookup(child.parent),
              host.path == Bundle.main.executableURL?.path,
              trustedHost(host.id),
              let confirmed = lookup(engine), child.isSameProcess(as: confirmed),
              confirmed.parent == host.id,
              lookup(host.id).map(host.isSameProcess) == true else { return false }
        return true
    }

    static func trustedHost(_ pid: pid_t) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        let rule = CodeIdentity.developerIDRequirement(for: CodeIdentity.hostID)
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess
            && SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess
            && code.map { SecCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
    }

    static func status(_ state: String) {
        FileHandle.standardError.write(Data("MITTEN_STARTUP \(state)\n".utf8))
    }

    static func validInvocation(arguments: [String], environment: [String: String], engine: pid_t) -> Bool {
        // All Apps only. No process list: the routing file, bound to the permit by its digest.
        let scoped = environment["MITTEN_CAPTURE_SCOPE"] == "all"
            && (environment["MITTEN_MEMBERS"] ?? "").isEmpty
            && environment["MITTEN_ROUTING_FILE"]?.hasPrefix("/") == true
            && environment["MITTEN_ROUTING_DIGEST"]?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        return engine > 1 && arguments.count == 3
            && arguments[1] == "--mitten-extension" && arguments[2] == redirectorSocket(engine: engine)
            && environment["MITTEN_RULES_SOCKET"]?.hasPrefix("/") == true
            && environment["MITTEN_SESSION_ID"]?.isEmpty == false
            && scoped
    }

    /// The routing file's contents, if its SHA-256 is the digest the UI's permit names and it is within the
    /// routing limit. The permit check (requireParent) has already compared the digest with the UI's.
    static func routing(path: String, digest: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: CapturePolicyDocument.routingLimit + 1),
              data.count <= CapturePolicyDocument.routingLimit,
              SHA256.hash(data: data).hex() == digest else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Older providers read only the v1 option. Give them the ordinary routes with no localhost consent.
    static func routingOptions(_ routing: String) throws -> [String: NSObject] {
        guard var document = try JSONSerialization.jsonObject(with: Data(routing.utf8)) as? [String: Any] else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        if document["v"] as? Int == 4 {
            // Watched ports: an older provider gets the same routes without them, and never names the capability.
            guard Set(document.keys) == ["v", "revision", "system", "grants", "localhost", "watchedPorts"],
                  let grants = document["grants"] as? [Any], let localhost = document["localhost"] as? [Any] else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            document["watchedPorts"] = nil
            document["v"] = !grants.isEmpty ? 3 : localhost.isEmpty ? 1 : 2
            if grants.isEmpty && localhost.isEmpty { document["localhost"] = nil }
            let unwatched = try JSONSerialization.data(withJSONObject: document)
            var options = try routingOptions(String(decoding: unwatched, as: UTF8.self))
            options["mittenWatchedRouting"] = routing as NSString
            return options
        }
        guard document["v"] as? Int == 2 else { return ["mittenRouting": routing as NSString] }
        guard Set(document.keys) == ["v", "revision", "system", "grants", "localhost"],
              (document["grants"] as? [Any])?.isEmpty == true else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        document["v"] = 1
        document["localhost"] = nil
        let legacy = try JSONSerialization.data(withJSONObject: document)
        return ["mittenRouting": String(decoding: legacy, as: UTF8.self) as NSString,
                "mittenScopedRouting": routing as NSString]
    }

    static func run() async throws {
        let version = Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String
        log.debug("starting mitmproxy redirector app \(version, privacy: .public) with \(CommandLine.arguments, privacy: .public)")
        
        let environment = ProcessInfo.processInfo.environment
        let engine = getppid()
        guard validInvocation(arguments: CommandLine.arguments, environment: environment, engine: engine),
              let rules = environment["MITTEN_RULES_SOCKET"],
              let session = environment["MITTEN_SESSION_ID"], !session.isEmpty else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        guard let path = environment["MITTEN_ROUTING_FILE"], let digest = environment["MITTEN_ROUTING_DIGEST"],
              let routing = routing(path: path, digest: digest) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }

        // The engine owns this helper. Watch its exit independently of the approval callbacks.
        let lifetime = DispatchSource.makeProcessSource(identifier: engine, eventMask: .exit, queue: .global())
        lifetime.setEventHandler { _exit(0) }
        lifetime.resume()
        defer { lifetime.cancel() }
        try requireParent(engine)
        let managedOnly = environment[CaptureAuthorization.managedSetupKey] == "1"
        if !managedOnly { try await SystemExtensionInstaller.run() }
        try requireParent(engine)
        try await startProxy(engine: engine, rules: rules, routing: routing, session: session, managedOnly: managedOnly)
    }

    static func requireParent(_ engine: pid_t) throws {
        let environment = ProcessInfo.processInfo.environment
        let policy = environment.filter { CaptureAuthorization.policyKeys.contains($0.key) }
        guard getppid() == engine, authorizedParent(engine),
              let host = ProcessCatalog.identity(engine)?.parent,
              let path = environment["MITTEN_AUTH_SOCKET"],
              CaptureAuthorization.request(path: path, policy: policy, host: host) else { throw CancellationError() }
    }
}

final class SystemExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    enum ActivationError: Error { case restartRequired }

    static func run() async throws {
        let inst = SystemExtensionInstaller()
        defer { withExtendedLifetime(inst) {} }

        try await withCheckedThrowingContinuation { continuation in
            inst.continuation = continuation

            let request = OSSystemExtensionRequest.activationRequest(
                forExtensionWithIdentifier: CodeIdentity.extensionID,
                queue: DispatchQueue.main
            )
            request.delegate = inst
            OSSystemExtensionManager.shared.submitRequest(request)
            log.debug("system extension request submitted")
        }

    }

    private var continuation: CheckedContinuation<Void, Error>?

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        log.debug("requesting to replace existing network extension \(existing.bundleShortVersion, privacy: .public) with \(ext.bundleShortVersion, privacy: .public)")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        EmbeddedRedirector.status("extension-pending")
        FileHandle.standardError.write(Data("Approve Mitten Network Extension in System Settings.\n".utf8))
    }

    /// What a failed activation means. macOS reports no denial: a request stays pending until approved or
    /// abandoned, so a failure is policy, a damaged or incomplete build, or indeterminate.
    enum FailureCategory: String { case policyBlocked, damaged, indeterminate }

    static func category(_ error: Error) -> FailureCategory {
        let failure = error as NSError
        guard failure.domain == OSSystemExtensionErrorDomain else { return .indeterminate }
        switch OSSystemExtensionError.Code(rawValue: failure.code) {
        case .forbiddenBySystemPolicy: return .policyBlocked
        case .missingEntitlement, .unsupportedParentBundleLocation, .extensionNotFound, .extensionMissingIdentifier,
             .duplicateExtensionIdentifer, .unknownExtensionCategory, .codeSignatureInvalid, .validationFailed:
            return .damaged
        default: return .indeterminate
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        log.debug("system extension install failed: \(error, privacy: .public)")
        let code = (error as NSError).code
        let message: String
        switch Self.category(error) {
        case .policyBlocked: message = "MITTEN_EXTENSION_POLICY_BLOCKED"
        case .damaged: message = "MITTEN_EXTENSION_DAMAGED \(code)"
        case .indeterminate: message = "MITTEN_EXTENSION_FAILED \(code)"
        }
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        continuation?.resume(throwing: error)
        continuation = nil
    }
    
    func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        log.debug("system extension install succeeded: \(result.rawValue, privacy: .public)")
        if result == .completed {
            EmbeddedRedirector.status("extension-ready")
            continuation?.resume()
        } else {
            // Never start a tunnel using an older provider while replacement is pending reboot.
            FileHandle.standardError.write(Data("Guarded redirector activation requires a restart.\n".utf8))
            continuation?.resume(throwing: ActivationError.restartRequired)
        }
        continuation = nil
    }
}

extension EmbeddedRedirector {
    static func reusableProxyManager(_ manager: NETransparentProxyManager, managedOnly: Bool) -> Bool {
        guard (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == CodeIdentity.extensionID
        else { return false }
        if managedOnly { return manager.isEnabled && manager.connection.status == .disconnected }
        return !manager.isEnabled || manager.connection.status != .connected
    }
}

func startProxy(engine: pid_t, rules: String, routing: String, session: String, managedOnly: Bool) async throws {
    let savedManagers = try await NETransparentProxyManager.loadAllFromPreferences()
    let reusable = savedManagers.first { EmbeddedRedirector.reusableProxyManager($0, managedOnly: managedOnly) }
    let manager: NETransparentProxyManager
    if managedOnly {
        guard let reusable else { throw CancellationError() }
        try await reusable.loadFromPreferences()
        guard EmbeddedRedirector.reusableProxyManager(reusable, managedOnly: true),
              try CaptureRuntime.installedExtensionState() == .active else { throw CancellationError() }
        EmbeddedRedirector.status("extension-ready")
        EmbeddedRedirector.status("proxy-starting")
        manager = reusable
    } else {
        manager = reusable ?? NETransparentProxyManager()
        try await configureProxy(manager, engine: engine)
    }
    try EmbeddedRedirector.requireParent(engine)
    var options: [String: NSObject] = [
        "mittenRules": rules as NSString,
        "mittenSession": session as NSString,
        "mittenUID": String(getuid()) as NSString,
    ]
    // The extension excludes this Mitten: its UI process and everything under its bundle.
    guard let host = ProcessCatalog.identity(engine)?.parent, let ui = ProcessCatalog.identity(host),
          let bundle = AppIdentity.canonical(Bundle.main.bundlePath) else { throw CancellationError() }
    options["mittenScope"] = "all" as NSString
    options["mittenHost"] = "\(ui.id):\(ui.pidVersion)" as NSString
    options["mittenBundle"] = bundle as NSString
    // The provider names watched ports to the engine only when asked, so an older engine never meets the line.
    options["mittenWatchedPorts"] = "1" as NSString
    if managedOnly { options["mittenEnginePID"] = String(engine) as NSString }
    options.merge(try EmbeddedRedirector.routingOptions(routing)) { _, route in route }
    try manager.connection.startVPNTunnel(options: options)

    log.debug("VPN initialized.")
}

private func configureProxy(_ manager: NETransparentProxyManager, engine: pid_t) async throws {
    let providerProtocol = NETunnelProviderProtocol()
    providerProtocol.providerBundleIdentifier = CodeIdentity.extensionID
    providerProtocol.serverAddress = EmbeddedRedirector.redirectorSocket(engine: engine)
    
    /*
    // NETransparentProxyManager does not support these properties and setting them causes silent failures.
    providerProtocol.includeAllNetworks = true
    providerProtocol.enforceRoutes = true
    providerProtocol.excludeLocalNetworks = false
    providerProtocol.excludeAPNs = false
    providerProtocol.excludeCellularServices = false
     */

    manager.protocolConfiguration = providerProtocol
    manager.localizedDescription = "Mitten"
    manager.isEnabled = true

    try EmbeddedRedirector.requireParent(engine)
    EmbeddedRedirector.status("proxy-pending")
    do {
        try await manager.saveToPreferences()
    } catch {
        // NEVPN configuration failures do not establish that the user refused.
        let failure = error as NSError
        FileHandle.standardError.write(Data("MITTEN_PROXY_ERROR \(failure.domain) \(failure.code)\n".utf8))
        throw error
    }
    EmbeddedRedirector.status("proxy-starting")
    // Reload the saved configuration before starting the tunnel.
    try await manager.loadFromPreferences()
}
