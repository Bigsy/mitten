import AppKit
import SwiftUI

struct TrafficWindow: View {
    let capture: CaptureSession
    let options: WindowOptions
    @ObservedObject var launch: MittenLaunch
    @Binding var startup: TrafficStartup
    let savedFilters: SavedFilters
    /// Every sheet but the response baseline comparison, which the store owns.
    @State var sheets = ModalQueue<WindowSheet>()
    @State var alerts = ModalQueue<WindowAlert>()
    @State private var nativeAutoStartAvailable: Bool?
    @State var slipOpened = false
    @State var parcelDelivered = false
    @State var parcelGuideHidden = false
    @State var liveGuide: LiveGuideContext?
    @State var skippedHTTPS = false
    @State var compareSampleRequest = 0
    @State var sampleConfirmation: NSAlert?
    @State var filePanelVisible = false
    @State var savedFilterTransfer: UUID?
    @State var openingFile = false
    @State var noteDraft: NoteDraft?
    @State var requestTask: Task<Void, Never>?
    @State var inspectionNotice: String?
    @State var inspectionDisabling = false
    @State var mockTask: Task<Void, Never>?
    @State private var breakpointQueue = false
    @State private var breakpointSelection: BreakpointHold.ID?
    @State var previewHolds: [BreakpointHold] = []
    @State var previewLive = false
    @State var previewPaused = false
    #if DEBUG
    @State var busyPreviewRun: String?
    @State var busyPreviewIssue: String?
    @State var previewSimulationStopped = false
    #endif
    @State private var httpInspectorFraction = 0.40
    @State private var socketInspectorFraction = 0.58
    @State private var streamInspectorFraction = 0.60
    // Keep each inspector's split independently adjustable. Transcripts need room for several records.
    private var inspectorFraction: CGFloat {
        get {
            if store.mountedWebSocket { return socketInspectorFraction }
            if store.mountedResponseStream { return streamInspectorFraction }
            return httpInspectorFraction
        }
        nonmutating set {
            if store.mountedWebSocket { socketInspectorFraction = newValue }
            else if store.mountedResponseStream { streamInspectorFraction = newValue }
            else { httpInspectorFraction = newValue }
        }
    }
    @State private var dragStart: CGFloat?
    @State private var splitHeight: CGFloat = 700
    @State private var filterFocusRequest = 0
    @State private var savedFilterReveal: SavedFilterReveal
    @State private var sidebarVisible = true
    /// False while no part of the window can be seen. The table and running totals then wait for it.
    @State private var windowVisible = true
    #if DEBUG
    /// Benchmark windows open behind others. They keep their table live, so a run measures it, unless the
    /// scenario minimises the window to measure the hidden case.
    private static let tracksVisibility = BusyBench.config.map(\.minimize) ?? true
    #else
    private static let tracksVisibility = true
    #endif
    @State private var sidebarWidth: CGFloat
    @State private var trafficWidth: CGFloat
    @GestureState private var sidebarDrag: CGFloat = 0
    @State private var columnLayout: TrafficColumnLayout
    @State private var sidebarFocusRequest = 0
    @State private var sidebarRevealRequest: UUID?
    @State var pickedApp: MittenLaunch.AppPick?
    @State var pickedGrant: DevelopmentAppGrant?
    @State private var pins: TrafficPins
    @State var headerPreference: TrafficHeaderColumnPreference
    @State var bodySave: BodySaveJob?
    private static let sidebarWidthKey = "trafficSidebarWidth"
    private static let defaultSidebarWidth: CGFloat = 224
    private static let sidebarDividerWidth: CGFloat = 7

    struct NoteDraft {
        let window: UUID
        let target: FlowStore.NoteTarget
        let editor: FlowNoteEditor
    }

    init(capture: CaptureSession, options: WindowOptions, launch: MittenLaunch, startup: Binding<TrafficStartup>,
         savedFilters: SavedFilters, savedFilterReveal: SavedFilterReveal = SavedFilterReveal()) {
        self.capture = capture
        self.options = options
        self.launch = launch
        _startup = startup
        self.savedFilters = savedFilters
        _savedFilterReveal = State(initialValue: savedFilterReveal)
        let defaults = options.preview ? UserDefaults(suiteName: "com.hedworth.Mitten.SidebarPreview")! : .standard
        let rememberedSidebarWidth = options.preview ? 0 : defaults.double(forKey: Self.sidebarWidthKey)
        _sidebarWidth = State(initialValue: rememberedSidebarWidth.isFinite && rememberedSidebarWidth > 0
                              ? CGFloat(rememberedSidebarWidth) : Self.defaultSidebarWidth)
        _trafficWidth = State(initialValue: options.size.width)
        _columnLayout = State(initialValue: TrafficColumnLayout(defaults: options.preview ? nil : defaults))
        _pins = State(initialValue: TrafficPins(defaults: defaults))
        let preference = TrafficHeaderColumnPreference(defaults: options.preview ? nil : .standard,
                                                      override: options.previewHeaderColumn)
        #if DEBUG
        if options.preview, ProcessInfo.processInfo.arguments.contains("--custom-columns") {
            preference.setColumns([
                TrafficCustomColumn(source: .query, name: "region", label: "Region"),
                TrafficCustomColumn(source: .requestJSON, name: "$.quantity", label: "Quantity"),
                TrafficCustomColumn(source: .responseJSON, name: "$.error", label: "Error")
            ].compactMap { $0 })
        }
        #endif
        _headerPreference = State(initialValue: preference)
    }

