import SwiftUI

/// Editing membership is independent of a capture. Hold the displayed rule library and the editor's
/// original revision together so a stale checklist cannot overwrite intervening metadata changes.
struct RuleGroupMembershipDraft: Identifiable {
    let id = UUID()
    let groupID: UUID
    let isNew: Bool
    let rules: [SavedRule]
    let groups: [SavedRuleGroup]
    let knownIDs: Set<UUID>
    let missingIDs: [UUID]
    var name: String
    var memberIDs: Set<UUID>

    init(group: SavedRuleGroup?, rules: [SavedRule], groups: [SavedRuleGroup]) {
        groupID = group?.id ?? UUID()
        isNew = group == nil
        self.rules = rules
        self.groups = groups
        knownIDs = Set(rules.map(\.id))
        name = group?.name ?? ""
        memberIDs = group?.memberIDs ?? Set(rules.filter(\.enabled).map(\.id))
        missingIDs = memberIDs.subtracting(knownIDs).sorted { $0.uuidString < $1.uuidString }
    }

    func savedGroup() throws -> SavedRuleGroup {
        guard memberIDs.isSubset(of: knownIDs) else {
            throw ReplayProblem(message: "Deselect the missing rules before saving this group.")
        }
        let candidate = SavedRuleGroup(id: groupID, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                       memberIDs: memberIDs)
        try SavedRuleGroup.validate(groups.filter { $0.id != groupID } + [candidate])
        return candidate
    }
}

/// Security-sensitive fields are displayed separately so even a long escaped path or executable name
/// is legible without relying on a truncated summary of the rule.
struct RuleGroupForwardingDetails {
    let scope: String
    let method: String
    let scheme: String
    let host: String
    let port: String
    let path: String
    let wildcardHost: Bool
    let prefixPath: Bool
    let destination: String
    let destinationPath: String
    let downgradesHTTPS: Bool
    let localhost: Bool

    init?(rule: SavedRule, appTitle: String) {
        guard case .pattern(let method, let scheme, let host, let port, let path) = rule.match,
              case .mapRemote(let origin, let destinationPath) = rule.action else { return nil }
        if let executable = rule.executablePath {
            scope = "Verified executable\n\(MapRemoteDraft.reviewText(executable))"
        } else if let app = rule.app {
            let identity = appTitle == app ? MapRemoteDraft.reviewText(app)
                : MapRemoteDraft.reviewText(appTitle) + "\n" + MapRemoteDraft.reviewText(app)
            scope = identity + (rule.localhostPort.map { "\nApproved localhost port \($0)" } ?? "\nDevelopment app")
        } else {
            scope = "Any App"
        }
        self.method = method ?? "Any method (except CONNECT)"
        self.scheme = scheme?.rawValue ?? "http or https"
        self.host = host
        if let port { self.port = String(port) }
        else if let scheme { self.port = "\(scheme.defaultPort) (scheme default)" }
        else { self.port = "80 (http), 443 (https) — scheme defaults" }
        self.path = MapRemoteDraft.reviewText(path)
        wildcardHost = host.hasPrefix("*.")
        prefixPath = path.hasSuffix("*")
        destination = "\(origin.scheme.rawValue)://\(origin.host):\(origin.port)"
        self.destinationPath = destinationPath?.escaped ?? "Preserve the original escaped path"
        downgradesHTTPS = origin.scheme == .http && scheme != .http
        localhost = rule.localhostPort != nil
    }
}

struct SavedRuleGroups: View {
    enum PreviewPage {
        case manager, newGroup, editor(UUID), review(UUID), staleReview(UUID)
    }

    private struct Editor: Identifiable {
        let draft: RuleGroupMembershipDraft
        let basis: SavedMockBodyStore.Snapshot?
        var id: UUID { draft.id }
    }

    private struct Removal {
        let group: SavedRuleGroup
        let basis: SavedMockBodyStore.Snapshot
    }

    private enum Page {
        case manager
        case editor(Editor)
        case review(RuleGroupReview, stalePreview: Bool = false)
    }

