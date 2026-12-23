import SwiftUI

struct CLIAccessSheet: View {
    /// Layout evidence belongs to the rendered elements, rather than an observer of their input model.
    enum LayoutElement: Hashable {
        case offerCard, offerSummary(String), openOffer, dismissOffer, revokeAccess, done
        case explanationConsent, explanationDisclosure, sharedExplanation, errorDisclosure
        case savedHost, savedDisclosure, savedSharing
        case setupPurpose, setupOrigin, setupScope, setupConsent, setupDisclosure, setupSharing
        case setupCheckConsent, setupCheckDisclosure, setupCheckSharing
        case share(enabled: Bool)
    }

    struct LayoutAnchors: PreferenceKey {
        static var defaultValue: [LayoutElement: Anchor<CGRect>] { [:] }

        static func reduce(value: inout [LayoutElement: Anchor<CGRect>],
                           nextValue: () -> [LayoutElement: Anchor<CGRect>]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }

    enum Request {
        case manage
        case readOnly(window: UUID, presentation: String?, run: String?)
        case control(CaptureSession.CLIControlContext)
        case savedNative(CaptureSession.SavedCLIContext)
        #if DEBUG
        case clientSetupPreview
        #endif

        var isClientSetupPreview: Bool {
            #if DEBUG
            if case .clientSetupPreview = self { return true }
            #endif
            return false
        }

        @MainActor static func offered(in capture: CaptureSession, allowsControl: Bool) -> Self? {
            if capture.cliAccess != nil { return .manage }
            if let context = capture.savedCLIContext { return .savedNative(context) }
            if allowsControl, capture.canOfferCLICapture {
                return capture.cliControlContext.map(Self.control)
            }
            guard capture.canShareWithCLI else { return nil }
            return .readOnly(window: capture.windowGeneration, presentation: capture.store.presentationID,
                             run: capture.run?.id)
        }

        @MainActor func canIssue(in capture: CaptureSession, allowsControl: Bool) -> Bool {
            guard capture.cliAccess == nil else { return false }
            switch self {
            case .manage: return false
            case .readOnly(let window, let presentation, let run):
                return capture.canShareWithCLI && capture.windowGeneration == window &&
                    capture.store.presentationID == presentation && capture.run?.id == run
            case .control(let context):
                return allowsControl && capture.canOfferCLICapture && capture.cliControlContext == context
            case .savedNative(let context): return capture.matchesSavedCLIContext(context)
            #if DEBUG
            case .clientSetupPreview: return false
            #endif
            }
        }

        @MainActor func offersRuleExplanation(in capture: CaptureSession, markedRuns: Bool) -> Bool {
            guard case .readOnly = self, !markedRuns, canIssue(in: capture, allowsControl: false) else { return false }
            return CLIInspector.canExplain(in: capture)
        }

        /// The Share button is the sole issuance point. Recheck the presented context and the
        /// independent opt-in here as well as when displaying/enabling the form.
        @MainActor func shareReadOnly(in capture: CaptureSession, host: String, allowsError: Bool,
                                     markedRuns: Bool, consent: ReadOnlyConsent) throws {
            guard case .readOnly = self, canIssue(in: capture, allowsControl: false),
                  !consent.allowsRuleExplanation || offersRuleExplanation(in: capture, markedRuns: markedRuns)
            else { throw CaptureFileError.changed }
            if markedRuns { try CLIInspector.startMarkedRuns(capture: capture) }
            else {
                try CLIInspector.start(capture: capture, host: host, allowsError: allowsError,
                                       allowsRuleExplanation: consent.allowsRuleExplanation)
            }
        }

        @MainActor func shareSaved(in capture: CaptureSession, host: String) throws {
            guard case .savedNative(let context) = self, canIssue(in: capture, allowsControl: false) else {
                throw CaptureFileError.changed
            }
            try CLIInspector.startSaved(capture: capture, context: context, host: host)
        }

