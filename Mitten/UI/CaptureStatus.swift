import AppKit
import SwiftUI

struct CaptureSetupButton: View {
    let capture: CaptureSession
    let options: WindowOptions
    let certificateSheetOpen: Bool
    let showCertificate: (TrafficWindow.CertificateSheet) -> Void
    let canConfigureCapture: () -> Bool

    @State private var showingSetup = false
    @State private var showingClientSetup = false
    @State private var refresh = 0
    @State private var extensionCheck: Result<CaptureRuntime.ExtensionState, CaptureIssue>?
    @State private var certificateCheck: Result<CertificateTrust?, CertificateIssue>?
    @State private var engineCheck: CaptureSetupHealth.Status?

    private enum Repair {
        case install, settings, cancel, signingHelp, installationHelp, certificate

        var title: String {
            switch self {
            case .install: "Install Network Extension…"
            case .settings: "Open System Settings"
            case .cancel: "Cancel"
            case .signingHelp: "Build & Signing Help…"
            case .installationHelp: "Installation Help…"
            case .certificate: "Set Up HTTPS…"
            }
        }
    }

    private struct Check {
        let detail: String
        var ready: Bool?
        var repairs: [Repair]

        init(detail: String, ready: Bool? = false, repairs: [Repair] = []) {
            self.detail = detail
            self.ready = ready
            self.repairs = repairs
        }

        init(_ status: CaptureSetupHealth.Status, repairs: [Repair] = []) {
            self.init(detail: status.detail, ready: status.ready, repairs: repairs)
        }

        static let checking = Self(detail: "Checking…", ready: nil)
    }

    var body: some View {
        Button { showingSetup.toggle() } label: {
            Label {
                Text("Capture Setup")
            } icon: {
                // The same marks as the rows in the popover. A bare amber dot would read as a second Live dot.
                Image(systemName: ready ? "checkmark.circle.fill" : attention ? "exclamationmark.circle" : "circle.dotted")
                    .foregroundStyle(ready ? Theme.green : attention ? Theme.liveInk : Theme.secondary)
                    .frame(width: 12)
            }
        }
        .buttonStyle(FlatButtonStyle())
        .fixedSize()
        .accessibilityIdentifier("capture-setup")
        .accessibilityValue(ready ? "Ready" : attention ? "Needs attention" : "Checking")
        .popover(isPresented: $showingSetup, arrowEdge: .bottom) {
            if showingClientSetup {
                ClientSetupGuide(capture: capture, preview: options.clientSetupPreview,
                                 canCopy: { showingSetup && showingClientSetup && !options.preview },
                                 showJavaTrust: {
                                     showingSetup = false
                                     showCertificate(.javaTrust)
                                 },
                                 back: { showingClientSetup = false })
            } else {
                setupPopover
            }
        }
        .onChange(of: showingSetup) {
            if showingSetup { refresh += 1 }
            else { showingClientSetup = false }
        }
        .onChange(of: certificateSheetOpen) { if !certificateSheetOpen { refresh += 1 } }
        .onChange(of: capture.phase) { refresh += 1 }
        .onChange(of: capture.extensionActivation) { _, activation in
            if activation == nil { extensionCheck = nil }
            refresh += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh += 1 }
        .task(id: refresh) {
            guard !options.preview else { return }
            async let extensionResult = Self.checkExtension()
            async let certificateResult = Self.checkCertificate()
            async let engineResult = Self.checkEngine(capture.executable)
            let (extensionResultValue, certificateResultValue, engineResultValue) = await
                (extensionResult, certificateResult, engineResult)
            guard !Task.isCancelled else { return }
            extensionCheck = extensionResultValue
            certificateCheck = certificateResultValue
            engineCheck = engineResultValue
        }
        #if DEBUG
        .task {
            if options.clientSetupPreview { showingClientSetup = true }
            if options.captureSetupPreview || options.clientSetupPreview { showingSetup = true }
        }
        #endif
    }

    private var routingStatus: CaptureSetupHealth.Status {
        CaptureSetupHealth.routing(phase: capture.phase, mode: capture.mode,
                                   startup: capture.startupState, issue: capture.issue)
    }

