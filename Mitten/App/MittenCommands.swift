import AppKit
import SwiftUI

struct MittenCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.trafficCommand) private var command
    @FocusedValue(\.localProjectCommandAvailable) private var localProjectCommandAvailable
    @FocusedValue(\.captureCommandsAvailable) private var captureCommandsAvailable
    @FocusedValue(\.cliAccessAvailable) private var cliAccessAvailable
    @FocusedValue(\.requestEditingAvailable) private var requestEditingAvailable
    @FocusedValue(\.headerColumnAvailable) private var headerColumnAvailable
    @FocusedValue(\.inspectorVisible) private var inspectorVisible
    @FocusedValue(\.redactedReportCommands) private var redactedReportCommands
    @FocusedValue(\.responseBaselineActions) private var responseBaselineActions
    let capture: CaptureSession
    @ObservedObject var launch: MittenLaunch
    let preview: Bool

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if !preview && Bundle.main.bundleIdentifier == "com.hedworth.Mitten" {
                Button("Check for Updates…") { launch.checkForUpdates() }
                    .disabled(!launch.canCheckForUpdates)
                Toggle("Automatically Check for Updates", isOn: Binding(
                    get: { launch.automaticChecks }, set: launch.setAutomaticChecks))
                    .disabled(!launch.canCheckForUpdates)
            }
            Divider()
            Button(launch.installedTools.contains(.cli) ? "Manage Command Line Tool…" : "Install Command Line Tool…") {
                launch.presentDeveloperTools(.cli)
            }
            .disabled(preview || !launch.canPresentDeveloperTools)
            Button(launch.installedTools.contains(where: { $0 != .cli }) ? "Manage Agent Skill…" : "Install Agent Skill…") {
                launch.presentDeveloperTools(.skill)
            }
            .disabled(preview || !launch.canPresentDeveloperTools)
        }
        CommandGroup(replacing: .newItem) {
            Button("New Request…") { command?(.newRequest) }
                .keyboardShortcut("n")
                .disabled(requestEditingAvailable != true)
            Button("Open Traffic Inspector") {
                launch.inspectorRequested()
                openWindow(id: "traffic")
            }
            Divider()
            Button("Open Capture…") { command?(.openCapture) }
                .keyboardShortcut("o")
                .disabled(command == nil || capture.fileBusy)
            Button("Save Capture…") { command?(.saveCapture) }
                .keyboardShortcut("s")
                .disabled(command == nil || !capture.store.hasRows || capture.fileBusy)
            Divider()
            HARMenuItems(store: capture.store) { command?(.exportHAR($0)) }
                .disabled(command == nil || capture.fileBusy)
            Divider()
            Menu("Create Redacted Report…") {
                Button("Selected Request…") { command?(.createRedactedReport(.selection)) }
                    .disabled(redactedReportCommands?.selection != true)
                Button("Filtered Traffic…") { command?(.createRedactedReport(.filtered)) }
                    .disabled(redactedReportCommands?.filtered != true)
            }
            .disabled(command == nil || redactedReportCommands?.canCreate != true || launch.hasNativeModal)
            Button("Open Redacted Report…") { command?(.openRedactedReport) }
                .disabled(preview || command == nil || redactedReportCommands?.canOpen != true || launch.hasNativeModal)
        }
        CommandGroup(after: .toolbar) {
            Button("Toggle Traffic Sidebar") { command?(.sidebar) }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Button("Focus Traffic Sidebar") { command?(.focusSidebar) }
                .keyboardShortcut("1", modifiers: [.command, .option])
            Button("Apps") { command?(.apps) }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Button("Pin or Unpin Selected Scope") { command?(.pin) }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(!capture.store.scope.canPin)
            CaptureSystemProcessesToggle(capture: capture)
            Toggle("Hide System Traffic", isOn: Binding(
                get: { capture.store.query.hidesSystemTraffic },
                set: capture.store.setHideSystemTraffic
            ))
            .disabled(command == nil)
            Divider()
            Button("Filter Traffic") { command?(.filter) }
                .keyboardShortcut("f")
                .disabled(command == nil)
            Button("Add Custom Column…") { command?(.headerColumn) }
                .disabled(headerColumnAvailable != true)
            Button("Grow Inspector") { command?(.grow) }
                .keyboardShortcut("=", modifiers: [.command, .option])
                .disabled(inspectorVisible != true)
            Button("Shrink Inspector") { command?(.shrink) }
                .keyboardShortcut("-", modifiers: [.command, .option])
                .disabled(inspectorVisible != true)
            Divider()
            ForEach(ResponseBaselineAction.allCases, id: \.self) { action in
                Button(action.title) { command?(.responseBaseline(action)) }
                    .disabled(responseBaselineActions?.contains(action) != true)
            }
        }
        CommandMenu("Capture") {
            Button(captureCommandTitle) { command?(.toggleCapture) }
            .disabled(preview || captureCommandsAvailable != true || (capture.phase == .stopping && !capture.recoveringPolicy) ||
                      (capture.phase == .idle && !capture.canRequestCapture))
            Button(capture.localProjectDetails == nil ? "Local Project Session…" : "Session Details…") {
                command?(.localProject)
            }
            .disabled(preview || localProjectCommandAvailable != true)
            Menu("Proxy Listener") {
                if let port = capture.listenerPort {
                    Text(verbatim: "Listening on 127.0.0.1:\(port)")
                    if capture.listener?.access == .passwordFree {
                        Label("No password required", systemImage: "lock.open")
                    }
                } else if capture.listenerState == .starting {
                    Text("Starting proxy listener…")
                } else {
                    Text("Proxy listener off")
                }
                Button("Start Standalone…") {
                    if let settings = ProxyListenerPrompt.start(defaultPort: capture.preferredListenerPort) {
                        capture.startProxyListener(port: settings.port, requirePassword: settings.requirePassword)
                    }
                }
                .disabled(preview || !capture.canStartLocalProject)
                Button(capture.listenerPort == nil ? "Enable Alongside All Apps…" : "Stop Proxy Listener") {
                    if capture.listenerPort != nil {
                        Task { await capture.setProxyListener(enabled: false) }
                    } else if let settings = ProxyListenerPrompt.start(defaultPort: capture.preferredListenerPort) {
                        Task {
                            await capture.setProxyListener(enabled: true, port: settings.port,
                                                           requirePassword: settings.requirePassword)
                        }
                    }
                }
                .disabled(preview || capture.phase != .live || !capture.capturesApps ||
                          capture.run?.startedByCLI == true || capture.listenerState == .starting ||
                          capture.listenerCommandInFlight)
                Button("Show Client Configuration…") {
                    ProxyListenerPrompt.show(capture)
                }
                .disabled(capture.listener == nil)
                if let problem = capture.listenerIssue { Text(problem) }
            }
            Button("Watch Localhost Ports…") { command?(.watchPorts) }
                .disabled(captureCommandsAvailable != true || !capture.capturesApps)
            Button(capture.currentPolicy?.paused == true ? "Resume Capture" : "Pause Capture") {
                command?(.pause)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(captureCommandsAvailable != true || (!preview && (capture.currentPolicy == nil || capture.pausePending)))
            #if DEBUG
            if UserDefaults.standard.bool(forKey: AcceptancePolicy.menuKey) {
                // The hidden acceptance hook for guest scripts (AcceptancePolicy).
                Menu("Acceptance") {
                    Button("Load Policy…") {
                        if captureCommandsAvailable == true && !launch.hasNativeModal { AcceptancePolicy.loadPolicy(into: capture) }
                    }
                        .disabled(captureCommandsAvailable != true || capture.currentPolicy == nil)
                }
            }
            #endif
            Divider()
            Button(capture.cliAccess == nil ? "CLI Access…" : "Manage CLI Access…") { command?(.cliAccess) }
                .disabled(command == nil || cliAccessAvailable != true)
            if let grant = capture.cliAccess {
                Button(grant.cliRevocationTitle(phase: capture.phase)) { grant.revoke() }
            }
            Divider()
            Button("HTTPS Certificate…") { command?(.certificate) }
                .disabled(captureCommandsAvailable != true || !(capture.capturesApps || capture.mode == .proxyListener))
            Button("Public CA Certificate…") { command?(.publicCertificate) }
                .disabled(captureCommandsAvailable != true || !(capture.capturesApps || capture.mode == .proxyListener))
            Button("Network Extension Settings…", action: openExtensionSettings)
                .disabled(launch.windowIsOfflineOnly || launch.parcelSampleRequest != nil)
        }
        CommandGroup(after: .help) {
            Button("First Live Capture Guide") {
                launch.requestLiveGuide()
                if launch.liveGuideRequest != nil { launch.showTrafficWindow { openWindow(id: "traffic") } }
            }
            .disabled(preview || !launch.canResumeLiveGuide)
            Button("Open Parcel Sample") {
                launch.requestParcelSample()
                if launch.parcelSampleRequest != nil { launch.showTrafficWindow { openWindow(id: "traffic") } }
            }
                .disabled(preview || !launch.canOpenParcelSample)
            Button("Installation Help…", action: showInstallationHelp)
                .disabled(launch.windowIsOfflineOnly || launch.parcelSampleRequest != nil)
        }
    }
    private var captureCommandTitle: String {
        switch capture.phase {
        case .idle: "Start Capture"
        case .starting: "Cancel Capture"
        case .live, .stopping: "Stop Capture"
        }
    }
}