        @MainActor func offersWebSockets(in capture: CaptureSession) -> Bool {
            switch self {
            case .readOnly, .savedNative:
                return canIssue(in: capture, allowsControl: false) && CLIInspector.canShareWebSockets(in: capture)
            default: return false
            }
        }

        @MainActor func shareWebSockets(in capture: CaptureSession, consent: WebSocketConsent) throws {
            guard offersWebSockets(in: capture), let host = consent.host else { throw CaptureFileError.changed }
            let allowsWrites: Bool
            if case .readOnly = self { allowsWrites = true } else { allowsWrites = false }
            try CLIInspector.startWebSockets(capture: capture, host: host,
                                             permissions: consent.permissions(allowsWrites: allowsWrites))
        }
    }

    enum Purpose: Hashable { case readOnly, clientSetup, webSockets }

    struct WebSocketConsent {
        var hostText = "" { didSet { if hostText != oldValue { sharesPayloads = false } } }
        var sharesPayloads = false {
            didSet {
                if !sharesPayloads {
                    allowsSend = false
                    allowsBreakpoints = false
                }
            }
        }
        var allowsSend = false
        var allowsBreakpoints = false

        var host: String? { CLIWebSocketHost.canonical(hostText) }

        func permissions(allowsWrites: Bool) -> CLIWebSocketPermissions {
            .init(payloads: sharesPayloads, send: sharesPayloads && allowsWrites && allowsSend,
                  breakpoints: sharesPayloads && allowsWrites && allowsBreakpoints)
        }
    }

    struct ReadOnlyConsent {
        var allowsRuleExplanation = false
    }

    static let explanationConsentTitle = "Also share recorded rule actions and paused queue phases"
    static let explanationDisclosure = "For shared requests, share phase, action, recorded outcome and queue presence. Missing evidence does not mean no rule acted."
    static let sharedExplanationTitle = "Sharing recorded rule actions and paused queue phases"
    static let savedDisclosure = "Shares matching retained rows across this capture, including rows hidden by filters. Includes method, recorded outcome, HTTP status and elapsed time when known. App names, URLs, bodies, notes, rule details and replay links stay hidden."
    private static let webSocketGrantReader = "Any process running as you that can read the grant file can use it. An agent may send results to its model."

    struct ControlConsent {
        var allowsControl = false
        var replacesStoppedCapture = false

        func permitsControl(requiresReplacement: Bool) -> Bool {
            allowsControl && (!requiresReplacement || replacesStoppedCapture)
        }
    }

    struct OfferPresentation {
        private(set) var card: CLIOffers.Target?
        private(set) var opened = false

        mutating func receive(_ pending: CLIOffers.Target?) {
            if card == nil { card = pending }
        }

        @MainActor mutating func open(in access: CLIInspector, allowed: Bool) {
            guard allowed, let card, access.offeredFlow(card) != nil else { return }
            access.offers.dismiss(card)
            opened = true
        }
    }

    /// Pre-open metadata has the CLI's bounded verb and no response reason or other captured text.
    static func offerSummary(_ flow: TrafficFlow) -> String {
        "\(CLIRow(flow, alias: "", includesApp: false).method) · \(flow.statusText)"
    }

