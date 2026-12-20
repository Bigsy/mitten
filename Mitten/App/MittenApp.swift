import AppKit
import Combine
import SwiftUI
import Sparkle

/// AppKit gives us a cold file open before didFinishLaunching. Keep the request
/// until the traffic window exists, including when SwiftUI creates it later.
@MainActor
final class MittenLaunch: NSObject, ObservableObject, NSApplicationDelegate {
    nonisolated static let appModalEnded = Notification.Name("MittenAppModalEnded")
    let preview: Bool

    override convenience init() {
        self.init(preview: WindowOptions().preview)
    }

    init(preview: Bool) {
        self.preview = preview
        super.init()
        modalEndObservation = NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            .merge(with: NotificationCenter.default.publisher(for: Self.appModalEnded))
            .sink { [weak self] notification in
                let parent = notification.object as? NSWindow
                DispatchQueue.main.async { [weak self] in
                    guard let self, parent == nil || parent === self.inspectorWindow else { return }
                    // SwiftUI may have cleared windowHasModal while AppKit still
                    // reported an attached sheet. Refresh commands after detachment.
                    self.objectWillChange.send()
                }
            }
    }

    struct Document: Equatable {
        let url: URL
        let context: CaptureSession.FileOpenContext?
        private let id = UUID()
    }

    struct ReportDocument: Equatable {
        let url: URL
        var window: UUID?
        private let id = UUID()
    }

    struct AppPick: Equatable {
        let app: PickedApp
        let filter: String
        let id = UUID()

        @MainActor
        func applyScope(to store: FlowStore) {
            // The live-ready event may have reset the filter while the inspector was reopening.
            if store.filter.isEmpty && !filter.isEmpty { store.setFilter(filter) }
            store.setScope(app.scope)
        }
    }

    @Published private(set) var finished = false
    @Published private(set) var ordinaryOpening = false
    @Published private(set) var windowOpenedForDocument = false
    @Published private(set) var document: Document?
    private weak var captureOpenEvent: NSAppleEventDescriptor?
    static let reportDocumentLimit = 32
    @Published private(set) var reportDocuments: [ReportDocument] = []
    @Published private(set) var reportOverflow = false
    var reportDocument: ReportDocument? { reportDocuments.first }
    @Published private(set) var parcelSampleRequest: UUID?
    @Published private(set) var liveGuideRequest: UUID?
    @Published private(set) var appPick: AppPick?
    @Published private(set) var windowBlocksPicking = false
    @Published private(set) var windowHasModal = false
    @Published private(set) var windowIsOfflineOnly = false
    private(set) var launchedForDocument = false
    private weak var receivingWindow: CaptureSession?
    private weak var captureSession: CaptureSession?
    private var projectQuitPending = false
    weak var inspectorWindow: NSWindow?
    /// The view that reports the inspector window. It can outlive a content replacement in the same window.
    weak var inspectorReference: NSView?
    @Published var developerToolsPanel: NSPanel?
    @Published var installedTools = Set<DeveloperTools.Tool>()
    private let picker = WindowAppPicker()
    private var modalEndObservation: AnyCancellable?

    var canPickApp: Bool {
        document == nil && reportDocument == nil && parcelSampleRequest == nil && !windowBlocksPicking && !hasNativeModal &&
            receivingWindow?.isParcelSample != true
    }

    var hasNativeModal: Bool { NSApp.modalWindow != nil || inspectorWindow?.attachedSheet != nil }

    var canOpenParcelSample: Bool {
        document == nil && reportDocument == nil && parcelSampleRequest == nil && !windowHasModal && !hasNativeModal &&
            (captureSession?.canOpenParcelSample ?? true)
    }

    func requestParcelSample() {
        guard canOpenParcelSample else { return }
        cancelAppPick()
        parcelSampleRequest = UUID()
    }

    func finishParcelSampleRequest(_ request: UUID) {
        if parcelSampleRequest == request { parcelSampleRequest = nil }
    }

    var canResumeLiveGuide: Bool {
        document == nil && reportDocument == nil && parcelSampleRequest == nil && !windowHasModal && !hasNativeModal &&
            captureSession?.capturesApps != false
    }

    func requestLiveGuide() {
        guard canResumeLiveGuide else { return }
        liveGuideRequest = UUID()
    }

    func takeLiveGuideRequest() -> Bool {
        guard canResumeLiveGuide, liveGuideRequest != nil else { return false }
        liveGuideRequest = nil
        return true
    }

    func inspectorRequested() { ordinaryOpening = true }

    func setWindowHasModal(_ modal: Bool) {
        if windowHasModal != modal { windowHasModal = modal }
    }

    func setOfflineOnly(_ offline: Bool) {
        if windowIsOfflineOnly != offline { windowIsOfflineOnly = offline }
    }