    private var listenerStatus: CaptureSetupHealth.Status {
        CaptureSetupHealth.listener(phase: capture.phase, state: capture.listenerState,
                                    port: capture.listenerPort, issue: capture.listenerIssue,
                                    passwordFree: capture.listener?.access == .passwordFree,
                                    captureIssue: capture.issue)
    }

    private var attention: Bool {
        CaptureSetupHealth.badge(mode: capture.mode, engine: engineStatus, extensionReady: extensionStatus.ready,
                                 certificate: certificateStatus.ready, routing: routingStatus,
                                 listener: listenerStatus).attention
    }

    private var ready: Bool {
        CaptureSetupHealth.badge(mode: capture.mode, engine: engineStatus, extensionReady: extensionStatus.ready,
                                 certificate: certificateStatus.ready, routing: routingStatus,
                                 listener: listenerStatus).ready
    }

    private var setupPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeader(title: "Capture Setup") {
                Button {
                    showingClientSetup = true
                } label: {
                    Label("Client Setup", systemImage: "terminal")
                }
                .buttonStyle(FlatButtonStyle(height: 24))
                .accessibilityIdentifier("client-setup")
            }
            VStack(alignment: .leading, spacing: 13) {
                row("Capture Engine", check: Check(engineStatus, repairs: engineRepair))
                SheetRule()
                row("Mitten Network Extension", check: extensionStatus)
                SheetRule()
                row("System Routing", check: Check(routingStatus,
                    repairs: capture.issue?.setupFailure == .proxyConfiguration ? [.settings] : []))
                SheetRule()
                row("HTTPS Certificate", check: certificateStatus)
                SheetRule()
                row("Proxy Listener", check: Check(listenerStatus))
            }
            .padding(14)
        }
        .font(Theme.control)
        .frame(width: 370, alignment: .leading)
        .background(Theme.canvas)
    }

    private func row(_ title: String, check: Check) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: check.ready == true ? "checkmark.circle.fill" : check.ready == false ? "exclamationmark.circle" : "circle.dotted")
                .foregroundStyle(check.ready == true ? Theme.green : check.ready == false ? Theme.liveInk : Theme.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(Theme.control.weight(.semibold))
                Text(check.detail).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                if !check.repairs.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(check.repairs, id: \.self) { repair in
                            Button(repair.title) { perform(repair) }
                                .buttonStyle(FlatButtonStyle(height: 24))
                                .disabled(options.preview || (repair == .install && !capture.canInstallExtension))
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private var engineStatus: CaptureSetupHealth.Status {
        if options.preview { return .init(detail: "Found; validated when capture starts", ready: true) }
        if let failure = CaptureSetupHealth.engineFailure(capture.issue) { return failure }
        return engineCheck ?? .init(detail: "Checking…", ready: nil)
    }

    private var engineRepair: [Repair] {
        engineStatus.needsInstallationHelp ? [.installationHelp] : []
    }

    private var extensionStatus: Check {
        if options.preview { return Check(detail: "Installed and enabled", ready: true) }
        if case .success(.active) = extensionCheck { return Check(detail: "Installed and enabled", ready: true) }
        switch capture.extensionActivation {
        case .requesting: return Check(detail: "Requesting activation…", ready: nil, repairs: [.cancel])
        case .approvalNeeded: return Check(detail: "Approval required in System Settings", repairs: [.settings, .cancel])
        case .canceling: return Check(detail: "Canceling activation…", ready: nil)
        case .restartRequired: return Check(detail: "Restart this Mac to finish installing the extension.")
        case .blocked: return Check(detail: "Blocked by system policy. Contact your Mac’s administrator.")
        case .failed(let message):
            return Check(detail: message, repairs: [.install, .settings])
        case nil: break
        }
        switch extensionCheck {
        case .success(let state):
            switch state {
            case .active: return Check(detail: "Installed and enabled", ready: true)
            case .inactive: return Check(detail: "Enable the extension in System Settings", repairs: [.settings])
            case .unknown: return Check(detail: "Could not check the macOS extension status", repairs: [.install, .settings])
            case .missing, .updateRequired:
                return Check(detail: state == .missing ? "Activation required" : "A different version is installed", repairs: [.install])
            }
        case .failure(let issue):
            return Check(detail: issue.message, repairs: [issue.action == .signedBuild ? .signingHelp : .installationHelp])
        case nil: return .checking
        }
    }

    private var certificateStatus: Check {
        if options.preview { return Check(detail: "Not installed", repairs: [.certificate]) }
        switch certificateCheck {
        case .success(.none): return Check(detail: "Not installed", repairs: [.certificate])
        case .success(.some(let trust)):
            let ready = trust.installed && trust.rule == .ssl
            return Check(detail: trust.description, ready: ready, repairs: ready ? [] : [.certificate])
        case .failure(let issue): return Check(detail: issue.message, repairs: [.certificate])
        case nil: return .checking
        }
    }

    private func perform(_ repair: Repair) {
        guard canConfigureCapture() else { return }
        switch repair {
        case .install: capture.installExtension()
        case .settings: openExtensionSettings()
        case .cancel: capture.cancelExtensionInstallation()
        case .signingHelp: showingSetup = false; showBuildAndSigningHelp()
        case .installationHelp: showingSetup = false; showInstallationHelp()
        case .certificate: showingSetup = false; showCertificate(.setup)
        }
    }

    private nonisolated static func checkExtension() async -> Result<CaptureRuntime.ExtensionState, CaptureIssue> {
        do { return .success(try CaptureRuntime.installedExtensionState()) }
        catch let issue as CaptureIssue { return .failure(issue) }
        catch { return .success(.unknown) }
    }

    private nonisolated static func checkCertificate() async -> Result<CertificateTrust?, CertificateIssue> {
        do {
            guard let directory = try CaptureRuntime.existingConfdir() else { return .success(nil) }
            let identity = try CaptureCertificate.existing(in: directory)
            return .success(try identity.map(CertificateTrust.read))
        } catch {
            return .failure(CertificateIssue(error.localizedDescription))
        }
    }

    private nonisolated static func checkEngine(_ executable: URL?) async -> CaptureSetupHealth.Status {
        CaptureSetupHealth.engine(executable: executable)
    }
}

/// Local setup facts only. This does not start an engine, connect to a listener, or inspect traffic.
enum CaptureSetupHealth {
    struct Status {
        let detail: String
        let ready: Bool?
        var needsInstallationHelp = false
    }

    @MainActor
    static func badge(mode: CaptureSession.Mode, engine: Status, extensionReady: Bool?,
                      certificate: Bool?, routing: Status, listener: Status) -> (ready: Bool, attention: Bool) {
        let needsExtension = mode != .proxyListener
        let attention = [engine.ready, certificate, routing.ready, listener.ready,
                         needsExtension ? extensionReady : nil].contains(false)
        let ready = !attention && engine.ready == true && certificate == true &&
            (needsExtension ? extensionReady == true : listener.ready == true)
        return (ready, attention)
    }

    static func engineFailure(_ issue: CaptureIssue?) -> Status? {
        guard let issue, issue.component == .engine else { return nil }
        let detail = switch issue.action {
        case .replacementEngine: "Replacement engine failed. Fix or unset MITTEN_MITMDUMP, then reopen Mitten."
        case .reinstall: "Bundled engine failed validation. Reinstall Mitten."
        default: "Engine check failed. Try capture again."
        }
        return Status(detail: detail, ready: false, needsInstallationHelp: issue.action == .reinstall)
    }

    static func engine(executable: URL?, bundled: URL = CaptureRuntime.embeddedEngine()) -> Status {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            let detail = CaptureIssue.engineProblem(executable, bundled: "Capture engine missing.",
                replacement: executable == nil ? "MITTEN_MITMDUMP must be an absolute path."
                    : "Replacement engine missing or not executable.", embedded: bundled).message
            return Status(detail: detail, ready: false,
                          needsInstallationHelp: executable.map { CaptureRuntime.isEmbedded($0, bundled) } == true)
        }
        guard CaptureRuntime.compatibleEngine(executable, bundled: bundled) else {
            return Status(detail: CaptureIssue.engineProblem(executable, bundled: "Capture engine is incomplete.",
                replacement: "Replacement engine is incompatible.", embedded: bundled).message, ready: false,
                needsInstallationHelp: CaptureRuntime.isEmbedded(executable, bundled))
        }
        return Status(detail: "Found; full validation runs when capture starts", ready: true)
    }

    @MainActor
    static func routing(phase: CaptureSession.Phase, mode: CaptureSession.Mode,
                        startup: EngineMessages.Startup?, issue: CaptureIssue?) -> Status {
        if mode == .proxyListener {
            return Status(detail: "System routing is off. Configure each client to use the proxy listener.", ready: nil)
        }
        if phase == .live { return Status(detail: "Active for new connections. Make a fresh request if traffic is missing.", ready: true) }
        if phase == .starting {
            let detail = switch startup {
            case .extensionPending: "Waiting for Network Extension approval"
            case .proxyPending: "Waiting for macOS proxy approval"
            case .proxyStarting: "Applying macOS proxy configuration"
            case .extensionReady, nil: "Starting system routing"
            }
            return Status(detail: detail, ready: nil)
        }
        if issue?.setupFailure == .proxyConfiguration {
            return Status(detail: "macOS could not add the proxy configuration. Try capture again or review Network Extension settings.", ready: false)
        }
        return Status(detail: "Off. Start All Apps capture to route new connections.", ready: nil)
    }

    static func listener(phase: CaptureSession.Phase, state: CaptureSession.ListenerState,
                         port: Int?, issue: String?, passwordFree: Bool = false,
                         captureIssue: CaptureIssue? = nil) -> Status {
        if state == .live && phase == .live, let port, let issue {
            let action = issue.contains("still active") ? "Stop capture to close it." :
                "Stop the listener before changing its settings."
            return Status(detail: "Listening on 127.0.0.1:\(port). \(action)", ready: false)
        }
        if state == .failed || issue != nil || captureIssue?.action == .proxyListener {
            let conflict = issue?.contains("Port is already in use") == true ||
                captureIssue?.message.contains("Port is already in use") == true
            return Status(detail: conflict ? "Port in use. Choose another port in Capture → Proxy Listener." :
                "Listener unavailable. Try another port in Capture → Proxy Listener.", ready: false)
        }
        if state == .starting { return Status(detail: "Starting listener…", ready: nil) }
        if state == .live && phase == .live, let port {
            if passwordFree {
                return Status(detail: "Listening on 127.0.0.1:\(port) without a password. Any app on this Mac can connect.", ready: true)
            }
            return Status(detail: "Listening on 127.0.0.1:\(port). Configure the client in Capture → Proxy Listener.", ready: true)
        }
        return Status(detail: "Off. Enable in Capture → Proxy Listener, then configure the client.", ready: nil)
    }
}

