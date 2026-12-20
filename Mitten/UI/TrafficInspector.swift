import AppKit
import SwiftUI

struct TrafficInspector: View {
    static let requestTabKey = "trafficInspectorRequestTab"
    static let responseTabKey = "trafficInspectorResponseTab"

    let flow: TrafficFlow
    let target: TargetLabel?
    var showingContent = true
    var presentationID: String?
    var fieldSearchIsCurrent: () -> Bool = { true }
    var bodyIsCurrent: (StoredRecord.Side, MessageSnapshot) -> Bool = { _, _ in true }
    var graphQLIsCurrent: (GraphQLHTTP.Job) -> Bool = { _ in true }
    var diskBodyIsCurrent: (BodyRequest) -> Bool = { _ in true }
    var observeReadInvalidation: ((@escaping () -> Void) -> UUID)?
    var removeReadObserver: ((UUID) -> Void)?
    var multipartIsCurrent: (MultipartPane.Job) -> Bool = { _ in true }
    var noteLine: FlowNoteLine?
    var editEnabled = true
    var edit: (() -> Void)?
    var copyRequest: (() -> Void)?
    var readOnly = false
    var requestTab: Binding<MessagePane.Tab>?
    var responseTab: Binding<MessagePane.Tab>?
    @AppStorage(TrafficInspector.requestTabKey) private var savedRequestTab = MessagePane.Tab.headers
    @AppStorage(TrafficInspector.responseTabKey) private var savedResponseTab = MessagePane.Tab.headers
    var loadingRequest = false
    var mock: (() -> Void)?
    var mockProblem: String?
    var anyAppMock: (() -> Void)? = nil
    var executableMock: (() -> Void)? = nil
    var seedBreakpoint: ((PausePhase) -> Void)?
    var seedAnyAppRequestBreakpoint: (() -> Void)? = nil
    var seedAnyAppResponseBreakpoint: (() -> Void)? = nil
    var seedExecutableRequestBreakpoint: (() -> Void)? = nil
    var seedExecutableResponseBreakpoint: (() -> Void)? = nil
    var createRewrite: (() -> Void)?
    var createSimulation: (() -> Void)?
    var showBreakpoint: (() -> Void)?
    var original: (() -> Void)?
    var comparison: ResponseComparison?
    var comparisonParentSize: (() -> CGSize)?
    var showParcelClue = false
    var guideComparisonRequest = 0
    var didCompare: (() -> Void)?
    @State private var showingComparison = false
    @State private var showingTiming = false
    var completeBodies = CompleteBodies.none
    /// The presentation's spool, which the selected pane reads its complete body from.
    var bodies: BodySpool?
    /// Save Body… for one side; nil when this presentation keeps no complete bodies.
    var saveBody: ((StoredRecord.Side) -> Void)?
    /// A save is under way; another waits for it.
    var savingBody = false
    /// The capture is running, so a body can still be arriving.
    var live = false
    var tunnelHTTPS: TunnelInspector.HTTPSActions?
    var tunnelInspection: TunnelInspector.InspectionActions?
    var webSocketControls: WebSocketControls? = nil
    var requestSearchMatch: String? = nil
    var responseSearchMatch: String? = nil
    var bodySearchTerms: [String] = []
    var traceValue: ((String) -> Void)? = nil
    var traceDestination: ValueTraceDestination? = nil
    var streamHistory: StreamHistory? = nil
    var streamSelectionRevision: UUID? = nil
    var streamReadIsCurrent: (BodyRequest) -> Bool = { _ in true }

    private var activeTrace: ((String) -> Void)? { showingContent && !readOnly ? traceValue : nil }
    private var destination: ValueTraceDestination? { showingContent && !readOnly ? traceDestination : nil }

    var body: some View {
        if let tunnel = flow.tunnel {
            TunnelInspector(flow: flow, tunnel: tunnel, https: tunnelHTTPS, inspection: tunnelInspection, noteLine: noteLine)
        } else if let history = flow.webSocket {
            VStack(spacing: 0) {
                requestHeader
                WebSocketInspector(history: history, noteLine: readOnly ? nil : noteLine,
                                   controls: readOnly ? nil : webSocketControls,
                                   graphQLProtocol: readOnly || flow.response.headersTruncated == true ? nil : GraphQLWebSocketProtocol(negotiatedHeaders: flow.response.headers ?? []),
                                   traceValue: activeTrace, traceDestination: destination) {
                    requestBody(showHeader: false, showNote: false)
                }
                .id(WebSocketInspectorIdentity(presentation: presentationID, flow: flow.id))
            }
            .foregroundStyle(Theme.ink)
            .background(Theme.inspector)
        } else {
            requestBody()
        }
    }

