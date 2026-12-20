import SwiftUI

struct MockEditor: View {
    @State var draft: SavedMockDraft
    let capture: CaptureSession
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var saving = false

    var body: some View {
        SheetScaffold(title: isNew ? "New Mock" : "Edit Mock", subtitle: draft.appTitle) {
            VStack(alignment: .leading, spacing: 14) {
                RuleMatchFields(target: $draft.target, conditions: $draft.conditions)
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        FieldLabel("Status")
                        TextField("Status", text: $draft.status).lineField()
                            .foregroundStyle(Theme.status(code: Int(draft.status), error: false))
                            .frame(width: 72)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        FieldLabel("Delay", hint: "ms")
                        TextField("Response delay (ms)", text: $draft.delay, prompt: Text("0")).lineField()
                            .frame(width: 90)
                            .help("Use 0 for an immediate reply, or enter 100 to 5,000 milliseconds.")
                            .accessibilityIdentifier("mock-response-delay")
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Headers", hint: "one Name: Value per line")
                    ReplayTextEditor(text: $draft.headers, label: "Mock response headers").frame(height: 84).flatField()
                }
                VStack(alignment: .leading, spacing: 5) {
                    if draft.isReadOnly, let bodyFile = draft.bodyFile {
                        FieldLabel("Body", hint: "\(BodyText.size(bodyFile.bytes)), read-only")
                        Text("Map Local will send these bytes with the captured Content-Type.")
                            .foregroundStyle(Theme.secondary)
                        Spacer(minLength: 65)
                    } else {
                        FieldLabel("Body", hint: "UTF-8 text, up to \(ByteSize.text(SavedMockBodyStore.editableLimit))")
                        ReplayTextEditor(text: $draft.body, label: "Mock response body").frame(minHeight: 90).flatField()
                    }
                }
                SheetNote(draft.isWebScoped
                    ? "HTTPS needs an active inspection approval."
                    : "The app must allow mocking on each request. Saved rules open disabled when Mitten relaunches.")
                if earlierExactRuleIsEnabled {
                    SheetNote("Earlier exact rules in this scope win ties when their conditions match. Review the earlier exact matches in Saved Rules.")
                }
                if let problem { SheetNote.problem(problem) }
            }
        } footer: {
            Toggle("Enable after saving", isOn: $draft.enabled)
                .disabled(!draft.enabled && !capture.canEnableRule(draft.rule))
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button(isNew ? "Save Mock" : "Save Changes") {
                saving = true
                Task {
                    defer { saving = false }
                    do { try await capture.saveMock(draft); dismiss() }
                    catch { problem = error.localizedDescription }
                }
            }.keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
        }
        .frame(width: 620, height: 580)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onDisappear { try? draft.staged?.cancel() }
    }

    private var earlierExactRuleIsEnabled: Bool {
        guard draft.enabled, !draft.target.isPattern else { return false }
        return capture.savedRules.prefix { $0.id != draft.id }.contains { rule in
            guard rule.enabled, rule.match.matchesExactly(method: draft.target.method, url: draft.target.url) else {
                return false
            }
            return draft.isWebScoped ? rule.matchesWebScope(executable: draft.rule.executablePath)
                : rule.app == draft.rule.app && rule.localhostPort == draft.rule.localhostPort
        }
    }
}

struct RuleMatchFields: View {
    @Binding var target: RuleMatchDraft
    var showsPicker = true
    var hostOnly = false
    var conditions: Binding<RuleConditions?>? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsPicker {
                HStack {
                    FieldLabel("Request")
                    Spacer()
                    if let conditions { RequestConditionsButton(conditions: conditions, allowsJSON: true) }
                    Picker("Match", selection: $target.isPattern) {
                        Text("Exact URL").tag(false)
                        Text("Host and path").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            if target.isPattern {
                HStack(spacing: 8) {
                    if !hostOnly {
                        TextField("Method", text: $target.method).lineField().frame(width: 90)
                            .help("Leave empty to match any method.")
                    }
                    Picker("Scheme", selection: $target.scheme) {
                        Text("Any").tag("")
                        Text("HTTP").tag("http")
                        Text("HTTPS").tag("https")
                    }
                    .labelsHidden().frame(width: 84)
                    TextField("Host", text: $target.host, prompt: Text(hostOnly ? "example.test" : "*.example.test"))
                        .lineField().accessibilityIdentifier("rule-pattern-host")
                    TextField("Port", text: $target.port, prompt: Text("Default"))
                        .lineField().frame(width: 100)
                        .help("Leave empty to match the scheme’s default port.")
                }
                if hostOnly {
                    SheetNote("Match any method and path on this host. A blank port uses the scheme’s default.")
                } else {
                    TextField("Path, with optional final *", text: $target.path).lineField()
                    SheetNote("Use *.example.test to match its subdomains. Use example.test to match the bare domain.")
                }
            } else {
                HStack(spacing: 8) {
                    TextField("Method", text: $target.method).lineField()
                        .foregroundStyle(Theme.method(target.method))
                        .frame(width: 90)
                    TextField("URL", text: $target.url).lineField()
                }
            }
        }
    }
}