struct CaptureSetupPanel: View {
    enum Action: String {
        case finder = "Show in Finder"
        case settings = "Open System Settings"
        case networkSettings = "Open Network Extension Settings"
        case deferCapture = "Not Now"
        case retry = "Try Again"
        case start = "Start Capture"
    }

    enum StartupStage: Equatable {
        case engine, extensionReady, routing, installingExtension, cancelingExtension

        var title: String {
            switch self {
            case .engine: "Starting capture engine…"
            case .extensionReady: "Network extension is ready"
            case .routing: "Starting macOS traffic routing…"
            case .installingExtension: "Installing Mitten Network Extension…"
            case .cancelingExtension: "Canceling extension installation…"
            }
        }
    }

    enum State: Equatable {
        case starting(StartupStage)
        case extensionApproval, proxyApproval, off
        case failed(CaptureIssue.SetupFailure)

        static func current(phase: CaptureSession.Phase, startup: EngineMessages.Startup?,
                            failure: CaptureIssue.SetupFailure?, activation: CaptureSession.ExtensionActivation?,
                            captureOff: Bool, showingFile: Bool) -> Self? {
            if captureOff && !showingFile { return .off }
            switch phase {
            case .live: return nil
            case .starting:
                switch startup {
                case .extensionPending: return .extensionApproval
                case .proxyPending: return .proxyApproval
                case .extensionReady: return .starting(.extensionReady)
                case .proxyStarting: return .starting(.routing)
                case nil: return .starting(.engine)
                }
            case .idle, .stopping:
                if let failure { return .failed(failure) }
                switch activation {
                case .approvalNeeded: return .extensionApproval
                case .requesting: return .starting(.installingExtension)
                case .canceling: return .starting(.cancelingExtension)
                case .restartRequired: return .failed(.restartRequired)
                case .blocked: return .failed(.policyBlocked)
                case .failed, nil: return nil // Standalone installer details stay in Capture Setup.
                }
            }
        }

