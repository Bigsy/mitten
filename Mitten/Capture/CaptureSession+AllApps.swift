import Foundation
import Security

extension CaptureSession {
    func installExtension() {
        guard canInstallExtension, let host = Bundle.main.executableURL else { return }
        let helper = Process()
        let stderr = Pipe()
        let reader = stderr.fileHandleForReading
        let messages = EngineMessages()
        helper.executableURL = host
        helper.arguments = ["--mitten-install-extension"]
        helper.standardError = stderr
        reader.readabilityHandler = { [weak self, weak helper] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil; return }
            messages.append(bytes, stream: 1)
            guard messages.startupState == .extensionPending else { return }
            Task { @MainActor in
                guard let self, let helper, self.extensionInstaller === helper,
                      self.extensionActivation == .requesting else { return }
                self.extensionActivation = .approvalNeeded
            }
        }
        helper.terminationHandler = { [weak self] helper in
            reader.readabilityHandler = nil
            Task { @MainActor in self?.extensionInstallerExited(helper) }
        }
        extensionActivation = .requesting
        do {
            try helper.run()
            extensionInstaller = helper
        } catch {
            reader.readabilityHandler = nil
            extensionActivation = .failed(error.localizedDescription)
        }
    }

    func cancelExtensionInstallation() {
        guard let helper = extensionInstaller, helper.isRunning else { return }
        extensionActivation = .canceling
        helper.terminate()
    }

    private func extensionInstallerExited(_ helper: Process) {
        guard extensionInstaller === helper else { return }
        extensionInstaller = nil
        if helper.terminationReason == .uncaughtSignal {
            extensionActivation = extensionActivation == .canceling ? nil : .failed("The extension installer exited unexpectedly.")
            return
        }
        switch EmbeddedRedirector.InstallResult(rawValue: helper.terminationStatus) {
        case .installed:
            extensionActivation = nil
            if issue?.action == .installExtension || issue?.action == .approval { issue = nil }
        case .restartRequired: extensionActivation = .restartRequired
        case .blocked: extensionActivation = .blocked
        case .damaged: extensionActivation = .failed("This copy of Mitten is damaged or incomplete. Reinstall it from the original download.")
        case .failed, nil: extensionActivation = .failed("macOS could not activate Mitten Network Extension.")
        }
    }

    func startAllApps(allowExtensionInstallation: Bool, recovery: PolicyBatch? = nil,
                      preserveTrafficView: Bool = false, cliOwner: CLIInspector? = nil) {
        let seeded = recovery?.document
        let defaults = defaults
        #if DEBUG
        allAppsStarts.append(seeded)
        #endif
        let managedOnly = cliOwner != nil
        let current = beginRun(preserveTrafficView: preserveTrafficView, cliOwner: cliOwner)
        if let recovery {
            current.recoveringPolicy = true
            recovery.run = current
        } else {
            policyError = nil
        }
        #if DEBUG
        if managedOnly, attachManagedTestEngineIfConfigured(to: current) { return }
        if let seeded, let replacement = makePolicyRecoveryEngine?(current.id) {
            attachTestEngine(to: current, socket: replacement.socket, bodies: replacement.bodies, policy: seeded)
            return
        }
        #endif
        let executable = executable
        let preparation = Task.detached(priority: .userInitiated) {
            if managedOnly, !(await CaptureRuntime.canStartAutomatically(managedOnly: true)) { throw Self.managedSetupRequired }
            try Task.checkCancellation()
            let approval = try CaptureRuntime.verify(executable, allowExtensionInstallation: allowExtensionInstallation && !managedOnly)
            let directory: URL
            let certificate: CaptureCertificate
            if managedOnly {
                guard approval, let existing = try CaptureRuntime.existingConfdir(),
                      let identity = try CaptureCertificate.existing(in: existing, requirePrivate: true) else {
                    throw Self.managedSetupRequired
                }
                directory = existing
                certificate = identity
            } else {
                directory = try CaptureRuntime.confdir()
                certificate = try CaptureCertificate.prepare(in: directory, engine: executable, exportPublic: false)
            }
            let trusted = Self.trusted(certificate)
            var policy = try seeded ?? Self.initialPolicy(defaults: defaults)
            if managedOnly { policy.paused = false }
            if policy.development == true {
                policy.localhostHTTPS = trusted && policy.localhostPorts != nil ? true : nil
                if !trusted { policy.suspendHTTPS() }
            }
            policy.revision = 1
            try policy.validate()
            return (approval, directory, policy, certificate, trusted)
        }
        current.cancelPreparation = { preparation.cancel() }
        Task {
            let result = await preparation.result
            current.cancelPreparation = nil
            guard run === current else { return }
            if current.ended {
                complete(current)
                return
            }
            guard !managedOnly || cliAccess?.canCommitControlStart(current, in: self) == true else {
                finish(current)
                return
            }
            do {
                let (approval, directory, policy, certificate, trusted) = try result.get()
                current.approvalActive = approval
                current.policy = policy
                current.certificate = certificate
                developmentCATrusted = trusted
                guard let executable else { throw CaptureIssue(message: "Mitten’s capture engine is missing.", action: .reinstall) }
                try launch(current, executable: executable, directory: directory)
                if policy.development == true { monitorDevelopmentTrust(current) }
            } catch let problem as CapturePolicyDocument.Problem {
                finish(current, issue: CaptureIssue(message: "The starting policy was refused: " + problem.message, action: .retry))
            } catch {
                finish(current, issue: error as? CaptureIssue ?? CaptureIssue(
                    message: "Mitten could not prepare the capture session.", action: .retry))
            }
        }
    }

    #if DEBUG
    /// The same managed-control test handoff is used by All Apps and the standalone listener.
    func attachManagedTestEngineIfConfigured(to current: Run) -> Bool {
        guard let testPreparation = prepareCLIEngineForTesting else { return false }
        let preparation = Task { await testPreparation(current.id) }
        current.cancelPreparation = { preparation.cancel() }
        Task {
            let engine = await preparation.value
            current.cancelPreparation = nil
            guard run === current else { return }
            if current.ended { complete(current); return }
            guard cliAccess?.canCommitControlStart(current, in: self) == true, let engine else {
                finish(current)
                return
            }
            attachTestEngine(to: current, socket: engine.socket, bodies: nil, policy: engine.policy)
        }
        return true
    }
    #endif

    nonisolated private static let managedSetupRequired = CaptureIssue(
        message: "Complete All Apps capture setup in Mitten before starting it from the CLI.", action: .retry)

    /// All Apps: the engine runs in local mode behind the Network Extension, with revision 1 of the policy.
    func allAppsLaunch(_ current: Run, socket: EventSocket) throws -> EngineLaunch {
        guard let policy = current.policy else {
            throw CaptureIssue(message: "Mitten could not prepare the capture session.", action: .retry)
        }
        current.acceptanceTrace = try AcceptanceTrace(session: current.id)
        // The routing digest binds the extension's policy to the engine's permit.
        let files = try Self.writePolicyFiles(policy, in: URL(fileURLWithPath: socket.rulesPath).deletingLastPathComponent())
        current.policyFiles = [files.policy, files.routing]
        var permit = ["MITTEN_SESSION_ID": current.id, "MITTEN_RULES_SOCKET": socket.rulesPath,
                      "MITTEN_CAPTURE_SCOPE": "all", "MITTEN_ROUTING_DIGEST": files.digest]
        if current.startedByCLI { permit[CaptureAuthorization.managedSetupKey] = "1" }
        let authorization = try CaptureAuthorization(path: socket.path + "-authorize", policy: permit)
        current.authorization = authorization
        var environment = ProcessInfo.processInfo.environment
        environment[CaptureAuthorization.managedSetupKey] = nil
        for (key, value) in permit { environment[key] = value }
        environment["MITTEN_LOCAL_MODE"] = "local"
        environment["MITTEN_POLICY"] = files.policy
        environment["MITTEN_ROUTING_FILE"] = files.routing
        environment["MITTEN_MEMBERS"] = nil
        environment["MITTEN_PROJECT_CONFIG"] = nil
        environment["MITTEN_PROXY_LISTENER"] = nil
        environment["MITTEN_LISTENER_CONFIG"] = nil
        environment["MITMPROXY_KEEP_REDIRECTOR"] = "1"
        environment["MITTEN_HOST_EXECUTABLE"] = Bundle.main.executableURL?.path
        environment["MITTEN_AUTH_SOCKET"] = authorization.path
        var arguments = ["--mode", "local"]
        if let trust = environment["MITTEN_UPSTREAM_CA"], trust.hasPrefix("/") {
            arguments += ["--set", "ssl_verify_upstream_trusted_ca=\(trust)"]
        }
        let output = [Pipe(), Pipe()]
        current.bytes.read(output)
        return EngineLaunch(arguments: arguments, environment: environment, output: output)
    }

    nonisolated static let defaultListenerPort = 9191
    nonisolated static let listenerPortKey = "proxyListenerPort"

    nonisolated static func validListenerPort(_ port: Int) -> Bool { (1024...65535).contains(port) }

    var preferredListenerPort: Int {
        let saved = defaults.integer(forKey: Self.listenerPortKey)
        return Self.validListenerPort(saved) ? saved : Self.defaultListenerPort
    }

    static func listenerProblem(_ reason: String?, standalone: Bool = true) -> CaptureIssue {
        let message = reason == "addressInUse"
            ? "Port is already in use. Choose another proxy listener port."
            : "The proxy listener could not start or has closed. Try another port."
        return CaptureIssue(message: message, action: standalone ? .proxyListener : .retry)
    }

    nonisolated static func newListenerPassword() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CaptureIssue(message: "Mitten could not create a proxy client credential.", action: .retry)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func listenerConfiguration(port: Int, requirePassword: Bool) throws -> ProxyListenerConfiguration {
        let access: ProxyListenerConfiguration.Access = requirePassword ? .password(try newListenerPassword()) : .passwordFree
        return .init(port: port, access: access)
    }

    /// Start a user-owned listener without activating or requiring the Network Extension.
    func startProxyListener(port: Int = defaultListenerPort, requirePassword: Bool = true, cliOwner: CLIInspector? = nil) {
        guard canStartLocalProject else { return }
        if let cliOwner { guard requirePassword, cliAccess === cliOwner else { return } }
        guard Self.validListenerPort(port) else {
            listenerIssue = "Choose a port from 1024 to 65535."
            return
        }
        if cliOwner == nil { defaults.set(port, forKey: Self.listenerPortKey) }
        let current = beginRun(mode: .proxyListener(port: port), cliOwner: cliOwner)
        requestedListenerPort = port
        mode = .proxyListener
        listenerState = .starting
        listenerIssue = nil
        do { current.listener = try Self.listenerConfiguration(port: port, requirePassword: requirePassword) }
        catch { finish(current, issue: error as? CaptureIssue ?? Self.listenerProblem(nil)); return }
        let executable = executable
        let defaults = defaults
        let managedOnly = cliOwner != nil
        #if DEBUG
        if managedOnly, attachManagedTestEngineIfConfigured(to: current) { return }
        #endif
        let preparation = Task.detached(priority: .userInitiated) {
            let engine = try CaptureRuntime.verifyEngine(executable)
            let directory: URL
            let certificate: CaptureCertificate
            if managedOnly {
                guard let existing = try CaptureRuntime.existingConfdir(),
                      let identity = try CaptureCertificate.existing(in: existing, requirePrivate: true) else {
                    throw CaptureIssue(message: "Set up Mitten's capture certificate before CLI control.", action: .retry)
                }
                directory = existing
                certificate = identity
            } else {
                directory = try CaptureRuntime.confdir()
                certificate = try CaptureCertificate.prepare(in: directory, engine: engine, exportPublic: false)
            }
            let trusted = Self.trusted(certificate)
            let saved = try Self.initialPolicy(defaults: defaults)
            var policy = CapturePolicyDocument.empty()
            policy.development = true
            // Proxy clients have no verified app identity. Only exact, approved HTTPS domains carry over.
            if trusted { policy.httpsDomains = saved.httpsDomains }
            try policy.validate()
            return (engine, directory, certificate, trusted, policy)
        }
        current.cancelPreparation = { preparation.cancel() }
        Task {
            let result = await preparation.result
            current.cancelPreparation = nil
            guard run === current else { return }
            if current.ended { complete(current); return }
            if current.startedByCLI, cliAccess?.canCommitControlStart(current, in: self) != true {
                finish(current)
                return
            }
            do {
                let (engine, directory, certificate, trusted, policy) = try result.get()
                current.certificate = certificate
                developmentCATrusted = trusted
                current.policy = policy
                try launch(current, executable: engine, directory: directory)
                monitorDevelopmentTrust(current)
            } catch {
                finish(current, issue: error as? CaptureIssue ?? Self.listenerProblem(nil))
            }
        }
    }

    /// Toggle a listener on a live, user-owned All Apps engine. Port changes require disabling it first.
    @discardableResult
    func setProxyListener(enabled: Bool, port: Int = defaultListenerPort, requirePassword: Bool = true) async -> Bool {
        guard phase == .live, let current = run, !current.startedByCLI,
              case .allApps = current.mode, let control = current.control,
              listenerState != .starting, !listenerCommandInFlight else { return false }
        listenerCommandInFlight = true
        defer { listenerCommandInFlight = false }
        if enabled {
            guard Self.validListenerPort(port) else {
                listenerIssue = "Choose a port from 1024 to 65535."
                return false
            }
            // Clients of the listener would be captured on their way to it, and then again inside it.
            guard !savedWatchedPorts.contains(where: { Int($0) == port }) else {
                listenerIssue = "Port \(port) is a watched localhost port. Choose another proxy listener port."
                return false
            }
            if let listener {
                if listener.port == port && listener.requiresPassword == requirePassword { return true }
                listenerIssue = "Stop the proxy listener before changing its settings."
                return false
            }
            cliAccess?.revoke()
            let configuration: ProxyListenerConfiguration
            do { configuration = try Self.listenerConfiguration(port: port, requirePassword: requirePassword) }
            catch { listenerIssue = error.localizedDescription; return false }
            listenerState = .starting
            listenerIssue = nil
            do {
                try await control.setListener(configuration)
                guard run === current, !current.ended, listenerState == .starting,
                      listenerIssue == nil else { return false }
                listener = configuration
                listenerState = .live
                defaults.set(port, forKey: Self.listenerPortKey)
                return true
            } catch {
                guard run === current, !current.ended else { return false }
                if case .rejected = error as? ControlError {
                    listenerState = .failed
                    listenerIssue = Self.listenerProblem((error as? ControlError).flatMap {
                        if case .rejected(let reason) = $0 { return reason }; return nil
                    }).message
                    return false
                }
                finish(current, issue: Self.listenerProblem(nil, standalone: false))
                return false
            }
        }
        guard listenerPort != nil else { listenerState = .off; return true }
        listenerState = .starting
        listenerIssue = nil
        do {
            try await control.setListener(nil)
            guard run === current, !current.ended else { return false }
            listener = nil
            listenerState = .off
            return true
        } catch {
            guard run === current, !current.ended else { return false }
            if case .rejected = error as? ControlError {
                listenerState = .live
                listenerIssue = "The proxy listener is still active. Stop capture to close it."
                return false
            }
            finish(current, issue: Self.listenerProblem(nil, standalone: false))
            return false
        }
    }

    /// The private file is never displayed or written into the capture log.
    func proxyListenerLaunch(_ current: Run, socket: EventSocket, port: Int) throws -> EngineLaunch {
        guard let policy = current.policy, let listener = current.listener, listener.port == port else { throw Self.listenerProblem(nil) }
        let directory = URL(fileURLWithPath: socket.rulesPath).deletingLastPathComponent()
        let files = try Self.writePolicyFiles(policy, in: directory)
        current.policyFiles = [files.policy, files.routing]
        let configPath = directory.appendingPathComponent("listener.json").path
        let config = try JSONEncoder().encode(listener)
        let file = try PrivateFS.createExclusive(configPath)
        current.listenerConfigPath = configPath
        try file.write(contentsOf: config)
        try file.close()
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("MITTEN_") && !$0.key.hasPrefix("MITMPROXY_")
        }
        environment["MITTEN_CAPTURE_SCOPE"] = "all"
        environment["MITTEN_POLICY"] = files.policy
        environment["MITTEN_PROXY_LISTENER"] = "127.0.0.1:\(port)"
        environment["MITTEN_LISTENER_CONFIG"] = configPath
        let output = [Pipe(), Pipe()]
        current.bytes.read(output)
        return EngineLaunch(arguments: ["--mode", "regular@127.0.0.1:\(port)"], environment: environment, output: output)
    }

    /// At most this many events from before the engine's `ready` are kept for the capture.
    static let earlyFrameLimit = EventSocket.batchFrameLimit

    /// The redirector starts routing a moment before the engine reports `ready`, so the engine can
    /// report flows first. Keep those, in order, for when the capture goes live: flow events, body
    /// records, and a `spoolDiscarded` that ends the records before it. Past `earlyFrameLimit` keep
    /// none of them, as before they were kept at all: a part could hold a request without the response
    /// and body record the engine sent for it.
    func keepEarly(_ frames: ArraySlice<EventFrame>, in current: Run) {
        guard !current.earlyOverflowed else { return }
        for event in Self.events(in: frames, for: current.id)
            where [.request, .response, .error, .stored, .tunnel, .websocket].contains(event.type)
                || (event.type == .diagnostic && event.category == "spoolDiscarded") {
            if current.early.count == Self.earlyFrameLimit {
                if event.optionalPreview { continue }
                // Make room for a handshake or close without losing the whole transcript.
                if let index = current.early.lastIndex(where: { frame in
                    if case .event(let buffered) = frame { return buffered.optionalPreview }
                    return false
                }) { current.early.remove(at: index) }
            }
            guard current.early.count < Self.earlyFrameLimit else {
                current.early = []
                current.earlyOverflowed = true
                return
            }
            current.early.append(.event(event))
        }
    }

    func watch(_ current: Run) {
        current.watcher = every(Self.startupCheckInterval, while: current) { session, current in
            if session.phase == .starting, let state = current.bytes.startupState, state != session.startupState {
                session.startupState = state
                if state != .extensionPending { current.approvalActive = true }
            }
            if current.bytes.latest == .extensionDisconnected {
                session.finish(current, issue: session.exitIssue(current, socketClosed: false))
                return false
            }
            return true
        }
    }
}
