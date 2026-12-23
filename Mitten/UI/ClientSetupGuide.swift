import AppKit
import SwiftUI

struct ClientSetupGuide: View {
    let capture: CaptureSession
    let preview: Bool
    let canCopy: () -> Bool
    let showJavaTrust: () -> Void
    let back: () -> Void

    @State private var search = ""
    @State private var selectedRuntime: ClientSetup.Tool = .curl
    @State private var originInput: String
    @State private var copyResult: Bool?
    @State private var connectionTest = ClientConnectionTest()
    @State private var reviewedTestContext: TestContext?
    @State private var terminalReview: TestContext?

    private struct TestContext: Equatable {
        let scope: ClientConnectionTest.Scope
        let captureStopID: UUID
        let runtime: ClientSetup.Tool
        let originInput: String
        let search: String
    }

    private static let testDisclosure = "Sends one GET / via macOS curl with a random X-Mitten-Probe header. Redirects are disabled."

    init(capture: CaptureSession, preview: Bool, canCopy: @escaping () -> Bool,
         showJavaTrust: @escaping () -> Void, back: @escaping () -> Void) {
        self.capture = capture
        self.preview = preview
        self.canCopy = canCopy
        self.showJavaTrust = showJavaTrust
        self.back = back
        _originInput = State(initialValue: preview ? "https://api.parcel.test" : "")
        #if DEBUG
        if preview && PreviewFlags.launch.contains("--java-preview") {
            _selectedRuntime = State(initialValue: .java)
        }
        #endif
    }