        var startupStage: StartupStage? {
            if case .starting(let stage) = self { return stage }
            return nil
        }

        var title: String {
            switch self {
            case .starting(let stage): stage.title
            case .extensionApproval: "Allow Mitten Network Extension"
            case .proxyApproval: "Allow the proxy configuration macOS is asking about"
            case .off: "Capture is off."
            case .failed(.applicationsFolder): "Move Mitten to Applications to capture traffic."
            case .failed(.proxyConfiguration): "macOS didn’t add Mitten’s proxy configuration."
            case .failed(.activation(let code)): "macOS couldn’t activate Mitten Network Extension (error \(code))."
            case .failed(.damaged): "This copy of Mitten is damaged or incomplete. Reinstall it from the original download."
            case .failed(.policyBlocked): "Your administrator blocks Mitten Network Extension."
            case .failed(.restartRequired): "Restart your Mac to finish updating Mitten Network Extension."
            }
        }

        var actions: [Action] {
            switch self {
            case .extensionApproval: [.settings, .deferCapture]
            case .proxyApproval: [.deferCapture]
            case .off: [.start]
            case .failed(.applicationsFolder), .failed(.damaged): [.finder]
            case .failed(.proxyConfiguration): [.retry, .networkSettings]
            case .failed(.activation): [.retry]
            case .starting, .failed(.policyBlocked), .failed(.restartRequired): []
            }
        }