    let capture: CaptureSession
    let parentSize: CGSize
    let fixture: SavedRuleList.Fixture?
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .manager
    @State private var problem: String?
    @State private var confirmingRemoval = false
    @State private var removal: Removal?
    @State private var saving = false
    @State private var seededPreview = false

    private var groups: [SavedRuleGroup] { fixture?.groups ?? capture.savedRuleGroups }
    private var rules: [SavedRule] { fixture?.saved ?? capture.savedRules }
    private var storageAvailable: Bool {
        fixture != nil || (capture.savedRuleSnapshot != nil && capture.ruleStorageError == nil)
    }
    private var previewOnly: Bool { fixture != nil }

    var body: some View {
        Group {
            switch page {
            case .manager:
                manager
            case .editor(let editor):
                RuleGroupEditor(draft: editor.draft, previewOnly: previewOnly, capture: capture,
                                cancel: showManager) { group in
                    guard let basis = editor.basis else {
                        throw ReplayProblem(message: "Reload Saved Rules before editing a group.")
                    }
                    try capture.saveRuleGroup(group, basedOn: basis)
                    showManager()
                }
                .id(editor.id)
            case .review(let review, let stalePreview):
                RuleGroupReviewSheet(review: review, capture: capture, previewOnly: previewOnly,
                                     stalePreview: stalePreview, cancel: showManager,
                                     reviewAgain: { try openReview(review.group.id) },
                                     applied: { dismiss() })
                    .id(review.id)
            }
        }
        .frame(width: min(max(parentSize.width - 280, 620), 840),
               height: min(max(parentSize.height - 128, 360), 640))
        .presentationSizing(.fitted)
        .task {
            // Preview data never reaches the session's storage or publication APIs.
            guard !seededPreview, let preview = fixture?.groupPage else { return }
            seededPreview = true
            switch preview {
            case .manager: break
            case .newGroup: openEditor(nil)
            case .editor(let id):
                if let group = groups.first(where: { $0.id == id }) { openEditor(group) }
            case .review(let id): reviewGroup(id)
            case .staleReview(let id):
                if let review = fixture?.groupReviews[id] { page = .review(review, stalePreview: true) }
            }
        }
        .onDisappear {
            if !previewOnly, case .review(let review, _) = page {
                capture.cancelRuleGroupReview(review.id)
            }
        }
    }

