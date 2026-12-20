import CryptoKit
import Foundation
import Observation

/// An immutable projection of the replacement for display. Only the session can accept a review.
struct RuleGroupReview: Identifiable {
    let id: UUID
    let group: SavedRuleGroup
    let target: [SavedRule]
    let additions: [SavedRule]
    let removals: [SavedRule]
    let retained: [SavedRule]
    let activeRemovals: [SavedRule]
    let activeUpdates: [SavedRule]
    let unconfirmed: [SavedRule]
    let blockers: [String]
    let forwardingReviews: [SavedRule]
}

fileprivate struct PendingRuleGroupReview {
    let display: RuleGroupReview
    let revision: SavedMockBodyStore.Snapshot.Revision
    let selection: Int
    let runID: String
    let window: UUID
    let policyRevision: Int
    let trustGeneration: UUID
    let caTrusted: Bool
    let bindings: [UUID: PolicyGrant]
    let confirmed: [SavedRule]
}

/// The pending plan is private to the capture implementation; callers only get a display projection.
@MainActor
@Observable
final class RuleGroupReviewState {
    fileprivate var pending: PendingRuleGroupReview?
}

extension CaptureSession {
    // MARK: Saved rules

    private var pendingRuleGroupReview: PendingRuleGroupReview? {
        get { ruleGroupReviewState.pending }
        set { ruleGroupReviewState.pending = newValue }
    }

    func invalidateRuleGroupReview() { pendingRuleGroupReview = nil }

    func invalidateRuleGroupReviewIfBodyAvailabilityChanged(from previous: [UUID: String]) {
        if pendingRuleGroupReview?.display.target.contains(where: {
            unavailableRuleBodies[$0.id] != previous[$0.id]
        }) == true { invalidateRuleGroupReview() }
    }

    func saveRuleGroup(_ group: SavedRuleGroup, basedOn snapshot: SavedMockBodyStore.Snapshot) throws {
        guard group.memberIDs.isSubset(of: Set(savedRules.map(\.id))) else {
            throw ReplayProblem(message: "Remove missing rules from the group before saving it.")
        }
        let normalized = SavedRuleGroup(id: group.id, name: group.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                        memberIDs: group.memberIDs)
        var next = savedRuleGroups
        if let index = next.firstIndex(where: { $0.id == group.id }) { next[index] = normalized }
        else { next.append(normalized) }
        try persistRuleDocument(savedRules, basedOn: snapshot, groups: next)
        savedRuleGroups = next
        pendingRuleGroupReview = nil
    }

    func removeRuleGroup(_ id: UUID, basedOn snapshot: SavedMockBodyStore.Snapshot) throws {
        let next = savedRuleGroups.filter { $0.id != id }
        try persistRuleDocument(savedRules, basedOn: snapshot, groups: next)
        savedRuleGroups = next
        pendingRuleGroupReview = nil
    }

    private func settledRuleGroupCapture() throws -> (Run, Int) {
        guard phase == .live, (capturesApps || mode == .proxyListener), let current = run,
              !current.ended, current.control != nil else {
            throw ReplayProblem(message: "Start All Apps capture or the standalone proxy listener to apply a group.")
        }
        guard let revision = rulePublicationRevision, policyQueue.isEmpty, current.rulePublication == nil else {
            throw ReplayProblem(message: "Wait for the capture and rule updates to settle, then review the group again.")
        }
        switch ruleStatus {
        case .confirmed, .refused: return (current, revision)
        case .stopped, .applying, .unconfirmed:
            throw ReplayProblem(message: "Wait for the engine to confirm its rule state before applying a group.")
        }
    }

    /// Check the existing approved identity and any in-progress changes to it, without requesting access.
    private func admittedRuleGrant(for rule: SavedRule) -> PolicyGrant? {
        guard let app = rule.app, !developmentAppChanges.contains(app),
              rule.localhostPort != nil || !changedApps.contains(app) else { return nil }
        return ruleGrant(for: app, localhostPort: rule.localhostPort)
    }