        #if DEBUG
        static func preview(named name: String) -> Self? {
            switch name {
            case "starting": .starting(.engine)
            case "starting-routing": .starting(.routing)
            case "extension": .extensionApproval
            case "proxy": .proxyApproval
            case "off": .off
            case "applications": .failed(.applicationsFolder)
            case "proxy-failed": .failed(.proxyConfiguration)
            case "activation-failed": .failed(.activation(1))
            case "damaged": .failed(.damaged)
            case "blocked": .failed(.policyBlocked)
            case "restart": .failed(.restartRequired)
            default: nil
            }
        }
        #endif
    }

    let state: State
    let capture: CaptureSession
    let preview: Bool
    var inline = false
    let startCapture: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: inline ? 8 : 14) {
                Text(state.title).font(.system(size: 16, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if state == .extensionApproval {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. In System Settings, go to General → Login Items & Extensions.")
                        Text("2. Open Network Extensions.")
                        Text("3. Turn on Mitten Network Extension.")
                        Text("Capture starts once you allow it.").padding(.top, 4)
                    }
                    .foregroundStyle(Theme.secondary)
                }
                if !state.actions.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(state.actions, id: \.self) { action in
                            Button(action.rawValue) { perform(action) }
                                .buttonStyle(FlatButtonStyle(kind: action == state.actions.first ? .primary : .neutral, height: 28))
                                .disabled(preview || ((action == .retry || action == .start) && !capture.canRequestCapture))
                        }
                    }
                }
            }
            .font(Theme.control)
            .frame(maxWidth: 420, alignment: .leading)
            .padding(.horizontal, inline ? 15 : 24)
            .padding(.vertical, inline ? 10 : 24)
            .frame(maxWidth: .infinity, alignment: inline ? .leading : .center)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .accessibilityIdentifier("capture-startup-panel")
    }

    private func perform(_ action: Action) {
        switch action {
        case .finder: NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .settings, .networkSettings: openExtensionSettings()
        case .deferCapture: capture.deferCapture()
        case .retry, .start: startCapture()
        }
    }
}

