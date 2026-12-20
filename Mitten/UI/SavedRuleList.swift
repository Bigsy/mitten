import AppKit
import SwiftUI

struct SavedRuleList: View {
    struct Fixture {
        let saved: [SavedRule]
        let active: [SavedRule]
        var groups: [SavedRuleGroup] = []
        var groupPage: SavedRuleGroups.PreviewPage? = nil
        var groupReviews: [UUID: RuleGroupReview] = [:]
    }

    let capture: CaptureSession
    let parentSize: CGSize
    var fixture: Fixture?
    @State private var editing: SavedMockDraft?
    @State private var breakpoint: SavedRule?
    @State private var mapRemote: MapRemoteDraft?
    @State private var rewrite: RewriteRuleDraft?
    @State private var simulation: NetworkSimulationDraft?
    @State private var problem: String?
    @State private var saving = false
    @State private var showingGroups = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let savedRules = fixture?.saved ?? capture.savedRules
        let activeRules = fixture?.active ?? capture.activeRules
        let activeByID = Dictionary(uniqueKeysWithValues: activeRules.map { ($0.id, $0) })
        let pendingRemovals = fixture == nil ? capture.pendingRuleRemovals : []
        let storageError = fixture == nil ? capture.ruleStorageError : nil
        let empty = savedRules.isEmpty && pendingRemovals.isEmpty
        SheetScaffold(title: "Saved Rules") {
            HStack(spacing: 8) {
                if !empty, fixture != nil || (capture.savedRuleSnapshot != nil && storageError == nil) {
                    Text("\(savedRules.count) of \(SavedMockBodyStore.ruleLimit) saved")
                        .foregroundStyle(Theme.secondary)
                        .monospacedDigit()
                        .fixedSize()
                }
                if fixture == nil, case .refused = capture.ruleStatus {
                    Button("Apply Again") { capture.retrySavedRules() }.buttonStyle(FlatButtonStyle(height: 24))
                    Button("Stop Capture") { capture.stop() }.buttonStyle(FlatButtonStyle(height: 24))
                }
                if storageError != nil {
                    Button("Reload") {
                        problem = nil
                        capture.reloadSavedRules()
                    }.buttonStyle(FlatButtonStyle(height: 24))
                }
                Button("New Simulation…") { simulation = NetworkSimulationDraft() }
                    .buttonStyle(FlatButtonStyle(height: 24))
                    .disabled(fixture == nil && (capture.savedRuleSnapshot == nil || saving))
                    .accessibilityIdentifier("new-network-simulation")
                if fixture == nil, let status = capture.simulationStopStatus {
                    StopSimulationButton(status: status, action: capture.stopSimulation)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text("\(savedRules.filter(\.enabled).count) enabled · \(status)")
                        .foregroundStyle(Theme.secondary)
                        .accessibilityIdentifier("saved-rule-status")
                    Spacer(minLength: 0)
                    Button("Groups…") { showingGroups = true }
                        .buttonStyle(FlatButtonStyle(height: 24))
                        .disabled(saving || (fixture == nil && (capture.savedRuleSnapshot == nil || storageError != nil)))
                        .accessibilityIdentifier("saved-rule-groups")
                }
                if empty {
                    if fixture != nil || capture.savedRuleSnapshot != nil {
                        SheetEmptyState(systemImage: "list.bullet.rectangle", title: "No saved rules",
                                        message: "Open a captured exchange to create a rule.")
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(savedRules) { rule in
                                row(rule, active: activeByID[rule.id])
                                SheetRule()
                            }
                            ForEach(pendingRemovals) { active in
                                VStack(alignment: .leading, spacing: 4) {
                                    RuleMatchTitle(match: active.match)
                                    RuleConditionSummary(rule: active)
                                    Text("\(capture.savedRuleAppTitle(active)) · \(active.action.displayTitle) · Removal pending")
                                        .foregroundStyle(Theme.secondary)
                                    ruleID(active.id)
                                }
                                .padding(.vertical, 7)
                                .opacity(0.7)
                                SheetRule()
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                if let problem = problem ?? storageError { SheetNote.problem(problem) }
            }
        } footer: {
            if !empty { SheetNote("Development app rules run first, then executable rules, then Any App rules. Within a scope, exact URLs take priority over patterns and earlier rules win ties.") }
            Spacer(minLength: 12)
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
        }
        .frame(minWidth: empty ? 650 : 620,
               idealWidth: empty ? 650 : min(max(parentSize.width - 72, 620), 1_500),
               maxWidth: empty ? 650 : 1_600,
               minHeight: empty ? nil : 320,
               idealHeight: empty ? nil : min(max(parentSize.height - 64, 320), 1_000),
               maxHeight: empty ? nil : 1_100)
        .presentationSizing(.fitted)
        .sheet(item: $editing) { MockEditor(draft: $0, capture: capture, isNew: false) }
        .sheet(item: $breakpoint) { BreakpointRuleEditor(rule: $0, capture: capture) }
        .sheet(item: $mapRemote) { MapRemoteEditor(draft: $0, capture: capture) }
        .sheet(item: $rewrite) { RewriteRuleEditor(draft: $0, capture: capture, previewOnly: fixture != nil) }
        .sheet(item: $simulation) { NetworkSimulationEditor(draft: $0, capture: capture, previewOnly: fixture != nil) }
        .sheet(isPresented: $showingGroups) {
            SavedRuleGroups(capture: capture, parentSize: parentSize, fixture: fixture)
        }
        .task {
            if fixture?.groupPage != nil { showingGroups = true }
        }
    }

    private func row(_ rule: SavedRule, active: SavedRule?) -> some View {
        let confirmation = active.map { SavedRuleConfirmation(saved: rule, active: $0) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    RuleMatchTitle(match: rule.match)
                        .help(rule.match.displayTitle)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        let details = "\(capture.savedRuleAppTitle(rule)) · \(rule.action.displayTitle)"
                        Text(details).lineLimit(1).truncationMode(.middle).help(details)
                        if let confirmation {
                            let current = confirmation.isCurrent
                            Label(current ? "Confirmed" : "Previous version",
                                  systemImage: current ? "checkmark.circle" : "clock")
                                .font(.system(size: 11))
                                .fixedSize()
                                .foregroundStyle(current ? Theme.secondary : Theme.orange)
                                .help(current ? "Engine confirmed this rule" : "The engine previously confirmed a different version of this rule")
                                .accessibilityLabel(current ? "Engine confirmed this rule" : "Engine previously confirmed a different rule version")
                        }
                        ruleID(rule.id)
                    }
                    .foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                rowActions(rule)
            }
            RuleConditionSummary(rule: rule)
            if case .mapRemote = rule.action, rule.localhostPort != nil {
                SheetNote(MapRemoteEditor.sourceRequirement)
            }
            if let limit = rule.action.simulation?.attemptLimit {
                SheetNote("Fail first \(limit.formatted()) \(limit == 1 ? "match" : "matches"). The count includes all connections in this rule’s scope and requests cancelled after matching. Later matches go to the real server.")
                SheetNote(NetworkSimulation.attemptResetNote)
            }
            if fixture == nil, capture.simulationDisablePending(rule.id) {
                SheetNote("Wait for the engine to confirm this rule is disabled before enabling it again.")
            }
            if fixture == nil, let unavailable = capture.unavailableRuleBodies[rule.id] {
                SheetNote.problem(unavailable)
            }
            if let active, let confirmation, !confirmation.isCurrent {
                if !rule.enabled {
                    SheetNote("The engine still has this rule enabled.")
                }
                if confirmation.scopeChanged {
                    SheetNote("Engine scope · \(capture.savedRuleAppTitle(active))\(active.localhostPort.map { " · localhost:\($0)" } ?? "")")
                }
                if confirmation.matchChanged {
                    SheetNote("Engine match · \(active.match.displayTitle)").lineLimit(2)
                }
                if confirmation.conditionsChanged {
                    SheetNote("The engine still uses the previous request conditions.")
                }
                if confirmation.actionChanged {
                    let title = active.action.displayTitle
                    SheetNote(title == rule.action.displayTitle ? "The engine still uses the previous action settings."
                              : "Engine action · \(title)").lineLimit(2)
                }
                if confirmation.bodyChanged {
                    SheetNote("The saved mock body differs from the engine’s version.")
                }
                if rule.enabled && confirmation.attemptSeriesChanged {
                    SheetNote("The engine has yet to confirm the new failure counter.")
                }
            }
        }
        .padding(.vertical, 7)
    }