    private func makeGroupReview(_ group: SavedRuleGroup, id: UUID) -> (RuleGroupReview, [UUID: PolicyGrant]) {
        let members = savedRules.filter { group.memberIDs.contains($0.id) }
        let target = members.map { rule in
            var candidate = rule
            candidate.enabled = true
            return candidate
        }
        let byID = Dictionary(uniqueKeysWithValues: activeRules.map { ($0.id, $0) })
        let desired = savedRules.filter(\.enabled)
        let missing = group.memberIDs.subtracting(members.map(\.id))
        var blockers = missing.sorted { $0.uuidString < $1.uuidString }.map {
            "Missing rule \($0.uuidString.prefix(8)). Edit the group to remove it."
        }
        var bindings: [UUID: PolicyGrant] = [:]
        for rule in members {
            let title = "Rule \(rule.id.uuidString.prefix(8))"
            if simulationDisablePending(rule.id) {
                blockers.append("\(title): wait for the engine to confirm its disable before enabling it again.")
            } else if !canEnableRule(rule) {
                let reason = mode == .proxyListener ? "Only Any App rules can be enabled in the standalone proxy listener."
                    : "The rule’s required capture access is unavailable."
                blockers.append("\(title): \(reason)")
            } else if !rule.isWebScoped {
                if let grant = admittedRuleGrant(for: rule) {
                    if rule.enabled && ruleBindings[rule.id] != grant {
                        blockers.append("\(title): the app’s capture access changed. Disable it, wait for confirmation, then review again.")
                    } else {
                        bindings[rule.id] = grant
                    }
                } else {
                    blockers.append("\(title): the app’s capture access or signing identity changed or is still pending.")
                }
            }
            if let problem = unavailableRuleBodies[rule.id] {
                blockers.append("\(title): \(problem)")
            }
        }
        if !Self.sameRuleVersions(target, eligibleRules(target, bindings: bindings)), blockers.isEmpty {
            blockers.append("One or more rules cannot be published under the current capture policy.")
        }
        let targetByID = Dictionary(uniqueKeysWithValues: target.map { ($0.id, $0) })
        let unconfirmed = target.filter { rule in
            byID[rule.id].map { !SavedRuleConfirmation(saved: rule, active: $0).isCurrent } ?? true
        }
        // Use the original enabled intent, so even an identical map after a refused disable needs fresh consent.
        let forwarding = members.filter { rule in
            guard case .mapRemote = rule.action, case .pattern = rule.match else { return false }
            return byID[rule.id].map { !SavedRuleConfirmation(saved: rule, active: $0).isCurrent } ?? true
        }
        let review = RuleGroupReview(id: id, group: group, target: target,
            additions: members.filter { !$0.enabled }, removals: desired.filter { !group.memberIDs.contains($0.id) },
            retained: members.filter(\.enabled), activeRemovals: activeRules.filter { !group.memberIDs.contains($0.id) },
            activeUpdates: activeRules.filter { prior in
                targetByID[prior.id].map { !SavedRuleConfirmation(saved: $0, active: prior).isCurrent } ?? false
            }, unconfirmed: unconfirmed, blockers: blockers, forwardingReviews: forwarding)
        return (review, bindings)
    }

    func reviewRuleGroup(_ id: UUID) throws -> RuleGroupReview {
        pendingRuleGroupReview = nil
        let (_, snapshot) = try mockStorage()
        let (current, policyRevision) = try settledRuleGroupCapture()
        guard let group = savedRuleGroups.first(where: { $0.id == id }) else {
            throw ReplayProblem(message: "This rule group no longer exists. Reload saved rules and review again.")
        }
        let (display, bindings) = makeGroupReview(group, id: UUID())
        pendingRuleGroupReview = PendingRuleGroupReview(display: display, revision: snapshot.revision,
            selection: ruleSelection, runID: current.id, window: windowGeneration, policyRevision: policyRevision,
            trustGeneration: current.trustGeneration, caTrusted: developmentCATrusted, bindings: bindings, confirmed: activeRules)
        return display
    }

    /// A cheap token check for the review sheet. Apply additionally checks the durable revision and full candidate.
    func isCurrentRuleGroupReview(_ reviewID: UUID) -> Bool {
        pendingRuleGroupReview?.display.id == reviewID
    }

    func cancelRuleGroupReview(_ reviewID: UUID) {
        if pendingRuleGroupReview?.display.id == reviewID { pendingRuleGroupReview = nil }
    }