struct CaptureStartupStatus: View {
    let stage: CaptureSetupPanel.StartupStage
    var inline = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showProgress = false
    @State private var showWaitNote = false

    var body: some View {
        VStack(alignment: inline ? .leading : .center, spacing: 5) {
            HStack(spacing: 9) {
                ZStack {
                    if reduceMotion {
                        Image(systemName: "network").foregroundStyle(Theme.secondary)
                    } else if showProgress {
                        ProgressView().progressViewStyle(.circular).controlSize(.small)
                    }
                }
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
                Text(stage.title)
                    .font(.system(size: inline ? 13 : 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            if stage == .engine && showWaitNote {
                Text("macOS can take a few seconds to verify the engine after an update.")
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(inline ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, inline ? 25 : 0)
            }
        }
        .accessibilityIdentifier("capture-startup-panel")
        .task {
            do {
                try await Task.sleep(for: .milliseconds(350))
                showProgress = true
                try await Task.sleep(for: .seconds(3))
                showWaitNote = true
            } catch { return }
        }
    }
}

struct CaptureIssueBanner: View {
    let issue: CaptureIssue
    let capture: CaptureSession
    let startCapture: () -> Void
    let showProject: () -> Void
    var guided = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.failure)
                .accessibilityHidden(true)
            Text(issue.message).font(Theme.control)
            Spacer()
            switch issue.action {
            case .reinstall: Button("Installation Help…", action: showInstallationHelp)
            case .signedBuild: Button("Build & Signing Help…", action: showBuildAndSigningHelp)
            case .installExtension:
                Button("Install Network Extension…", action: startCapture)
                    .disabled(!capture.canRequestCapture)
            case .approval:
                Button("Open System Settings", action: openExtensionSettings)
                if guided { Button("Try Again", action: startCapture).disabled(!capture.canRequestCapture) }
            case .replacementEngine, .administrator: EmptyView()
            case .retry: Button("Retry", action: startCapture).disabled(!capture.canRequestCapture)
            case .localProject: Button("Local Project Session…", action: showProject).disabled(!capture.canStartLocalProject)
            case .proxyListener:
                Button("Retry Proxy Listener") {
                    capture.startProxyListener(port: capture.requestedListenerPort ?? CaptureSession.defaultListenerPort)
                }.disabled(!capture.canStartLocalProject)
            }
        }
        .bannerStrip()
    }
}

struct LiveGuideContext {
    let file: CaptureSession.FileOpenContext
    let stopID: UUID

    @MainActor init(_ capture: CaptureSession) {
        file = capture.fileOpenContext
        stopID = capture.captureStopID
    }

    @MainActor func isCurrent(in capture: CaptureSession) -> Bool {
        capture.captureStopID == stopID && capture.acceptsFileOpen(file) &&
            !capture.recoveringPolicy && capture.capturesApps
    }
}

struct LiveCaptureGuide: View {
    enum Progress: Equatable {
        case start, setup, approvalRecovery, recovery, waiting(paused: Bool, filtered: Bool)
        case traffic(skippedHTTPS: Bool, paused: Bool, filtered: Bool)
        case waitingHTTPS(String, paused: Bool), decoded(String)

        static func current(phase: CaptureSession.Phase, panel: CaptureSetupPanel.State?,
                            issue: CaptureIssue.Action?, firstTraffic: Bool, paused: Bool, filtered: Bool,
                            skippedHTTPS: Bool) -> Self {
            if phase == .live {
                return firstTraffic ? .traffic(skippedHTTPS: skippedHTTPS, paused: paused, filtered: filtered) :
                    .waiting(paused: paused, filtered: filtered)
            }
            if issue == .approval && panel == nil { return .approvalRecovery }
            if case .failed = panel { return .recovery }
            if panel == .off || (phase == .idle && issue == nil && panel == nil) { return .start }
            return issue == nil ? .setup : .recovery
        }