    private var manager: some View {
        let knownIDs = Set(rules.map(\.id))
        return SheetScaffold(title: "Rule Groups") {
            Text("\(groups.count) of \(SavedRuleGroup.limit) groups")
                .monospacedDigit().foregroundStyle(Theme.secondary).fixedSize()
            Button("New Group…") { openEditor(nil) }
                .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple), height: 24))
                .disabled(!storageAvailable || saving)
                .accessibilityIdentifier("new-rule-group")
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                SheetNote("Applying a group enables its rules and disables all others. A rule can belong to more than one group.")
                if !previewOnly && (!capture.canEnableWebRules || capture.ruleStatus == .stopped
                                    || capture.ruleStatus == .applying || capture.ruleStatus == .unconfirmed) {
                    SheetNote("Start All Apps or Proxy Listener and wait for pending changes to finish before applying a group.")
                }
                if let problem = capture.ruleStorageError ?? problem, !previewOnly {
                    SheetNote.problem(problem)
                } else if let problem {
                    SheetNote.problem(problem)
                }
                if groups.isEmpty {
                    SheetEmptyState(systemImage: "square.stack.3d.up", title: "No rule groups",
                                    message: "Create a group using any saved rules, or use an empty group to disable all rules.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(groups) { group in
                                groupRow(group, missing: group.memberIDs.subtracting(knownIDs).count)
                                SheetRule()
                            }
                        }
                        .padding(.trailing, 6)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        } footer: {
            if !previewOnly, capture.ruleStorageError != nil || capture.savedRuleSnapshot == nil {
                Button("Reload") {
                    problem = nil
                    capture.reloadSavedRules()
                }.buttonStyle(FlatButtonStyle(height: 28))
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .alert("Remove Rule Group?", isPresented: $confirmingRemoval, presenting: removal) { request in
            Button("Cancel", role: .cancel) { removal = nil }
            Button("Remove", role: .destructive) { remove(request) }
        } message: { request in
            Text("Remove ‘\(request.group.name)’? Its rules and their current settings will stay in place.")
        }
    }

    private func groupRow(_ group: SavedRuleGroup, missing: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: group.name).font(Theme.control.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rule-group-\(group.id.uuidString)")
                HStack(spacing: 6) {
                    Text("\(group.memberIDs.count) \(group.memberIDs.count == 1 ? "member" : "members")")
                        .foregroundStyle(Theme.secondary)
                    if missing > 0 {
                        Label("\(missing) missing", systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(Theme.failure)
                    }
                }
                .font(Theme.meta)
            }
            Spacer(minLength: 6)
            Button("Review & Apply…") { reviewGroup(group.id) }
                .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple), height: 24))
                .accessibilityIdentifier("review-rule-group-\(group.id.uuidString)")
            Button("Edit…") { openEditor(group) }
                .buttonStyle(FlatButtonStyle(height: 24))
                .accessibilityIdentifier("edit-rule-group-\(group.id.uuidString)")
            Button("Remove") {
                guard let basis = capture.savedRuleSnapshot, !previewOnly else { return }
                removal = Removal(group: group, basis: basis)
                confirmingRemoval = true
            }
            .buttonStyle(FlatButtonStyle(kind: .danger, height: 24))
            .disabled(previewOnly)
            .accessibilityIdentifier("remove-rule-group-\(group.id.uuidString)")
        }
        .padding(.vertical, 8)
        .disabled(!storageAvailable)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(group.name)
    }

    private func showManager() {
        problem = nil
        page = .manager
    }

    private func openEditor(_ group: SavedRuleGroup?) {
        let draft = RuleGroupMembershipDraft(group: group, rules: rules, groups: groups)
        page = .editor(Editor(draft: draft, basis: previewOnly ? nil : capture.savedRuleSnapshot))
    }

    private func reviewGroup(_ id: UUID) {
        problem = nil
        do { try openReview(id) }
        catch { problem = error.localizedDescription }
    }

    private func openReview(_ id: UUID) throws {
        if let fixture {
            guard let review = fixture.groupReviews[id] else {
                throw ReplayProblem(message: "This preview has no review for the selected group.")
            }
            page = .review(review)
        } else {
            page = .review(try capture.reviewRuleGroup(id))
        }
    }

    private func remove(_ request: Removal) {
        saving = true
        defer { saving = false; removal = nil }
        problem = nil
        do { try capture.removeRuleGroup(request.group.id, basedOn: request.basis) }
        catch { problem = error.localizedDescription }
    }
}

private struct RuleGroupEditor: View {
    @State var draft: RuleGroupMembershipDraft
    let previewOnly: Bool
    let capture: CaptureSession
    let cancel: () -> Void
    let save: (SavedRuleGroup) throws -> Void
    @State private var problem: String?
    @State private var saving = false

