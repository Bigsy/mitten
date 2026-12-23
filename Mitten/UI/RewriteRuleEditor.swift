import SwiftUI

struct RewriteRuleDraft: Identifiable {
    struct Sample: Sendable {
        let flow: TrafficFlow
        let spool: BodySpool?
        let availability: CompleteBodies
        let executable: String?
        private let session: String?

        @MainActor
        init(flow: TrafficFlow, in store: FlowStore) {
            self.flow = flow
            spool = store.bodySpool(for: flow)
            availability = store.completeBodies(for: flow)
            executable = flow.ruleExecutablePath(in: store.sessionID)
            session = store.sessionID
        }

        func preview(_ edit: RewriteEdit) throws -> RewriteEdit.Preview {
            // Interim stream previews are optional. Require the engine's positive
            // evidence of an eligible buffered message for this phase.
            guard flow.canSeedAnyAppBreakpoint(edit.phase, in: session) else {
                return .unavailable("No eligible buffered \(edit.phase.rawValue) was recorded for this example.")
            }
            return try edit.preview(of: flow, spool: spool, availability: availability)
        }

        // Check the sample against the scope and URL match. The live engine evaluates request conditions.
        func matches(_ rule: SavedRule) -> Bool {
            guard let method = flow.method, !flow.methodTruncated, let url = flow.copyableURL else { return false }
            return (rule.isAnyApp || rule.matchesWebScope(executable: executable)) &&
                rule.match.matches(method: method, url: url)
        }
    }

    let rule: SavedRule
    let edit: RewriteEdit
    var conditions: RuleConditions?
    let sample: Sample?
    let isNew: Bool
    var id: UUID { rule.id }
    var executable: String? { rule.executablePath ?? sample?.executable }

    init?(rule: SavedRule, sample: Sample?) {
        guard rule.isWebScoped, case .rewrite(let edit) = rule.action else { return nil }
        self.rule = rule
        self.edit = edit
        conditions = rule.conditions
        self.sample = sample
        isNew = false
    }

    init(sample: Sample, match: SavedRule.Match, edit: RewriteEdit, preferExecutable: Bool = true) {
        let action = SavedRule.Action.rewrite(edit)
        let executable = preferExecutable ? sample.executable : nil
        rule = executable.map { SavedRule(executablePath: $0, match: match, action: action) }
            ?? SavedRule(anyAppMatch: match, action: action)
        self.edit = edit
        conditions = nil
        self.sample = sample
        isNew = true
    }

    func savedRule(executable: Bool, match: SavedRule.Match, edit: RewriteEdit, enabled: Bool) -> SavedRule? {
        let action = SavedRule.Action.rewrite(edit)
        var saved: SavedRule
        if executable {
            guard let path = self.executable else { return nil }
            saved = SavedRule(id: id, executablePath: path, match: match, action: action)
        } else {
            saved = SavedRule(id: id, anyAppMatch: match, action: action)
        }
        saved.conditions = conditions
        saved.enabled = enabled
        return saved
    }
}

struct RewriteRuleEditor: View {
    @State private var draft: RewriteRuleDraft
    let capture: CaptureSession
    let previewOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SavedMockBodyStore.Snapshot?
    @State private var exactOrPattern: RuleMatchDraft
    @State private var useExecutable: Bool
    @State private var edit: RewriteEdit
    @State private var enabled: Bool
    @State private var saving = false
    @State private var saveProblem: String?
    @State private var evaluation: Evaluation?

    private struct Evaluation: Sendable {
        let edit: RewriteEdit
        var validationProblem: String?
        var preview: RewriteEdit.Preview?
    }

    init(draft: RewriteRuleDraft, capture: CaptureSession, previewOnly: Bool = false) {
        _draft = State(initialValue: draft)
        self.capture = capture
        self.previewOnly = previewOnly
        _snapshot = State(initialValue: capture.savedRuleSnapshot)
        _exactOrPattern = State(initialValue: RuleMatchDraft(draft.rule.match))
        _useExecutable = State(initialValue: draft.rule.executablePath != nil)
        _edit = State(initialValue: draft.edit)
        _enabled = State(initialValue: draft.rule.enabled)
    }