    private var matches: [ClientSetup.Tool] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return ClientSetup.Tool.allCases.filter { query.isEmpty || $0.matches(query) }
    }

    private var runtime: ClientSetup.Tool? {
        matches.contains(selectedRuntime) ? selectedRuntime : matches.first
    }

    private var origin: ClientSetup.Origin? { ClientSetup.Origin(originInput) }

    private var setupContext: ClientSetup.Context {
        #if DEBUG
        if preview { return .preview }
        #endif
        return ClientSetup.Context(capture: capture, host: origin?.host ?? "")
    }

    private var guide: ClientSetup.Guide? {
        guard let runtime, let origin else { return nil }
        return runtime.guide(origin: origin, context: setupContext)
    }

    private var testContext: TestContext? {
        guard !preview, canCopy(), let runtime, let origin,
              let scope = ClientConnectionTest.scope(in: capture, origin: origin) else { return nil }
        return TestContext(scope: scope, captureStopID: capture.captureStopID, runtime: runtime,
                           originInput: originInput, search: search)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeader(title: "Client Setup") {
                Button(action: goBack) {
                    Label("Capture Setup", systemImage: "chevron.left")
                }
                .buttonStyle(FlatButtonStyle(kind: .quiet, height: 24))
                .accessibilityLabel("Back to Capture Setup")
            }
            inputs
            SheetRule()
            captureMode
            SheetRule()
            ScrollView {
                if capture.configuredTerminal.origin != nil || capture.configuredTerminal.issue != nil {
                    terminalStatus
                    SheetRule()
                }
                if let guide {
                    VStack(alignment: .leading, spacing: 0) {
                        if let review = terminalReview, review == testContext {
                            terminalConfirmation(review)
                        } else {
                            if runtime == .java && !connectionTest.running && !connectionTest.reviewing {
                                if let command = guide.command {
                                    commandExample(command, stopID: capture.captureStopID)
                                        .padding(14)
                                } else {
                                    SheetNote("For a Java command, use a live Proxy Listener and an HTTPS origin with a DNS name. See the routing instructions below.")
                                        .padding(14)
                                }
                                SheetRule()
                            }
                            connectionTestPanel
                            if capture.configuredTerminal.origin == nil && !connectionTest.running && !connectionTest.reviewing {
                                terminalButton
                            }
                        }
                        SheetRule()
                        steps(guide)
                            .padding(14)
                    }
                } else if runtime == nil {
                    SheetEmptyState(systemImage: "magnifyingglass", title: "No matching guides",
                                    message: "Try curl, Node.js, Java, Python or OrbStack.")
                } else {
                    SheetEmptyState(systemImage: "link", title: runtime == .java ? "Enter an HTTPS origin for Java" : "Enter an HTTPS origin",
                                    message: "Use a development host, with its port if needed. Start with https://, and enter the origin without a path, query, or fragment.")
                }
            }
            .id(runtime)
            .frame(height: 330)
            .accessibilityIdentifier("client-setup-guide")
        }
        .font(Theme.control)
        .foregroundStyle(Theme.ink)
        .frame(width: 536)
        .background(Theme.canvas)
        .onExitCommand(perform: goBack)
        .onDisappear(perform: clearConnectionTest)
        .onChange(of: testContext) { _, context in
            if let reviewedTestContext, context != reviewedTestContext { clearConnectionTest() }
            if context != terminalReview { terminalReview = nil }
        }
        .onChange(of: guide?.command) { copyResult = nil }
        .onChange(of: capture.captureStopID) { copyResult = nil }
    }

    private var inputs: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel("Client guide").accessibilityHidden(true)
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.secondary)
                        .accessibilityHidden(true)
                    TextField("Search clients", text: clearingTestBeforeEditing($search),
                              prompt: Text("Find a runtime or tool"))
                        .accessibilityIdentifier("client-setup-search")
                }
                .lineField(mono: false)
                FlatMenuPicker(label: "Client", title: runtime?.title ?? "No matches",
                               selection: Binding(get: { runtime }, set: { choice in
                    guard let choice, choice != runtime else { return }
                    clearConnectionTest()
                    selectedRuntime = choice
                }), fills: true) {
                    if matches.isEmpty { Text("No matches").tag(Optional<ClientSetup.Tool>.none) }
                    ForEach(matches) { match in Text(match.title).tag(Optional(match)) }
                }
                .accessibilityIdentifier("client-setup-tool")
            }
            .frame(width: 188, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel("HTTPS origin").accessibilityHidden(true)
                TextField("HTTPS origin", text: clearingTestBeforeEditing($originInput),
                          prompt: Text("https://api.example.test"))
                    .lineField()
                    .accessibilityIdentifier("client-setup-origin")
                if origin == nil && !originInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    SheetNote.problem("Use an HTTPS origin such as https://api.example.test:8443.")
                }
            }
        }
        .padding(14)
    }

    private var captureMode: some View {
        HStack(spacing: 8) {
            FieldLabel("Capture mode")
            Text(setupContext.title)
                .font(Theme.control.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if runtime == .java && setupContext.mode != .project {
                Button(action: showJavaTrust) {
                    Label("Java Trust Store…", systemImage: "lock.shield")
                }
                .buttonStyle(FlatButtonStyle())
                .disabled(!canCopy() || connectionTest.running || connectionTest.reviewing || terminalReview != nil)
                .accessibilityIdentifier("client-setup-java-trust")
            }
            if preview { Text("Preview").foregroundStyle(Theme.secondary) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.chrome)
        .accessibilityElement(children: .contain)
    }

    private var connectionTestPanel: some View {
        let context = testContext
        let showsCurrentTest = context != nil && context == reviewedTestContext
        return VStack(alignment: .leading, spacing: 7) {
            if showsCurrentTest, let context, connectionTest.reviewing {
                connectionTestReview(context)
            } else if showsCurrentTest && connectionTest.running {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Testing via macOS curl…")
                        .accessibilityIdentifier("client-setup-test-progress")
                    Spacer()
                    cancelConnectionTest
                }
                if let id = connectionTest.activeProbeID { probeMarker(id) }
                SheetNote("The service may receive the request before you cancel.")
            } else {
                HStack(alignment: .top, spacing: 10) {
                    guideText(Self.testDisclosure)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Test Connection…") {
                        guard let context, testContext == context else { return }
                        clearConnectionTest()
                        reviewedTestContext = context
                        connectionTest.review(context.scope)
                    }
                    .buttonStyle(FlatButtonStyle())
                    .disabled(context == nil)
                    .accessibilityIdentifier("client-setup-test")
                }
                if preview {
                    SheetNote("Connection tests are disabled in previews.")
                } else if context == nil {
                    SheetNote("Use an HTTPS origin with a DNS name and a live Proxy Listener started in Mitten. Wait for capture changes to settle and check CA trust when HTTPS inspection is active.")
                }
                if showsCurrentTest, let result = connectionTest.result {
                    connectionTestResult(result)
                }
            }
            if let runtime, runtime != .curl {
                SheetNote("This test uses macOS curl. Check \(runtime.title) routing and trust separately.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private var terminalButton: some View {
        let context = testContext
        return VStack(alignment: .leading, spacing: 6) {
            Button("Launch Configured Terminal…") {
                guard let context, testContext == context, context.scope.inspected else { return }
                clearConnectionTest()
                terminalReview = context
            }
            .buttonStyle(FlatButtonStyle())
            .disabled(context?.scope.inspected != true)
            .accessibilityIdentifier("client-terminal-review")
            if context?.scope.inspected != true && !preview {
                SheetNote("Approve HTTPS inspection for this host to configure a separate shell.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.horizontal, .bottom], 14)
    }

    private func terminalConfirmation(_ context: TestContext) -> some View {
        let scope = context.scope
        return VStack(alignment: .leading, spacing: 8) {
            FieldLabel("Review configured terminal")
            Text(verbatim: scope.origin.url)
                .font(Theme.mono).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "Proxy Listener · 127.0.0.1:\(scope.port)")
            guideText("Open a separate zsh in Terminal for curl and Node.js fetch. It gets a temporary HTTPS proxy for this host and port, plus the public capture CA. No request is sent on launch.")
            SheetNote("Programs can ignore proxy settings or connect directly. Use trusted commands. Type exit to finish, or disconnect here.")
            HStack(spacing: 8) {
                Button("Cancel", action: clearConnectionTest).buttonStyle(FlatButtonStyle())
                Button("Open Terminal") {
                    guard !preview, canCopy(), context == testContext, context == terminalReview else { return }
                    terminalReview = nil
                    capture.configuredTerminal.start(in: capture, reviewed: scope)
                }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue)))
                .accessibilityIdentifier("client-terminal-open")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private var terminalStatus: some View {
        let terminal = capture.configuredTerminal
        return VStack(alignment: .leading, spacing: 6) {
            if let origin = terminal.origin {
                HStack {
                    FieldLabel(terminal.opening ? "Opening Terminal…" : "Configured terminal")
                    Spacer()
                    Button("Disconnect") { terminal.stop() }
                        .buttonStyle(FlatButtonStyle())
                        .accessibilityIdentifier("client-terminal-disconnect")
                }
                Text(verbatim: origin.url).font(Theme.mono).textSelection(.enabled)
                guideText("Type exit in that shell to finish. Disconnect ends its proxy access and leaves the listener running.")
            } else if let issue = terminal.issue {
                SheetNote.problem(issue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private func connectionTestReview(_ context: TestContext) -> some View {
        let scope = context.scope
        return VStack(alignment: .leading, spacing: 7) {
            FieldLabel("Review connection test")
            Text(verbatim: scope.origin.url + "/")
                .font(Theme.mono)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("client-setup-test-url")
            Text(verbatim: "Proxy 127.0.0.1:\(scope.port) · \(scope.inspected ? "HTTPS inspection" : "TLS tunnel")")
                .foregroundStyle(Theme.secondary)
            guideText(Self.testDisclosure)
            SheetNote("The service can see the marker. Active Mitten rules apply.")
            HStack(spacing: 7) {
                cancelConnectionTest
                Button("Send GET /") {
                    guard testContext == context, reviewedTestContext == context else { return }
                    connectionTest.send(in: capture, scope: scope, whilePresented: canCopy)
                }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue)))
                .accessibilityIdentifier("client-setup-test-send")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("client-setup-test-review")
    }

    private var cancelConnectionTest: some View {
        Button("Cancel", action: connectionTest.cancelSend)
            .buttonStyle(FlatButtonStyle())
            .accessibilityIdentifier("client-setup-test-cancel")
    }

    private func connectionTestResult(_ result: ClientConnectionTest.Result) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(result.title, systemImage: result.decoded ? "checkmark.circle" : "info.circle")
                .labelStyle(FlatLabelStyle())
                .font(Theme.control.weight(.semibold))
            guideText(result.detail)
            probeMarker(result.probeID)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("client-setup-test-result")
    }

    private func probeMarker(_ id: UUID) -> some View {
        Text(verbatim: "X-Mitten-Probe: \(id.uuidString)")
            .font(Theme.mono)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityIdentifier("client-setup-test-marker")
    }

    private func clearConnectionTest() {
        reviewedTestContext = nil
        terminalReview = nil
        connectionTest.cancel()
    }

    private func clearingTestBeforeEditing(_ text: Binding<String>) -> Binding<String> {
        Binding(
            get: { text.wrappedValue },
            set: { value in
                guard text.wrappedValue != value else { return }
                clearConnectionTest()
                text.wrappedValue = value
            }
        )
    }

    private func goBack() {
        clearConnectionTest()
        back()
    }

    private func steps(_ guide: ClientSetup.Guide) -> some View {
        let stopID = capture.captureStopID
        return VStack(alignment: .leading, spacing: 13) {
            step("Route", guide.route)
            if let configuration = guide.configuration { guideText(configuration) }
            step("HTTPS inspection", guide.approval)
            step("Client trust", guide.trust)
            if runtime != .java, let command = guide.command {
                SheetRule()
                commandExample(command, stopID: stopID)
            }
            SheetRule()
            step("Next step", guide.nextStep)
            step("Undo", guide.undo)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func step(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            FieldLabel(title)
            guideText(detail)
        }
    }

    private func guideText(_ detail: String) -> some View {
        Text(verbatim: detail)
            .foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func commandExample(_ command: String, stopID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                FieldLabel(runtime == .java ? "Java request · JDK 21" : "Temporary command")
                Spacer()
                Button {
                    copy(command, stopID: stopID)
                } label: {
                    Label(copyResult == true ? "Copied" : "Copy Command",
                          systemImage: copyResult == true ? "checkmark" : "document.on.document")
                }
                .buttonStyle(FlatButtonStyle(height: 24))
                .disabled(!canCopy())
                .accessibilityIdentifier("client-setup-copy")
            }
            if runtime == .java {
                guideText("Run in Terminal with JDK 21 while this listener is live. Java sends GET / with a random X-Mitten-Probe header and follows no redirects. Use a service where a retry is safe if the connection drops.")
                DisclosureGroup("Show Java command") { commandText(command) }
            } else {
                guideText("Run in a clean macOS zsh while this listener is live. Sends one GET / with a random X-Mitten-Probe header. Redirects are disabled.")
                commandText(command)
            }
            if copyResult == false { SheetNote.problem("Couldn’t copy the command.") }
        }
    }

    private func commandText(_ command: String) -> some View {
        Text(verbatim: command)
            .font(Theme.mono)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .flatField()
    }

    private func copy(_ command: String, stopID: UUID) {
        guard canCopy(), capture.captureStopID == stopID, guide?.command == command else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyResult = pasteboard.setString(command, forType: .string)
    }
}