enum TrafficCommand {
    case newRequest, openCapture, saveCapture, exportHAR(HARScope), filter, pause, grow, shrink
    case cliAccess, certificate, publicCertificate, sidebar, focusSidebar, apps, pin, localProject, watchPorts, toggleCapture
    case responseBaseline(ResponseBaselineAction), headerColumn
    case createRedactedReport(RedactedReport.Scope), openRedactedReport
}

enum ResponseBaselineAction: CaseIterable {
    case mark, compare, clear

    var title: String {
        switch self {
        case .mark: "Set as Baseline"
        case .compare: "Compare with Baseline"
        case .clear: "Clear Baseline"
        }
    }
}

struct HARMenuItems: View {
    let store: FlowStore
    let export: (HARScope) -> Void

    var body: some View {
        Button("Export Selected Request as HAR…") { export(.selection) }
            .disabled(store.selected == nil || store.selected?.tunnel != nil)
        Button("Export Filtered Requests as HAR…") { export(.filtered) }
            .disabled(!store.canExportFilteredRows)
    }
}

private struct TrafficCommandKey: FocusedValueKey {
    typealias Value = (TrafficCommand) -> Void
}

private struct LocalProjectCommandKey: FocusedValueKey { typealias Value = Bool }
private struct CaptureCommandsKey: FocusedValueKey { typealias Value = Bool }
private struct CLIAccessKey: FocusedValueKey { typealias Value = Bool }
private struct RequestEditingKey: FocusedValueKey { typealias Value = Bool }
private struct HeaderColumnKey: FocusedValueKey { typealias Value = Bool }
private struct InspectorVisibleKey: FocusedValueKey { typealias Value = Bool }
private struct RedactedReportCommandsKey: FocusedValueKey { typealias Value = RedactedReportCommands }
private struct ResponseBaselineActionsKey: FocusedValueKey { typealias Value = Set<ResponseBaselineAction> }

