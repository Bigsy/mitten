import SwiftUI

struct BreakpointRuleDraft {
    let rule: SavedRule
    var target: RuleMatchDraft
    var conditions: RuleConditions?
    var request: Bool
    var response: Bool
    var enabled: Bool

    init(rule: SavedRule) {
        self.rule = rule
        target = RuleMatchDraft(rule.match)
        conditions = rule.conditions
        if case .breakpoint(let phases) = rule.action {
            request = phases.contains(.request)
            response = phases.contains(.response)
        } else {
            request = false
            response = false
        }
        enabled = rule.enabled
    }

    func savedRule() throws -> SavedRule {
        let phases = [request ? PausePhase.request : nil, response ? .response : nil].compactMap { $0 }
        guard !phases.isEmpty else { throw ReplayProblem(message: "Select a request or response breakpoint.") }
        var updated = rule
        updated.match = try target.savedMatch()
        updated.action = .breakpoint(phases: phases)
        updated.conditions = conditions
        updated.enabled = enabled
        try updated.validateConditions()
        return updated
    }
}

struct BreakpointRuleEditor: View {
    let capture: CaptureSession
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BreakpointRuleDraft
    @State private var snapshot: SavedMockBodyStore.Snapshot?
    @State private var saving = false
    @State private var problem: String?

    init(rule: SavedRule, capture: CaptureSession) {
        self.capture = capture
        _draft = State(initialValue: BreakpointRuleDraft(rule: rule))
        _snapshot = State(initialValue: capture.savedRuleSnapshot)
    }

    var body: some View {
        SheetScaffold(title: "Breakpoint", subtitle: draft.rule.scopeTitle) {
            VStack(alignment: .leading, spacing: 16) {
                RuleMatchFields(target: $draft.target, conditions: $draft.conditions)
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Pause")
                    Toggle("Break on Request", isOn: $draft.request)
                    Toggle("Break on Response", isOn: $draft.response)
                }
                if draft.rule.isWebScoped {
                    SheetNote("Breakpoints hold buffered requests and responses.")
                }
                if let problem { SheetNote.problem(problem) }
            }
        } footer: {
            Toggle("Enable after saving", isOn: $draft.enabled)
                .disabled(!draft.enabled && !capture.canEnableRule(draft.rule))
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button("Save Breakpoint", action: save).keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
                .disabled(!draft.request && !draft.response)
        }
        .frame(width: 500)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        do {
            let updated = try draft.savedRule()
            saving = true
            Task {
                defer { saving = false }
                do { try await capture.saveRule(updated, basedOn: snapshot); dismiss() }
                catch { problem = error.localizedDescription }
            }
        } catch { problem = error.localizedDescription }
    }
}

struct BreakpointQueue: View {
    let holds: [BreakpointHold]
    @Binding var selection: BreakpointHold.ID?
    let act: (BreakpointHold.ID, BreakpointAction) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    private static let rowHeight: CGFloat = 26
    private static let visibleRows = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Paused Traffic") { count }
            if holds.isEmpty {
                SheetEmptyState(systemImage: "pause.circle", title: "Nothing is paused",
                                message: "Requests and responses that hit a breakpoint wait here until you resume them.")
                    .frame(maxHeight: .infinity)
            } else {
                holdList
                SheetRule()
                if let hold = holds.first(where: { $0.id == selection }) {
                    HeldMessageEditor(hold: hold, act: act, done: { dismiss() }).id(hold.id)
                } else {
                    Spacer(minLength: 0)
                }
            }
            if !holds.contains(where: { $0.id == selection }) {
                SheetFooter {
                    Spacer()
                    DoneButton { dismiss() }
                }
            }
        }
        .font(Theme.control)
        .resizableSheet(.pausedTraffic)
        .background(Theme.canvas)
        .onChange(of: holds.map(\.id), initial: true) {
            if !holds.contains(where: { $0.id == selection }) { selection = holds.first?.id }
        }
    }

    @ViewBuilder private var count: some View {
        if !holds.isEmpty {
            Text(holds.count, format: .number)
                .font(Theme.meta.weight(.semibold)).monospacedDigit()
                .foregroundStyle(Theme.purple)
                .padding(.horizontal, 6).frame(height: 17)
                .background(Theme.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityLabel("\(holds.count) paused")
        }
    }

    private var holdList: some View {
        let shown = CGFloat(min(holds.count, Self.visibleRows))
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(holds) { hold in
                        HoldRow(hold: hold, selected: selection == hold.id) { selection = hold.id }
                            .frame(height: Self.rowHeight)
                            .id(hold.id)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: shown * Self.rowHeight + (shown - 1) * 2 + 12)
            .focusable()
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                guard let index = holds.firstIndex(where: { $0.id == selection }) else { return .ignored }
                let next = index + (key.key == .upArrow ? -1 : 1)
                if holds.indices.contains(next) { selection = holds[next].id }
                return .handled
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Paused flows")
            .onChange(of: selection, initial: true) {
                if let selection { scroll.scrollTo(selection) }
            }
        }
    }
}