    let capture: CaptureSession
    let canApproveControl: () -> Bool
    let canOpenOffer: () -> Bool
    #if DEBUG
    /// Instance-local observation of the rendered toggle binding for offscreen fixture checks.
    var observeErrorConsentForTesting: ((Binding<Bool>) -> Void)? = nil
    var observeSavedHostForTesting: ((Binding<String>) -> Void)? = nil
    struct ClientSetupControls {
        let purpose: Binding<Purpose>
        let origin: Binding<String>
        let runtime: Binding<ClientSetup.Runtime?>
        let clientChecks: Binding<Bool>
        let approval: Binding<Bool>
        let submit: () -> Void
    }
    var observeClientSetupForTesting: ((ClientSetupControls) -> Void)? = nil
    #endif
    @Environment(\.dismiss) private var dismiss
    @State private var request: Request
    @State private var host: String
    @State private var allowsError = false
    @State private var observesMarkedRuns = false
    @State private var consent = ControlConsent()
    @State private var listenerOnly = false
    @State private var portText = String(CaptureSession.defaultListenerPort)
    @State private var readOnlyConsent = ReadOnlyConsent()
    @State private var setupConsent = ClientSetupConsent()
    @State private var webSocketConsent = WebSocketConsent()
    @State private var failed = false
    @State private var copied = false
    @State private var offerPresentation = OfferPresentation()

    init(capture: CaptureSession, request: Request, canApproveControl: @escaping () -> Bool,
         canOpenOffer: @escaping () -> Bool = { true }) {
        self.capture = capture
        self.canApproveControl = canApproveControl
        self.canOpenOffer = canOpenOffer
        _request = State(initialValue: request)
        #if DEBUG
        if request.isClientSetupPreview && PreviewFlags.launch.contains("--websocket-consent-preview") {
            _setupConsent = State(initialValue: .init(purpose: .webSockets))
            _webSocketConsent = State(initialValue: .init(hostText: "api.parcel.test"))
        } else if request.isClientSetupPreview {
            _setupConsent = State(initialValue: .init(purpose: .clientSetup, originText: "https://api.parcel.test:8443", runtime: .node))
        }
        #endif
        switch request {
        case .control, .savedNative:
            _host = State(initialValue: "")
        default:
            _host = State(initialValue: capture.suggestedCLIHost ?? "")
        }
    }

    private var control: CaptureSession.CLIControlContext? {
        if case .control(let context) = request { return context }
        return nil
    }

    private var savedNative: Bool {
        if case .savedNative = request { return true }
        return capture.cliAccess?.isSavedCapture == true
    }

    private var requestStillAvailable: Bool {
        request.canIssue(in: capture, allowsControl: canApproveControl())
    }

    private var canShare: Bool {
        guard requestStillAvailable else { return false }
        if setupConsent.purpose == .webSockets { return offersWebSockets && webSocketConsent.host != nil }
        if savedNative { return CLISavedHost.canonical(host) != nil }
        if let control {
            return (!listenerOnly || approvedPort != nil) &&
                capture.canStartCLIControl(listenerPort: approvedPort) &&
                consent.permitsControl(requiresReplacement: control.requiresReplacement) &&
                CLIInspector.canonicalHost(host) != nil
        }
        if setupConsent.purpose == .clientSetup { return setupConsent.isApproved(for: clientSetupScope) }
        guard !readOnlyConsent.allowsRuleExplanation || offersRuleExplanation else { return false }
        return observesMarkedRuns ? capture.cliRunOrigin != nil : CLIInspector.canonicalHost(host) != nil
    }

    private var approvedPort: Int? {
        guard listenerOnly, let port = Int(portText), String(port) == portText,
              CaptureSession.validListenerPort(port) else { return nil }
        return port
    }

    private var offersRuleExplanation: Bool {
        request.offersRuleExplanation(in: capture, markedRuns: observesMarkedRuns)
    }

    private var offersWebSockets: Bool {
        #if DEBUG
        if request.isClientSetupPreview && PreviewFlags.launch.contains("--websocket-consent-preview") { return true }
        #endif
        return request.offersWebSockets(in: capture)
    }

    private var purpose: Binding<Purpose> {
        Binding(get: { setupConsent.purpose }, set: { choice in
            if choice != setupConsent.purpose { webSocketConsent.sharesPayloads = false }
            setupConsent.purpose = choice
        })
    }

    private var clientSetupScope: ClientSetupScope? { request.clientSetupScope(in: capture, consent: setupConsent) }