    var body: some View {
        let result = Result { try draft.savedGroup() }
        let candidate = try? result.get()
        SheetScaffold(title: draft.isNew ? "New Rule Group" : "Edit Rule Group") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Group name")
                    TextField("Group name", text: $draft.name, prompt: Text("e.g. Healthy"))
                        .lineField(mono: false)
                        .accessibilityIdentifier("rule-group-name")
                }
                SheetNote("Membership changes take effect the next time you review and apply the group.")
                SheetRule()
                HStack {
                    FieldLabel("Saved rules")
                    Spacer()
                    Text("\(draft.memberIDs.count) selected").monospacedDigit().foregroundStyle(Theme.secondary)
                }
                if draft.rules.isEmpty && draft.missingIDs.isEmpty {
                    SheetEmptyState(systemImage: "list.bullet.rectangle", title: "No saved rules",
                                    message: "You can save an empty group and use it to disable every rule.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(draft.missingIDs, id: \.self) { id in
                                Toggle(isOn: member(id)) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Missing rule \(RuleDecision.shortID(id))").foregroundStyle(Theme.failure)
                                        Text(verbatim: id.uuidString).font(Theme.meta).foregroundStyle(Theme.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)
                                .accessibilityIdentifier("rule-group-member-\(id.uuidString)")
                                .padding(.vertical, 7)
                                SheetRule()
                            }
                            ForEach(draft.rules) { rule in
                                Toggle(isOn: member(rule.id)) {
                                    RuleGroupRow(rule: rule, capture: capture)
                                }
                                .toggleStyle(.checkbox)
                                .accessibilityIdentifier("rule-group-member-\(rule.id.uuidString)")
                                .padding(.vertical, 7)
                                SheetRule()
                            }
                        }
                        .padding(.trailing, 6)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                if !previewOnly, let storageProblem = capture.ruleStorageError {
                    SheetNote.problem(storageProblem)
                    SheetNote("Cancel, then reload saved rules and reopen this group.")
                } else if let problem { SheetNote.problem(problem) }
                else if case .failure(let error) = result, !draft.isNew || !draft.name.isEmpty {
                    SheetNote.problem(error.localizedDescription)
                }
            }
        } footer: {
            Spacer()
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
                .accessibilityIdentifier("cancel-rule-group-edit")
            Button("Save Group") {
                guard let candidate, !previewOnly else { return }
                saving = true
                defer { saving = false }
                problem = nil
                do { try save(candidate) }
                catch { problem = error.localizedDescription }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
            .disabled(previewOnly || candidate == nil || capture.ruleStorageError != nil)
            .accessibilityIdentifier("save-rule-group")
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onChange(of: draft.name) { _, _ in problem = nil }
    }

    private func member(_ id: UUID) -> Binding<Bool> {
        Binding(get: { draft.memberIDs.contains(id) }, set: { selected in
            problem = nil
            if selected { draft.memberIDs.insert(id) }
            else { draft.memberIDs.remove(id) }
        })
    }
}

private struct RuleGroupReviewSheet: View {
    let review: RuleGroupReview
    let capture: CaptureSession
    let previewOnly: Bool
    let stalePreview: Bool
    let cancel: () -> Void
    let reviewAgain: () throws -> Void
    let applied: () -> Void
    @State private var approvals: Set<UUID> = []
    @State private var problem: String?
    @State private var saving = false
    @State private var retainedExpanded = true

    private var required: Set<UUID> { Set(review.forwardingReviews.map(\.id)) }
    private var unconfirmed: Set<UUID> { Set(review.unconfirmed.map(\.id)) }
    private var earlierRemovals: [SavedRule] {
        review.activeRemovals.filter { prior in
            guard let saved = review.removals.first(where: { $0.id == prior.id }) else { return true }
            return !SavedRuleConfirmation(saved: saved, active: prior).isCurrent
        }
    }
    private var stale: Bool {
        stalePreview || (!previewOnly && !capture.isCurrentRuleGroupReview(review.id))
    }
    private var reviewProblem: String? {
        problem ?? (stale ? "Rules or capture changed since this review. Review again before applying." : nil)
    }
    private var canApply: Bool {
        !previewOnly && review.blockers.isEmpty && reviewProblem == nil && approvals == required
    }