    var store: FlowStore { capture.store }
    var holds: [BreakpointHold] { options.preview ? previewHolds : capture.engineControl?.breakpointHolds ?? [] }
    var comparisonParentSize: CGSize {
        // A preview may present its sheet before AppKit finishes sizing the parent.
        guard !options.preview, let window = launch.inspectorWindow else { return options.size }
        let size = window.contentLayoutRect.size
        guard let screen = window.screen else { return size }
        let visibleSize = screen.visibleFrame.size
        return CGSize(width: min(size.width, visibleSize.width), height: min(size.height, visibleSize.height))
    }
    private var savedRuleCount: Int {
        #if DEBUG
        if let fixture = savedRulesPreview { return fixture.saved.count }
        #endif
        return capture.savedRules.count
    }
    var canOpenFiles: Bool {
        !capture.fileBusy && !filePanelVisible && savedFilterTransfer == nil && !openingFile &&
            !alerts.contains(where: \.isFileConfirmation) && !sheets.contains(where: { $0.project != nil }) && noteDraft == nil
    }
    private var showingInvitation: Bool { startup.showingInvitation && !launch.windowOpenedForDocument }
    var offlineOnly: Bool { showingInvitation || capture.isParcelSample }
    var canEditRequests: Bool { canOpenFiles && !offlineOnly && launch.parcelSampleRequest == nil }
    private var modalBusy: Bool {
        !canOpenFiles || sampleConfirmation != nil || !sheets.isEmpty || !alerts.isEmpty || breakpointQueue ||
        store.baselineComparison != nil
    }
    private var blocksPicking: Bool { modalBusy || offlineOnly || !capture.capturesApps }
    // SwiftUI can clear its modal state before AppKit detaches the sheet. Use reactive
    // state for control availability and check the native window again at dispatch.
    private var transitionStateAvailable: Bool {
        !modalBusy && launch.document == nil && launch.reportDocument == nil && launch.parcelSampleRequest == nil
    }
    var transitionsAvailable: Bool { transitionStateAvailable && !launch.hasNativeModal }
    // Each of these jobs can still present a sheet or an error alert after it finishes.
    var backgroundSheetJobsIdle: Bool { requestTask == nil && mockTask == nil && bodySave == nil }
    var noteEntryAvailable: Bool { transitionStateAvailable && backgroundSheetJobsIdle }

    private var cliControlWindowAvailable: Bool {
        !options.preview && launch.finished && !offlineOnly && !liveGuideAvailable && canOpenFiles &&
            backgroundSheetJobsIdle && launch.document == nil && launch.parcelSampleRequest == nil &&
            launch.liveGuideRequest == nil
    }

    private var canShowCLIAccess: Bool {
        transitionStateAvailable && (capture.cliAccess != nil || capture.canShareWithCLI || capture.savedCLIContext != nil ||
                                     (cliControlWindowAvailable && capture.canOfferCLICapture))
    }

    private func showCLIAccess() {
        guard canShowCLIAccess, !launch.hasNativeModal,
              let request = CLIAccessSheet.Request.offered(in: capture, allowsControl: cliControlWindowAvailable)
        else { return }
        sheets.present(.cliAccess(request))
    }

    private func responseBaselineActions(for reference: ResponseReference?) -> Set<ResponseBaselineAction> {
        guard transitionStateAvailable else { return [] }
        if let reference, !store.retainsResponseRow(reference) { return [] }
        var actions: Set<ResponseBaselineAction> = []
        if store.responseBaseline.reference != nil { actions.insert(.clear) }
        if let reference {
            if store.canSetResponseBaseline(reference) { actions.insert(.mark) }
            if store.canCompareWithBaseline(reference) { actions.insert(.compare) }
        }
        return actions
    }

    func performResponseBaselineAction(_ action: ResponseBaselineAction, for reference: ResponseReference?) {
        guard transitionsAvailable, responseBaselineActions(for: reference).contains(action) else { return }
        switch action {
        case .mark: if let reference { store.setResponseBaseline(reference) }
        case .compare: if let reference { store.compareWithBaseline(reference) }
        case .clear: store.resetResponseBaseline()
        }
    }

    private var baselineSheet: Binding<BaselineComparison.Pair?> {
        Binding(get: { store.baselineComparison?.pair }, set: { if $0 == nil { store.dismissBaselineComparison() } })
    }

    private var captureCommandStateAvailable: Bool { transitionStateAvailable && !offlineOnly }
    var captureCommandsAvailable: Bool { captureCommandStateAvailable && !launch.hasNativeModal }
    private var canShowProject: Bool {
        !options.preview && captureCommandStateAvailable && (capture.canStartLocalProject || capture.localProjectDetails != nil)
    }

    private func showProject() {
        guard canShowProject, !launch.hasNativeModal else { return }
        if let details = capture.localProjectDetails {
            sheets.present(.project(.details(details)))
        } else {
            startup.useManualCapture()
            _ = launch.takeAppPick()
            pickedApp = nil
            pickedGrant = nil
            sheets.present(.project(.setup(window: capture.windowGeneration, instance: UUID())))
        }
    }

    private var pickedHTTPS: TrafficSidebar.PickedHTTPS? {
        guard let scope = pickedApp?.app.scope, scope == store.scope else { return nil }
        guard let pickedGrant else { return .init(scope: scope, saved: false, active: false) }
        let saved = capture.appGrant(for: scope)?.evidence == pickedGrant.evidence
        let active = saved && capture.isAppHTTPSActive(scope) && capture.currentPolicy?.apps.contains(pickedGrant.evidence) == true
        return .init(scope: scope, saved: saved, active: active)
    }

    var setupPanel: CaptureSetupPanel.State? {
        if options.preview { return options.startupPanelPreview }
        if !capture.capturesApps || capture.issue?.action == .localProject ||
            capture.issue?.action == .proxyListener { return nil }
        return CaptureSetupPanel.State.current(phase: capture.phase, startup: capture.startupState,
            failure: capture.issue?.setupFailure, activation: capture.extensionActivation,
            captureOff: capture.captureOff, showingFile: store.openedFileName != nil)
    }

    private struct StartupInputs: Equatable {
        let ordinaryOpening: Bool
        let documentOpening: Bool
        let document: MittenLaunch.Document?
        let reportDocument: MittenLaunch.ReportDocument?
        let reportOverflow: Bool
        let canOpenReport: Bool
        let sampleRequest: UUID?
        let liveGuideRequest: UUID?
        let canStart: Bool
        let canOpen: Bool
        let nativeAvailable: Bool?
    }

    private var startupInputs: StartupInputs {
        StartupInputs(ordinaryOpening: launch.finished && launch.ordinaryOpening,
                      documentOpening: launch.windowOpenedForDocument, document: launch.document,
                      reportDocument: launch.reportDocument, reportOverflow: launch.reportOverflow,
                      canOpenReport: !modalBusy && backgroundSheetJobsIdle,
                      sampleRequest: launch.parcelSampleRequest, liveGuideRequest: launch.liveGuideRequest,
                      canStart: capture.canRequestCapture,
                      canOpen: !modalBusy, nativeAvailable: nativeAutoStartAvailable)
    }

    private var nativeProbeWindow: UUID? {
        guard !options.preview, launch.finished, launch.ordinaryOpening, !launch.windowOpenedForDocument,
              launch.parcelSampleRequest == nil, !capture.captureOff, !capture.shouldOfferFirstUse else { return nil }
        return capture.windowGeneration
    }