    private var clientSetupChecks: Binding<Bool> {
        Binding(get: { setupConsent.allowsClientChecks(for: clientSetupScope) },
                set: { setupConsent.allowClientChecks($0, scope: clientSetupScope) })
    }

    private var clientSetupApproval: Binding<Bool> {
        Binding(get: { setupConsent.isApproved(for: clientSetupScope) },
                set: { setupConsent.approve($0, scope: clientSetupScope) })
    }

    private var managingAccess: Bool {
        if case .manage = request { return true }
        return capture.cliAccess != nil
    }

    private var subtitle: String? {
        if capture.cliAccess?.webSocketPermissions != nil || (!managingAccess && setupConsent.purpose == .webSockets) {
            return savedNative ? "WebSockets · Opened native capture · 5 minutes" : "WebSockets · This session · 5 minutes"
        }
        if let grant = capture.cliAccess {
            if grant.clientSetupOrigin != nil { return "Client Setup · This proxy listener" }
            if grant.isSavedCapture { return "Read-only · Opened native capture · 5 minutes" }
            if let port = grant.controlledListenerPort { return "Proxy listener · 127.0.0.1:\(port) · 5 minutes" }
            return grant.controlsCapture ? "One All Apps capture · 5 minutes" : "Read-only · This session · 5 minutes"
        }
        if managingAccess { return nil }
        if savedNative { return "Read-only · Opened native capture · 5 minutes" }
        if setupConsent.purpose == .clientSetup { return "Client Setup · This proxy listener · 5 minutes" }
        return control == nil ? "Read-only · This session · 5 minutes" : "One capture · 5 minutes"
    }

    private var shareTitle: String {
        if control != nil { return "Allow for 5 Minutes" }
        if setupConsent.purpose == .clientSetup { return "Allow Setup for 5 Minutes" }
        if setupConsent.purpose == .webSockets { return "Share WebSockets for 5 Minutes" }
        return "Share for 5 Minutes"
    }

    var body: some View {
        if offerPresentation.opened, let offerCard = offerPresentation.card, let access = capture.cliAccess {
            CLIOfferInspector(capture: capture, access: access, target: offerCard, done: { dismiss() })
        } else {
            accessForm
        }
    }