    private static var staleRuleGroupReview: ReplayProblem {
        ReplayProblem(message: "The saved rules or capture access changed. Review the group again.")
    }

    func applyRuleGroup(_ reviewID: UUID, approvedForwarding: Set<UUID>) throws {
        guard let review = pendingRuleGroupReview, review.display.id == reviewID else {
            throw Self.staleRuleGroupReview
        }
        // Consume consent before any validation can fail. A later dismissal cannot cancel a new review.
        pendingRuleGroupReview = nil
        try Task.checkCancellation()
        guard review.display.blockers.isEmpty else {
            throw ReplayProblem(message: "Resolve the group’s blockers and review it again.")
        }
        let (storage, snapshot) = try mockStorage()
        let (current, policyRevision) = try settledRuleGroupCapture()
        guard snapshot.revision == review.revision, ruleSelection == review.selection,
              current.id == review.runID, windowGeneration == review.window, policyRevision == review.policyRevision,
              current.trustGeneration == review.trustGeneration, developmentCATrusted == review.caTrusted,
              let group = savedRuleGroups.first(where: { $0.id == review.display.group.id }), group == review.display.group,
              Self.sameRuleVersions(activeRules, review.confirmed) else { throw Self.staleRuleGroupReview }
        // This runtime-only mutation has no metadata CAS; check the durable revision at acceptance.
        do {
            guard try storage.bodies.load().revision == review.revision else {
                throw SavedMockBodyStore.Failure.snapshotChanged
            }
        } catch {
            ruleStorageError = error.localizedDescription
            throw error
        }
        let (fresh, bindings) = makeGroupReview(group, id: reviewID)
        guard fresh.blockers.isEmpty, bindings == review.bindings,
              Self.sameRuleVersions(fresh.target, review.display.target),
              fresh.forwardingReviews.map(\.id) == review.display.forwardingReviews.map(\.id) else {
            throw Self.staleRuleGroupReview
        }
        guard approvedForwarding == Set(review.display.forwardingReviews.map(\.id)) else {
            throw ReplayProblem(message: "Review and approve every required forwarding pattern before applying the group.")
        }
        if ruleStatus == .confirmed, bindings == ruleBindings,
           Self.sameRuleVersions(fresh.target, savedRules.filter(\.enabled)),
           Self.sameRuleVersions(fresh.target, activeRules) { return }

        // Preserve the saved array and every definition. Series are assigned only at this acceptance.
        savedRules = savedRules.map { rule in
            var next = rule
            next.enabled = group.memberIDs.contains(rule.id)
            next.updateAttemptSeries(from: rule)
            return next
        }
        ruleBindings = bindings
        ruleSelection += 1
        publishSavedRules()
    }