    func reconcileStartup() {
        let input = startupInputs
        if options.preview {
            if options.firstUsePreview {
                startup.offerFirstUse(eligible: true, ordinaryOpening: true, documentOpening: false)
            }
            return
        }
        if input.documentOpening { startup.suppressAutoStart() }
        if let confirmation = sampleConfirmation, input.sampleRequest == nil,
           launch.inspectorWindow?.attachedSheet === confirmation.window {
            launch.inspectorWindow?.endSheet(confirmation.window, returnCode: .cancel)
            return
        }
        if FileOpen.deliverDocument(from: launch, capture: capture, canOpen: input.canOpen,
                                    nativeModal: launch.hasNativeModal, request: {
            requestOpen($0.url, context: $0.context)
        }) { return }
        if ReportOpen.deliverDocument(from: launch, capture: capture, canOpen: input.canOpenReport,
                                       nativeModal: launch.hasNativeModal, request: {
            presentReportDocument($0.url, in: $0.window)
        }) { return }
        guard input.canOpen, !launch.hasNativeModal else { return }
        if input.reportOverflow, launch.takeReportOverflow() {
            alerts.present(.report("Too many reports were opened at once. Open the remaining files separately."))
            return
        }
        if let request = input.sampleRequest {
            startup.suppressAutoStart()
            receiveParcelSample(request)
            return
        }
        if launch.takeLiveGuideRequest() {
            startup.suppressAutoStart()
            dismissLiveGuide()
            rememberLiveGuide()
            return
        }
        startup.offerFirstUse(eligible: capture.shouldOfferFirstUse, ordinaryOpening: input.ordinaryOpening,
                             documentOpening: input.documentOpening)
        if startup.shouldStart(launched: input.ordinaryOpening, launchedForDocument: launch.launchedForDocument,
                               preview: false, openingDocument: input.documentOpening,
                               captureOff: capture.captureOff, canStart: input.canStart,
                               nativeAvailable: input.nativeAvailable) {
            capture.startCapture(preserveTrafficView: Self.preservesEmptyTrafficView(store))
        }
    }

    func startCaptureExplicitly() {
        guard !options.preview, transitionsAvailable, capture.canRequestCapture else { return }
        let guided = liveGuideAvailable
        startup.suppressAutoStart()
        capture.startCapture(preserveTrafficView: guided || Self.preservesEmptyTrafficView(store))
        if guided { rememberLiveGuide() }
    }

    /// Filters in an empty inspector already describe the capture that is starting.
    static func preservesEmptyTrafficView(_ store: FlowStore) -> Bool {
        store.openedFileName == nil && !store.hasRows
    }

    private func applyAppPick() {
        guard !blocksPicking, launch.document == nil, launch.reportDocument == nil, launch.parcelSampleRequest == nil,
              capture.phase != .starting, capture.phase != .stopping,
              let pick = launch.takeAppPick(), pick.app.isCurrent() else { return }
        pick.applyScope(to: store)
        sidebarVisible = true
        sidebarRevealRequest = pick.id
        pickedGrant = nil
        pickedApp = pick
    }

    private func reviewPickedHTTPS() {
        guard !blocksPicking, let pick = pickedApp, let pickedGrant, pick.app.scope == store.scope else { return }
        guard pick.app.isCurrent() else {
            self.pickedGrant = nil
            return
        }
        showCertificate(.picked(pick.app.scope, pickedGrant))
    }

    private func newRequest() {
        guard canEditRequests, transitionsAvailable, requestTask == nil else { return }
        sheets.present(.replay(ReplayDraft()))
    }

    func showCertificate(_ sheet: CertificateSheet) {
        guard captureCommandsAvailable, capture.capturesApps || capture.mode == .proxyListener else { return }
        sheets.present(.certificate(sheet))
    }

    private func showRules() {
        guard captureCommandsAvailable else { return }
        sheets.present(.rules)
    }

    private var contentWithSheets: some View {
        let panel = setupPanel
        let inlineSetup = panel != nil && store.hasRows
        return Group {
            if showingInvitation {
                firstUseInvitation
            } else {
                inspectorContent(panel: panel, inlineSetup: inlineSetup)
            }
        }
        .background(alignment: .top) {
            if showingInvitation { WindowDragGestureArea().frame(height: 40) }
        }
    }

    private var inspectorVisible: Bool {
        let panel = setupPanel
        return !showingInvitation && (panel == nil || panel?.startupStage != nil || store.hasRows)
    }

