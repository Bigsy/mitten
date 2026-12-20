import AppKit
import SwiftUI

/// Rule entry points: the Map Remote strip, mock and breakpoint drafts, and the inspector that offers them.
extension TrafficWindow {
    var simulationStopStatus: StopSimulationButton.Status? {
        #if DEBUG
        if options.preview, previewSimulationActive { return .active }
        #endif
        return capture.simulationStopStatus
    }

    func stopSimulation() {
        #if DEBUG
        if options.preview {
            previewSimulationStopped = true
            return
        }
        #endif
        capture.stopSimulation()
    }

    func simulationDraft(for reference: ResponseReference) -> NetworkSimulationDraft? {
        guard transitionsAvailable, !offlineOnly, capture.canEnableWebRules || (options.preview && previewLive),
              store.presentationID == reference.presentationID, let session = store.sessionID,
              let flow = store.flows[reference.flowID] else { return nil }
        return NetworkSimulationDraft(flow: flow, session: session)
    }

    func createSimulation(for reference: ResponseReference) {
        guard let draft = simulationDraft(for: reference) else { return }
        sheets.present(.simulationRule(draft))
    }

    func canCreateRewrite(for reference: ResponseReference) -> Bool {
        rewriteSource(for: reference) != nil
    }

    func createRewrite(for reference: ResponseReference) {
        guard let source = rewriteSource(for: reference) else { return }
        let sample = RewriteRuleDraft.Sample(flow: source.flow, in: store)
        let phase: PausePhase = source.flow.canSeedAnyAppBreakpoint(.request, in: store.sessionID) ? .request : .response
        let edit = RewriteEdit(phase: phase, kind: .header, name: "", value: "", remove: false)
        sheets.present(.rewriteRule(RewriteRuleDraft(sample: sample, match: source.match, edit: edit)))
    }

    private func rewriteSource(for reference: ResponseReference) -> (flow: TrafficFlow, match: SavedRule.Match)? {
        guard transitionsAvailable, !offlineOnly, capture.canEnableWebRules || (options.preview && previewLive),
              store.presentationID == reference.presentationID, store.sessionID != nil,
              let flow = store.flows[reference.flowID], !flow.isLocallySent, flow.replayOf == nil, !flow.importedFromHAR,
              flow.tunnel == nil, flow.webSocket == nil, flow.status != 101,
              flow.canSeedAnyAppBreakpoint(.request, in: store.sessionID)
                || flow.canSeedAnyAppBreakpoint(.response, in: store.sessionID),
              let method = flow.method, !flow.methodTruncated, method.uppercased() != "CONNECT",
              let url = flow.copyableURL else { return nil }
        let match = SavedRule.Match.exact(method: method, url: url)
        guard (try? RuleMatchDraft(match).savedMatch()) != nil else { return nil }
        return (flow, match)
    }