    var body: some View {
        SheetScaffold(title: "Review & Apply Group", subtitle: review.group.name) {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(review.target.count) \(review.target.count == 1 ? "rule" : "rules") enabled after applying")
                    .font(Theme.control.weight(.semibold))
                    .accessibilityIdentifier("rule-group-review-target-count")
                HStack(spacing: 12) {
                    Text("Enable \(review.additions.count)")
                    Text("Disable \(review.removals.count)")
                    Text("Keep \(review.retained.count)")
                }
                .monospacedDigit().foregroundStyle(Theme.secondary)
                if let reviewProblem { SheetNote.problem(reviewProblem) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if review.group.memberIDs.isEmpty {
                            SheetNote("This group is empty. Applying it disables all rules once the engine confirms the change.")
                        }
                        if !review.blockers.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                FieldLabel("Cannot apply this group")
                                ForEach(review.blockers.indices, id: \.self) { index in
                                    SheetNote.problem(review.blockers[index])
                                }
                                SheetNote("Fix these issues, then review the group again.")
                            }
                        }
                        if !review.forwardingReviews.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                FieldLabel("Review forwarding", hint: "\(approvals.count) of \(required.count) approved")
                                ForEach(review.forwardingReviews) { rule in
                                    if let details = RuleGroupForwardingDetails(rule: rule, appTitle: capture.savedRuleAppTitle(rule)) {
                                        ForwardingReviewRow(ruleID: rule.id, details: details, canApprove: reviewProblem == nil && review.blockers.isEmpty, approved: approval(rule.id))
                                        SheetRule()
                                    }
                                }
                            }
                        }
                        ruleSection("Enable", rules: review.additions, target: true)
                        ruleSection("Disable", rules: review.removals, annotateRemovals: true)
                        if !review.retained.isEmpty {
                            DisclosureGroup(isExpanded: $retainedExpanded) {
                                ruleRows(review.retained, target: true)
                            } label: {
                                FieldLabel("Keep enabled", hint: "\(review.retained.count)")
                            }
                        }
                        ruleSection("Previously confirmed · will be removed", rules: earlierRemovals)
                        if !review.activeUpdates.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                FieldLabel("Previously confirmed · will be replaced", hint: "\(review.activeUpdates.count)")
                                ForEach(review.activeUpdates) { previous in
                                    RuleGroupRow(rule: previous, capture: capture)
                                    if let next = review.target.first(where: { $0.id == previous.id }) {
                                        previousVersionNotes(saved: next, active: previous)
                                    }
                                    SheetRule()
                                }
                            }
                        }
                    }
                    .padding(.trailing, 6)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        } footer: {
            if !required.isEmpty {
                Text("\(approvals.count) of \(required.count) forwarding approvals")
                    .monospacedDigit().foregroundStyle(Theme.secondary)
                    .accessibilityIdentifier("rule-group-approval-count")
            }
            Spacer(minLength: 4)
            Button("Cancel") {
                invalidateReview()
                cancel()
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(FlatButtonStyle(height: 28))
            .accessibilityIdentifier("cancel-rule-group-review")
            if reviewProblem != nil || !review.blockers.isEmpty {
                Button("Review Again") {
                    invalidateReview()
                    approvals.removeAll()
                    do { try reviewAgain() }
                    catch { problem = error.localizedDescription }
                }
                .buttonStyle(FlatButtonStyle(height: 28))
                .accessibilityIdentifier("review-rule-group-again")
            }
            Button("Apply Group") { apply() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
                .disabled(!canApply)
                .accessibilityIdentifier("apply-rule-group")
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onChange(of: stale) { _, stale in
            if stale { approvals.removeAll() }
        }
        .onDisappear { invalidateReview() }
    }

    @ViewBuilder
    private func ruleSection(_ title: String, rules: [SavedRule], target: Bool = false, annotateRemovals: Bool = false) -> some View {
        if !rules.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel(title, hint: "\(rules.count)")
                ruleRows(rules, target: target, annotateRemovals: annotateRemovals)
            }
        }
    }

    private func ruleRows(_ rules: [SavedRule], target: Bool, annotateRemovals: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(rules) { rule in
                RuleGroupRow(rule: rule, capture: capture)
                if target && unconfirmed.contains(rule.id) {
                    SheetNote("Current version needs engine confirmation after Apply.", systemImage: "clock")
                }
                if annotateRemovals, let prior = review.activeRemovals.first(where: { $0.id == rule.id }),
                   SavedRuleConfirmation(saved: rule, active: prior).isCurrent {
                    SheetNote("Currently confirmed by the engine.", systemImage: "checkmark.circle")
                }
                SheetRule()
            }
        }
    }

    @ViewBuilder
    private func previousVersionNotes(saved: SavedRule, active: SavedRule) -> some View {
        let confirmation = SavedRuleConfirmation(saved: saved, active: active)
        if confirmation.conditionsChanged { SheetNote("Previous request conditions") }
        if confirmation.actionChanged { SheetNote("Previous action settings") }
        if confirmation.bodyChanged { SheetNote("Previous mock body") }
        if confirmation.attemptSeriesChanged { SheetNote("Previous failure counter") }
    }

    private func approval(_ id: UUID) -> Binding<Bool> {
        Binding(get: { approvals.contains(id) }, set: { approved in
            if approved { approvals.insert(id) }
            else { approvals.remove(id) }
        })
    }

    private func invalidateReview() {
        if !previewOnly { capture.cancelRuleGroupReview(review.id) }
    }

    private func apply() {
        guard canApply, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try capture.applyRuleGroup(review.id, approvedForwarding: approvals)
            applied()
        } catch {
            approvals.removeAll()
            invalidateReview()
            problem = error.localizedDescription
        }
    }
}