    var body: some View {
        let currentEdit = configuredEdit
        let match = Result { try exactOrPattern.savedMatch() }
        let result = evaluation.flatMap { $0.edit == currentEdit ? $0 : nil }
        let rule = (try? match.get()).flatMap {
            draft.savedRule(executable: useExecutable, match: $0, edit: currentEdit, enabled: enabled)
        }
        let conditionProblem: String? = rule.flatMap { rule in
            do { try rule.validateConditions(); return nil }
            catch { return error.localizedDescription }
        }
        let valid = result != nil && result?.validationProblem == nil && rule != nil && conditionProblem == nil
        let canEnable = valid && rule.map(capture.canEnableRule) == true
        SheetScaffold(title: draft.isNew ? "New Rewrite Rule" : "Edit Rewrite Rule") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    scopeFields
                    RuleMatchFields(target: $exactOrPattern, conditions: $draft.conditions)
                    operationFields
                    SheetNote("Match URLs, including query values, and replacements are saved locally with the rule. Avoid entering secrets.",
                              systemImage: "lock.shield")
                    SheetRule()
                    samplePreview(for: rule, match: match, result: result, conditionProblem: conditionProblem)
                    if let saveProblem { SheetNote.problem(saveProblem) }
                }
                .padding(.trailing, 6)
            }
            #if DEBUG
            .defaultScrollAnchor(previewOnly && PreviewFlags.launch.contains("--rewrite-preview-values") ? .bottom : nil)
            .defaultScrollAnchor(.top, for: .alignment)
            #endif
            .scrollBounceBehavior(.basedOnSize)
        } footer: {
            Toggle("Enable after saving", isOn: $enabled)
                .disabled(!enabled && !canEnable)
                .help("Enabled rules apply during eligible live capture. Saved rules reopen disabled.")
                .accessibilityIdentifier("rewrite-enabled")
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button(draft.isNew ? "Save Rule" : "Save Changes") {
                if let rule, valid { save(rule) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
            .disabled(previewOnly || !valid || (enabled && !canEnable))
        }
        .resizableSheet(.rewrite)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: currentEdit) { await preview(currentEdit) }
    }

    /// The replacement and its preview each take a share of the height left once the whole form fits.
    private static func spareHeight(in height: CGFloat) -> CGFloat { max(0, height - 500) * 0.45 }

    private var scopeFields: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                FieldLabel("Applies to")
                Spacer()
                if draft.executable != nil {
                    Picker("Application scope", selection: $useExecutable) {
                        Text("Any App").tag(false)
                        Text("This Executable").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("rewrite-scope")
                } else {
                    Text("Any App")
                }
            }
            if useExecutable, let executable = draft.executable {
                Text(verbatim: executable)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(executable)
            }
        }
    }

    private var operationFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                FieldLabel("Rewrite")
                Spacer()
                Picker("Phase", selection: Binding(get: { edit.phase }, set: selectPhase)) {
                    Text("Request").tag(PausePhase.request)
                    Text("Response").tag(PausePhase.response)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("rewrite-phase")
                Picker("Field", selection: Binding(get: { edit.kind }, set: selectKind)) {
                    Text("Custom Header").tag(RewriteEdit.Kind.header)
                    if edit.phase == .request { Text("Query Parameter").tag(RewriteEdit.Kind.query) }
                    Text("JSON Member").tag(RewriteEdit.Kind.json)
                    if edit.phase == .response { Text("Status Code").tag(RewriteEdit.Kind.status) }
                }
                .labelsHidden()
                .accessibilityIdentifier("rewrite-field")
                .fixedSize()
                if edit.kind != .status {
                    Picker("Operation", selection: $edit.remove) {
                        Text(edit.kind == .header ? "Set" : "Replace").tag(false)
                        Text("Remove").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("rewrite-operation")
                }
            }
            switch edit.kind {
            case .header:
                editFields("Header name", prompt: "X-Parcel-Mode", valueTitle: "Header value")
            case .query:
                editFields("Existing query key", prompt: "mode", valueTitle: "New parameter value")
            case .json:
                editFields("JSON Pointer", prompt: "/features/express", valueTitle: "Replacement JSON")
            case .status:
                TextField("Status code", text: $edit.value, prompt: Text("503"))
                    .lineField()
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("rewrite-value")
            }
        }
    }

    private func editFields(_ name: String, prompt: String, valueTitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(name, text: $edit.name, prompt: Text(prompt))
                .lineField()
                .autocorrectionDisabled()
                .accessibilityIdentifier("rewrite-name")
            if !edit.remove {
                if edit.kind == .json {
                    ReplayTextEditor(text: $edit.value, label: valueTitle)
                        .containerRelativeFrame(.vertical) { height, _ in 58 + Self.spareHeight(in: height) }
                        .flatField()
                        .accessibilityIdentifier("rewrite-value")
                } else {
                    TextField(valueTitle, text: $edit.value, prompt: Text(valueTitle))
                        .lineField()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("rewrite-value")
                }
            }
        }
    }

    @ViewBuilder
    private func samplePreview(for rule: SavedRule?, match: Result<SavedRule.Match, Error>, result: Evaluation?,
                               conditionProblem: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldLabel("Preview", hint: "Captured example · Sends no traffic")
            if case .failure(let error) = match {
                SheetNote.problem(error.localizedDescription)
            } else if let problem = result?.validationProblem {
                SheetNote.problem(problem)
            } else if let conditionProblem {
                SheetNote.problem(conditionProblem)
            } else if draft.sample == nil {
                SheetNote("Select a matching capture row before opening Saved Rules to preview it here.")
            } else if let rule, let sample = draft.sample, sample.matches(rule),
                      let method = sample.flow.method, let url = sample.flow.copyableURL {
                RuleMatchTitle(match: .exact(method: method, url: url), lineLimit: 1)
                if rule.conditions != nil {
                    SheetNote("This previews the rewrite on the captured example. Request conditions are evaluated during live capture.")
                }
                if let result, let preview = result.preview {
                    switch preview {
                    case .change(let before, let after):
                        RewriteValuesView(kind: result.edit.kind, before: before, after: after)
                            .containerRelativeFrame(.vertical) { height, _ in 120 + Self.spareHeight(in: height) }
                    case .unchanged(let message), .unavailable(let message):
                        SheetNote(message)
                    }
                } else {
                    ProgressView("Checking captured example…").controlSize(.small)
                }
            } else {
                SheetNote("The selected row is outside this rule’s scope or match.")
            }
        }
        .accessibilityIdentifier("rewrite-preview")
    }

    private var configuredEdit: RewriteEdit {
        RewriteEdit(phase: edit.phase, kind: edit.kind, name: edit.kind == .status ? "" : edit.name,
                    value: edit.remove ? "" : edit.value, remove: edit.remove)
    }

    private func selectPhase(_ phase: PausePhase) {
        edit.phase = phase
        if (phase == .response && edit.kind == .query) || (phase == .request && edit.kind == .status) {
            selectKind(.header)
        }
    }

    private func selectKind(_ kind: RewriteEdit.Kind) {
        edit = RewriteEdit(phase: edit.phase, kind: kind, name: "", value: "", remove: false)
    }

    private func preview(_ edit: RewriteEdit) async {
        do { try await Task.sleep(for: .milliseconds(120)) }
        catch { return }
        let result: Evaluation = await offMain { [sample = draft.sample] in
            do { try edit.validate() }
            catch { return Evaluation(edit: edit, validationProblem: error.localizedDescription) }
            guard let sample, !Task.isCancelled else { return Evaluation(edit: edit) }
            let preview: RewriteEdit.Preview
            do { preview = try sample.preview(edit) }
            catch { preview = .unavailable(error.localizedDescription) }
            return Evaluation(edit: edit, preview: preview)
        }
        guard !Task.isCancelled else { return }
        evaluation = result
    }

    private func save(_ rule: SavedRule) {
        saving = true
        saveProblem = nil
        Task {
            defer { saving = false }
            do {
                try await capture.saveRule(rule, basedOn: snapshot)
                dismiss()
            } catch { saveProblem = error.localizedDescription }
        }
    }
}