    @ViewBuilder
    func mapRemoteControls(for flow: TrafficFlow) -> some View {
        let draft = mapRemoteDraft(for: flow) ?? webMapRemoteDraft(for: flow, executable: nil)
        let executableDraft = flow.ruleExecutablePath(in: store.sessionID).flatMap {
            webMapRemoteDraft(for: flow, executable: $0)
        }
        if draft != nil || flow.mappedOrigin != nil {
            HStack(spacing: 8) {
                if let draft, let executableDraft {
                    Menu {
                        Button("Any App…") { sheets.present(.mapRemote(draft)) }
                        Button("This Executable…") { sheets.present(.mapRemote(executableDraft)) }
                    } label: {
                        Label("Map Remote…", systemImage: "arrow.turn.up.right")
                    } primaryAction: {
                        sheets.present(.mapRemote(draft))
                    }
                    .fixedSize()
                    .disabled(!canEditRequests)
                    .accessibilityIdentifier("map-remote")
                } else if let draft {
                    Button { sheets.present(.mapRemote(draft)) } label: {
                        Label("Map Remote…", systemImage: "arrow.turn.up.right")
                    }
                    .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple)))
                    .disabled(!canEditRequests)
                    .accessibilityIdentifier("map-remote")
                }
                if let origin = flow.mappedOrigin {
                    let target = origin + (flow.mappedPath ?? "")
                    let label = flow.ruleDecisions?.request?.outcome == .rejected ? "Rejected destination" : "Mapped to"
                    Text("\(label) \(target)")
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .help(target)
                        .accessibilityIdentifier("mapped-origin")
                }
                Spacer(minLength: 0)
            }
            .font(Theme.control)
            .bannerStrip(horizontal: 10, vertical: 4, background: Theme.chrome)
        }
    }

    private func mapRemoteDraft(for flow: TrafficFlow) -> MapRemoteDraft? {
        guard let context = FlowRuleContext(flow: flow, evidence: flow.mapRemoteEvidence, capture: capture),
              let port = context.localhostPort, context.granted, context.methodComplete,
              MapRemoteOrigin.source(for: context.match, port: port) != nil else { return nil }
        // Opening one captured URL must never turn a broader saved pattern into an exact rule.
        for rule in context.matching(capture.savedRules) where rule.match.matchesExactly(method: context.method, url: context.url) {
            if case .mapRemote(let origin, let path) = rule.action {
                return MapRemoteDraft(id: rule.id, app: context.app, appTitle: context.appTitle, port: port,
                                      match: context.match, destination: origin.url, destinationPath: path?.escaped ?? "",
                                      enabled: rule.enabled)
            }
        }
        return MapRemoteDraft(app: context.app, appTitle: context.appTitle, port: port, match: context.match)
    }

    private func webMapRemoteDraft(for flow: TrafficFlow, executable: String?) -> MapRemoteDraft? {
        guard capture.canEnableWebRules, let session = store.sessionID, flow.anyAppMapRemoteSession == session,
              !flow.methodTruncated, let method = flow.method, let url = flow.copyableURL else { return nil }
        let match = SavedRule.Match.exact(method: method, url: url)
        guard MapRemoteOrigin.source(for: match) != nil else { return nil }
        let title = executable ?? "Any App"
        for rule in capture.savedRules where rule.matchesWebScope(executable: executable)
            && rule.match.matchesExactly(method: method, url: url) {
            if case .mapRemote(let origin, let path) = rule.action {
                return MapRemoteDraft(id: rule.id, app: nil, appTitle: title, port: nil, match: match,
                                      destination: origin.url, destinationPath: path?.escaped ?? "", enabled: rule.enabled,
                                      executablePath: executable)
            }
        }
        return MapRemoteDraft(app: nil, appTitle: title, port: nil, match: match, executablePath: executable)
    }

    private func openMock(for flow: TrafficFlow, scoped: FlowRuleContext?, executable: String? = nil) {
        guard mockTask == nil, transitionsAvailable else { return }
        mockTask = Task { @MainActor in
            defer { mockTask = nil }
            do {
                try Task.checkCancellation()
                let draft = try await capture.prepareMock(flow: flow, app: scoped?.app,
                                                          appTitle: scoped?.appTitle ?? executable ?? "Any App",
                                                          executablePath: executable)
                guard !Task.isCancelled else {
                    try? draft.staged?.cancel()
                    return
                }
                sheets.present(.mock(draft))
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { alerts.present(.mockFailed(error.localizedDescription)) }
            }
        }
    }

    private func openWebBreakpoint(method: String, url: String, executable: String?, phase: PausePhase) {
        let existing = capture.savedRules.filter { rule in
            guard rule.conditions == nil, rule.matchesWebScope(executable: executable), case .breakpoint = rule.action else { return false }
            return rule.match.matches(method: method, url: url)
        }.max { $0.match.priority < $1.match.priority }
        let match = SavedRule.Match.exact(method: method, url: url)
        let action = SavedRule.Action.breakpoint(phases: [phase])
        var draft = existing ?? executable.map { SavedRule(executablePath: $0, match: match, action: action) }
            ?? SavedRule(anyAppMatch: match, action: action)
        if case .breakpoint(var phases) = draft.action, !phases.contains(phase) {
            phases.append(phase)
            draft.action = .breakpoint(phases: phases)
        }
        draft.enabled = true
        sheets.present(.breakpointRule(draft))
    }

    private func webSocketControls(for flow: TrafficFlow) -> WebSocketControls? {
        guard flow.webSocket?.ended == false, !offlineOnly, let url = flow.copyableURL,
              let engine = capture.engineControl, engine.session == store.sessionID,
              capture.currentPolicy?.paused == false else { return nil }
        let id = flow.id
        let revision = store.selectionRevision
        return WebSocketControls(engine: engine, flowID: id, url: url) { [capture] in
            capture.engineControl === engine && capture.store.sessionID == engine.session &&
                capture.currentPolicy?.paused == false && capture.store.selectionRevision == revision &&
                capture.store.selected?.id == id &&
                capture.store.selected?.webSocket?.ended == false
        }
    }

    func inspector(_ flow: TrafficFlow, showingContent: Bool) -> some View {
        var mock: (() -> Void)?
        var anyAppMock: (() -> Void)?
        var executableMock: (() -> Void)?
        var issue: String?
        var seedBreakpoint: ((PausePhase) -> Void)?
        var seedAnyAppRequestBreakpoint: (() -> Void)?
        var seedAnyAppResponseBreakpoint: (() -> Void)?
        var seedExecutableRequestBreakpoint: (() -> Void)?
        var seedExecutableResponseBreakpoint: (() -> Void)?
        let development = FlowRuleContext(flow: flow, evidence: flow.developmentMock, capture: capture)
        let scoped = development?.granted == true ? development : nil
        if let scoped, scoped.methodComplete {
            seedBreakpoint = { phase in
                let existing = scoped.matching(capture.savedRules).filter {
                    if case .breakpoint = $0.action { $0.conditions == nil } else { false }
                }.max { $0.match.priority < $1.match.priority }
                var draft = existing ?? SavedRule(app: scoped.app, localhostPort: scoped.localhostPort,
                                                  match: scoped.match, action: .breakpoint(phases: [phase]))
                if case .breakpoint(var phases) = draft.action, !phases.contains(phase) {
                    phases.append(phase)
                    draft.action = .breakpoint(phases: phases)
                }
                draft.enabled = true
                sheets.present(.breakpointRule(draft))
            }
        }
        let anyAppSession = capture.canEnableWebRules ? store.sessionID : nil
        let executable = flow.ruleExecutablePath(in: anyAppSession)
        let anyAppRequest = flow.canSeedAnyAppBreakpoint(.request, in: anyAppSession)
        let anyAppResponse = flow.canSeedAnyAppBreakpoint(.response, in: anyAppSession)
        if anyAppRequest || anyAppResponse, !flow.methodTruncated, let method = flow.method, let url = flow.copyableURL {
            if anyAppRequest {
                seedAnyAppRequestBreakpoint = { openWebBreakpoint(method: method, url: url, executable: nil, phase: .request) }
                if let executable {
                    seedExecutableRequestBreakpoint = {
                        openWebBreakpoint(method: method, url: url, executable: executable, phase: .request)
                    }
                }
            }
            if anyAppResponse {
                seedAnyAppResponseBreakpoint = { openWebBreakpoint(method: method, url: url, executable: nil, phase: .response) }
                if let executable {
                    seedExecutableResponseBreakpoint = {
                        openWebBreakpoint(method: method, url: url, executable: executable, phase: .response)
                    }
                }
            }
        }
        let canMockAnyApp = anyAppRequest && flow.status != nil
        if scoped != nil || canMockAnyApp {
            mock = { openMock(for: flow, scoped: scoped) }
            if scoped != nil && canMockAnyApp { anyAppMock = { openMock(for: flow, scoped: nil) } }
            if canMockAnyApp, let executable { executableMock = { openMock(for: flow, scoped: nil, executable: executable) } }
            if capture.preparingMock {
                issue = "Preparing mock body…"
            }
        } else if development != nil {
            mock = {}
            issue = "Approve this development app’s capture access before saving a mock."
        }
        let spool = store.bodySpool(for: flow)
        let hold = holds.first { $0.id.flow == flow.id }
        let presentation = store.presentationID
        let createRewrite: (() -> Void)? = presentation.flatMap {
            let reference = ResponseReference(presentationID: $0, flowID: flow.id)
            guard canCreateRewrite(for: reference) else { return nil }
            return { self.createRewrite(for: reference) }
        }
        let createSimulation: (() -> Void)? = presentation.flatMap {
            let reference = ResponseReference(presentationID: $0, flowID: flow.id)
            guard simulationDraft(for: reference) != nil else { return nil }
            return { self.createSimulation(for: reference) }
        }
        let traceAction: ((String) -> Void)? = store.selectedResponseReference.flatMap { source in
            guard showingContent, source.flowID == flow.id else { return nil }
            let revision = store.selectionRevision
            return { selection in
                guard store.selectionRevision == revision else { return }
                store.traceValue(selection, from: source)
            }
        }
        let noteTarget = store.noteTarget(for: flow.id)
        let streamSelection = store.selectionRevision
        return TrafficInspector(flow: flow, target: store.target ?? flow.origin, showingContent: showingContent,
                                presentationID: presentation, fieldSearchIsCurrent: {
                                    guard store.presentationID == presentation, let selected = store.selected,
                                          selected.id == flow.id else { return false }
                                    return JSONFieldAvailability.sameRepresentation(flow.response, selected.response)
                                },
                                graphQLIsCurrent: { job in
                                    guard store.presentationID == presentation, let selected = store.selected,
                                          selected.id == flow.id else { return false }
                                    return job == GraphQLHTTP.Job(flow: selected, spool: store.bodySpool(for: selected),
                                                                 availability: store.completeBodies(for: selected))
                                },
                                multipartIsCurrent: { $0.isCurrent(in: store) },
                                noteLine: flow.importedFromHAR ? nil : FlowNoteLine(
                                    note: flow.note,
                                    enabled: noteTarget != nil && (noteEntryAvailable || noteDraft != nil),
                                    open: { button in
                                        if let noteTarget { beginEditingNote(noteTarget, from: button) }
                                    }),
                                editEnabled: canEditRequests,
                                edit: offlineOnly ? nil : { requestAction(.edit, flow.id) },
                                copyRequest: { requestAction(.curl, flow.id) },
                                loadingRequest: requestTask != nil,
                                mock: mock, mockProblem: issue, anyAppMock: anyAppMock, executableMock: executableMock,
                                seedBreakpoint: seedBreakpoint, seedAnyAppRequestBreakpoint: seedAnyAppRequestBreakpoint,
                                seedAnyAppResponseBreakpoint: seedAnyAppResponseBreakpoint,
                                seedExecutableRequestBreakpoint: seedExecutableRequestBreakpoint,
                                seedExecutableResponseBreakpoint: seedExecutableResponseBreakpoint,
                                createRewrite: createRewrite,
                                createSimulation: createSimulation,
                                showBreakpoint: hold.map { hold in { showBreakpoints(hold.id) } },
                                original: flow.replayOf.map { id in { store.selectOriginal(id) } },
                                comparison: ResponseComparison(replay: flow, in: store),
                                comparisonParentSize: { comparisonParentSize },
                                showParcelClue: capture.isParcelSample && !parcelGuideHidden && slipOpened && !parcelDelivered,
                                guideComparisonRequest: compareSampleRequest,
                                didCompare: capture.isParcelSample ? { parcelDelivered = true } : nil,
                                completeBodies: store.completeBodies(for: flow), bodies: spool,
                                saveBody: spool == nil ? nil : { side in saveBody(flow, side) },
                                savingBody: bodySave != nil, live: store.sessionID != nil,
                                tunnelHTTPS: tunnelHTTPSActions(for: flow),
                                tunnelInspection: tunnelInspectionActions(for: flow),
                                webSocketControls: showingContent ? webSocketControls(for: flow) : nil,
                                requestSearchMatch: store.selectedBodyMatch?.request,
                                responseSearchMatch: store.selectedBodyMatch?.response,
                                bodySearchTerms: store.query.fullBodyTerms,
                                traceValue: traceAction, traceDestination: store.valueTrace?.destination,
                                streamHistory: store.mountedStream?.flowID == flow.id ? store.mountedStream?.history : nil,
                                streamSelectionRevision: streamSelection,
                                streamReadIsCurrent: { request in
                                    store.streamReadIsCurrent(request, presentation: presentation,
                                                              selection: streamSelection, spoolID: spool?.id)
                                })
            .defaultAppStorage(options.preview ? UserDefaults(suiteName: "com.hedworth.Mitten.SidebarPreview")! : .standard)
            // Per presentation too: a new capture or file can reuse a flow ID.
            .id("\(presentation ?? "")/\(flow.id)")
    }
}