private struct RuleGroupRow: View {
    let rule: SavedRule
    let capture: CaptureSession

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            RuleMatchTitle(match: rule.match).help(rule.match.displayTitle)
            RuleConditionSummary(rule: rule)
            let scope = capture.savedRuleAppTitle(rule) + (rule.localhostPort.map { " · localhost:\($0)" } ?? "")
            let action = rule.action.displayTitle
            Text("\(scope) · \(action)")
                .foregroundStyle(Theme.secondary).lineLimit(2).truncationMode(.middle)
                .help("\(scope) · \(action)")
            Text("Rule \(RuleDecision.shortID(rule.id))").font(Theme.meta).foregroundStyle(Theme.secondary)
                .help("Rule ID \(rule.id.uuidString)")
                .accessibilityLabel("Rule ID \(rule.id.uuidString)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ForwardingReviewRow: View {
    let ruleID: UUID
    let details: RuleGroupForwardingDetails
    let canApprove: Bool
    @Binding var approved: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldLabel("Forwarding pattern", hint: "Rule \(RuleDecision.shortID(ruleID))")
            field("Scope", details.scope)
            field("Source method", details.method)
            field("Source scheme", details.scheme)
            field("Source host", details.host)
            if details.wildcardHost { SheetNote("Wildcard matches subdomains at any depth.") }
            field("Source port", details.port)
            field("Source escaped path", details.path)
            if details.prefixPath { SheetNote("A final * matches any remaining escaped path.") }
            SheetNote("All query strings match.")
            field("Destination origin", details.destination)
            field("Destination path", details.destinationPath)
            SheetNote("The original query is forwarded byte for byte.")
            SheetNote("The destination receives the original request method, body, custom headers and raw query, which may contain sensitive data. Mitten removes authorization, cookies and the referrer.",
                      systemImage: "lock.shield")
            if details.downgradesHTTPS {
                SheetNote("Matching HTTPS requests will travel to the destination over cleartext HTTP.",
                          systemImage: "exclamationmark.triangle.fill", tint: Theme.failure)
            }
            if details.localhost {
                SheetNote(MapRemoteEditor.sourceRequirement, systemImage: "exclamationmark.circle")
            } else {
                SheetNote("HTTPS sources require an active inspection approval.", systemImage: "info.circle")
            }
            Toggle("I reviewed the scope and destination and approve forwarding all matching requests, including their bodies, custom headers and raw queries.",
                   isOn: $approved)
                .toggleStyle(.checkbox)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(!canApprove)
                .accessibilityIdentifier("approve-group-forwarding-\(ruleID.uuidString)")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.controlFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            FieldLabel(title)
            Text(verbatim: value).font(Theme.mono).foregroundStyle(Theme.ink)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