    func pickApp(openInspector: @escaping () -> Void) {
        // The status item dispatches during menu handling. Take key focus after tracking ends.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canPickApp else { return }
            self.picker.begin { [weak self] app in
                guard let self, self.canPickApp else { return }
                self.appPick = AppPick(app: app, filter: self.receivingWindow?.store.filter ?? "")
                NSApp.activate()
                if let window = self.inspectorWindow {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                } else {
                    openInspector()
                }
            }
        }
    }

    func takeAppPick() -> AppPick? {
        guard let appPick else { return nil }
        self.appPick = nil
        return appPick
    }

    func setPickingBlocked(_ blocked: Bool) {
        guard windowBlocksPicking != blocked else { return }
        windowBlocksPicking = blocked
        if blocked { cancelAppPick() }
    }

    private func cancelAppPick() {
        picker.cancel()
        appPick = nil
    }

    static var openDocumentsEvent: NSAppleEventDescriptor? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEOpenDocuments else { return nil }
        return event
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        receiveExternalDocuments(urls, event: Self.openDocumentsEvent)
    }

    /// SwiftUI can deliver individual URLs before AppKit passes the remaining files to
    /// the delegate. Take the first capture in each event, even if a previous choice is
    /// waiting behind a modal. The event manager owns the event only during delivery.
    func receiveExternalDocuments(_ urls: [URL], event: NSAppleEventDescriptor?) {
        guard !preview else { return }
        if event == nil || event !== captureOpenEvent,
           let capture = urls.first(where: { $0.isFileURL && ["mitten", "har"].contains($0.pathExtension.lowercased()) }) {
            captureOpenEvent = event
            receive(capture)
        }
        for url in urls where Self.isReport(url) { receiveReport(url) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if !preview && developerToolsPanel == nil { refreshDeveloperTools() }
    }

    private var updateController: SPUStandardUpdaterController?
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticChecks = false

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updateController?.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ enabled: Bool) {
        updateController?.updater.automaticallyChecksForUpdates = enabled
    }

    private func startUpdates() {
        guard !preview, Bundle.main.bundleIdentifier == "com.hedworth.Mitten",
              NSClassFromString("XCTestCase") == nil, updateController == nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false,
                                                      updaterDelegate: nil, userDriverDelegate: nil)
        do {
            try controller.updater.start()
            updateController = controller
            controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
            controller.updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        } catch {
            NSLog("Could not start Mitten updates: %@", error.localizedDescription)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !preview { ConfiguredTerminalLaunch.reapStaleRuns() }
        // Launch Services sends oapp for an ordinary launch. SwiftUI may create the
        // inspector before this callback, including when the launch is for a document.
        let event = NSAppleEventManager.shared().currentAppleEvent
        startUpdates()
        finishLaunching(openApplication: event?.eventClass == kCoreEventClass && event?.eventID == kAEOpenApplication)
    }

    func finishLaunching(openApplication: Bool) {
        if openApplication && !windowOpenedForDocument { inspectorRequested() }
        finished = true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { inspectorRequested() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureSession?.configuredTerminal.stop()
        cancelAppPick()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if projectQuitPending { return .terminateLater }
        guard let capture = captureSession, !capture.capturesApps else { return .terminateNow }
        projectQuitPending = true
        Task {
            await capture.stopLocalProjectForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func receive(_ url: URL) {
        if Self.isReport(url) {
            receiveReport(url)
            return
        }
        cancelAppPick()
        if !finished { launchedForDocument = true }
        windowOpenedForDocument = true
        document = Document(url: url, context: receivingWindow?.fileOpenContext)
        parcelSampleRequest = nil
        liveGuideRequest = nil
    }

    static func isReport(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "mittenreport"
    }

    /// Reports are independent of capture replacement and of any queued capture or setup request.
    func receiveReport(_ url: URL) {
        guard !preview, Self.isReport(url) else { return }
        if !finished { launchedForDocument = true }
        if !finished || receivingWindow == nil { windowOpenedForDocument = true }
        guard reportDocuments.count < Self.reportDocumentLimit else {
            if !reportOverflow { reportOverflow = true }
            return
        }
        reportDocuments.append(ReportDocument(url: url, window: receivingWindow?.windowGeneration))
    }

    func takeReportDocument() -> ReportDocument? {
        guard !reportDocuments.isEmpty else { return nil }
        return reportDocuments.removeFirst()
    }

    func takeReportOverflow() -> Bool {
        guard reportOverflow else { return false }
        reportOverflow = false
        return true
    }

    func takeDocument() -> Document? {
        guard let document else { return nil }
        self.document = nil
        return document
    }

    /// Shared by document delivery and the Help requests that may need a window.
    func showTrafficWindow(_ open: () -> Void) {
        // Calling SwiftUI's openWindow for an existing Window can replace its
        // content, tearing down its sheets before queued delivery can defer.
        if receivingWindow != nil {
            guard let window = inspectorWindow else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.orderFront(nil)
            // Keep a picker or another native modal in front of its parent.
            var front = NSApp.modalWindow ?? window
            while let sheet = front.attachedSheet { front = sheet }
            front.makeKeyAndOrderFront(nil)
            return
        }
        open()
    }

    func acceptsProjectSetup(in window: UUID, capture: CaptureSession) -> Bool {
        document == nil && parcelSampleRequest == nil && !capture.isParcelSample &&
            window == capture.windowGeneration && capture.canStartLocalProject
    }

    func windowAppeared(_ capture: CaptureSession, openingDocument: Bool = false) {
        // onAppear can run before onOpenURL when Finder creates or reopens the window.
        // Suppress ordinary startup during that gap, even after a previous window closed.
        if !preview, receivingWindow == nil, openingDocument {
            if !finished { launchedForDocument = true }
            windowOpenedForDocument = true
        }
        receivingWindow = capture
        captureSession = capture
        for index in reportDocuments.indices where reportDocuments[index].window == nil {
            reportDocuments[index].window = capture.windowGeneration
        }
        // When a document opens Mitten, SwiftUI can replace the inspector's content in the same window.
        // windowClosed() then forgets the window, and the reference view stays put without reporting it again.
        if inspectorWindow == nil, let window = inspectorReference?.window { inspectorWindow = window }
    }

    func windowClosed() {
        captureOpenEvent = nil
        cancelAppPick()
        setPickingBlocked(false)
        setWindowHasModal(false)
        setOfflineOnly(false)
        inspectorWindow = nil
        receivingWindow = nil
        if document?.context != nil { document = nil }
        reportDocuments.removeAll { $0.window != nil }
        if reportDocuments.isEmpty { reportOverflow = false }
        windowOpenedForDocument = document != nil || reportDocument != nil
        parcelSampleRequest = nil
        liveGuideRequest = nil
        ordinaryOpening = true
    }
}

struct TrafficStartup {
    private var firstWindow = true
    private var decided = false
    private var manualCapture = false
    private(set) var showingInvitation = false

    mutating func offerFirstUse(eligible: Bool, ordinaryOpening: Bool, documentOpening: Bool) {
        if documentOpening { showingInvitation = false }
        if eligible && ordinaryOpening && !documentOpening && !decided { showingInvitation = true }
    }

    mutating func shouldStart(launched: Bool, launchedForDocument: Bool, preview: Bool,
                              openingDocument: Bool, captureOff: Bool, canStart: Bool,
                              nativeAvailable: Bool? = true) -> Bool {
        guard launched, !decided, !showingInvitation else { return false }
        if preview || openingDocument || (firstWindow && launchedForDocument) || captureOff {
            decided = true
            return false
        }
        guard let nativeAvailable else { return false }
        if !nativeAvailable { decided = true; return false }
        guard canStart else { return false }
        decided = true
        return true
    }

    mutating func useManualCapture() {
        manualCapture = true
        suppressAutoStart()
    }

    mutating func suppressAutoStart() {
        showingInvitation = false
        decided = true
    }

    mutating func windowClosed() {
        firstWindow = false
        decided = manualCapture
        showingInvitation = false
    }
}

struct WindowOptions {
    var preview = false
    var busy = false
    var headerFixture = false
    var previewHeaderColumn: TrafficHeaderColumn?
    var empty = false
    var compose = false
    var captureSetupPreview = false
    var clientSetupPreview = false
    var firstUsePreview = false
    var parcelSamplePreview = false
    var redactedReportPreview = false
    var redactedReportViewer = false
    var startupPanelPreview: CaptureSetupPanel.State?
    var liveGuidePreview: LiveCaptureGuide.Progress?
    var paused = false
    var appearance: ColorScheme?
    var size = CGSize(width: 1040, height: 660)

    init() {
        #if DEBUG
        let args = PreviewFlags.launch
        busy = args.contains("--busy-fixture")
        headerFixture = args.contains("--header-fixture")
        if headerFixture && !args.contains("--header-column-off") {
            previewHeaderColumn = TrafficHeaderColumn(side: args.contains("--header-response") ? .response : .request,
                                                       name: "X-Request-ID")
        }
        compose = args.contains("--compose-preview")
        captureSetupPreview = args.contains("--capture-setup-preview")
        clientSetupPreview = args.contains("--client-setup-preview")
        firstUsePreview = args.contains("--first-use-preview")
        redactedReportPreview = args.contains("--redacted-report-preview")
        redactedReportViewer = args.contains("--redacted-report-viewer")
        parcelSamplePreview = args.contains("--parcel-sample-preview") ||
            (!busy && (redactedReportPreview || redactedReportViewer))
        if let name = args.value(after: "--startup-panel") {
            startupPanelPreview = CaptureSetupPanel.State.preview(named: name)
        }
        if let name = args.value(after: "--live-guide-preview") {
            liveGuidePreview = LiveCaptureGuide.Progress.preview(named: name)
        }
        empty = compose || firstUsePreview || parcelSamplePreview || args.contains("--empty-preview")
        paused = args.contains("--paused-preview")
        preview = busy || headerFixture || empty || captureSetupPreview || clientSetupPreview || startupPanelPreview != nil ||
            liveGuidePreview != nil || paused || args.contains("--preview") ||
            args.contains("--rewrite-editor") || args.contains("--saved-rules")
        if preview {
            if args.contains("--light") { appearance = .light }
            if args.contains("--dark") { appearance = .dark }
            size = args.contains("--compact") ? CGSize(width: 900, height: 600) : CGSize(width: 1280, height: 800)
        }
        #endif
    }
}

@main
enum MittenEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--cli" {
            exit(CLIClient.main(Array(arguments.dropFirst())))
        }
        if arguments.first == CLIClientProcess.supervisorArgument {
            exit(arguments.count == 1 ? CLIClientProcess.supervise() : 1)
        }
        #if DEBUG
        if let flag = CommandLine.arguments.firstIndex(of: "--mitten-orbstack-acceptance"),
           flag + 1 < CommandLine.arguments.count {
            OrbStackAcceptance.run(CommandLine.arguments[flag + 1])
            return
        }
        #endif
        switch arguments.first {
        case "--mitten-install-extension":
            Task { exit(await EmbeddedRedirector.installOnly().rawValue) }
            dispatchMain()
        case "--mitten-extension":
            Task {
                do {
                    try await EmbeddedRedirector.run()
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Mitten extension startup failed: \(error)\n".utf8))
                    exit(1)
                }
            }
            dispatchMain()
        default:
            MittenApp.main()
        }
    }
}