    private var requestHeader: some View {
        HStack(spacing: 10) {
            Text(flow.method ?? "-")
                .font(Theme.mono.weight(.bold))
                .foregroundStyle(Theme.method(flow.method ?? ""))
            if let url = flow.url {
                let displayURL = FormattedPayload.visibleText(url)
                let value = Text(URLStyle.attributed(url: displayURL, hueKey: flow.domainScope?.key))
                    .font(Theme.mono)
                    .textSelection(.enabled)
                ViewThatFits(in: .horizontal) {
                    value.fixedSize()
                    ScrollView { value.frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(height: 32)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Request URL")
                .accessibilityValue(Text(verbatim: displayURL))
                .contextMenu {
                    if let original = flow.copyableURL {
                        Button("Copy URL") { copyURL(original) }
                    }
                }
            } else {
                Spacer(minLength: 0)
            }
            if flow.urlTruncated { Text("URL incomplete").foregroundStyle(Theme.failure) }
            if let target, flow.replayOf == nil, !flow.isLocallySent {
                let app = flow.origin ?? target
                HStack(spacing: 6) {
                    AppIdentityIcon(source: TrafficScope.app(app).appIcon, name: app.name, size: 15)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(target.name) · PID \(String(target.pid))")
                        if let origin = flow.origin, origin.pid != target.pid {
                            Text("\(origin.processName ?? origin.name) · PID \(origin.pid)")
                        } else if let process = flow.origin?.processName, process != app.name {
                            Text(process)
                        }
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Theme.secondary)
            }
            if flow.source == "proxyListener" {
                Text("Proxy client")
                    .foregroundStyle(Theme.secondary)
            }
            if flow.importedFromHAR, let started = flow.started {
                let date = Date(timeIntervalSince1970: started)
                Text(date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                    .fixedSize()
                    .foregroundStyle(Theme.secondary)
                    .help(date.formatted(.dateTime.year().month().day().hour().minute().second().timeZone()))
                    .accessibilityLabel("Started \(date.formatted(date: .abbreviated, time: .standard))")
            }
            StatusBadge(text: flow.detailStatus, code: flow.status, error: flow.isErrored, pending: flow.isPending,
                        mocked: flow.hasPreparedMock)
            timingButton
        }
        .font(Theme.meta)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background(Theme.chrome)
    }

    private var timingButton: some View {
        Button { showingTiming.toggle() } label: {
            HStack(spacing: 4) {
                Text(flow.duration)
                    .monospacedDigit()
                    .foregroundStyle(Theme.duration(milliseconds: flow.milliseconds))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!showingContent)
        .help("Show request timing")
        .accessibilityLabel("Request timing")
        .accessibilityValue(flow.milliseconds == nil ? "Elapsed unavailable" : flow.duration)
        .accessibilityIdentifier("request-timing")
        .popover(isPresented: $showingTiming, arrowEdge: .bottom) {
            RequestTimingView(flow: flow)
        }
        .onChange(of: flow.id) { showingTiming = false }
        .onChange(of: presentationID) { showingTiming = false }
        .onChange(of: showingContent) { if !showingContent { showingTiming = false } }
        #if DEBUG
        .onAppear {
            if PreviewFlags.launch.contains("--preview"), PreviewFlags.launch.contains("--timing-details") {
                showingTiming = true
            }
        }
        #endif
    }

    private func requestBody(showHeader: Bool = true, showNote: Bool = true) -> some View {
        VStack(spacing: 0) {
            if showHeader { requestHeader }
            if !readOnly {
            HStack(spacing: 10) {
                let input = Result { try ReplayInput(flow, hasSpool: bodies != nil) }
                let editProblem = requestProblem(input, .edit)
                let curlProblem = requestProblem(input, .curl)
                if let edit {
                    Button(action: edit) { Label("Edit & Resend…", systemImage: "arrow.uturn.forward") }
                        .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.blue)))
                        .disabled(editProblem != nil || !editEnabled || loadingRequest)
                        .help(editProblem ?? "Open a copy of this request")
                        .accessibilityIdentifier("edit-resend")
                }
                if let mock, anyAppMock != nil || executableMock != nil {
                    Menu {
                        if let anyAppMock {
                            Button("This App…", action: mock)
                            Button("Any App…", action: anyAppMock)
                        } else {
                            Button("Any App…", action: mock)
                        }
                        if let executableMock {
                            Button("This Executable…", action: executableMock)
                        }
                    } label: {
                        Label("Mock This Response…", systemImage: "theatermasks")
                    } primaryAction: {
                        mock()
                    }
                    .fixedSize()
                    .disabled(mockProblem != nil)
                    .help(mockProblem ?? "Choose which apps the mock applies to")
                } else if let mock {
                    Button(action: mock) { Label("Mock This Response…", systemImage: "theatermasks") }
                        .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple)))
                        .disabled(mockProblem != nil)
                        .help(mockProblem ?? "Edit an inline response for this capture")
                }
                if let showBreakpoint {
                    Button(action: showBreakpoint) { Label("Open Pause", systemImage: "pause.circle.fill") }
                        .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple)))
                }
                let hasBreakpointActions = showBreakpoint == nil && (seedBreakpoint != nil ||
                    seedAnyAppRequestBreakpoint != nil || seedAnyAppResponseBreakpoint != nil)
                if hasBreakpointActions || createRewrite != nil || createSimulation != nil {
                    Menu {
                        if hasBreakpointActions {
                            if let seedBreakpoint {
                                Button("Break on Request…") { seedBreakpoint(.request) }
                                Button("Break on Response…") { seedBreakpoint(.response) }
                            }
                            if let seedAnyAppRequestBreakpoint {
                                Button("Break on Request for Any App…", action: seedAnyAppRequestBreakpoint)
                            }
                            if let seedAnyAppResponseBreakpoint {
                                Button("Break on Response for Any App…", action: seedAnyAppResponseBreakpoint)
                            }
                            if let seedExecutableRequestBreakpoint {
                                Button("Break on Request for This Executable…", action: seedExecutableRequestBreakpoint)
                            }
                            if let seedExecutableResponseBreakpoint {
                                Button("Break on Response for This Executable…", action: seedExecutableResponseBreakpoint)
                            }
                        }
                        if let createRewrite {
                            Button("Create Rewrite Rule…", action: createRewrite)
                        }
                        if let createSimulation {
                            Button("Simulate Network…", action: createSimulation)
                        }
                    } label: {
                        if createRewrite == nil && createSimulation == nil { Label("Breakpoints", systemImage: "pause.circle") }
                        else { Label("Rules", systemImage: "list.bullet.rectangle") }
                    }
                    .fixedSize()
                    .accessibilityIdentifier(hasBreakpointActions ? "breakpoint-menu" : "inspector-rules-menu")
                }
                if let copyRequest {
                Button(action: copyRequest) { Label("Copy as cURL", systemImage: "terminal") }
                .buttonStyle(FlatButtonStyle())
                .disabled(curlProblem != nil || loadingRequest)
                .accessibilityIdentifier("copy-as-curl")
                .help(curlProblem ?? "Copy a command including captured authorization headers and cookies. Copying sends no traffic.")
                }
                if showNote { noteLine?.button }
                if loadingRequest {
                    ProgressView().controlSize(.small).accessibilityLabel("Verifying request body")
                } else if let reason = curlProblem {
                    Text(reason).foregroundStyle(Theme.tertiary)
                        .textSelection(.enabled)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Label("cURL includes authorization and cookies", systemImage: "exclamationmark.shield")
                            .labelStyle(FlatLabelStyle())
                            .fixedSize()
                        Image(systemName: "exclamationmark.shield")
                            .help("cURL includes authorization and cookies")
                            .accessibilityLabel("cURL includes authorization and cookies")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.tertiary)
                }
                Spacer(minLength: 0)
                if flow.replayOf != nil, comparison == nil {
                    replayActions
                } else if flow.replayOf == nil, flow.isLocallySent {
                    tag("Sent from Mitten", ink: Theme.liveInk, fill: Theme.live)
                }
            }
            .font(Theme.control)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .background(Theme.chrome)
            }
            if comparison != nil {
                replayActions
                    .font(Theme.control)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .background(Theme.chrome)
            }
            if showNote, let noteLine, noteLine.note != nil {
                noteLine.summary
                    .font(Theme.control)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                    .background(Theme.chrome)
            }
            if let streamed = Self.streamedNote(for: flow) {
                Label(streamed, systemImage: "arrow.up.forward.circle")
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .background(Theme.chrome)
                    .accessibilityIdentifier("request-streamed")
            }
            if flow.ruleDecisions != nil || flow.rewriteEvidence != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let request = flow.ruleDecisions?.request { ruleDetail(request) }
                    if let response = flow.ruleDecisions?.response { ruleDetail(response) }
                    if let simulation = flow.simulationEvidence {
                        Text("Recorded settings · \(simulation.settingsTitle)")
                            .font(Theme.meta)
                            .foregroundStyle(Theme.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("recorded-network-simulation")
                        if let attempt = simulation.attemptTitle(flow.simulationAttempt) {
                            Text(attempt)
                                .font(Theme.meta.weight(.medium))
                                .foregroundStyle(Theme.ink)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("recorded-simulation-attempt")
                                .help(NetworkSimulation.attemptResetNote)
                                .accessibilityHint(NetworkSimulation.attemptResetNote)
                        }
                    }
                    if let evidence = flow.rewriteEvidence { RewriteEvidenceView(evidence: evidence) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .background(Theme.chrome)
                .accessibilityIdentifier("rule-decisions")
            }
            if !readOnly, GraphQLHTTP.recognizes(flow) {
                GraphQLHTTPInspector(job: .init(flow: flow, spool: bodies, availability: completeBodies),
                                     showingContent: showingContent, isCurrent: graphQLIsCurrent)
            }
            Theme.divider.frame(height: 1).accessibilityHidden(true)

            GeometryReader { geometry in
                let paneWidth = (geometry.size.width - 1) / 2
                HStack(spacing: 0) {
                    MessagePane(title: "Request", flowID: flow.id, side: .request, message: flow.request, pending: flow.isPending,
                                showingContent: showingContent, presentationID: presentationID,
                                bodyIsCurrent: { bodyIsCurrent(.request, flow.request) },
                                diskBodyIsCurrent: diskBodyIsCurrent,
                                observeReadInvalidation: observeReadInvalidation, removeReadObserver: removeReadObserver,
                                compactHeader: geometry.size.width < 735,
                                preferredTab: requestTab ?? $savedRequestTab,
                                showParcelClue: showParcelClue,
                                multipartType: flow.importedFromHAR ? nil : MultipartForm.RequestType(flow.request),
                                multipartCanWait: live && flow.error == nil && !flow.interrupted
                                    && (completeBodies == .kept || (flow.isLocallySent && flow.isPending)),
                                multipartIsCurrent: multipartIsCurrent,
                                arriving: live && flow.request.body == nil && flow.request.stored == nil && flow.error == nil && !flow.interrupted,
                                completeBodies: completeBodies, bodies: bodies,
                                save: saveBody.map { save in { save(.request) } }, saving: savingBody,
                                searchMatch: requestSearchMatch, bodySearchTerms: bodySearchTerms,
                                traceValue: activeTrace, traceDestination: destination)
                        .frame(width: paneWidth)
                    Rectangle().fill(Theme.divider).frame(width: 1)
                    MessagePane(title: flow.ruleDecisions == nil && flow.mocked == true ? "Response · Mocked" : "Response",
                                flowID: flow.id, side: .response,
                                message: flow.response, pending: flow.isPending,
                                showingContent: showingContent, presentationID: presentationID,
                                fieldSearchIsCurrent: fieldSearchIsCurrent,
                                bodyIsCurrent: { bodyIsCurrent(.response, flow.response) },
                                diskBodyIsCurrent: diskBodyIsCurrent,
                                observeReadInvalidation: observeReadInvalidation, removeReadObserver: removeReadObserver,
                                compactHeader: geometry.size.width < 735,
                                preferredTab: responseTab ?? $savedResponseTab,
                                arriving: live && flow.isPending && flow.response.stored == nil,
                                completeBodies: completeBodies, bodies: bodies,
                                save: saveBody.map { save in { save(.response) } }, saving: savingBody,
                                error: flow.error ?? (flow.missingHARResponse ? "No response was recorded in the HAR."
                                    : flow.interrupted ? "Capture stopped before the response arrived." : nil),
                                searchMatch: responseSearchMatch, bodySearchTerms: bodySearchTerms,
                                traceValue: activeTrace, traceDestination: destination,
                                streamInspection: !readOnly && flow.webSocket == nil,
                                streamHistory: readOnly ? nil : streamHistory,
                                streamSelectionRevision: streamSelectionRevision,
                                streamReadIsCurrent: streamReadIsCurrent)
                        .frame(width: paneWidth)
                }
            }
        }
        .foregroundStyle(Theme.ink)
        .background(Theme.inspector)
        .onChange(of: guideComparisonRequest) { if comparison != nil { showingComparison = true } }
        .sheet(isPresented: $showingComparison, onDismiss: { didCompare?() }) {
            if !showingContent {
                ProgressView("Checking request…").padding(20)
            } else if let comparison {
                ResponseComparisonView(comparison: comparison, parentSize: comparisonParentSize?())
            }
        }
        #if DEBUG
        .onAppear {
            if comparison != nil, PreviewFlags.launch.contains("--compare-response") ||
                (PreviewFlags.launch.contains("--preview") && PreviewFlags.launch.contains("--compare-requests")) {
                showingComparison = true
            }
        }
        #endif
    }

    private func ruleDetail(_ decision: RuleDecision) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(decision.action == .simulation ? decision.outcomeTitle : "\(decision.phaseTitle) · \(decision.outcomeTitle)",
                  systemImage: decision.symbol)
                .font(Theme.control.weight(.medium))
                .foregroundStyle(decision.action == .simulation ? Theme.orange : Theme.ink)
            Text("\(decision.scopeTitle) · \(decision.matchTitle) · Rule \(decision.id.uuidString)")
                .font(Theme.meta)
                .foregroundStyle(Theme.secondary)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private var replayActions: some View {
        HStack(spacing: 10) {
            tag("Replay", ink: Theme.blue, fill: Theme.blue)
            if let original {
                Button(action: original) { Label("Show Original", systemImage: "arrow.turn.up.left") }
                    .buttonStyle(FlatButtonStyle(kind: .quiet))
                    .modifier(ButtonKeyboardFocus(action: original))
            }
            if comparison != nil {
                Button { showingComparison = true } label: {
                    Label("Compare with Original", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.blue)))
                .modifier(ButtonKeyboardFocus { showingComparison = true })
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .help("Compare with Original · ⇧⌘D")
                .accessibilityIdentifier("compare-with-original")
            }
        }
    }

    /// Why breakpoints and mocks left this request alone: the engine forwarded its body while it arrived.
    static func streamedNote(for flow: TrafficFlow) -> String? {
        flow.requestStreamed == true ? "Streamed: forwarded while arriving, bypassing request breakpoints and mocks." : nil
    }

    private func requestProblem(_ input: Result<ReplayInput, Error>, _ action: RequestAction) -> String? {
        do { try input.get().validate(action); return nil }
        catch { return error.localizedDescription }
    }

    /// Amber is too light for text, so a tag names its text colour and its fill separately.
    private func tag(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(fill.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

@discardableResult
func copyURL(_ url: String) -> Bool {
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(url, forType: .string)
}

/// The selected HTTP exchange's recorded phases, positioned on a single elapsed-time axis.
private struct RequestTimingView: View {
    let flow: TrafficFlow
    private let labelWidth: CGFloat = 116
    private let valueWidth: CGFloat = 94

    var body: some View {
        let timing = RequestTimingWaterfall(flow)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Request timing").font(.system(size: 15, weight: .semibold))
                Spacer()
                if let elapsed = timing.elapsed {
                    Text(Self.duration(elapsed))
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .accessibilityLabel("Elapsed \(Self.duration(elapsed))")
                } else {
                    Text(flow.isPending ? "Pending" : "Elapsed unavailable")
                        .font(Theme.control).foregroundStyle(Theme.secondary)
                }
            }
            Text(connectionLabel(timing.connection))
                .font(Theme.control)
                .foregroundStyle(Theme.secondary)

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("Phase").frame(width: labelWidth, alignment: .leading)
                    HStack {
                        Text("0 ms")
                        Spacer(minLength: 2)
                        if let elapsed = timing.elapsed { Text(Self.duration(elapsed)) }
                    }
                    Text("Duration").frame(width: valueWidth, alignment: .trailing)
                }
                .font(Theme.meta)
                .foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)

                ForEach(timing.lanes) { lane in
                    let text = measurementLabel(lane.measurement)
                    timingRow(title: lane.phase.title, spans: lane.measurement.span.map { [$0] } ?? [],
                              elapsed: timing.elapsed, value: text, color: lane.phase.color)
                        .help(lane.phase.detail)
                        .accessibilityLabel("\(lane.phase.title), \(accessibleMeasurement(lane.measurement))")
                        .accessibilityHint(lane.phase.detail)
                }
                Theme.divider.frame(height: 1).accessibilityHidden(true)
                timingRow(title: "Unattributed", spans: timing.gaps ?? [], elapsed: timing.elapsed,
                          value: timing.unattributed.map(Self.duration) ?? "Unknown", color: Theme.secondary)
                    .accessibilityLabel("Unattributed elapsed time, \(timing.unattributed.map(Self.duration) ?? "Unknown")")
                    .help("Elapsed time with no recorded phase")
            }
            Text("Times are observed at the proxy. Wait runs from request read completion to response headers, including any upstream transmission, setup or proxy delays. Lanes can overlap. Unattributed time is outside all measured lanes.")
                .font(Theme.control)
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 452)
        .foregroundStyle(Theme.ink)
        .background(Theme.inspector)
    }

    private func timingRow(title: String, spans: [ClosedRange<Double>], elapsed: Double?,
                           value: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(Theme.control)
                .frame(width: labelWidth, alignment: .leading)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.controlFill)
                    if let elapsed, elapsed > 0 {
                        ForEach([0.25, 0.5, 0.75], id: \.self) { fraction in
                            Rectangle().fill(Theme.divider)
                                .frame(width: 1)
                                .offset(x: width * CGFloat(fraction))
                        }
                        ForEach(spans, id: \.self) { span in
                            let left = width * CGFloat(span.lowerBound / elapsed)
                            let length = max(1, width * CGFloat((span.upperBound - span.lowerBound) / elapsed))
                            RoundedRectangle(cornerRadius: 2).fill(color)
                                .frame(width: min(width, length))
                                .offset(x: max(0, min(left, width - length)))
                        }
                    }
                }
            }
            .frame(height: 10)
            .accessibilityHidden(true)
            Text(value)
                .font(Theme.meta)
                .foregroundStyle(spans.isEmpty ? Theme.secondary : Theme.ink)
                .frame(width: valueWidth, alignment: .trailing)
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .ignore)
    }

    private func connectionLabel(_ connection: RequestTiming.Connection?) -> String {
        switch connection {
        case .new: "New upstream connection"
        case .reused: "Reused upstream connection"
        case nil: "Upstream connection unknown"
        }
    }

    private func measurementLabel(_ measurement: RequestTimingWaterfall.Measurement) -> String {
        switch measurement {
        case .unknown: "Unknown"
        case .reused: "Reused"
        case .notUsed: "Not used"
        case .beforeStart: "Before start"
        case .overlapping: "Overlapping"
        case .measured(let span, let beforeStart):
            Self.duration(span.upperBound - span.lowerBound) + (beforeStart ? " in view" : "")
        }
    }

    private func accessibleMeasurement(_ measurement: RequestTimingWaterfall.Measurement) -> String {
        let label = measurementLabel(measurement)
        guard let span = measurement.span else { return label }
        return "\(label), from \(Self.duration(span.lowerBound)) to \(Self.duration(span.upperBound)) after start"
    }

    private static func duration(_ seconds: Double) -> String {
        let milliseconds = seconds * 1000
        if milliseconds > 0 && milliseconds < 1 { return "<1 ms" }
        return "\(milliseconds.formatted(.number.precision(.fractionLength(0)))) ms"
    }
}

private extension RequestTimingWaterfall.Phase {
    var title: String {
        switch self {
        case .tcpConnect: "TCP connect"
        case .tlsHandshake: "TLS handshake"
        case .requestRead: "Request read"
        case .wait: "Wait for response"
        case .responseTransfer: "Response transfer"
        }
    }

    var color: Color {
        switch self {
        case .tcpConnect: Theme.purple
        case .tlsHandshake: Theme.blue
        case .requestRead: Theme.teal
        case .wait: Theme.orange
        case .responseTransfer: Theme.green
        }
    }

    var detail: String {
        switch self {
        case .tcpConnect: "Upstream connection start to TCP establishment"
        case .tlsHandshake: "TCP establishment to upstream TLS establishment"
        case .requestRead: "Request start to completion of the request read at the proxy"
        case .wait: "Request read completion to response headers, which may include connection setup, upstream transmission and proxy delays"
        case .responseTransfer: "Response headers to completion of the response read at the proxy"
        }
    }
}