    private func rowActions(_ rule: SavedRule) -> some View {
        let canEdit: Bool
        switch rule.action {
        case .rewrite, .simulation: canEdit = true
        default: canEdit = fixture == nil
        }
        return HStack(spacing: 8) {
            Toggle("Enabled", isOn: Binding(get: { rule.enabled }, set: { enabled in
                if enabled, case .mapRemote(let origin, let path) = rule.action, case .pattern = rule.match {
                    // Re-enabling a forwarding pattern requires reviewing its scope and destination again.
                    mapRemote = mapRemoteDraft(rule, origin: origin, path: path, enabled: true)
                    return
                }
                var updated = rule
                updated.enabled = enabled
                saving = true
                problem = nil
                Task { @MainActor in
                    defer { saving = false }
                    do { try await capture.saveRule(updated) }
                    catch { problem = error.localizedDescription }
                }
            })).disabled(fixture != nil || (!rule.enabled && (capture.unavailableRuleBodies[rule.id] != nil
                || !capture.canEnableRule(rule))))
            Button("Edit…") { edit(rule) }
                .buttonStyle(FlatButtonStyle(height: 24))
                .disabled(!canEdit)
            Button("Remove") {
                problem = nil
                do { try capture.removeRule(rule) } catch { problem = error.localizedDescription }
            }
            .buttonStyle(FlatButtonStyle(kind: .danger, height: 24))
            .disabled(fixture != nil)
        }
        .fixedSize()
        .disabled(saving)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rule.match.displayTitle)
    }

    private func ruleID(_ id: UUID) -> some View {
        Text("Rule \(RuleDecision.shortID(id))")
            .font(Theme.meta)
            .fixedSize()
            .help("Rule ID \(id.uuidString)")
            .accessibilityLabel("Rule ID \(id.uuidString)")
            .contextMenu {
                Button("Copy Rule ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(id.uuidString, forType: .string)
                }
            }
    }

    private func edit(_ rule: SavedRule) {
        switch rule.action {
        case .mock:
            saving = true
            problem = nil
            Task { @MainActor in
                defer { saving = false }
                do { editing = try await capture.editMock(rule, appTitle: capture.savedRuleAppTitle(rule)) }
                catch { problem = error.localizedDescription }
            }
        case .breakpoint: breakpoint = rule
        case .mapRemote(let origin, let path):
            mapRemote = mapRemoteDraft(rule, origin: origin, path: path, enabled: rule.enabled)
        case .rewrite:
            let sample = capture.store.selected.map { RewriteRuleDraft.Sample(flow: $0, in: capture.store) }
            rewrite = RewriteRuleDraft(rule: rule, sample: sample)
        case .simulation:
            simulation = NetworkSimulationDraft(rule: rule)
        }
    }

    private func mapRemoteDraft(_ rule: SavedRule, origin: MapRemoteOrigin, path: MapRemotePath?, enabled: Bool) -> MapRemoteDraft {
        MapRemoteDraft(id: rule.id, app: rule.app, appTitle: capture.savedRuleAppTitle(rule), port: rule.localhostPort,
                       match: rule.match, destination: origin.url, destinationPath: path?.escaped ?? "",
                       enabled: enabled, executablePath: rule.executablePath)
    }

    private var status: String {
        if let fixture { return "\(fixture.active.count) active · confirmed by the engine" }
        switch capture.ruleStatus {
        case .stopped: return "Capture stopped · saved rules inactive"
        case .confirmed: return "\(capture.activeRules.count) active · confirmed by the engine"
        case .applying: return "Applying changes · \(capture.activeRules.count) previously confirmed"
        case .unconfirmed: return "Rule activity unconfirmed · restarting capture"
        case .refused(let message): return "\(message) \(capture.activeRules.count) previously confirmed."
        }
    }

}