    private var accessForm: some View {
        SheetScaffold(title: "CLI Access", subtitle: subtitle) {
            VStack(alignment: .leading, spacing: 12) {
                if let grant = capture.cliAccess {
                    grantDetails(grant)
                } else if case .manage = request {
                    Text("The grant is no longer available.")
                } else {
                    if let control { controlForm(control) }
                    else { sharingForm }
                    if failed { SheetNote.problem("Could not start CLI access. Check the capture and try again.") }
                    if !requestStillAvailable && !request.isClientSetupPreview {
                        SheetNote.problem("The session changed. Close this sheet and reopen CLI Access.")
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } footer: {
            if let grant = capture.cliAccess {
                Button(grant.cliRevocationTitle(phase: capture.phase), role: .destructive) {
                    grant.revoke()
                    dismiss()
                }
                .buttonStyle(FlatButtonStyle(height: 28))
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.revokeAccess: $0] }
            }
            Spacer()
            if managingAccess {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(FlatButtonStyle(height: 28))
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.done: $0] }
            } else {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(FlatButtonStyle(height: 28))
                Button(shareTitle, action: share)
                .disabled(!canShare)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.share(enabled: canShare): $0] }
            }
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(request.isClientSetupPreview)
        .onChange(of: capture.cliAccess?.offers.pending, initial: true) { _, pending in
            // Once visible, a card cannot be retargeted by another CLI command.
            offerPresentation.receive(pending)
        }
        .onChange(of: offersRuleExplanation) { _, eligible in
            if !eligible { readOnlyConsent = ReadOnlyConsent() }
        }
        .onChange(of: clientSetupScope) { _, scope in
            setupConsent.reconcile(with: scope)
        }
        .onChange(of: offersWebSockets) { _, available in
            if !available && setupConsent.purpose == .webSockets {
                webSocketConsent.sharesPayloads = false
                setupConsent.purpose = .readOnly
            }
        }
    }

    @ViewBuilder
    private func grantDetails(_ grant: CLIInspector) -> some View {
        if let origin = grant.clientSetupOrigin, let runtime = grant.clientSetupRuntime {
            Label("CLI Client Setup is active", systemImage: "terminal")
                .font(Theme.control.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: origin.url).font(Theme.mono).textSelection(.enabled)
                if let port = grant.clientSetupPort {
                    Text(verbatim: "\(runtime.title) · 127.0.0.1:\(port)")
                } else {
                    Text(runtime.title)
                }
            }
            .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.setupSharing: $0] }
            Text(Self.clientSetupDisclosure)
            SheetNote(Self.clientSetupLimits)
            if grant.allowsClientChecks {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CLI client checks are enabled")
                    SheetNote(Self.clientChecksDisclosure)
                }
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.setupCheckSharing: $0] }
            } else {
                Text("Listener settings only")
            }
            grantFile(for: grant)
            SheetNote(Self.clientSetupGrantReader, systemImage: "lock")
            SheetNote("Access ends after 5 minutes or sooner if recording or inspection ends. Revoking access leaves the listener running. A client may keep information it already read.")
        } else if let permissions = grant.webSocketPermissions {
            webSocketDetails(grant, permissions: permissions)
        } else {
            sharingDetails(grant)
        }
    }

    @ViewBuilder
    private func webSocketDetails(_ grant: CLIInspector, permissions: CLIWebSocketPermissions) -> some View {
        Label("Sharing WebSockets with the CLI", systemImage: "terminal")
            .font(Theme.control.weight(.semibold))
            .accessibilityIdentifier("cli-websocket-grant")
        FieldLabel("Exact WebSocket host", hint: "All apps and ports for this host")
        Text(verbatim: grant.host).font(Theme.mono).textSelection(.enabled)
        Text(permissions.payloads ? "Metadata, message payloads and close reasons" : "Metadata only")
        if permissions.send { Text("Sending and replaying messages enabled") }
        if permissions.breakpoints { Text("Message breakpoints and edits enabled") }
        grantFile(for: grant)
        SheetNote(Self.webSocketGrantReader, systemImage: "lock")
        SheetNote(grant.isSavedCapture
                  ? "Closing this sheet keeps access active. Access lasts up to 5 minutes and ends if you close the capture."
                  : "Closing this sheet keeps access active. Access lasts up to 5 minutes and ends if you stop the capture.")
    }

    @ViewBuilder
    private func sharingDetails(_ grant: CLIInspector) -> some View {
        Label(grant.controlsCapture ? "CLI capture control" : "Sharing with the CLI", systemImage: "terminal")
            .font(Theme.control.weight(.semibold))
        Text(verbatim: grant.runOrigin ?? grant.host).font(Theme.mono).textSelection(.enabled)
        if grant.isSavedCapture {
            Text("Saved native capture · Metadata only")
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.savedSharing: $0] }
        } else if grant.runOrigin != nil {
            Text("Metadata for marked project runs")
        } else {
            Text(grant.allowsError ? "Metadata and the JSON error field" : "Metadata only")
        }
        if grant.allowsRuleExplanation {
            Text(Self.sharedExplanationTitle)
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.sharedExplanation: $0] }
        }
        grantFile(for: grant)
        SheetNote(grant.controlsCapture
                  ? "Closing this sheet keeps access active. Revoking access also stops any capture started with this grant."
                  : "Closing this sheet keeps access active. Use the terminal button in the toolbar to stop sharing.")
        if !grant.isSavedCapture, let offerCard = offerPresentation.card {
            VStack(alignment: .leading, spacing: 8) {
                Text("Offered request").font(Theme.control.weight(.semibold))
                if let flow = grant.offeredFlow(offerCard) {
                    let summary = Self.offerSummary(flow)
                    Text(verbatim: summary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityLabel(Text(verbatim: summary))
                        .accessibilityIdentifier("cli-offer-summary")
                        .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.offerSummary(summary): $0] }
                } else {
                    Text("This request is no longer available.")
                }
                HStack(spacing: 8) {
                    Button("Open Request") {
                        offerPresentation.open(in: grant, allowed: canOpenOffer())
                    }
                    .disabled(!canOpenOffer() || grant.offeredFlow(offerCard) == nil)
                    .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue)))
                    .accessibilityIdentifier("cli-offer-open")
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.openOffer: $0] }
                    Button("Dismiss Offer") {
                        grant.offers.dismiss(offerCard)
                        dismiss()
                    }
                    .buttonStyle(FlatButtonStyle())
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.dismissOffer: $0] }
                }
            }
            .transformAnchorPreference(key: LayoutAnchors.self, value: .bounds) { elements, bounds in
                elements[.offerCard] = bounds
            }
        }
    }

    @ViewBuilder
    private func grantFile(for grant: CLIInspector) -> some View {
        FieldLabel("Grant file", hint: "Set MITTEN_GRANT to this path.")
        Text(verbatim: grant.grantPath).font(Theme.mono).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        Button(copied ? "Copied" : "Copy Export Command") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            copied = pasteboard.setString("export MITTEN_GRANT='\(grant.grantPath)'", forType: .string)
        }
        .buttonStyle(FlatButtonStyle())
    }

    private var savedForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldLabel("Exact HTTPS host", hint: "All ports for this exact host")
            TextField("api.example.test", text: $host).lineField()
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.savedHost: $0] }
                #if DEBUG
                .onAppear { observeSavedHostForTesting?($host) }
                #endif
            Text(Self.savedDisclosure)
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.savedDisclosure: $0] }
            Text("These are recorded file assertions, not current traffic or HTTPS approval.")
            SheetNote("Any process running as you that can read the grant file can use it. An agent may send results to its model.",
                      systemImage: "lock")
        }
    }

    @ViewBuilder
    private func controlForm(_ context: CaptureSession.CLIControlContext) -> some View {
        FlatSegments("Capture", selection: $listenerOnly,
                     [FlatChoice("All Apps", false), FlatChoice("Proxy Listener", true)])
        .onChange(of: listenerOnly) { consent = ControlConsent() }
        if listenerOnly {
            HStack {
                Text("127.0.0.1")
                TextField("Port (1024–65535)", text: $portText).lineField()
                    .onChange(of: portText) { consent = ControlConsent() }
            }
            Text("Only configured clients use this listener. Existing host approvals and eligible Any App rules apply. Get credentials in Capture → Proxy Listener.")
        } else if !capture.canRequestCapture {
            Text("All Apps needs a restart. You can use Proxy Listener now.")
        } else {
            Text("All Apps uses your existing routing, HTTPS approvals and rules.")
        }
        Toggle(listenerOnly ? "Allow control of one proxy listener" : "Allow control of one All Apps capture",
               isOn: $consent.allowsControl)
        Text("The CLI can start, pause, resume and stop this capture.")
        Text("Pause stops adding requests while routing continues and existing requests can finish. Stop ends routing and CLI sharing.")
        if context.requiresReplacement {
            Toggle("Replace the stopped capture when the CLI starts", isOn: $consent.replacesStoppedCapture)
        }
        FieldLabel("Exact HTTPS host", hint: "Limits what the CLI can read, across all clients and ports")
        TextField("api.example.test", text: $host).lineField()
        errorFieldOption
        offerDisclosure
        SheetNote("Any process running as you that can read the grant file can control this capture. An agent may send results to its model.",
                  systemImage: "lock")
    }

    @ViewBuilder
    private var sharingForm: some View {
        let offersSetup = request.offersClientSetup(in: capture)
        let preview = request.isClientSetupPreview
        if offersSetup || offersWebSockets || setupConsent.purpose == .clientSetup {
            FlatSegments("Permission", selection: purpose,
                         [FlatChoice(savedNative ? "Saved Metadata" : "Read-only Sharing", .readOnly)]
                             + (offersWebSockets ? [FlatChoice("WebSockets", .webSockets)] : [])
                             + (offersSetup || setupConsent.purpose == .clientSetup ? [FlatChoice("Client Setup", .clientSetup)] : []))
            .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.setupPurpose: $0] }
            #if DEBUG
            .onAppear {
                observeClientSetupForTesting?(.init(purpose: purpose, origin: $setupConsent.originText,
                                                    runtime: $setupConsent.runtime, clientChecks: clientSetupChecks,
                                                    approval: clientSetupApproval, submit: share))
            }
            #endif
        }
        switch setupConsent.purpose {
        case .clientSetup:
            let scope = clientSetupScope
            CLIClientSetupConsentForm(consent: $setupConsent, clientChecks: clientSetupChecks, approval: clientSetupApproval,
                                      scope: scope, issue: preview || scope != nil ? nil : clientSetupIssue(offersSetup: offersSetup),
                                      preview: preview)
        case .webSockets: webSocketForm
        case .readOnly:
            if savedNative { savedForm } else { readOnlyForm }
        }
    }

    private var webSocketForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldLabel("Exact WebSocket host", hint: "All apps and ports for this host")
            TextField("api.example.test", text: $webSocketConsent.hostText)
                .lineField()
                .accessibilityIdentifier("cli-websocket-host")
            if !webSocketConsent.hostText.isEmpty && webSocketConsent.host == nil {
                SheetNote.problem("Enter only the host name or IP address. Put IPv6 addresses in brackets.")
            }
            Text(savedNative
                 ? "Share retained plain WS and inspected WSS connections, including rows hidden by filters."
                 : "Share retained and future plain WS and inspected WSS connections, including rows hidden by filters.")
            SheetNote("Metadata includes connection state, message direction, time and size.")
            Toggle("Share message payloads and close reasons", isOn: $webSocketConsent.sharesPayloads)
                .toggleStyle(.checkbox)
                .disabled(webSocketConsent.host == nil)
                .accessibilityIdentifier("cli-websocket-payloads")
            SheetNote(savedNative ? "Shares retained text and binary previews, which can contain secrets."
                      : "Shares retained text and binary previews, including any held messages. Payloads can contain secrets.")
            if !savedNative {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Allow sending and replaying messages", isOn: $webSocketConsent.allowsSend)
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("cli-websocket-send")
                    Toggle("Allow message breakpoints and edits", isOn: $webSocketConsent.allowsBreakpoints)
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("cli-websocket-breakpoints")
                }
                .disabled(!webSocketConsent.sharesPayloads)
                SheetNote("Sending delivers messages to the client or server. Breakpoints let the CLI pause, edit, drop or resume messages. Both require payload sharing.")
            }
            SheetNote(Self.webSocketGrantReader, systemImage: "lock")
        }
    }

    private func clientSetupIssue(offersSetup: Bool) -> String? {
        guard offersSetup else { return "Start recording with your standalone Proxy Listener to allow setup." }
        guard let origin = setupConsent.origin else {
            return setupConsent.originText.isEmpty ? nil : "Enter an HTTPS origin with a DNS name and optional port."
        }
        guard setupConsent.runtime != nil else { return nil }
        if capture.currentPolicy?.paused == true { return "Resume recording before allowing setup." }
        if !capture.developmentCATrusted || capture.run?.certificate == nil {
            return "Trust Mitten’s HTTPS certificate before allowing setup."
        }
        if !capture.isHTTPSInspectionActive(.domain(origin.host)) {
            return "Approve HTTPS inspection for this exact host before allowing setup."
        }
        return "Wait for the listener’s inspection settings to settle before allowing setup."
    }

    @ViewBuilder
    private var readOnlyForm: some View {
        if capture.cliRunOrigin != nil {
            Toggle("Observe marked project runs", isOn: $observesMarkedRuns)
        }
        if observesMarkedRuns, let origin = capture.cliRunOrigin {
            FieldLabel("Project HTTPS origin")
            Text(verbatim: origin.url).font(Theme.mono).textSelection(.enabled)
            Text("Share method, status and timing for requests that carry the run marker. Use Session Details to reveal the separate client configuration for routing.")
        } else {
            FieldLabel("Exact HTTPS host", hint: "All apps and ports in this session")
            TextField("api.example.test", text: $host).lineField()
                .disabled(capture.isParcelSample)
            Text(capture.isParcelSample
                 ? "Share the two offline Parcel sample requests."
                 : "Share new HTTPS requests for this host and matching TLS tunnels. A request’s host can differ from the server it reached.")
            Text("Includes app name, method, status and timing. Paths, queries, headers and notes stay hidden.")
            errorFieldOption
            if offersRuleExplanation {
                Toggle(Self.explanationConsentTitle, isOn: $readOnlyConsent.allowsRuleExplanation)
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.explanationConsent: $0] }
                Text(Self.explanationDisclosure)
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.explanationDisclosure: $0] }
            }
        }
        SheetNote(observesMarkedRuns
                  ? "Any process running as you that can read the grant file can use it. An agent may send results to its model."
                  : "Any process running as you that can read the grant file can use it. An agent may send results to its model. HTTPS inspection still requires separate approval.",
                  systemImage: "lock")
        offerDisclosure
    }

    private var offerDisclosure: some View {
        Text("The CLI can leave a shared request here for you to open. It cannot change your selection or filters. Offers expire within one minute.")
    }

    @ViewBuilder
    private var errorFieldOption: some View {
        Toggle("Also allow the top-level JSON response field “error”", isOn: $allowsError)
            #if DEBUG
            .onAppear { observeErrorConsentForTesting?($allowsError) }
            #endif
        if allowsError {
            SheetNote("Error messages can contain secrets. Only complete, small JSON responses qualify.")
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.errorDisclosure: $0] }
        }
    }

    private func share() {
        guard canShare else { return }
        do {
            switch request {
            case .manage: return
            case .control(let context):
                try CLIInspector.startControl(capture: capture, host: host, allowsError: allowsError,
                                              context: context, replaceStoppedCapture: consent.replacesStoppedCapture,
                                              listenerPort: approvedPort)
            case .readOnly:
                switch setupConsent.purpose {
                case .clientSetup:
                    try request.shareClientSetup(in: capture, consent: setupConsent)
                case .webSockets:
                    try request.shareWebSockets(in: capture, consent: webSocketConsent)
                case .readOnly:
                    try request.shareReadOnly(in: capture, host: host, allowsError: allowsError,
                                              markedRuns: observesMarkedRuns, consent: readOnlyConsent)
                }
            case .savedNative:
                if setupConsent.purpose == .webSockets {
                    try request.shareWebSockets(in: capture, consent: webSocketConsent)
                } else {
                    try request.shareSaved(in: capture, host: host)
                }
            #if DEBUG
            case .clientSetupPreview: return
            #endif
            }
            request = .manage
        } catch { failed = true }
    }
}

extension CLIInspector {
    func cliRevocationTitle(phase: CaptureSession.Phase) -> String {
        if clientSetupOrigin != nil { return "Revoke CLI Client Setup" }
        if webSocketPermissions != nil { return "Stop CLI WebSocket Sharing" }
        if !controlsCapture { return "Stop CLI Sharing" }
        return phase == .idle ? "Revoke CLI Control" : "Stop CLI Capture"
    }
}