struct MittenApp: App {
    @NSApplicationDelegateAdaptor(MittenLaunch.self) private var launch
    @Environment(\.openWindow) private var openWindow
    @State private var capture = CaptureSession()
    @State private var startup = TrafficStartup()
    private let options: WindowOptions
    private let savedFilters: SavedFilters

    init() {
        let options = WindowOptions()
        self.options = options
        savedFilters = SavedFilters(preview: options.preview)
    }

    var body: some Scene {
        Window("Mitten", id: "traffic") {
            TrafficWindow(capture: capture, options: options, launch: launch, startup: $startup,
                          savedFilters: savedFilters)
                .frame(minWidth: 760, minHeight: 440)
                .preferredColorScheme(options.appearance)
                // Without a view-level handler SwiftUI closes this singleton window
                // before delegating a Finder open, losing its recording and sheets.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { launch.receiveExternalDocuments([$0], event: MittenLaunch.openDocumentsEvent) }
                .onDisappear {
                    launch.windowClosed()
                    startup.windowClosed()
                    capture.closeWindow()
                }
        }
        .defaultSize(width: options.size.width, height: options.size.height)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: ["*"])
        .onChange(of: launch.document, initial: true) {
            if launch.document != nil { launch.showTrafficWindow { openWindow(id: "traffic") } }
        }
        .onChange(of: launch.reportDocument, initial: true) {
            if launch.reportDocument != nil { launch.showTrafficWindow { openWindow(id: "traffic") } }
        }
        .commands { MittenCommands(capture: capture, launch: launch, preview: options.preview) }

        MenuBarExtra("Mitten", image: "KittenTemplate") {
            MittenStatusMenu(launch: launch, preview: options.preview)
        }
    }
}

private struct MittenStatusMenu: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var launch: MittenLaunch
    let preview: Bool

    var body: some View {
        Button("Open Traffic Inspector") {
            launch.inspectorRequested()
            NSApp.activate()
            openWindow(id: "traffic")
        }
        Button("Pick App…") { launch.pickApp { openWindow(id: "traffic") } }
            .disabled(preview || !launch.canPickApp)
        Divider()
        Button("Quit Mitten") { NSApp.terminate(nil) }
    }
}

/// Tracks the inspector even when another app is active or the inspector is minimized.
struct InspectorWindowReference: NSViewRepresentable {
    let launch: MittenLaunch

    func makeNSView(context: Context) -> ReferenceView { ReferenceView(launch: launch) }
    func updateNSView(_ nsView: ReferenceView, context: Context) {}

    final class ReferenceView: NSView {
        weak var launch: MittenLaunch?

        init(launch: MittenLaunch) {
            self.launch = launch
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                launch?.inspectorReference = self
                launch?.inspectorWindow = window
            }
        }
    }
}