    private static func sameRuleVersions(_ first: [SavedRule], _ second: [SavedRule]) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy {
            $0.0.id == $0.1.id && SavedRuleConfirmation(saved: $0.0, active: $0.1).isCurrent
        }
    }

    var pendingRuleRemovals: [SavedRule] {
        let saved = Set(savedRules.map(\.id))
        return activeRules.filter { !saved.contains($0.id) }
    }

    enum RuleStatus: Equatable {
        case stopped, confirmed, applying, unconfirmed
        case refused(String)
    }

    @discardableResult
    func disableRuleIntents(where matches: (SavedRule) -> Bool = { _ in true }) -> Set<UUID> {
        var retired: Set<UUID> = []
        for index in savedRules.indices where matches(savedRules[index]) {
            let id = savedRules[index].id
            retired.insert(id)
            ruleBindings[id] = nil
            savedRules[index].enabled = false
            savedRules[index].updateAttemptSeries(from: nil)
        }
        if !retired.isEmpty { ruleSelection += 1 }
        return retired
    }

    /// A development policy that changes an app's mock grant disables the rules bound to the old grant,
    /// including rules from an earlier snapshot that are still active or awaiting acknowledgement.
    func retireRulesWithChangedGrants(from previous: CapturePolicyDocument?, to policy: CapturePolicyDocument, in current: Run) {
        guard policy.development == true, let previous else { return }
        func grantChanged(_ rule: SavedRule) -> Bool {
            guard let app = rule.app, let prior = previous.mockGrant(for: app, localhostPort: rule.localhostPort)
            else { return false }
            return policy.mockGrant(for: app, localhostPort: rule.localhostPort) != prior
        }
        disableRuleIntents(where: grantChanged)
        activeRules.removeAll(where: grantChanged)
        current.sentRuleReplacement.removeAll(where: grantChanged)
    }

    /// Losing the CA's trust disables the app rules that need it: those neither web scoped nor bound to a localhost port.
    func disableRulesNeedingTrust() {
        disableRuleIntents { !$0.isWebScoped && $0.localhostPort == nil }
    }

    func ruleGrant(for app: String?, localhostPort: UInt16?) -> PolicyGrant? {
        guard let app, let policy = currentPolicy, policy.development == true,
              localhostPort != nil || developmentCATrusted else { return nil }
        return policy.mockGrant(for: app, localhostPort: localhostPort)
    }

    var canEnableWebRules: Bool { (capturesApps || mode == .proxyListener) && phase == .live && currentPolicy != nil }

    func canEnableRule(_ rule: SavedRule) -> Bool {
        guard !simulationDisablePending(rule.id) else { return false }
        if mode == .proxyListener { return rule.isAnyApp && canEnableWebRules }
        return rule.isWebScoped ? canEnableWebRules
                                : ruleGrant(for: rule.app, localhostPort: rule.localhostPort) != nil
    }

    /// Enabling before the confirmed removal could coalesce the publications and preserve the counter.
    func simulationDisablePending(_ id: UUID) -> Bool {
        guard savedRules.contains(where: { $0.id == id && !$0.enabled }) else { return false }
        let counted: (SavedRule) -> Bool = { $0.id == id && $0.action.simulation?.attemptLimit != nil }
        return activeRules.contains(where: counted) || run?.sentRuleReplacement.contains(where: counted) == true
    }

    func reloadSavedRules() {
        guard let savedRuleStore else {
            ruleStorageError = "Mitten could not open its saved rules folder."
            return
        }
        do {
            let snapshot = try savedRuleStore.bodies.load()
            let recovered: SavedMockBodyStore.Snapshot
            do {
                recovered = try savedRuleStore.recover()
            } catch {
                // A readable snapshot remains useful even if recovery cannot take the write lock.
                try adoptRuleSnapshot(snapshot, from: savedRuleStore)
                throw error
            }
            try adoptRuleSnapshot(recovered, from: savedRuleStore)
            ruleStorageError = nil
            publishSavedRules()
            let versions = savedRules.compactMap { rule in rule.action.mockReply?.bodyFile.map { (rule.id, $0) } }
            Task { [weak self] in
                let (checked, problems) = await Task.detached(priority: .utility) {
                    var checked: Set<UUID> = []
                    var problems: [UUID: String] = [:]
                    for (id, reference) in versions {
                        do { try savedRuleStore.bodies.read(reference) { _ in } }
                        catch SavedMockBodyStore.Failure.storageBusy { continue }
                        catch { problems[id] = error.localizedDescription }
                        checked.insert(id)
                    }
                    return (checked, problems)
                }.value
                guard let self, self.savedRuleSnapshot?.revision == recovered.revision else { return }
                for id in checked { self.unavailableRuleBodies[id] = problems[id] }
            }
        } catch {
            ruleStorageError = error.localizedDescription
        }
    }

    private func adoptRuleSnapshot(_ snapshot: SavedMockBodyStore.Snapshot, from storage: SavedRuleStore) throws {
        guard savedRuleSnapshot?.revision != snapshot.revision else { return }
        let rules = try storage.rules(in: snapshot)
        let groups = try storage.groups(in: snapshot)
        savedRules = rules
        savedRuleGroups = groups
        savedRuleSnapshot = snapshot
        ruleBindings.removeAll()
        unavailableRuleBodies.removeAll()
        ruleSelection += 1
    }

    func prepareMock(flow: TrafficFlow, app: String?, appTitle: String,
                     executablePath: String? = nil) async throws -> SavedMockDraft {
        guard !preparingMock else { throw SavedMockBodyStore.Failure.decodeBusy }
        if app == nil {
            guard canEnableWebRules, let session = flow.anyAppRuleSession, session == store.sessionID else {
                throw ReplayProblem(message: "Select a request from the current capture.")
            }
        }
        if let executablePath {
            guard let verified = flow.ruleExecutablePath(in: store.sessionID),
                  verified.utf8.elementsEqual(executablePath.utf8) else {
                throw ReplayProblem(message: "Select traffic from the verified executable in the current capture.")
            }
        }
        let seed = try ResponseMock.response(from: flow)
        let (storage, snapshot) = try mockStorage()
        if let stored = flow.response.stored {
            guard stored.released != true else {
                throw ReplayProblem(message: "The complete response body was released.")
            }
            guard stored.complete else {
                throw ReplayProblem(message: stored.label())
            }
            if stored.bytes > 0 {
                guard let request = BodyRequest(flow: flow, side: .response), let spool = store.bodySpool(for: flow) else {
                    throw ReplayProblem(message: "The complete response body is unavailable.")
                }
                // Open before yielding, so eviction cannot take the body from the draft.
                let reader = try BodyLoader.open(request, in: spool)
                guard reader.length == stored.bytes, reader.length <= BodySpoolPolicy.current.bodyLimit else {
                    throw ReplayProblem(message: "The complete response body does not match its captured length.")
                }
                preparingMock = true
                defer { preparingMock = false; mockWork = nil }
                let capacity = BodyDecoder.isIdentity(stored.encoding)
                    ? min(reader.length, SavedMockBodyStore.bodyLimit) : SavedMockBodyStore.bodyLimit
                let draft = try storage.bodies.makeDraft(reserving: capacity, basedOn: snapshot.revision)
                do {
                    let work = Task.detached(priority: .userInitiated) {
                        try ResponseMock.stage(reader, request: request, headers: seed.headers, draft: draft)
                    }
                    mockWork = work
                    let (reference, text) = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: { work.cancel() }
                    try Task.checkCancellation()
                    return try SavedMockDraft(flow: flow, app: app, appTitle: appTitle,
                                             executablePath: executablePath,
                                             reply: seed.replacingBody(with: reference), text: text,
                                             revision: snapshot.revision, staged: draft)
                } catch {
                    try? draft.cancel()
                    throw error
                }
            }
            try ResponseMock.requireIdentityBody(flow)
            return try SavedMockDraft(flow: flow, app: app, appTitle: appTitle,
                                     executablePath: executablePath,
                                     reply: seed, text: "", revision: snapshot.revision)
        }

        // A preview can only replace storage when it is itself a complete identity representation.
        let text = try ResponseMock.previewText(from: flow)
        return try SavedMockDraft(flow: flow, app: app, appTitle: appTitle,
                                 executablePath: executablePath,
                                 reply: seed, text: text, revision: snapshot.revision)
    }

    func editMock(_ rule: SavedRule, appTitle: String) async throws -> SavedMockDraft {
        guard !preparingMock else { throw SavedMockBodyStore.Failure.decodeBusy }
        let (storage, snapshot) = try mockStorage()
        var text: String?
        if let reference = rule.action.mockReply?.bodyFile {
            preparingMock = true
            defer { preparingMock = false }
            do {
                text = try await ReplayInput.offMain {
                    var data = Data()
                    try storage.bodies.read(reference) { if reference.mode == .editable { data.append($0) } }
                    if reference.mode == .readOnly { return nil }
                    guard let text = String(validating: data, as: UTF8.self) else {
                        throw SavedMockBodyStore.Failure.bodyUnavailable(reference.name)
                    }
                    return text
                }
                if savedRuleSnapshot?.revision == snapshot.revision { unavailableRuleBodies[rule.id] = nil }
            } catch SavedMockBodyStore.Failure.storageBusy {
                throw SavedMockBodyStore.Failure.storageBusy
            } catch {
                if savedRuleSnapshot?.revision == snapshot.revision {
                    unavailableRuleBodies[rule.id] = error.localizedDescription
                }
                throw error
            }
        }
        return try SavedMockDraft(rule: rule, appTitle: appTitle, text: text, revision: snapshot.revision)
    }

    func saveMock(_ editor: SavedMockDraft) async throws {
        let (storage, snapshot) = try mockStorage()
        guard editor.revision == nil || editor.revision == snapshot.revision else {
            throw SavedMockBodyStore.Failure.snapshotChanged
        }
        var rule = try editor.savedRule()
        let context = try ruleSaveContext(for: rule, revision: snapshot.revision)
        guard let reply = rule.action.mockReply, let text = reply.body, !text.isEmpty else {
            try await saveRule(rule, basedOn: snapshot, installing: rule.action.mockReply?.bodyFile != nil ? editor.staged : nil,
                               context: context)
            return
        }
        let original = editor.bodyFile
        let staged = try await ReplayInput.offMain { () -> (SavedMockBodyStore.Reference, SavedMockBodyStore.Draft?) in
            let data = Data(text.utf8)
            let digest = SHA256.hash(data: data).hex()
            if let original, original.bytes == data.count, original.sha256 == digest { return (original, nil) }
            let draft = try storage.bodies.makeDraft(reserving: data.count, basedOn: snapshot.revision)
            do {
                guard let reference = try draft.stage({ write in
                    try write(data)
                    return (.complete, .editable)
                }) else { throw SavedMockBodyStore.Failure.invalidSnapshot }
                return (reference, draft)
            } catch {
                try? draft.cancel()
                throw error
            }
        }
        defer { try? staged.1?.cancel() }
        #if DEBUG
        try beforeMockSaveCommitForTesting?()
        #endif
        try validateRuleSaveContext(context, rule: rule)
        rule.action = .mock(reply: reply.replacingBody(with: staged.0))
        try await saveRule(rule, basedOn: snapshot, installing: staged.1 ?? editor.staged, context: context)
    }

    private func mockStorage() throws -> (SavedRuleStore, SavedMockBodyStore.Snapshot) {
        guard ruleStorageError == nil, let savedRuleStore, let savedRuleSnapshot else {
            throw ReplayProblem(message: ruleStorageError ?? "Mitten could not open its saved rules folder.")
        }
        return (savedRuleStore, savedRuleSnapshot)
    }

    func retrySavedRules() {
        ruleSelection += 1
        publishSavedRules()
    }

    var hasSimulationRulesToStop: Bool {
        savedRules.contains { $0.enabled && $0.action.simulation != nil }
            || activeRules.contains { $0.action.simulation != nil }
            || run?.sentRuleReplacement.contains { $0.action.simulation != nil } == true
    }

    /// Disable simulation intents together. The active snapshot changes only after an engine reply.
    func stopSimulation() {
        guard hasSimulationRulesToStop else { return }
        let disabled = disableRuleIntents { $0.enabled && $0.action.simulation != nil }
        if !disabled.isEmpty {
            publishSavedRules()
        } else if ruleStatus != .applying {
            retrySavedRules()
        }
    }

    private struct RuleSaveContext {
        let selection: Int
        let revision: SavedMockBodyStore.Snapshot.Revision
        let window: UUID
        let runID: String?
        let accessGeneration: UUID
        let grant: PolicyGrant?
    }

    private func ruleSaveContext(for rule: SavedRule, revision: SavedMockBodyStore.Snapshot.Revision) throws -> RuleSaveContext {
        try Task.checkCancellation()
        try rule.validateConditions()
        if rule.enabled && simulationDisablePending(rule.id) {
            throw ReplayProblem(message: "Wait for the engine to confirm this rule is disabled before enabling it again.")
        }
        if rule.enabled && rule.isWebScoped && !canEnableRule(rule) {
            throw ReplayProblem(message: "Start All Apps capture before enabling this rule.")
        }
        let grant = rule.enabled && !rule.isWebScoped ? admittedRuleGrant(for: rule) : nil
        if rule.enabled && !rule.isWebScoped && grant == nil {
            throw ReplayProblem(message: "Approve this development app’s capture access before enabling the rule.")
        }
        if rule.enabled && (phase != .live || run == nil || run?.ended == true) {
            throw ReplayProblem(message: "Start capture before enabling the rule.")
        }
        return RuleSaveContext(selection: ruleSelection, revision: revision, window: windowGeneration,
            runID: rule.enabled ? run?.id : nil, accessGeneration: ruleAccessGeneration, grant: grant)
    }

    private func matchesRuleSaveContext(_ context: RuleSaveContext, rule: SavedRule) -> Bool {
        guard ruleStorageError == nil, savedRuleSnapshot?.revision == context.revision,
              ruleSelection == context.selection, windowGeneration == context.window else { return false }
        guard rule.enabled else { return true }
        guard phase == .live, run?.id == context.runID, run?.ended == false, canEnableRule(rule) else { return false }
        if rule.isWebScoped { return true }
        return ruleAccessGeneration == context.accessGeneration && admittedRuleGrant(for: rule) == context.grant
    }

    private func validateRuleSaveContext(_ context: RuleSaveContext, rule: SavedRule) throws {
        try Task.checkCancellation()
        guard matchesRuleSaveContext(context, rule: rule) else {
            throw ReplayProblem(message: "The saved rules or capture access changed while saving. Review the rule and try again.")
        }
    }

    func saveRule(_ rule: SavedRule, basedOn snapshot: SavedMockBodyStore.Snapshot? = nil,
                  installing draft: SavedMockBodyStore.Draft? = nil) async throws {
        let (_, current) = try mockStorage()
        let basis = snapshot ?? current
        guard current.revision == basis.revision else { throw SavedMockBodyStore.Failure.snapshotChanged }
        let context = try ruleSaveContext(for: rule, revision: basis.revision)
        try await saveRule(rule, basedOn: basis, installing: draft, context: context)
    }

    private func saveRule(_ rule: SavedRule, basedOn basis: SavedMockBodyStore.Snapshot,
                          installing draft: SavedMockBodyStore.Draft?, context: RuleSaveContext) async throws {
        try validateRuleSaveContext(context, rule: rule)
        let wasSaved = savedRules.contains { $0.id == rule.id }
        if let identity = context.grant {
            let result = await applyPolicy(.registerRuleIdentity(identity), whileAdmitted: {
                self.matchesRuleSaveContext(context, rule: rule)
            })
            guard case .installed = result else {
                throw ReplayProblem(message: "The app’s capture access changed. Review it and try again.")
            }
            #if DEBUG
            try beforeRuleIdentityCommitForTesting?()
            #endif
        }
        try validateRuleSaveContext(context, rule: rule)
        var next = savedRules
        var updated = rule
        updated.updateAttemptSeries(from: next.first(where: { $0.id == rule.id }))
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = updated }
        else if wasSaved { throw ReplayProblem(message: "This rule was removed while its change was pending.") }
        else { next.append(updated) }
        try replaceSavedRules(next, basedOn: basis, installing: draft)
        if draft != nil || rule.action.mockReply?.bodyFile == nil { unavailableRuleBodies[rule.id] = nil }
        ruleBindings[rule.id] = context.grant
        publishSavedRules()
    }

    func removeRule(_ rule: SavedRule) throws {
        try replaceSavedRules(savedRules.filter { $0.id != rule.id })
        ruleBindings[rule.id] = nil
        publishSavedRules()
    }

    private func replaceSavedRules(_ next: [SavedRule], basedOn snapshot: SavedMockBodyStore.Snapshot? = nil,
                                   installing draft: SavedMockBodyStore.Draft? = nil) throws {
        try persistRuleDocument(next, basedOn: snapshot, installing: draft)
        savedRules = next
        unavailableRuleBodies = unavailableRuleBodies.filter { id, _ in next.contains { $0.id == id } }
        ruleSelection += 1
    }

    private func persistRuleDocument(_ rules: [SavedRule], basedOn snapshot: SavedMockBodyStore.Snapshot?,
                                     installing draft: SavedMockBodyStore.Draft? = nil,
                                     groups: [SavedRuleGroup]? = nil) throws {
        let (storage, current) = try mockStorage()
        let basis = snapshot ?? current
        guard basis.revision == current.revision else { throw SavedMockBodyStore.Failure.snapshotChanged }
        do {
            savedRuleSnapshot = try storage.save(rules, basedOn: basis, installing: draft.map { [$0] } ?? [], groups: groups)
        } catch let error as SavedMockBodyStore.Failure where [.uncertainCommit, .snapshotChanged].contains(error) {
            ruleStorageError = error.localizedDescription
            throw error
        }
    }

    private func eligibleRules(_ rules: [SavedRule], bindings: [UUID: PolicyGrant]) -> [SavedRule] {
        rules.filter { rule in
            guard rule.enabled else { return false }
            if mode == .proxyListener { return rule.isAnyApp }
            if rule.isWebScoped { return true }
            guard let binding = bindings[rule.id] else { return false }
            return ruleGrant(for: rule.app, localhostPort: rule.localhostPort) == binding
        }
    }

    func publishSavedRules() {
        guard ruleStorageError == nil, (capturesApps || mode == .proxyListener), let current = run, let control = current.control,
              let revision = rulePublicationRevision, current.rulePublication == nil else { return }
        let selection = ruleSelection
        guard current.lastRuleAttempt != selection else { return }
        current.lastRuleAttempt = selection
        let eligible = eligibleRules(savedRules, bindings: ruleBindings)
        if eligible.isEmpty && activeRules.isEmpty {
            ruleStatus = .confirmed
            return
        }
        ruleStatus = .applying
        let transfers = Dictionary(uniqueKeysWithValues: eligible.compactMap { rule in
            rule.action.mockReply?.bodyFile.map { (rule.id, MockBodyRun.Transfer(source: $0)) }
        })
        let files = Array(transfers.values)
        current.rulePublication = Task { [weak self, weak current] in
            guard let self, let current else { return }
            let mockBodies = current.mockBodies
            var sent = false
            var retainFiles = false
            defer {
                if !retainFiles { mockBodies?.release(files) }
                current.sentRuleReplacement.removeAll()
                current.rulePublication = nil
                if self.run === current, !current.ended {
                    if !sent, let problem = self.ruleStorageError {
                        current.lastRuleAttempt = nil
                        self.ruleStatus = .refused(problem)
                    }
                    self.publishSavedRules()
                }
            }
            do {
                guard self.ruleStorageError == nil, self.ruleSelection == selection else { return }
                let replacement = try control.prepareRules(eligible, policyRevision: revision,
                                                           bodyFiles: transfers.mapValues(\.target))
                if !files.isEmpty {
                    guard let mockBodies, let savedRuleStore = self.savedRuleStore else {
                        throw ReplayProblem(message: "The private mock publication folder or its key is unavailable.")
                    }
                    try await ReplayInput.offMain { try mockBodies.stage(files, from: savedRuleStore.bodies) }
                }
                guard self.run === current, !current.ended else { return }
                guard self.ruleStorageError == nil, self.ruleSelection == selection else { return }
                guard self.rulePublicationRevision == revision else {
                    current.lastRuleAttempt = nil
                    return
                }
                sent = true
                current.sentRuleReplacement = eligible
                try await control.sendRules(replacement)
                guard self.run === current, !current.ended else { return }
                self.activeRules = current.sentRuleReplacement
                self.ruleStatus = .confirmed
            } catch {
                guard self.run === current, !current.ended else {
                    // Stop closes the control channel before the engine has necessarily closed its files.
                    retainFiles = sent
                    return
                }
                if !sent && (self.ruleStorageError != nil || self.ruleSelection != selection) { return }
                switch error {
                case ControlError.rejected("policyNotInstalled") where self.rulePublicationRevision != revision:
                    current.lastRuleAttempt = nil
                case ControlError.rejected(let reason):
                    self.ruleStatus = .refused("The engine refused this rule set (\(reason)).")
                case ControlError.oversized:
                    self.ruleStatus = .refused("The enabled rules exceed the \(ByteSize.text(EngineControl.commandLimit)) command limit.")
                case ControlError.unsent, ControlError.queueFull:
                    self.ruleStatus = .refused("Mitten could not send the rules. Apply them again.")
                default:
                    if !sent {
                        self.ruleStatus = .refused(error.localizedDescription)
                        return
                    }
                    retainFiles = true
                    self.ruleStatus = .unconfirmed
                    self.recoveringPolicy = true
                    if self.policyBatch == nil, let confirmed = self.currentPolicy {
                        self.policyBatch = PolicyBatch(run: current, document: confirmed, confirmed: confirmed, requests: [])
                    }
                    self.finish(current)
                }
            }
        }
    }
}
