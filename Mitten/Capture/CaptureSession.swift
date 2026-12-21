import AppKit
import CryptoKit
import Darwin
import Observation

@MainActor
@Observable
final class CaptureSession {
    enum Phase { case idle, starting, live, stopping }
    enum ExtensionActivation: Equatable {
        case requesting, approvalNeeded, canceling, restartRequired, blocked, failed(String)
    }

    static let captureOffKey = "captureOff.v2"
    static let firstUseDecisionKey = "firstUseDecided.v2"
    static let parcelOriginalID = "parcel-order-original"
    static let parcelReplayID = "parcel-order-replay"
    let store: FlowStore
    var cliAccess: CLIInspector?
    var developmentHTTPS: DevelopmentHTTPSGrants
    let configuredTerminal = ConfiguredTerminalSession()
    var developmentCATrusted = false {
        didSet {
            if !developmentCATrusted && oldValue { configuredTerminal.stop() }
            if developmentCATrusted != oldValue { invalidateRuleAccess() }
        }
    }
    private(set) var supportsScopedLocalhost = false
    private(set) var supportsWatchedPorts = false
    var watchedPortChanges: Set<UInt16> = []
    @ObservationIgnored var developmentAppChanges: Set<String> = [] {
        didSet { if developmentAppChanges != oldValue { invalidateRuleAccess() } }
    }
    @ObservationIgnored var developmentServiceChanges: Set<String> = []
    @ObservationIgnored var inspectionChangePending = false
    var changedApps: Set<String> = [] {
        didSet { if changedApps != oldValue { invalidateRuleAccess() } }
    }
    var changedServices: Set<String> = []
    var savedRules: [SavedRule] = []
    var savedRuleGroups: [SavedRuleGroup] = []
    var activeRules: [SavedRule] = []
    private(set) var simulationProfiles: [NetworkSimulationProfile]
    var ruleStatus: RuleStatus = .stopped
    var ruleStorageError: String? {
        didSet { if ruleStorageError != oldValue { invalidateRuleGroupReview() } }
    }
    var unavailableRuleBodies: [UUID: String] = [:] {
        didSet {
            invalidateRuleGroupReviewIfBodyAvailabilityChanged(from: oldValue)
        }
    }
    var preparingMock = false
    private(set) var captureOff: Bool
    var fileBusy = false {
        willSet { if newValue { invalidateSavedCLIAdoption() } }
    }
    var parcelSamplePresentation: String?

    struct SavedCLIContext: Equatable, Sendable {
        let window: UUID
        let presentation: String
        let revision: UUID
    }

    private var savedCLIAdoption: SavedCLIContext?

    var savedCLIContext: SavedCLIContext? {
        guard let context = savedCLIAdoption, context.window == windowGeneration,
              context.presentation == store.presentationID, context.revision == store.cliContentRevision,
              phase == .idle, run == nil, store.sessionID == nil, !fileBusy, store.savedCLIWorkIsIdle else { return nil }
        return context
    }

    func matchesSavedCLIContext(_ context: SavedCLIContext) -> Bool { savedCLIContext == context }

    /// Called only after Open Capture has successfully adopted the parser's result.
    func recordSavedCLIAdoption(_ imported: CaptureFile.Imported) {
        guard imported.source == .native, let presentation = store.presentationID else { return }
        savedCLIAdoption = SavedCLIContext(window: windowGeneration, presentation: presentation,
                                           revision: store.cliContentRevision)
    }

    private func invalidateSavedCLIAdoption() {
        guard savedCLIAdoption != nil else { return }
        let wasCurrent = savedCLIContext != nil
        savedCLIAdoption = nil
        if wasCurrent { cliAccess?.revoke() }
    }

    var shouldOfferFirstUse: Bool {
        !defaults.bool(forKey: Self.firstUseDecisionKey) && !defaults.bool(forKey: Self.captureOffKey)
    }
    @ObservationIgnored var cancelFileWork: (() -> Void)?
    @ObservationIgnored private(set) var windowGeneration = UUID()
    private(set) var phase: Phase = .idle
    private(set) var captureStopID = UUID()
    private(set) var firstNativeTrafficID: String?
    private(set) var nativeTrafficRevealID: String?
    var guidedHTTPS: GuidedHTTPSProgress?
    var startupState: EngineMessages.Startup?
    var issue: CaptureIssue?
    var extensionActivation: ExtensionActivation?
    /// What the session captures. A local project session has its name from Start until its run has
    /// settled, and its details only while its listener is ready.
    enum Mode: Equatable {
        case allApps
        case localProject(name: String, details: LocalProjectDetails?)
        case proxyListener
    }
    var mode: Mode = .allApps
    enum ListenerState: Equatable { case off, starting, live, failed }
    var listenerState: ListenerState = .off
    private(set) var listenerGeneration = UUID()
    var listener: ProxyListenerConfiguration? {
        didSet {
            if listener != oldValue {
                configuredTerminal.stop()
                listenerGeneration = UUID()
                store.connectionTest?.cancel()
            }
        }
    }
    var listenerPort: Int? { listener?.port }
    var listenerIssue: String?
    var requestedListenerPort: Int?
    var listenerCommandInFlight = false
    /// False while a local project session owns the capture, from its Start until its run has settled.
    var capturesApps: Bool { mode == .allApps }
    var localProjectDetails: LocalProjectDetails? {
        guard case .localProject(_, let details) = mode else { return nil }
        return details
    }
    let executable: URL?

    final class Run {
        /// All Apps captures every app through the Network Extension. A local project captures one project
        /// through the engine's own listener, and carries that session's state.
        enum Mode {
            case allApps
            case project(LocalProjectRun)
            case proxyListener(port: Int)
        }