extension FocusedValues {
    var redactedReportCommands: RedactedReportCommands? {
        get { self[RedactedReportCommandsKey.self] }
        set { self[RedactedReportCommandsKey.self] = newValue }
    }

    var localProjectCommandAvailable: Bool? {
        get { self[LocalProjectCommandKey.self] }
        set { self[LocalProjectCommandKey.self] = newValue }
    }

    var captureCommandsAvailable: Bool? {
        get { self[CaptureCommandsKey.self] }
        set { self[CaptureCommandsKey.self] = newValue }
    }

    var cliAccessAvailable: Bool? {
        get { self[CLIAccessKey.self] }
        set { self[CLIAccessKey.self] = newValue }
    }

    var requestEditingAvailable: Bool? {
        get { self[RequestEditingKey.self] }
        set { self[RequestEditingKey.self] = newValue }
    }

    var inspectorVisible: Bool? {
        get { self[InspectorVisibleKey.self] }
        set { self[InspectorVisibleKey.self] = newValue }
    }

    var responseBaselineActions: Set<ResponseBaselineAction>? {
        get { self[ResponseBaselineActionsKey.self] }
        set { self[ResponseBaselineActionsKey.self] = newValue }
    }

    var headerColumnAvailable: Bool? {
        get { self[HeaderColumnKey.self] }
        set { self[HeaderColumnKey.self] = newValue }
    }

    var trafficCommand: ((TrafficCommand) -> Void)? {
        get { self[TrafficCommandKey.self] }
        set { self[TrafficCommandKey.self] = newValue }
    }
}