    private func inspectorContent(panel: CaptureSetupPanel.State?, inlineSetup: Bool) -> some View {
        let startupStage = panel?.startupStage
        let showsTraffic = panel == nil || inlineSetup || startupStage != nil
        return VStack(spacing: 0) {
            TrafficToolbar(capture: capture, options: options, previewLive: previewLive, previewPaused: $previewPaused,
                           filterFocusRequest: $filterFocusRequest, canOpenFiles: canOpenFiles,
                           savedFilters: savedFilters, savedFiltersAvailable: transitionStateAvailable,
                           canUseSavedFilters: { transitionsAvailable },
                           applySavedFilter: { savedFilterReveal.apply($0, to: store) },
                           savedFilterTransferAvailable: backgroundSheetJobsIdle,
                           transferSavedFilters: transferSavedFilters, restoreTrafficWindow: restoreTrafficWindow,
                           showsCaptureSetup: showsCaptureSetup,
                           certificateSheetOpen: sheets.contains(where: { $0.certificate != nil }), showCertificate: showCertificate,
                           canConfigureCapture: { captureCommandsAvailable },
                           toggleSidebar: toggleSidebar, openCapture: openCapture, saveCapture: saveCapture,
                           exportHAR: exportHAR, showProject: showProject)
            if capture.isParcelSample && !liveGuideAvailable {
                if parcelGuideHidden {
                    HStack {
                        Label("Parcel sample", systemImage: "shippingbox").font(Theme.control)
                        Button("Show guide") { parcelGuideHidden = false }
                            .buttonStyle(FlatButtonStyle(kind: .quiet, height: 22))
                        Spacer()
                        parcelCaptureAction
                    }
                    .bannerStrip(horizontal: 14, vertical: 6, background: Theme.chrome)
                } else {
                    parcelSampleBar
                }
            }
            if panel == nil, let issue = capture.issue {
                CaptureIssueBanner(issue: issue, capture: capture, startCapture: startCaptureExplicitly,
                                   showProject: showProject, guided: liveGuideAvailable)
            }
            #if DEBUG
            if let busyPreviewIssue {
                Label(busyPreviewIssue, systemImage: "exclamationmark.circle")
                    .font(Theme.control)
                    .foregroundStyle(Theme.failure)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .bannerStrip()
                    .accessibilityIdentifier("busy-preview-issue")
            }
            #endif
            if let progress = options.liveGuidePreview {
                LiveCaptureGuide(progress: progress, start: progress == .start ? {} : nil,
                                 unlockHTTPS: progress.unlocksHTTPS ? {} : nil, dismiss: {}).disabled(true)
            } else if liveGuideAvailable, launch.document == nil, launch.parcelSampleRequest == nil {
                liveGuideBar(panel)
            }
            if capture.capturesApps, let error = capture.policyError {
                HStack {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.failure)
                        .accessibilityHidden(true)
                    Text(error)
                    Spacer()
                    Button("Dismiss") { capture.dismissPolicyError() }
                }
                .font(Theme.control)
                .bannerStrip()
            }
            if let inspectionNotice {
                HStack {
                    Text(verbatim: inspectionNotice)
                    Spacer()
                    Button("Dismiss") { self.inspectionNotice = nil }
                }
                .font(Theme.control)
                .bannerStrip()
                .accessibilityIdentifier("https-inspection-notice")
            }
            if capture.phase == .live, capture.capturesApps, !capture.developmentCATrusted,
               !capture.developmentHTTPS.apps.isEmpty || capture.developmentHTTPS.services?.isEmpty == false {
                HStack {
                    Label("Saved HTTPS grants are waiting for CA trust.", systemImage: "lock")
                    Spacer()
                    Button("Review Certificate…") { showCertificate(.setup) }
                }
                .font(Theme.control)
                .bannerStrip()
            }
            CaptureDiagnostics(store: store)
            if let bodySave { BodySaveBar(job: bodySave) }
            if let pickedHTTPS, pickedGrant != nil {
                HStack {
                    Spacer(minLength: 0)
                    Button(pickedHTTPS.saved ? "Review HTTPS for This App…" : "Enable HTTPS for This App…",
                           action: reviewPickedHTTPS)
                        .accessibilityIdentifier("picked-app-https")
                }
                .font(Theme.control)
                .bannerStrip(vertical: 5)
            }

            HStack(spacing: 0) {
                if sidebarVisible {
                    TrafficSidebar(capture: capture, pins: pins, focusRequest: sidebarFocusRequest,
                                   revealRequest: sidebarRevealRequest, pickedHTTPS: pickedHTTPS,
                                   reviewHTTPS: { showCertificate(.scope($0)) },
                                   inspectHTTPS: { showInspection($0) },
                                   disableInspection: { disableSidebarInspection($0) },
                                   inspectionDisabling: inspectionDisabling || !captureCommandStateAvailable,
                                   previewInspection: options.preview &&
                                       PreviewFlags.launch.contains("--sidebar-https-preview"),
                                   watchPorts: offlineOnly ? nil : showWatchedPorts,
                                   watchFailed: { alerts.present(.watchPort($0)) })
                        .frame(width: displayedSidebarWidth - Self.sidebarDividerWidth)
                    sidebarDivider
                }
                VStack(spacing: 0) {
                    TrafficScopeBar(store: store, savedRuleCount: savedRuleCount, canEditRequests: canEditRequests,
                                    showsCount: !sidebarVisible, showRules: offlineOnly ? nil : showRules, newRequest: newRequest) {
                        if let status = simulationStopStatus {
                            StopSimulationButton(status: status, action: stopSimulation)
                        }
                        if !holds.isEmpty || breakpointQueue {
                            Button { showBreakpoints() } label: {
                                Label("Paused · \(holds.count)", systemImage: "pause.circle.fill")
                            }
                            .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple)))
                            .accessibilityIdentifier("paused-traffic")
                            .popover(isPresented: $breakpointQueue, arrowEdge: .bottom) {
                                BreakpointQueue(holds: holds, selection: $breakpointSelection, act: actOnBreakpoint)
                            }
                        }
                    }
                    responseBaselineBar
                    if inlineSetup, let panel {
                        if let startupStage {
                            CaptureStartupStatus(stage: startupStage, inline: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .bannerStrip()
                        } else {
                            CaptureSetupPanel(state: panel, capture: capture, preview: options.preview, inline: true,
                                              startCapture: startCaptureExplicitly)
                                .frame(height: panel == .extensionApproval ? 164 : panel.actions.isEmpty ? 64 : 92)
                                .hairline()
                        }
                    }
                    if showsTraffic {
                        TrafficQuickFilterBar(store: store)
                        if store.query.searchesFullBodies { FullBodySearchBar(store: store) }
                    }
                    GeometryReader { geometry in
                        let height = geometry.size.height
                        let detail = min(max(180, height * inspectorFraction), max(180, height - 167),
                                         max(0, height - 77))
                        VStack(spacing: 0) {
                            if let panel, !showsTraffic {
                                CaptureSetupPanel(state: panel, capture: capture, preview: options.preview,
                                                  startCapture: startCaptureExplicitly)
                                    .frame(height: height)
                            } else {
                                let showInspector = store.tableSelection != nil
                                let tableHeight = max(0, height - detail - 7)
                                if let trace = store.valueTrace {
                                    ValueTraceView(store: store, trace: trace)
                                        .id(ObjectIdentifier(trace))
                                        .frame(height: tableHeight)
                                } else {
                                    table(height: tableHeight, startupStage: inlineSetup ? nil : startupStage)
                                        .frame(height: tableHeight)
                                }
                                divider(height: height, detail: detail)
                                ZStack {
                                    MountedTrafficInspector(store: store) { flow in
                                        VStack(spacing: 0) {
                                            mapRemoteControls(for: flow)
                                            inspector(flow, showingContent: showInspector)
                                        }
                                        .opacity(showInspector ? 1 : 0)
                                        .disabled(!showInspector)
                                        .allowsHitTesting(showInspector)
                                        .accessibilityHidden(!showInspector)
                                    }
                                    if !showInspector { emptyInspector }
                                }
                                .frame(height: detail)
                                .clipped()
                            }
                        }
                        .coordinateSpace(name: "traffic-split")
                        .onChange(of: height, initial: true) { splitHeight = height }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trafficWidth = $0 }
        }
    }

    private func restoreTrafficWindow() -> Bool {
        guard NSApp.isActive, let window = launch.inspectorWindow, window.isVisible else { return false }
        if !window.isKeyWindow { window.makeKey() }
        return true
    }

    private var showsCaptureSetup: Bool {
        guard !offlineOnly, launch.parcelSampleRequest == nil else { return false }
        if options.preview { return true }
        return launch.finished && !openingFile &&
            (!launch.windowOpenedForDocument || store.openedFileName != nil || capture.phase != .idle)
    }

    private var content: some View {
        contentWithSheets
        .sheet(item: baselineSheet) { pair in
            BaselineComparisonSheet(store: store, pair: pair, parentSize: comparisonParentSize)
        }
        // A mock or request still being prepared belongs to the row the user has left.
        .onChange(of: store.selectedID) { requestTask?.cancel(); mockTask?.cancel() }
        .onChange(of: store.presentationID) { requestTask?.cancel(); mockTask?.cancel() }
        .onChange(of: store.scope) {
            if pickedApp?.app.scope != store.scope {
                pickedApp = nil
                pickedGrant = nil
            }
        }
        .onDisappear {
            savedFilterTransfer = nil
            sheets.current?.redactedReport?.cancel()
            requestTask?.cancel()
            mockTask?.cancel()
        }
        // The certificate sheet is attached outside the window's ink and tint, every other sheet inside, as each was.
        .sheet(item: presentedSheet(certificate: false)) { sheet in
            switch sheet {
            case .cliAccess(let request):
                CLIAccessSheet(capture: capture, request: request, canApproveControl: { cliControlWindowAvailable },
                               canOpenOffer: {
                                   backgroundSheetJobsIdle && noteDraft == nil && !filePanelVisible && !capture.fileBusy &&
                                       NSApp.modalWindow == nil && launch.inspectorWindow?.attachedSheet?.attachedSheet == nil
                               })
            case .customColumn(let original):
                CustomColumnSheet(column: original) { replacement in
                    var columns = headerPreference.columns
                    if let original {
                        guard let index = columns.firstIndex(of: original) else { return }
                        if let replacement { columns[index] = replacement }
                        else { columns.remove(at: index) }
                    } else if let replacement {
                        columns.append(replacement)
                    }
                    headerPreference.setColumns(columns)
                }
            case .replay(let draft):
                ReplayEditor(draft: draft, send: {
                    guard !offlineOnly, launch.parcelSampleRequest == nil else { throw CaptureFileError.changed }
                    return try await store.sendEditedRequest($0)
                })
            case .mock(let draft): MockEditor(draft: draft, capture: capture, isNew: true)
            case .mapRemote(let draft): MapRemoteEditor(draft: draft, capture: capture)
            case .rewriteRule(let draft): RewriteRuleEditor(draft: draft, capture: capture, previewOnly: options.preview)
            case .simulationRule(let draft):
                NetworkSimulationEditor(draft: draft, capture: capture, previewOnly: options.preview)
            case .watchPorts:
                #if DEBUG
                WatchPortsSheet(capture: capture, fixture: options.preview ? PreviewFixture.listeningPorts : nil)
                #else
                WatchPortsSheet(capture: capture)
                #endif
            case .rules:
                let parentSize = launch.inspectorWindow?.contentLayoutRect.size ?? options.size
                #if DEBUG
                SavedRuleList(capture: capture, parentSize: parentSize, fixture: savedRulesPreview)
                #else
                SavedRuleList(capture: capture, parentSize: parentSize)
                #endif
            case .breakpointRule(let rule): BreakpointRuleEditor(rule: rule, capture: capture)
            case .project(.setup(let window, let instance)):
                LocalProjectSetupSheet { request in
                    sheets.current?.project?.id == instance.uuidString && launch.acceptsProjectSetup(in: window, capture: capture)
                        && capture.startLocalProject(request)
                }
            case .project(.details(let details)):
                LocalProjectDetailsSheet(details: details, active: capture.localProjectDetails?.id == details.id)
            case .redactedReport(let session):
                RedactedReportSheet(session: session, parentSize: comparisonParentSize,
                                    save: session.isPreview ? { saveRedactedReport(session) } : nil)
            case .certificate: EmptyView()
            }
        }
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink)
        .tint(Theme.selectionMark)
        .ignoresSafeArea(.container, edges: .top)
        .focusedSceneValue(\.trafficCommand, { command in
            guard sheets.current?.redactedReport == nil else { return }
            switch command {
            case .openCapture: openCapture()
            case .saveCapture: saveCapture()
            case .exportHAR(let scope): exportHAR(scope)
            case .createRedactedReport(let scope): createRedactedReport(scope)
            case .openRedactedReport: openRedactedReport()
            case .newRequest: newRequest()
            case .sidebar: toggleSidebar()
            case .focusSidebar: sidebarVisible = true; sidebarFocusRequest += 1
            case .apps: store.setScope(.all)
            case .pin: pins.toggle(store.scope)
            case .filter: filterFocusRequest += 1
            case .toggleCapture:
                guard !options.preview, captureCommandsAvailable else { return }
                if capture.phase == .idle { startCaptureExplicitly() }
                else if let grant = capture.cliAccess, grant.controlsCapture { grant.revoke() }
                else { capture.stop() }
            case .pause:
                guard captureCommandsAvailable else { return }
                if previewLive { previewPaused.toggle() }
                else if let policy = capture.currentPolicy, !capture.pausePending {
                    Task { await capture.setPaused(!policy.paused) }
                }
            case .certificate:
                showCertificate(.setup)
            case .publicCertificate:
                showCertificate(.publicOnly)
            case .cliAccess: showCLIAccess()
            case .localProject: showProject()
            case .watchPorts: showWatchedPorts()
            case .grow: resize(36)
            case .shrink: resize(-36)
            case .responseBaseline(let action):
                performResponseBaselineAction(action, for: store.selectedResponseReference)
            case .headerColumn:
                if transitionsAvailable, headerPreference.columns.count < TrafficHeaderColumnPreference.limit { sheets.present(.customColumn(nil)) }
            }
        })
        .focusedSceneValue(\.redactedReportCommands,
                           RedactedReportCommands(store: store, available: transitionStateAvailable && backgroundSheetJobsIdle))
        .focusedSceneValue(\.localProjectCommandAvailable, canShowProject)
        .focusedSceneValue(\.captureCommandsAvailable, captureCommandStateAvailable)
        .focusedSceneValue(\.cliAccessAvailable, canShowCLIAccess)
        .focusedSceneValue(\.requestEditingAvailable, canEditRequests && transitionStateAvailable)
        .focusedSceneValue(\.inspectorVisible, inspectorVisible)
        .focusedSceneValue(\.responseBaselineActions, responseBaselineActions(for: store.selectedResponseReference))
        .focusedSceneValue(\.headerColumnAvailable, transitionStateAvailable && headerPreference.columns.count < TrafficHeaderColumnPreference.limit)
        // Closing an alert closes it in the queue, so its buttons do nothing else to dismiss it.
        .alert(alerts.current?.title ?? "", isPresented: Binding(
            get: { alerts.current != nil }, set: { if !$0 { closeAlert() } }
        ), presenting: alerts.current) { alert in
            switch alert {
            case .requestFailed, .mockFailed: Button("OK", role: .cancel) {}
            case .file, .bodySaveFailed, .watchPort, .report: Button("OK") {}
            case .confirmOpen(let file):
                Button("Cancel", role: .cancel) { file.answerConfirmation(open: false, perform: openFile) }
                Button("Stop and Open") { file.answerConfirmation(open: true, perform: openFile) }
            }
        } message: { alert in
            Text(alert.message)
        }
        .sheet(item: presentedSheet(certificate: true)) { sheet in
            switch sheet.certificate ?? .setup {
            case .setup: CertificateSetup(capture: capture, publicOnly: false)
            case .publicOnly: CertificateSetup(capture: capture, publicOnly: true)
            case .javaTrust: JavaTrustSheet(engine: capture.executable, preview: options.preview)
            case .scope(let scope): CertificateSetup(capture: capture, publicOnly: false, scope: scope)
            case .picked(let scope, let grant):
                CertificateSetup(capture: capture, publicOnly: false, scope: scope, pickedGrant: grant)
            case .guided(let id, let candidate):
                let admission = guidedCertificateAdmission(id: id, session: candidate.session, candidate: candidate)
                CertificateSetup(capture: capture, publicOnly: false, guided: candidate, guideAdmission: admission)
            case .guidedPicker(let id, let session):
                CertificateSetup(capture: capture, publicOnly: false,
                                 guideAdmission: guidedCertificateAdmission(id: id, session: session))
            case .inspection(let inspection):
                CertificateSetup(capture: capture, publicOnly: false, inspection: inspection)
            }
        }
    }

    /// The shown sheet, for the presenter attached for its kind. Closing it lets the next waiting sheet show.
    private func presentedSheet(certificate: Bool) -> Binding<WindowSheet?> {
        Binding(get: { sheets.current.flatMap { ($0.certificate != nil) == certificate ? $0 : nil } },
                set: { if $0 == nil { closeSheet() } })
    }

    private func closeSheet() {
        sheets.current?.redactedReport?.cancel()
        sheets.dismiss()
        DispatchQueue.main.async { sheets.advance() }
    }

    private func closeAlert() {
        alerts.dismiss()
        DispatchQueue.main.async { alerts.advance() }
    }

    private var contentWithWindowState: some View {
        content
        .background { InspectorWindowReference(launch: launch).frame(width: 0, height: 0) }
        .background {
            if Self.tracksVisibility {
                WindowVisibilityReader { visible in
                    windowVisible = visible
                    store.setPresentationVisible(visible)
                }
                .frame(width: 0, height: 0)
            }
        }
        #if DEBUG
        .background {
            if options.preview { PreviewWindowSize(size: options.size) }
        }
        #endif
        .onAppear {
            nativeAutoStartAvailable = nil
            launch.windowAppeared(capture, openingDocument: MittenLaunch.openDocumentsEvent != nil)
            launch.setPickingBlocked(blocksPicking)
            launch.setWindowHasModal(modalBusy)
            launch.setOfflineOnly(offlineOnly)
            reconcileStartup()
            applyAppPick()
        }
        .onChange(of: startupInputs) { reconcileStartup(); applyAppPick() }
        .onChange(of: blocksPicking) { launch.setPickingBlocked(blocksPicking) }
        .onChange(of: modalBusy) { launch.setWindowHasModal(modalBusy) }
        .onChange(of: noteDraft.map(noteDraftIsCurrent)) { _, current in
            if current == false { noteDraft?.editor.invalidate() }
        }
        .onChange(of: offlineOnly) { launch.setOfflineOnly(offlineOnly) }
    }

    var body: some View {
        contentWithWindowState
        .onChange(of: launch.appPick) { applyAppPick() }
        .onChange(of: capture.phase) { applyAppPick() }
        .onChange(of: liveGuideAvailable) { if !liveGuideAvailable { dismissLiveGuide() } }
        .onChange(of: launch.document) { _, document in
            if document != nil { dismissLiveGuide() }
        }
        .onDisappear { dismissLiveGuide() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { note in
            if note.object as? NSWindow === launch.inspectorWindow {
                DispatchQueue.main.async { reconcileStartup() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: MittenLaunch.appModalEnded)) { _ in
            reconcileStartup()
        }
        .task(id: nativeProbeWindow) {
            nativeAutoStartAvailable = nil
            guard let window = nativeProbeWindow else { return }
            let available = await CaptureRuntime.canStartAutomatically()
            if !Task.isCancelled, nativeProbeWindow == window { nativeAutoStartAvailable = available }
        }
        .task(id: pickedApp?.id) {
            guard let pick = pickedApp else { return }
            let candidate = await Task.detached { try? DevelopmentAppGrant(target: pick.app.target) }.value
            guard !Task.isCancelled, pickedApp?.id == pick.id, pick.app.isCurrent() else { return }
            pickedGrant = candidate
        }
        #if DEBUG
        .sheet(isPresented: .constant(options.preview && PreviewFlags.launch.contains("--agent-skill-preview"))) {
            let tools = DeveloperTools(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                       resources: DeveloperTools.current.resources, path: "")
            DeveloperToolsView(choice: PreviewFlags.launch.contains("--combined-tools") ? .both : .skill,
                               installer: tools, dismiss: {}).disabled(true)
        }
        .onChange(of: store.presentationID) { _, presentation in
            if let busyPreviewRun, presentation != busyPreviewRun {
                self.busyPreviewRun = nil
                busyPreviewIssue = nil
                previewLive = false
            }
        }
        .task(id: busyPreviewRun) { [id = busyPreviewRun] in
            if let id { await runBusyPreview(id) }
        }
        #endif
        .task {
            #if DEBUG
            await seedPreview()
            #endif
        }
    }

    func beginEditingNote(_ target: FlowStore.NoteTarget, from button: NSButton) {
        let id = target.flowID
        guard noteEntryAvailable, !launch.hasNativeModal, store.noteTarget(for: id) == target,
              let window = button.window, window === launch.inspectorWindow,
              store.beginNoteEditing(target) else { return }
        let generation = capture.windowGeneration
        let editor = FlowNoteEditor(text: store.flows[id]?.note ?? "") { [capture] text in
            guard capture.windowGeneration == generation else { throw FlowStore.NoteError.expired }
            try capture.store.applyNote(text, to: target)
        }
        noteDraft = NoteDraft(window: generation, target: target, editor: editor)
        window.beginSheet(editor.window) { [weak window, weak button] _ in
            store.endNoteEditing(target)
            noteDraft = nil
            DispatchQueue.main.async {
                guard capture.windowGeneration == generation, let window, window.attachedSheet == nil else { return }
                if store.noteTarget(for: id) == target, let button, button.window === window,
                   !button.isHiddenOrHasHiddenAncestor {
                    window.makeFirstResponder(button)
                } else {
                    TrafficTable.restoreFocus(in: window)
                }
            }
        }
    }

    private func noteDraftIsCurrent(_ draft: NoteDraft) -> Bool {
        capture.windowGeneration == draft.window && store.canApplyNote(to: draft.target)
    }

    func showBreakpoints(_ id: BreakpointHold.ID? = nil) {
        if let id { breakpointSelection = id }
        breakpointQueue = true
    }

    private func actOnBreakpoint(_ id: BreakpointHold.ID, _ action: BreakpointAction) async throws {
        if options.preview {
            previewHolds.removeAll { $0.id == id }
            return
        }
        guard let control = capture.engineControl, control.session == id.session else {
            throw ReplayProblem(message: "This capture has ended.")
        }
        try await control.act(on: id, action)
    }

    func requestAction(_ action: RequestAction, _ id: String) {
        guard requestTask == nil, noteDraft == nil, action == .curl || (canEditRequests && transitionsAvailable) else { return }
        requestTask = Task { @MainActor in
            defer { requestTask = nil }
            do {
                switch action {
                case .edit:
                    let draft = try await store.editRequest(id)
                    if !Task.isCancelled, canEditRequests, transitionsAvailable { sheets.present(.replay(draft)) }
                case .curl:
                    let command = try await store.curlRequest(id)
                    try Task.checkCancellation()
                    try command.copy(using: copyURL)
                }
            } catch is CancellationError {
                // The user left the row or closed the inspector.
            } catch {
                if !Task.isCancelled { alerts.present(.requestFailed(error.localizedDescription)) }
            }
        }
    }

    private func toggleSidebar() {
        sidebarFocusRequest = 0
        sidebarVisible.toggle()
    }

    private func table(height: CGFloat, startupStage: CaptureSetupPanel.StartupStage?) -> some View {
        TrafficTable(store: store, paused: Dictionary(uniqueKeysWithValues: holds.map { ($0.id.flow, $0.id.phase) }),
                     customColumns: headerPreference.columns, columnLayout: columnLayout,
                     editColumn: { column in
                         if transitionsAvailable { sheets.present(.customColumn(column)) }
                     },
                     removeColumns: { id in
                         if transitionsAvailable {
                             headerPreference.setColumns(headerPreference.columns.filter { id != nil && $0.id != id })
                         }
                     },
                     viewportHeight: height, savedFilterReveal: savedFilterReveal,
                     responseActions: { transitionsAvailable ? responseBaselineActions(for: $0) : [] },
                     performResponseAction: { performResponseBaselineAction($0, for: $1) },
                     inspectionActions: { reference in
                         guard let flow = inspectionFlow(for: reference) else { return [] }
                         return [flow.domainScope?.kind, flow.appScope?.kind].compactMap { $0 }
                     }, inspectHTTPS: { kind, reference in
                         guard let flow = inspectionFlow(for: reference),
                               let scope = kind == .app ? flow.appScope : flow.domainScope else { return }
                         showInspection(scope, flow: flow)
                     }, canCreateRewrite: { canCreateRewrite(for: $0) },
                     createRewrite: { createRewrite(for: $0) },
                     canCreateSimulation: { simulationDraft(for: $0) != nil },
                     createSimulation: { createSimulation(for: $0) }, live: windowVisible)
            .id(store.presentationID)
            .overlay {
                if let startupStage {
                    CaptureStartupStatus(stage: startupStage)
                        .padding(.horizontal, 16)
                        .padding(.top, 28)
                        .allowsHitTesting(false)
                } else if store.awaitingContentResults || (store.searchingContent && !store.hasVisibleRows) {
                    ProgressView("Searching captured content…")
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .allowsHitTesting(false)
                } else if !store.hasVisibleRows {
                    emptyState.padding(.top, 28)
                }
            }
    }

    @ViewBuilder private var responseBaselineBar: some View {
        switch store.responseBaseline {
        case .marked(let reference, let request) where store.tableSelection?.id != reference.flowID:
            baselineStatus("Baseline · \(request.method) \(request.url)")
        case .evicted:
            baselineStatus("Baseline was evicted")
        default:
            EmptyView()
        }
    }

    private func baselineStatus(_ title: String) -> some View {
        Label(title, systemImage: "bookmark")
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(title)
            .accessibilityIdentifier("response-baseline-status")
            .frame(maxWidth: .infinity, alignment: .leading)
            .bannerStrip(horizontal: 12, vertical: 5, background: Theme.chrome)
    }

    private var emptyInspector: some View {
        let title = Text("No request selected")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.secondary)
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 8) {
                Image("SleepingKitten")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 120)
                    .accessibilityHidden(true)
                title
            }
            .padding(.vertical, 12)
            title
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.inspector)
    }

    private func showWatchedPorts() {
        if transitionsAvailable, !offlineOnly { sheets.present(.watchPorts) }
    }

    private func watch(_ port: UInt16) {
        Task {
            do { try await capture.watchPort(port) } catch { alerts.present(.watchPort(error.localizedDescription)) }
        }
    }

    private var emptyState: some View {
        let idle = capture.phase == .idle && !store.hasRows && !store.hasFilter
        let port = store.hasFilter && !offlineOnly ? LocalhostPort.named(in: store.filter) : nil
        let text = emptyText
        return VStack(spacing: 14) {
            VStack(spacing: 5) {
                Text(text.title)
                    .font(.system(size: 15, weight: .semibold))
                Text(text.message)
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            HStack(spacing: 8) {
                if let port, capture.canOfferWatch(port) {
                    Button { watch(port) } label: { Label("Watch Port \(String(port))", systemImage: "eye") }
                        .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
                        .disabled(capture.watchedPortChanges.contains(port))
                        .accessibilityIdentifier("watch-filtered-port")
                }
                if store.hasFilter {
                    Button { store.setFilter(""); filterFocusRequest += 1 } label: { Label("Clear Filter", systemImage: "xmark") }
                        .buttonStyle(FlatButtonStyle(height: 28))
                } else if idle {
                    Button(action: startCaptureExplicitly) { Label("Start Capture", systemImage: "record.circle") }
                        .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
                        .disabled(options.preview || !capture.canRequestCapture)
                    Button("Local Project Session…", action: showProject)
                        .buttonStyle(FlatButtonStyle(height: 28))
                        .disabled(!canShowProject)
                    Button(action: newRequest) { Label("New Request", systemImage: "plus") }
                        .buttonStyle(FlatButtonStyle(height: 28))
                        .disabled(!canEditRequests)
                } else if capture.phase == .live, capture.capturesApps, !offlineOnly, !store.hasRows {
                    Button("Watch a Localhost Port…", action: showWatchedPorts)
                        .buttonStyle(FlatButtonStyle(height: 28))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The empty table's title and message. A filter or a pause decides the title before the capture's phase;
    /// an empty scope decides the message first.
    private var emptyText: (title: String, message: String) {
        let paused = previewPaused || capture.currentPolicy?.paused == true
        let title = store.hasFilter ? "No matches" : paused ? "Capture paused" : capture.phase == .live ? "Listening" : "No traffic yet"
        let message: String
        switch capture.mode {
        case _ where store.hasScope && store.scopedCount == 0: message = "No retained requests for \(store.scope.title)."
        case _ where store.query.searchesFullBodies && store.bodySearchCoverage != BodySearchCoverage():
            message = "No matches in the text searched. Some bodies couldn’t be searched in full."
        case _ where !offlineOnly && LocalhostPort.named(in: store.filter).map(capture.isWatching) == true:
            message = "Watching this port. Reload or restart the client, because connections that are already open aren’t captured."
        case _ where !offlineOnly && LocalhostPort.named(in: store.filter).map(capture.canOfferWatch) == true:
            message = "All Apps skips localhost. Watch this port to capture requests from any app to it."
        case _ where store.hasFilter: message = "No requests match this filter."
        case _ where paused: message = "Resume capture to add new requests."
        case .localProject(let project, _):
            switch capture.phase {
            case .starting: message = "Starting the local project listener…"
            case .live: message = "Configure \(project)’s client from Session Details, then make a request."
            case .idle, .stopping: message = "Closing the local project listener…"
            }
        case .proxyListener:
            switch capture.phase {
            case .starting: message = "Starting the proxy listener…"
            case .live: message = "Configure a client from Capture → Proxy Listener → Show Client Configuration, then make a request."
            case .idle, .stopping: message = "Closing the proxy listener…"
            }
        case .allApps where capture.phase == .live: message = "Make a web request from any app to see it here."
        case .allApps where store.openedFileName != nil: message = "This saved capture has no requests."
        case .allApps: message = "Start capture to see web requests from your apps."
        }
        return (title, message)
    }

    private func divider(height: CGFloat, detail: CGFloat) -> some View {
        ZStack {
            Theme.inspector
            Rectangle().fill(Theme.divider).frame(height: 1)
            Capsule().fill(Theme.secondary.opacity(0.65)).frame(width: 25, height: 2)
        }
        .contentShape(Rectangle())
        .frame(height: 7)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("traffic-split"))
            .onChanged { value in
                if dragStart == nil { dragStart = detail }
                inspectorFraction = ((dragStart ?? detail) - value.translation.height) / height
                inspectorFraction = clamped(inspectorFraction, height: height)
            }
            .onEnded { _ in dragStart = nil })
        .accessibilityLabel("Inspector size")
        .accessibilityAdjustableAction { direction in
            if direction == .increment { resize(36) }
            if direction == .decrement { resize(-36) }
        }
    }

    private var sidebarDivider: some View {
        ZStack {
            Theme.chrome
            Rectangle().fill(Theme.divider).frame(width: 1)
            Capsule().fill(Theme.secondary.opacity(0.65)).frame(width: 2, height: 25)
            SidebarResizeCursor()
        }
        .frame(width: Self.sidebarDividerWidth)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($sidebarDrag) { value, offset, _ in offset = value.translation.width }
            .onEnded { changeSidebarWidth(by: $0.translation.width) })
        .accessibilityLabel("Sidebar width")
        .accessibilityValue("\(Int(displayedSidebarWidth)) points")
        .accessibilityAdjustableAction { direction in
            if direction == .increment { changeSidebarWidth(by: 24) }
            if direction == .decrement { changeSidebarWidth(by: -24) }
        }
    }

    private var displayedSidebarWidth: CGFloat { sidebarWidthInWindow(sidebarWidthInWindow(sidebarWidth) + sidebarDrag) }

    private func sidebarWidthInWindow(_ width: CGFloat) -> CGFloat {
        min(max(width, 148), max(148, min(420, trafficWidth - 536)))
    }

    private func changeSidebarWidth(by delta: CGFloat) {
        guard delta != 0 else { return }
        sidebarWidth = sidebarWidthInWindow(sidebarWidthInWindow(sidebarWidth) + delta)
        if !options.preview { UserDefaults.standard.set(Double(sidebarWidth), forKey: Self.sidebarWidthKey) }
    }

    private func clamped(_ value: CGFloat, height: CGFloat) -> CGFloat {
        guard height > 347 else { return 0.4 }
        return min(max(180 / height, value), (height - 167) / height)
    }

    private func resize(_ delta: CGFloat) {
        guard inspectorVisible, splitHeight > 0 else { return }
        inspectorFraction = clamped(inspectorFraction + delta / splitHeight, height: splitHeight)
    }
}

/// Keep transcript observation inside the inspector so incoming messages don't rebuild the table.
private struct MountedTrafficInspector<Content: View>: View {
    let store: FlowStore
    @ViewBuilder let content: (TrafficFlow) -> Content

    var body: some View {
        if let flow = store.mountedInspectorFlow { content(flow) }
    }
}

private struct SidebarResizeCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}

    final class CursorView: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .columnResize) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