        let id = UUID().uuidString
        let mode: Mode
        let rowsBeforeSetup: Set<String>
        let startedByCLI: Bool
        /// Revision 1. It becomes confirmed only when this run reports ready.
        var policy: CapturePolicyDocument?
        var recoveringPolicy = false
        var acceptanceTrace: AcceptanceTrace?
        var heartbeat: Task<Void, Never>?
        /// When this run last received frames from its engine.
        var engineHeard: ContinuousClock.Instant?
        var trustMonitor: Task<Void, Never>?
        var trustActivation: Task<Void, Never>?
        var trustGeneration = UUID()
        var certificate: CaptureCertificate?
        var rulePublication: Task<Void, Never>?
        var mockBodies: MockBodyRun?
        var lastRuleAttempt: Int?
        /// The sent replacement, reduced by confirmed policy revocations before its reply.
        var sentRuleReplacement: [SavedRule] = []
        #if DEBUG
        /// Tests: a run whose engine this process plays still gets the heartbeat.
        var testHeartbeat = false
        #endif
        var preserveTrafficView = false
        /// All Apps: the run's policy.json and routing.json, removed whenever the run ends.
        var policyFiles: [String] = []
        var listener: ProxyListenerConfiguration?
        var listenerConfigPath: String?
        var socket: EventSocket?
        var control: EngineControl?
        /// The run's spool until the engine is ready; then the store owns it.
        var bodies: BodySpool?
        var authorization: CaptureAuthorization?
        var child: Process?
        var cancelPreparation: (() -> Void)?
        var approvalActive = false
        var bytes = EngineMessages()
        var watcher: Task<Void, Never>?
        var stopped: [CheckedContinuation<Void, Never>] = []
        /// Flow and body events the engine sent before `ready`, applied once the capture is live.
        var early: [EventFrame] = []
        /// More arrived before `ready` than a run keeps, so this run keeps none of it.
        var earlyOverflowed = false
        var ended = false
        /// Identity lookup failed: readiness cannot commit while diagnostics and teardown settle.
        var identityUnavailable = false

        init(rowsBeforeSetup: Set<String>, mode: Mode = .allApps, startedByCLI: Bool = false) {
            self.rowsBeforeSetup = rowsBeforeSetup
            self.mode = mode
            self.startedByCLI = startedByCLI
        }

        /// The local project's state, or nil for All Apps.
        var project: LocalProjectRun? {
            guard case .project(let project) = mode else { return nil }
            return project
        }
    }

    /// A local project run's own state.
    final class LocalProjectRun {
        let request: LocalProjectRequest
        var files: LocalProjectFiles?
        var audit: LocalProjectAudit?
        var deadline: ContinuousClock.Instant?
        var relayWatch: Task<Void, Never>?
        var relaySettling = false
        var cleanupConfirmed = true
        #if DEBUG
        var testPeer = false
        #endif

        init(_ request: LocalProjectRequest) {
            self.request = request
        }
    }

    @ObservationIgnored var run: Run?
    @ObservationIgnored var lastReady: (run: String, previousPresentation: String?)?
    @ObservationIgnored var setupBaseline: (presentation: String?, rows: Set<String>)?
    @ObservationIgnored var extensionInstaller: Process?
    @ObservationIgnored private var activity: NSObjectProtocol?
    var quittingProject = false

    /// Sends breakpoint commands to the engine while a capture is live.
    var engineControl: EngineControl? { phase == .live ? run?.control : nil }

    @ObservationIgnored let beforeCaptureCommit: @Sendable () throws -> Void
    @ObservationIgnored let readCapture: @Sendable (URL, URL, Int) throws -> CaptureFile.Imported
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let savedRuleStore: SavedRuleStore?
    @ObservationIgnored var savedRuleSnapshot: SavedMockBodyStore.Snapshot?
    @ObservationIgnored var mockWork: Task<(SavedMockBodyStore.Reference?, String), Error>?
    #if DEBUG
    /// Tests can exercise an intervening MainActor update after staging completes.
    @ObservationIgnored var beforeMockSaveCommitForTesting: (() throws -> Void)?
    @ObservationIgnored var beforeRuleIdentityCommitForTesting: (() throws -> Void)?
    #endif
    @ObservationIgnored var ruleBindings: [UUID: PolicyGrant] = [:]
    @ObservationIgnored var ruleSelection = 0 {
        didSet { invalidateRuleGroupReview() }
    }
    let ruleGroupReviewState = RuleGroupReviewState()
    /// Fences an enabled editor whose grant was withdrawn and restored while it was suspended.
    @ObservationIgnored var ruleAccessGeneration = UUID()

    private func invalidateRuleAccess() {
        ruleAccessGeneration = UUID()
        invalidateRuleGroupReview()
    }

    @ObservationIgnored private var termination: NSObjectProtocol?