        #if DEBUG
        static func preview(named name: String) -> Self? {
            switch name {
            case "setup": .setup
            case "waiting": .waiting(paused: false, filtered: false)
            case "traffic": .traffic(skippedHTTPS: false, paused: false, filtered: false)
            case "https": .waitingHTTPS("Parcel Fixture", paused: false)
            case "decoded": .decoded("Parcel Fixture")
            default: nil
            }
        }
        #endif

        var title: String {
            switch self {
            case .start: "Ready to catch some traffic?"
            case .setup: "Getting ready to capture"
            case .approvalRecovery: "Mitten needs your OK"
            case .recovery: "Capture needs your attention"
            case .waiting: "Listening for traffic…"
            case .traffic: "Live traffic arrived!"
            case .waitingHTTPS: "Almost there: send a fresh request"
            case .decoded(let target): "HTTPS unlocked for \(target)!"
            }
        }

        var instruction: String {
            switch self {
            case .start: return "Start capture, then use any app that talks to the internet."
            case .setup: return "macOS asks you to allow Mitten once. Follow the steps below and Mitten carries on by itself."
            case .approvalRecovery:
                return "In System Settings, go to General → Login Items & Extensions → Network Extensions. Turn on Mitten Network Extension, then try again."
            case .recovery: return "Follow the capture instructions to continue."
            case .waiting(let paused, let filtered):
                if paused { return "Resume capture from the Capture menu, then send a request from the app you want to inspect." }
                if filtered { return "Send a request from the app you want to inspect. Your current filter or scope may hide it." }
                return "Use an app that talks to the internet, such as reloading a page in your browser. Its requests appear here."
            case .traffic(let skippedHTTPS, let paused, let filtered):
                if skippedHTTPS { return "Resume HTTPS guidance from Help → First Live Capture Guide." }
                if paused { return "Resume capture from the Capture menu, then unlock HTTPS to read your app’s encrypted requests." }
                if filtered { return "Your filter or scope may hide traffic. Unlock HTTPS to read your app’s encrypted requests." }
                return "TLS rows are encrypted: Mitten sees where they go but not what they say. Unlock HTTPS to read your app’s requests."
            case .waitingHTTPS(let target, let paused):
                return paused ? "Resume capture from the Capture menu, then make a fresh connection for \(target)." :
                    "Make a fresh connection for \(target). Restart your test client if it reuses the old connection."
            case .decoded:
                return "Its requests now show headers and bodies. To undo this, open Capture → HTTPS Certificate to revoke the grant or remove CA trust."
            }
        }

        static let steps = ["Start", "Allow Mitten", "Send a request", "Unlock HTTPS"]

        /// The guide's step: steps.count once capture is live and HTTPS is decoded or skipped.
        var step: Int {
            switch self {
            case .start: 0
            case .setup, .approvalRecovery, .recovery: 1
            case .waiting: 2
            case .traffic(let skippedHTTPS, _, _): skippedHTTPS ? 4 : 3
            case .waitingHTTPS: 3
            case .decoded: 4
            }
        }

        var skippedStep: Int? {
            if case .traffic(skippedHTTPS: true, _, _) = self { 3 } else { nil }
        }

        /// Live traffic arrived and the guide offers HTTPS next.
        var unlocksHTTPS: Bool {
            if case .traffic(skippedHTTPS: false, _, _) = self { true } else { false }
        }

        var badge: String {
            switch self {
            case .start: "play.circle.fill"
            case .setup: "gearshape.fill"
            case .approvalRecovery, .recovery: "exclamationmark.triangle.fill"
            case .waiting: "dot.radiowaves.left.and.right"
            case .traffic(let skippedHTTPS, _, _): skippedHTTPS ? "checkmark.circle.fill" : "lock.fill"
            case .waitingHTTPS: "lock.open.fill"
            case .decoded: "checkmark.seal.fill"
            }
        }

        var finished: Bool {
            if case .decoded = self { true } else { false }
        }
    }