extension CaptureSession {
    func savedRuleAppTitle(_ rule: SavedRule) -> String {
        if let scope = rule.scopeTitle { return scope }
        guard let app = rule.app else { return "Any App" }
        return developmentHTTPS.apps.first { $0.id == app }?.title
            ?? developmentHTTPS.localhost?.first { $0.id == app }?.client.title
            ?? app
    }
}

extension SavedRule.Match {
    var displayTitle: String {
        switch self {
        case .exact(let method, let url): "\(method) \(url)"
        case .pattern(let method, let scheme, let host, let port, let path):
            "\(method ?? "Any method") \(scheme?.rawValue ?? "http(s)")://\(host)\(port.map { ":\($0)" } ?? "")\(path)"
        }
    }
}

/// A saved rule's match in monospace, with an exact match's method in its usual colour.
struct RuleMatchTitle: View {
    let match: SavedRule.Match
    var lineLimit = 2

    var body: some View {
        Group {
            switch match {
            case .exact(let method, let url):
                Text("\(Text(verbatim: method).foregroundStyle(Theme.method(method)).fontWeight(.semibold)) \(Text(URLStyle.attributed(url: url)))")
            case .pattern(let method, let scheme, let host, let port, let path):
                let methodText = Text(verbatim: method ?? "Any method")
                    .foregroundStyle(method.map(Theme.method) ?? Theme.secondary).fontWeight(.semibold)
                let target = URLStyle.attributed(scheme: scheme?.rawValue ?? "http(s)",
                                              host: host + (port.map { ":\($0)" } ?? ""), path: path)
                Text("\(methodText) \(Text(target))")
            }
        }
        .font(Theme.mono).foregroundStyle(Theme.ink)
        .lineLimit(lineLimit).truncationMode(.middle)
        .textSelection(.enabled)
    }
}

extension SavedRule.Action {
    var displayTitle: String {
        switch self {
        case .mock(let reply):
            if let delay = reply.delayMs, delay > 0 {
                "HTTP \(reply.status) · \(delay) ms delay"
            } else {
                "HTTP \(reply.status)"
            }
        case .breakpoint(let phases):
            phases.count == 2 ? "Break on Request and Response" :
                phases.contains(.request) ? "Break on Request" : "Break on Response"
        case .mapRemote(let origin, let path): "Map Remote → \(origin.url)\(path?.escaped ?? "")"
        case .rewrite(let edit):
            "\(edit.phase == .request ? "Request" : "Response") Rewrite · \(edit.fieldTitle)"
        case .simulation(let profile): "Simulation · \(profile.settingsTitle)"
        }
    }
}

private extension RewriteEdit {
    var fieldTitle: String {
        let target = FormattedPayload.visibleText(name)
        let operation = remove ? "Remove" : "Replace"
        switch kind {
        case .header: return "\(remove ? "Remove" : "Set") header \(target)"
        case .query: return "\(operation) query key \(target)"
        case .json: return "\(operation) JSON member \(target)"
        case .status: return "Set status"
        }
    }
}