/// One held message: its phase, the method (and status for a response) in their usual colours, then the URL.
private struct HoldRow: View {
    let hold: BreakpointHold
    let selected: Bool
    let select: () -> Void

    var body: some View {
        let message = hold.message
        let request = hold.id.phase == .request
        Button(action: select) {
            HStack(spacing: 8) {
                Text(request ? "REQUEST" : "RESPONSE")
                    .font(Theme.sectionHeader).tracking(0.6)
                    .foregroundStyle(Theme.tertiary)
                    .frame(width: 64, alignment: .leading)
                Text(verbatim: message.method)
                    .font(Theme.mono.weight(.semibold))
                    .foregroundStyle(Theme.method(message.method))
                    .lineLimit(1)
                    .frame(minWidth: 44, alignment: .leading)
                    .fixedSize()
                HighlightedURL(url: message.url)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !request, let code = message.status {
                    let color = Theme.status(code: code, error: false)
                    Text(verbatim: String(code))
                        .font(Theme.meta.weight(.semibold))
                        .foregroundStyle(color)
                        .padding(.horizontal, 5).frame(height: 17)
                        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .padding(.leading, 10).padding(.trailing, 8)
            .frame(maxHeight: .infinity)
            .background(selected ? Theme.controlFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(alignment: .leading) {
                if selected {
                    RoundedRectangle(cornerRadius: 1, style: .continuous).fill(Theme.purple)
                        .frame(width: 2.5).padding(.vertical, 5)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(request ? "Request, \(message.method) \(message.url)"
                                    : "Response \(message.status.map(String.init) ?? "pending"), \(message.method) \(message.url)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DoneButton: View {
    let action: () -> Void

    var body: some View {
        Button("Done", action: action).keyboardShortcut(.cancelAction)
            .buttonStyle(FlatButtonStyle(height: 28))
            .accessibilityLabel("Done")
    }
}

private struct HeldMessageEditor: View {
    let hold: BreakpointHold
    let act: (BreakpointHold.ID, BreakpointAction) async throws -> Void
    let done: () -> Void
    @State private var method: String
    @State private var url: String
    @State private var status: String
    @State private var headers: String
    @State private var text: String
    @State private var working = false
    @State private var problem: String?
    private let originalHeaders: String

    init(hold: BreakpointHold, act: @escaping (BreakpointHold.ID, BreakpointAction) async throws -> Void,
         done: @escaping () -> Void) {
        self.hold = hold
        self.act = act
        self.done = done
        let message = hold.message
        _method = State(initialValue: message.method)
        _url = State(initialValue: message.url)
        _status = State(initialValue: message.status.map(String.init) ?? "")
        originalHeaders = Header.lines(message.headers ?? [])
        _headers = State(initialValue: originalHeaders)
        _text = State(initialValue: message.body ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            message
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .disabled(working)
            SheetFooter { actions }
        }
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let reason = hold.message.problem {
                Text(reason).font(Theme.control).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            } else {
                if hold.id.phase == .request {
                    HStack(spacing: 8) {
                        TextField("Method", text: $method).lineField()
                            .foregroundStyle(Theme.method(method))
                            .frame(width: 84).accessibilityLabel("Paused request method")
                        TextField("URL", text: $url).lineField().accessibilityLabel("Paused request URL")
                    }
                } else {
                    HStack(spacing: 8) {
                        TextField("Status", text: $status).lineField()
                            .foregroundStyle(Theme.status(code: Int(status), error: false))
                            .frame(width: 64).accessibilityLabel("Paused response status")
                        Text(verbatim: hold.message.method)
                            .font(Theme.mono.weight(.semibold)).foregroundStyle(Theme.method(hold.message.method))
                        HighlightedURL(url: hold.message.url)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Headers")
                    ReplayTextEditor(text: $headers, label: "Paused message headers").frame(height: 66).flatField()
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Body")
                    if let reason = hold.message.bodyProblem {
                        Text(reason + " The original bytes will be used.")
                            .font(Theme.control).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    } else {
                        ReplayTextEditor(text: $text, label: "Paused message body").frame(minHeight: 50).flatField()
                    }
                }
            }
            if let problem { SheetNote.problem(problem) }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Abort", role: .destructive) { run { .abort } }
            .keyboardShortcut(.delete, modifiers: [.command, .shift])
            .buttonStyle(FlatButtonStyle(kind: .danger, height: 28))
            .accessibilityLabel("Abort")
            .disabled(working)
        Label {
            Text("Auto-resumes at \(Date(timeIntervalSince1970: hold.expires).formatted(date: .omitted, time: .standard))")
        } icon: {
            Image(systemName: "timer")
        }
        .labelStyle(FlatLabelStyle())
        .lineLimit(1)
        .foregroundStyle(Theme.tertiary)
        Spacer(minLength: 0)
        // Still works while an action waits for the engine.
        DoneButton(action: done)
        Button("Resume Unchanged") { run { .resume(nil) } }
            .keyboardShortcut(.return, modifiers: [.command, .shift])
            .buttonStyle(FlatButtonStyle(height: 28))
            .accessibilityLabel("Resume Unchanged")
            .disabled(working)
        Button("Resume") { run { .resume(try edits()) } }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
            .accessibilityLabel("Resume")
            .disabled(working || hold.message.headers == nil)
    }

    private func edits() throws -> BreakpointEdits? {
        let message = hold.message
        let pairs = headers.utf8.elementsEqual(originalHeaders.utf8) ? message.headers ?? [] : try ReplayDraft.parseHeaders(headers)
        let body = message.body.flatMap { text.utf8.elementsEqual($0.utf8) ? nil : text }
        if let body {
            guard body.utf8.count <= BodyPreview.limit else {
                throw ReplayProblem(message: "The complete edit exceeds \(ByteSize.text(BodyPreview.limit)). Shorten the body or resume unchanged.")
            }
            for header in pairs where header.name.lowercased() == "content-type" {
                try ReplayDraft.validateCharset(header.value, body: body)
            }
        }
        switch hold.id.phase {
        case .request:
            if method.utf8.elementsEqual(message.method.utf8), url.utf8.elementsEqual(message.url.utf8),
               pairs == message.headers, body == nil { return nil }
            return BreakpointEdits(method: method, url: url, headers: pairs, body: body)
        case .response:
            guard let code = Int(status), (200...599).contains(code) else {
                throw ReplayProblem(message: "Enter an HTTP status from 200 to 599.")
            }
            if code == message.status, pairs == message.headers, body == nil { return nil }
            return BreakpointEdits(status: code, headers: pairs, body: body)
        }
    }

    private func run(_ action: () throws -> BreakpointAction) {
        do {
            let command = try action()
            working = true
            problem = nil
            Task {
                defer { working = false }
                do { try await act(hold.id, command) }
                catch { problem = error.localizedDescription }
            }
        } catch { problem = error.localizedDescription }
    }
}