    init(store: FlowStore? = nil,
         beforeCaptureCommit: @escaping @Sendable () throws -> Void = {},
         readCapture: @escaping @Sendable (URL, URL, Int) throws -> CaptureFile.Imported = {
             if $0.pathExtension.lowercased() == "har" { return try HARImport.read(from: $0, spoolRoot: $1, storedLimit: $2) }
             return try CaptureFile.read(from: $0, spoolRoot: $1, storedLimit: $2)
         },
         defaults: UserDefaults = .standard,
         savedRuleStore: SavedRuleStore? = Diagnostics.failOpen("Saved rules") { try SavedRuleStore() },
         terminating: Notification.Name = NSApplication.willTerminateNotification) {
        // A default argument cannot create the main actor's store, so the initializer does.
        self.store = store ?? FlowStore()
        self.beforeCaptureCommit = beforeCaptureCommit
        self.readCapture = readCapture
        self.defaults = defaults
        self.savedRuleStore = savedRuleStore
        simulationProfiles = NetworkSimulationProfile.load(from: defaults)
        developmentHTTPS = DevelopmentHTTPSGrants(defaults: defaults)
        captureOff = defaults.bool(forKey: Self.captureOffKey)
        executable = CaptureRuntime.discoverEngine()
        reloadSavedRules()
        // Complete bodies left by a Mitten that did not quit cleanly.
        DispatchQueue.global(qos: .utility).async {
            BodySpool.sweep()
            MockBodyRun.sweep()
        }
        termination = NotificationCenter.default.addObserver(forName: terminating, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.quit() }
        }
    }

    func saveSimulationProfile(name: String, simulation: NetworkSimulation) throws {
        try simulation.validate()
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NetworkSimulationProfile.validName(title) else {
            throw ReplayProblem(message: "Enter a profile name of up to 64 UTF-8 bytes.")
        }
        var profiles = NetworkSimulationProfile.load(from: defaults)
        guard profiles.count < NetworkSimulationProfile.limit else {
            throw ReplayProblem(message: "Remove a custom profile before adding another. Mitten allows 64 profiles.")
        }
        guard !profiles.contains(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) else {
            throw ReplayProblem(message: "A custom profile already has this name.")
        }
        profiles.append(NetworkSimulationProfile(id: UUID(), name: title, simulation: simulation))
        try setSimulationProfiles(profiles)
    }

    func removeSimulationProfile(_ id: UUID) {
        let profiles = NetworkSimulationProfile.load(from: defaults)
        try? setSimulationProfiles(profiles.filter { $0.id != id })
    }

    private func setSimulationProfiles(_ profiles: [NetworkSimulationProfile]) throws {
        let ordered = profiles.sorted { $0.name.caseInsensitiveCompare($1.name) == .orderedAscending }
        defaults.set(try JSONEncoder().encode(ordered), forKey: NetworkSimulationProfile.storageKey)
        simulationProfiles = ordered
    }

    /// Quit: stop capture and delete the presentation's complete bodies before the process exits.
    /// The engine may still be writing; it deletes what it writes after this, because the
    /// presentation's owner lock is gone.
    func quit() {
        invalidateSavedCLIAdoption()
        cancelFileWork?()
        mockWork?.cancel()
        stop()
        store.discardBodiesNow()
    }

    /// Points the engine at the run's spool. Never passes on a spool that Mitten itself inherited
    /// from a shell: without its own, the engine keeps previews only.
    static func passSpool(_ bodies: BodySpool?, in environment: inout [String: String]) {
        environment.removeValue(forKey: "MITTEN_BODY_SPOOL")
        environment.removeValue(forKey: "MITTEN_BODY_LIMITS")
        guard let bodies else { return }
        environment["MITTEN_BODY_SPOOL"] = bodies.path
        environment["MITTEN_BODY_LIMITS"] = BodySpoolPolicy.current.engineLimits
    }

    /// The spool the store should own once the engine reports `ready`: the run's, if the engine
    /// announced the spool protocol this build writes, or none, in which case the run's is deleted.
    static func adoptSpool(ready: FlowEvent, offered: BodySpool?) -> BodySpool? {
        guard ready.spool == BodySpool.protocolVersion else {
            offered?.discard()
            return nil
        }
        return offered
    }

    private var extensionSetupInProgress: Bool {
        extensionActivation == .requesting || extensionActivation == .approvalNeeded || extensionActivation == .canceling
    }

    var canInstallExtension: Bool {
        phase == .idle && !fileBusy && !extensionSetupInProgress && extensionActivation != .restartRequired
    }

    var canRequestCapture: Bool {
        quiescent && extensionActivation != .restartRequired && issue?.setupFailure != .restartRequired
    }

    var canStartLocalProject: Bool {
        quiescent
    }

    var canOpenParcelSample: Bool {
        quiescent
    }

    private var quiescent: Bool {
        phase == .idle && run == nil && !fileBusy && !extensionSetupInProgress && policyBatch == nil && !quittingProject
    }

    private func rowsBeforeSetup() -> Set<String> {
        let presentation = store.presentationID
        // Try Again in the same presentation must keep requests sent during the earlier attempt.
        if let setupBaseline, setupBaseline.presentation == presentation { return setupBaseline.rows }
        let rows = Set(store.order)
        setupBaseline = (presentation, rows)
        return rows
    }

    /// The user can retry setup or explicitly start after choosing Not Now.
    func startCapture(preserveTrafficView: Bool = false) {
        guard canRequestCapture else { return }
        defaults.set(true, forKey: Self.firstUseDecisionKey)
        captureOff = false
        defaults.removeObject(forKey: Self.captureOffKey)
        startAllApps(allowExtensionInstallation: true, preserveTrafficView: preserveTrafficView)
    }

    /// A new run becomes the session's run, starting.
    func beginRun(mode: Run.Mode = .allApps, preserveTrafficView: Bool = false, cliOwner: CLIInspector? = nil) -> Run {
        invalidateSavedCLIAdoption()
        if cliOwner == nil { cliAccess?.revoke() }
        let current = Run(rowsBeforeSetup: rowsBeforeSetup(), mode: mode, startedByCLI: cliOwner != nil)
        cliOwner?.controlDidBegin(current)
        current.preserveTrafficView = preserveTrafficView
        run = current
        issue = nil
        startupState = nil
        supportsScopedLocalhost = false
        supportsWatchedPorts = false
        phase = .starting
        return current
    }

    /// The engine reported `ready`: the store owns the run's spool from here, or none if the engine could not
    /// use it (it keeps previews only), and the run's presentation begins.
    func goLive(_ current: Run, ready: FlowEvent) {
        let bodies = Self.adoptSpool(ready: ready, offered: current.bodies)
        current.bodies = nil
        lastReady = (current.id, store.presentationID)
        // Only the verified owner's handoff may replace its original presentation.
        let cliOwner = current.startedByCLI ? cliAccess : nil
        if let cliOwner, store.cliObserver === cliOwner { store.cliObserver = nil }
        store.begin(current.id, bodies: bodies, completeBodies: bodies == nil ? .unavailable : .kept,
                    rowsBeforeSetup: current.rowsBeforeSetup, continuingCapture: current.recoveringPolicy,
                    preserveView: current.preserveTrafficView)
        if let cliOwner, cliAccess === cliOwner { store.cliObserver = cliOwner }
        setupBaseline = nil
        phase = .live
    }

    func deferCapture() {
        rememberCaptureDeferral()
        stop()
        cancelExtensionInstallation()
    }

    func skipFirstUse() {
        if cliAccess?.controlsCapture == true { cliAccess?.revoke() }
        defaults.set(true, forKey: Self.firstUseDecisionKey)
        rememberCaptureDeferral()
    }

    private func rememberCaptureDeferral() {
        captureOff = true
        defaults.set(true, forKey: Self.captureOffKey)
    }

    func stop() {
        cliAccess?.removeGrant()
        stopCurrentRun(disableRules: true)
    }

    func stopCLIControl(_ current: Run) {
        guard run === current, current.startedByCLI, !current.ended else { return }
        stopCurrentRun(disableRules: false)
    }

    private func stopCurrentRun(disableRules: Bool) {
        captureStopID = UUID()
        cancelPolicyRequests(with: .stopped)
        if disableRules { disableRuleIntents() }
        if let run { finish(run) }
    }

    func waitForStop(_ current: Run) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard run === current else {
                continuation.resume()
                return
            }
            current.stopped.append(continuation)
            stop()
        }
    }

    #if DEBUG
    /// Tests: the revision-1 policy each All Apps start was given, nil for the default seed.
    @ObservationIgnored var allAppsStarts: [CapturePolicyDocument?] = []
    #endif

    /// The engine's last confirmed policy, available only while capture is live.
    var currentPolicy: CapturePolicyDocument? {
        didSet {
            if currentPolicy != oldValue { invalidateRuleGroupReview() }
            if currentPolicy?.apps != oldValue?.apps || currentPolicy?.httpsApps != oldValue?.httpsApps ||
                currentPolicy?.localhostPorts != oldValue?.localhostPorts ||
                currentPolicy?.development != oldValue?.development || currentPolicy?.localhostHTTPS != oldValue?.localhostHTTPS {
                invalidateRuleAccess()
            }
        }
    }
    /// Includes changes waiting for an answer or for a replacement run to become ready.
    var desiredPolicy: CapturePolicyDocument?
    var policyError: String?
    var recoveringPolicy = false
    var policyBatch: PolicyBatch?
    @ObservationIgnored var policyQueue: [PolicyRequest] = []

    /// Every 2 s the app pings the engine. After three missed answers (6 s) the engine is unresponsive:
    /// its process group gets SIGKILL, which ends the extension's lease, so every app goes direct.
    /// While traffic flows, frames from the engine's event loop within the last half second stand in for a ping,
    /// for up to 10 s: a ping is also the only proof that the engine still reads commands.
    func startHeartbeat(_ current: Run) {
        #if DEBUG
        guard current.child != nil || current.testHeartbeat else { return }
        #else
        guard current.child != nil else { return }
        #endif
        current.heartbeat = Task { [weak self] in
            var missed = 0
            var pinged: ContinuousClock.Instant?
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let sent = clock.now
                guard let self, self.run === current, !current.ended, let control = current.control else { return }
                if missed == 0, let last = pinged, sent - last < Self.heartbeatQuietLimit,
                   let heard = current.engineHeard, sent - heard < Self.heartbeatEvidence {
                    // The engine's event loop has just written frames. Wait for the next interval.
                } else {
                    pinged = sent
                    do {
                        try await control.ping()
                        missed = 0
                    } catch ControlError.timedOut, ControlError.queueFull {
                        missed += 1
                    } catch {
                        return
                    }
                }
                if missed >= Self.heartbeatMisses {
                    self.engineUnresponsive(current)
                    return
                }
                let next = sent + EngineControl.pingInterval
                if clock.now < next { try? await Task.sleep(until: next, clock: clock) }
            }
        }
    }

    static let heartbeatMisses = 3
    /// How recent the engine's frames must be to stand in for a ping. A stall is found at most this much later.
    static let heartbeatEvidence: Duration = .milliseconds(500)
    /// The longest the heartbeat goes without a ping while frames keep arriving.
    static let heartbeatQuietLimit: Duration = .seconds(10)

    private func engineUnresponsive(_ current: Run) {
        guard run === current, !current.ended else { return }
        if let child = current.child { signalEngine(child, SIGKILL) }
        if current.project != nil {
            finish(current, issue: Self.projectIssue("The local project listener stopped responding."))
        } else {
            finish(current, issue: CaptureIssue(
                message: "Mitten’s capture engine stopped responding. Every app now connects directly.", action: .retry))
        }
    }

    func closeWindow() {
        invalidateSavedCLIAdoption()
        mockWork?.cancel()
        windowGeneration = UUID()
        invalidateRuleGroupReview()
        cancelFileWork?()
        lastReady = nil
        setupBaseline = nil
        parcelSamplePresentation = nil
        cancelExtensionInstallation()
        // Keep the operation lock until detached work has unwound and removed its scratch.
        stop()
        // The engine can write for a moment after Stop. Delete the presentation once it has exited.
        store.detachBodies(waitingForEngine: run != nil)
        issue = nil
        store.reset()
    }

    /// How the engine starts in one mode: the arguments after those every run shares, its environment, and
    /// pipes for its standard output and error that the run reads (without them, both go to the null device).
    struct EngineLaunch {
        var arguments: [String]
        var environment: [String: String]
        var output: [Pipe] = []
    }

    func launch(_ current: Run, executable: URL, directory: URL) throws {
        guard let addon = Bundle.main.url(forResource: "mitten_events", withExtension: "py") else {
            throw CaptureIssue(message: "The event addon is missing. Rebuild Mitten.", action: .retry)
        }
        let socket = try EventSocket()
        current.socket = socket
        current.control = Self.control(for: socket, session: current.id)
        let engine: EngineLaunch
        switch current.mode {
        case .allApps:
            engine = try allAppsLaunch(current, socket: socket)
        case .project(let project):
            guard let files = project.files else { throw Self.projectIssue("The local project session could not be prepared.") }
            engine = Self.projectLaunch(files)
        case .proxyListener(let port):
            engine = try proxyListenerLaunch(current, socket: socket, port: port)
        }
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--set", "flow_detail=0", "--set", "stream_large_bodies=64k",
                           "--set", "store_streamed_bodies=false", "--set", "ssl_insecure=false",
                           "--set", "confdir=\(directory.path)", "-s", addon.path] + engine.arguments
        let output = engine.output
        child.standardOutput = output.first ?? FileHandle.nullDevice
        child.standardError = output.last ?? FileHandle.nullDevice
        var environment = engine.environment
        environment["MITTEN_EVENT_SOCKET"] = socket.path
        environment["MITTEN_SESSION_ID"] = current.id
        environment["MITTEN_PARENT_PID"] = String(getpid())
        // Complete bodies fail open: without a spool the capture keeps previews only.
        current.bodies = Diagnostics.failOpen("Capture body spool") { try BodySpool(id: current.id) }
        Self.passSpool(current.bodies, in: &environment)
        if current.policy != nil, let key = current.bodies?.mockRunKey() {
            current.mockBodies = Diagnostics.failOpen("Mock body run") { try MockBodyRun(id: current.id, key: key) }
        }
        environment["MITTEN_MOCK_BODIES"] = current.mockBodies?.path
        child.environment = environment
        // The spool key goes to the engine on its standard input, never in its arguments or environment.
        let keyPipe = current.bodies == nil ? nil : Pipe()
        child.standardInput = keyPipe ?? FileHandle.nullDevice
        child.terminationHandler = { [weak self, weak current] _ in
            socket.peerDidExit()
            Task { @MainActor in
                guard let current else { return }
                await self?.childExited(current)
            }
        }
        do {
            try child.run()
        } catch {
            current.bytes.stopReading()
            try? keyPipe?.fileHandleForWriting.close()
            throw CaptureIssue.engineProblem(executable, bundled: "Mitten could not launch its capture engine.",
                                             replacement: "Mitten could not launch the engine in MITTEN_MITMDUMP.")
        }
        current.child = child
        // A failed hand-off leaves the engine without a key: it reports spoolUnavailable and keeps previews.
        if let keyPipe { current.bodies?.handOffKey(to: keyPipe.fileHandleForWriting) }
        // The engine connects only after it has loaded the addon, and the listener holds that
        // connection until the socket accepts it from this exact process.
        socket.start(peer: child.processIdentifier, startupSession: current.project == nil ? current.id : nil) { [weak self, weak current] frames, end in
            guard let self, let current else { return }
            self.receive(frames, end: end, from: current)
        }
        if let authorization = current.authorization {
            guard let identity = ProcessCatalog.identity(child.processIdentifier) else {
                // A fast exit can precede identity lookup. Resolve its safe diagnostics through
                // the same path as the termination notification, then clean up any live child.
                engineIdentityUnavailable(current)
                return
            }
            authorization.start(engine: identity)
            watch(current)
        }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                        reason: "Inspecting local app traffic")
    }

    static func control(for socket: EventSocket, session: String) -> EngineControl {
        EngineControl(session: session) { [weak socket] frame, done in
            guard let socket else { return done(.unsent) }
            socket.write(frame) { failure in done(failure.map { $0 == .full ? .queueFull : .unsent }) }
        }
    }

    func engineIdentityUnavailable(_ current: Run) {
        guard run === current, !current.ended, !current.identityUnavailable else { return }
        current.identityUnavailable = true
        Task {
            // Revoke event input at the same cutoff, but a failed identity lookup is not an
            // exit notification. Keep stderr readable until this child has actually exited.
            _ = await current.socket?.startupFailureAfterExit()
            guard run === current, !current.ended else { return }
            guard let child = current.child, child.isRunning else {
                await childExited(current)
                return
            }
            current.authorization?.stop()
            current.control?.close()
            current.socket?.stop()
            await EngineShutdown.run(after: current.socket, grace: EngineShutdown.startupGrace,
                isRunning: { [weak self] in self?.run === current && !current.ended && child.isRunning },
                signal: { [weak self] in self?.signalEngine(child, $0) })
        }
    }

    #if DEBUG
    @ObservationIgnored var makePolicyRecoveryEngine: ((String) -> (socket: EventSocket, bodies: BodySpool?))?
    @ObservationIgnored var prepareCLIEngineForTesting: ((String) async -> (socket: EventSocket, policy: CapturePolicyDocument)?)?
    @ObservationIgnored var afterProjectClientStagingForTesting: (() -> Void)?
    #endif

    func receive(_ frames: [EventFrame], end: EventSocket.End?, from current: Run) {
        guard run === current, !current.identityUnavailable else { return }
        if !frames.isEmpty { current.engineHeard = .now }
        if let audit = current.project?.audit {
            if !audit.record(frames, end: end, droppedPreviews: current.socket?.projectDroppedPreviews ?? 0), !current.ended {
                finish(current, issue: Self.projectIssue("Could not record the local project verification events."))
                return
            }
        }
        if current.ended {
            store.apply(frames, from: current.id) // Only a detached capture's storage records still matter.
            return
        }
        current.control?.receive(frames)
        if let project = current.project {
            receiveProject(frames, end: end, current: current, project: project)
            return
        }
        var liveFrames = frames[...]
        if phase == .starting {
            // The readiness boundary is an event, even when the socket delivers both sides together.
            let readyIndex = frames.firstIndex { frame in
                guard case .event(let event) = frame, event.sessionID == current.id else { return false }
                if case .proxyListener(let port) = current.mode {
                    return event.type == .ready && event.mode == "proxyListener" && event.listenerPort == UInt16(port)
                }
                return event.type == .ready && event.mode == nil && event.listenerPort == nil
            }
            let prefix = frames[..<(readyIndex ?? frames.endIndex)]
            if let failure = startupFailure(in: Self.events(in: prefix, for: current.id)) {
                finish(current, issue: failure)
                return
            }
            keepEarly(prefix, in: current)
            if let readyIndex, case .event(let ready) = frames[readyIndex] {
                if current.startedByCLI,
                   end != nil || current.policy?.paused != false || cliAccess?.canCommitControlStart(current, in: self) != true {
                    finish(current, issue: end == nil ? nil : exitIssue(current, socketClosed: true))
                    return
                }
                // The standalone engine has read its configuration. Remove the password file before going live.
                if case .proxyListener = current.mode, !removeListenerConfig(current) {
                    let issue = CaptureIssue(message: "Mitten couldn’t remove the temporary proxy listener configuration.",
                                             action: .proxyListener)
                    finish(current, issue: issue)
                    return
                }
                liveFrames = frames[readyIndex...]
                goLive(current, ready: ready)
                if case .proxyListener = current.mode {
                    listener = current.listener
                    listenerState = .live
                }
                supportsScopedLocalhost = ready.scopedLocalhost == true
                if !supportsScopedLocalhost, current.policy?.localhostPorts != nil {
                    current.policy?.localhostPorts = nil
                    policyError = Self.localhostUnsupported
                }
                supportsWatchedPorts = ready.watchedPorts == true
                if !supportsWatchedPorts, current.policy?.watchedPorts != nil {
                    current.policy?.watchedPorts = nil
                    policyError = Self.watchedPortsUnsupported
                }
                confirmStartingPolicy(current)
                if current.startedByCLI { cliAccess?.controlDidGoLive(current, in: self) }
                guard !current.ended else { return }
                startHeartbeat(current)
            }
        }
        if phase == .live {
            let early = current.early
            current.early = []
            let received = early + liveFrames
            current.acceptanceTrace?.record(received, from: current.id)
            store.apply(received, from: current.id)
            let events = Self.events(in: received, for: current.id)
            if let unavailable = events.first(where: { $0.type == .diagnostic && $0.category == "listenerUnavailable" }) {
                if case .proxyListener = current.mode {
                    finish(current, issue: Self.listenerProblem(unavailable.reason))
                    return
                }
                listener = nil
                listenerState = .failed
                listenerIssue = Self.listenerProblem(unavailable.reason).message
            }
            if nativeTrafficRevealID.flatMap({ store.flows[$0] }) == nil {
                let native = events.lazy.compactMap { event -> String? in
                    guard event.type == .request || (event.type == .tunnel && event.state == "open"),
                          let id = event.flowID, self.store.flows[id]?.isLocallySent != true else { return nil }
                    return id
                }
                if firstNativeTrafficID == nil { firstNativeTrafficID = native.first }
                nativeTrafficRevealID = native.first { store.flows[$0] != nil }
            }
            for event in events where event.type == .diagnostic {
                guard let target = event.host else { continue }
                let intent: PolicyIntent
                switch event.category {
                case "developmentAppChanged":
                    guard currentPolicy?.httpsApps.contains(target) == true, currentPolicy?.apps.contains(where: {
                        $0.app == target && $0.developmentCode?.cdHash == event.reason
                    }) == true, changedApps.insert(target).inserted else { continue }
                    disableRuleIntents { $0.app == target && $0.localhostPort == nil }
                    intent = .revokeDevelopmentApp(target)
                case "serviceIdentityChanged":
                    guard currentPolicy?.httpsServices?.contains(where: {
                        $0.domain == target && $0.leafSHA256 == event.reason
                    }) == true, changedServices.insert(target).inserted else { continue }
                    intent = .revokeDevelopmentService(target)
                default: continue
                }
                Task {
                    guard run === current, !current.ended else { return }
                    await applyRevocation(intent, in: current)
                }
            }
            if Self.hasDiagnostic("providerTimeout", in: Self.events(in: liveFrames, for: current.id)) {
                cancelPolicyRequests(with: .providerTimeout)
                finish(current, issue: Self.policyTimeoutIssue)
                return
            }
            discardInactiveGuidedHTTPS()
            if let progress = guidedHTTPS, progress.revealID.flatMap({ store.flows[$0] }) == nil {
                let matches = Self.events(in: received, for: progress.session).lazy.compactMap { event -> String? in
                    guard let id = event.flowID, let started = event.started, started >= progress.after,
                          self.store.flows[id]?.isLocallySent != true, progress.grant.matches(event) else { return nil }
                    return id
                }
                if guidedHTTPS?.observedID == nil { guidedHTTPS?.observedID = matches.first }
                guidedHTTPS?.revealID = matches.first { store.flows[$0] != nil }
            }
        }
        if end == .overflow {
            finish(current, issue: CaptureIssue(
                message: "Capture stopped because the traffic buffer filled. Start again to resume.", action: .retry))
        } else if end == .eof {
            // A startup failure can close the socket before its stderr or exit notification arrives.
            Task {
                try? await Task.sleep(for: Self.closedSocketSettle)
                guard run === current, !current.ended else { return }
                let failure = await current.socket?.startupFailureAfterExit()
                guard run === current, !current.ended else { return }
                finish(current, issue: exitIssue(current, socketClosed: true, startupFailure: failure))
            }
        }
    }

    /// The engine events in `frames` that belong to `session`, in order.
    static func events(in frames: some Collection<EventFrame>, for session: String) -> some Collection<FlowEvent> {
        frames.lazy.compactMap { frame -> FlowEvent? in
            guard case .event(let event) = frame, event.sessionID == session else { return nil }
            return event
        }
    }

    private static func hasDiagnostic(_ category: String, in events: some Sequence<FlowEvent>) -> Bool {
        events.contains { $0.type == .diagnostic && $0.category == category }
    }

    /// Before `ready`, the engine can report that it cannot run this capture at all.
    private func startupFailure(in events: some Sequence<FlowEvent>) -> CaptureIssue? {
        if let unavailable = events.first(where: { $0.type == .diagnostic && $0.category == "listenerUnavailable" }) {
            return Self.listenerProblem(unavailable.reason)
        }
        if Self.hasDiagnostic("versionMismatch", in: events) {
            return startupIssue(.versionMismatch)
        }
        if Self.hasDiagnostic("classifierUnavailable", in: events) {
            return startupIssue(.classifierUnavailable)
        }
        if Self.hasDiagnostic("rulesUnavailable", in: events) {
            return startupIssue(.rulesUnavailable)
        }
        return nil
    }

    private func startupIssue(_ failure: EventSocket.StartupFailure) -> CaptureIssue {
        switch failure {
        case .versionMismatch:
            return CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine does not have mitmproxy_rs 0.12.16.",
                                              replacement: "The engine in MITTEN_MITMDUMP does not have mitmproxy_rs 0.12.16.")
        case .classifierUnavailable:
            return CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine cannot tell tunnels from intercepted connections.",
                                              replacement: "The engine in MITTEN_MITMDUMP cannot tell tunnels from intercepted connections.")
        case .rulesUnavailable:
            return CaptureIssue(message: "Mitten Network Extension did not confirm the capture rules. Reinstall the complete signed app.",
                                action: .reinstall)
        }
    }

    func childExited(_ current: Run) async {
        guard run === current, current.child?.isRunning != true else { return }
        let failure = await current.socket?.startupFailureAfterExit()
        await current.bytes.finishReading()
        guard run === current else { return }
        if !current.ended {
            // Allow the final socket frames and pipe diagnostics to reach the app.
            try? await Task.sleep(for: Self.exitSettle)
            if run === current, !current.ended, phase == .live {
                await current.socket?.deliverPendingBeforeExit()
            }
            if run === current, !current.ended {
                finish(current, issue: exitIssue(current, socketClosed: false, startupFailure: failure))
            }
        }
        if run === current, current.child?.isRunning != true { complete(current) }
    }

    func exitIssue(_ current: Run, socketClosed: Bool, startupFailure: EventSocket.StartupFailure? = nil) -> CaptureIssue {
        if case .proxyListener = current.mode {
            return Self.listenerProblem(nil)
        }
        if current.project != nil {
            return Self.projectIssue(phase == .starting ? "The local project listener could not start."
                                                        : "The local project listener closed.")
        }
        if phase == .starting, let startupFailure { return startupIssue(startupFailure) }
        switch current.bytes.latest {
        case .proxyFailed:
            return CaptureIssue(message: "macOS didn’t add Mitten’s proxy configuration.", action: .retry,
                                setupFailure: .proxyConfiguration)
        case .approvalFailed:
            return CaptureIssue(message: "macOS did not approve Mitten Network Extension. Enable it in System Settings, then start capture again.", action: .approval)
        case .policyBlocked:
            return CaptureIssue(message: "Your administrator blocks Mitten Network Extension.", action: .administrator,
                                setupFailure: .policyBlocked)
        case .extensionDamaged(let code):
            return CaptureIssue(message: "This copy of Mitten is damaged or incomplete (error \(code)). Reinstall it from the original download.",
                                action: .reinstall, setupFailure: .damaged)
        case .activationFailed(let code):
            return CaptureIssue(message: "macOS couldn’t activate Mitten Network Extension (error \(code)).",
                                action: .retry, setupFailure: .activation(code))
        case .extensionDisconnected:
            return CaptureIssue(message: "The network extension disconnected. Start again to reconnect.", action: .retry)
        case .restartRequired:
            return CaptureIssue(message: "Restart your Mac to finish updating Mitten Network Extension.", action: .retry,
                                setupFailure: .restartRequired)
        case .redirectorStartup(let failure) where phase == .starting:
            let message: String
            switch failure {
            case .helperSignal:
                message = "Mitten’s extension helper ended after a signal. Retry capture. If the problem persists, quit and reopen Mitten."
            case .helperExit:
                message = "Mitten’s extension helper reported a startup failure. Retry capture. If the problem persists, quit and reopen Mitten."
            case .controlTimeout:
                message = "The capture engine timed out waiting for the extension’s local connection. Try starting capture again."
            case .rejectedPeerTimeout:
                message = "The capture engine timed out after rejecting a local connection. Try again with the complete signed app."
            case .rejectedPeerCategoryTimeout(let category):
                message = "The capture engine timed out after rejecting a local connection (\(category.rawValue)). The cause and peer are unknown. Try starting capture again."
            }
            return CaptureIssue(message: message, action: .retry)
        case .redirectorFailed where phase == .starting:
            return CaptureIssue(message: "Mitten Network Extension could not start. Check its status in System Settings.", action: .approval)
        default:
            if phase == .starting && !current.approvalActive {
                return CaptureIssue(message: "Capture could not start. Check network extension approval in System Settings.", action: .approval)
            }
            return CaptureIssue(message: socketClosed ? "The engine’s event connection closed." : "The capture engine exited. Start again to reconnect.",
                                action: .retry)
        }
    }

    // How long a run waits for things outside the app.
    /// A local project's listener must report ready within this.
    static let projectReadyLimit: Duration = .seconds(40)
    /// How often a local project checks that its OrbStack relay is still alive.
    static let relayCheckInterval: Duration = .milliseconds(200)
    /// How often a development run reads the capture CA's trust. It also reads it each time Mitten becomes active.
    static let trustCheckInterval: Duration = .seconds(10)
    /// How often a starting All Apps run reads the engine's startup state.
    static let startupCheckInterval: Duration = .milliseconds(250)
    /// After the event socket closes, how long a startup failure has for its stderr or exit to arrive.
    private static let closedSocketSettle: Duration = .milliseconds(180)
    /// After the engine exits, how long its final socket frames and pipe diagnostics have to arrive.
    private static let exitSettle: Duration = .milliseconds(100)

    /// Runs `body` every `interval` for as long as `current` is this session's run and has not ended, or
    /// until `body` returns false. With `waitingFirst`, the first run comes one interval after the start.
    /// Neither the session nor the run is kept alive by the loop.
    func every(_ interval: Duration, while current: Run, waitingFirst: Bool = false,
               _ body: @escaping @MainActor (CaptureSession, Run) async -> Bool) -> Task<Void, Never> {
        Task { [weak self, weak current] in
            if waitingFirst { try? await Task.sleep(for: interval) }
            while !Task.isCancelled, let self, let current, self.run === current, !current.ended {
                guard await body(self, current) else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    @discardableResult
    private func removeListenerConfig(_ current: Run) -> Bool {
        guard let path = current.listenerConfigPath else { return true }
        guard unlink(path) == 0 || errno == ENOENT else { return false }
        current.listenerConfigPath = nil
        return true
    }

    func finish(_ current: Run, issue: CaptureIssue? = nil) {
        guard run === current, !current.ended else { return }
        current.ended = true
        listener = nil
        listenerIssue = nil
        current.listener = nil
        listenerState = .off
        removeListenerConfig(current)
        cliAccess?.captureWillFinish(current, in: self, failed: issue != nil)
        firstNativeTrafficID = nil
        nativeTrafficRevealID = nil
        clearGuidedHTTPS()
        if let project = current.project {
            mode = .localProject(name: project.request.name, details: nil)
            project.relayWatch?.cancel()
            project.files?.relay?.close()
        }
        currentPolicy = nil
        if current.startedByCLI {
            // A replacement engine would be a second start under a spent grant.
            cancelPolicyRequests(with: .stopped)
        } else if phase == .starting && current.recoveringPolicy {
            cancelPolicyRequests(with: .unavailable("Capture did not restart. Start capture to try again."))
        }
        if policyBatch == nil { desiredPolicy = nil }
        current.heartbeat?.cancel()
        current.trustMonitor?.cancel()
        current.trustActivation?.cancel()
        current.rulePublication?.cancel()
        current.watcher?.cancel()
        current.authorization?.stop()
        // A run that never became live leaves no bodies.
        current.bodies?.discard()
        current.bodies = nil
        activeRules = []
        ruleStatus = recoveringPolicy ? .unconfirmed : .stopped
        // Native runs can have a pause in flight and need time to quiesce the provider.
        // Local project runs close their own listener and clients directly on socket loss.
        let wasLive = phase == .live
        current.control?.close()
        for path in current.policyFiles { unlink(path) }
        current.policyFiles.removeAll()
        current.socket?.stop()
        if phase == .live { store.end() }
        self.issue = issue
        phase = .stopping
        if let cancel = current.cancelPreparation { cancel(); return }
        guard let child = current.child, child.isRunning else {
            complete(current)
            return
        }
        // Closing the socket requests a graceful stop, including before local mode is ready.
        let socket = current.socket
        Task {
            await EngineShutdown.run(after: socket, grace: EngineShutdown.grace(live: wasLive && current.project == nil),
                                     isRunning: { [weak self] in self?.run === current && child.isRunning },
                                     signal: { [weak self] in self?.signalEngine(child, $0) })
        }
    }

    private func signalEngine(_ child: Process, _ signal: Int32) {
        let pid = child.processIdentifier
        // Foundation launches the engine in its own group. Its redirector inherits that group.
        let group = getpgid(pid)
        guard pid > 0, group > 0 else { return }
        kill(group == pid ? -group : pid, signal)
    }

    func complete(_ current: Run) {
        guard run === current, current.project?.relaySettling != true else { return }
        if let project = current.project, let files = project.files, let relay = files.relay {
            project.relaySettling = true
            project.files = nil
            Task {
                let removed = await Task.detached { files.discard() }.value
                project.relaySettling = false
                project.cleanupConfirmed = removed
                if !removed { issue = Self.projectIssue(OrbStackCleanupIssue(owner: relay.route.owner).localizedDescription) }
                complete(current)
            }
            return
        }
        let settle: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.run === current else { return }
            // The engine has exited and the last posted batch has reached the store.
            current.mockBodies = nil
            if let project = current.project, let audit = project.audit {
                if !audit.record([], end: nil, droppedPreviews: current.socket?.projectDroppedPreviews ?? 0, settled: project.cleanupConfirmed) {
                    self.issue = Self.projectIssue("The local project verification log is incomplete.")
                }
            }
            current.project?.files?.discard()
            current.bytes.stopReading()
            current.project?.files = nil
            self.store.settleBodies(current.id)
            self.store.discardDetachedBodies(current.id)
            if let activity = self.activity { ProcessInfo.processInfo.endActivity(activity) }
            self.activity = nil
            self.run = nil
            if current.project != nil || self.mode == .proxyListener { self.mode = .allApps }
            self.phase = .idle
            if current.startedByCLI { self.cliAccess?.controlDidSettle(current) }
            for waiter in current.stopped { waiter.resume() }
            current.stopped.removeAll()
            self.restartPolicy(after: current)
        }
        if let socket = current.socket { socket.afterPendingDelivery(settle) }
        else { settle() }
    }

}