    let progress: Progress
    var start: (() -> Void)?
    var cancel: (() -> Void)?
    var reveal: (() -> Void)?
    var unlockHTTPS: (() -> Void)?
    var skipHTTPS: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        GuideCard(steps: Progress.steps, current: progress.step, skipped: progress.skippedStep,
                  title: progress.title, message: progress.instruction, badge: progress.badge,
                  celebrating: progress.finished) {
            if start != nil || cancel != nil || unlockHTTPS != nil {
                HStack(spacing: 8) {
                    if let start {
                        Button(action: start) { Label("Start Capture", systemImage: "play.fill") }
                            .buttonStyle(FlatButtonStyle(kind: .primary, height: 30))
                    }
                    if let cancel {
                        Button("Cancel Capture", action: cancel)
                            .buttonStyle(FlatButtonStyle(height: 30))
                    }
                    if let unlockHTTPS {
                        Button(action: unlockHTTPS) { Label("Unlock HTTPS…", systemImage: "lock.open.fill") }
                            .buttonStyle(FlatButtonStyle(kind: .primary, height: 30))
                            .accessibilityIdentifier("live-guide-unlock-https")
                    }
                }
            }
            HStack(spacing: 8) {
                if let reveal {
                    Button("Reveal Traffic", action: reveal)
                        .buttonStyle(FlatButtonStyle(height: 24))
                }
                if let skipHTTPS {
                    Button("Skip HTTPS", action: skipHTTPS)
                        .buttonStyle(FlatButtonStyle(kind: .quiet, height: 24))
                }
                Button(progress.finished ? "Finish Guide" : "Dismiss Guide", action: dismiss)
                    .buttonStyle(FlatButtonStyle(kind: progress.finished ? .primary : .quiet,
                                                 height: progress.finished ? 30 : 24))
            }
        }
        .accessibilityIdentifier("first-live-capture-guide")
    }
}

struct CaptureDiagnostics: View {
    let store: FlowStore

    var body: some View {
        if let diagnostics { diagnosticBar(diagnostics) }
    }

    private var diagnostics: String? {
        var parts: [String] = []
        if store.malformed > 0 { parts.append("\(store.malformed.formatted()) invalid events") }
        let clientTLS = store.diagnostics["clientTLS", default: 0]
        let serverTLS = store.diagnostics["serverTLS", default: 0]
        if clientTLS > 0 { parts.append("\(clientTLS.formatted()) client TLS handshake failures") }
        if serverTLS > 0 { parts.append("\(serverTLS.formatted()) upstream TLS handshake failures") }
        if let host = store.latestTLSHost, !host.isEmpty { parts.append(FormattedPayload.visibleText(host)) }
        if store.latestTLSFailure == "clientTLS" {
            parts.append("Check client trust or certificate pinning. Disable inspection to reconnect without it.")
        } else if store.latestTLSFailure == "serverTLS" {
            parts.append("Mitten could not establish a TLS connection to the server.")
        }
        let other = store.diagnostics.values.reduce(0, +) - clientTLS - serverTLS
        if other > 0 { parts.append("\(other.formatted()) engine diagnostics") }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }

    private func diagnosticBar(_ summary: String) -> some View {
        Text(summary)
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .bannerStrip(vertical: 5, background: nil)
    }

}

func openExtensionSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}

func showInstallationHelp() {
    let alert = NSAlert()
    alert.messageText = "Install Mitten in Applications"
    alert.informativeText = "Copy the complete signed Mitten.app to /Applications and reopen it. Start capture and choose Install Network Extension if offered. Approve Mitten Network Extension in System Settings → General → Login Items & Extensions, then choose Allow if macOS asks to add a proxy configuration."
    alert.addButton(withTitle: "Open System Settings")
    alert.addButton(withTitle: "Done")
    if alert.runModal() == .alertFirstButtonReturn { openExtensionSettings() }
    NotificationCenter.default.post(name: MittenLaunch.appModalEnded, object: nil)
}

func showBuildAndSigningHelp() {
    let alert = NSAlert()
    alert.messageText = "Live capture requires a complete signed build"
    alert.informativeText = "Copy a signed Mitten release to /Applications and reopen it. If you’re building from source, follow docs/single-app-installation.md to package Mitten Network Extension and sign the app and extension with Developer ID."
    alert.addButton(withTitle: "Done")
    alert.runModal()
    NotificationCenter.default.post(name: MittenLaunch.appModalEnded, object: nil)
}
