#if DEBUG
import AppKit
import SwiftUI

/// Debug preview seeding, driven by the --preview launch flags.
extension TrafficWindow {
    var savedRulesPreview: SavedRuleList.Fixture? {
        guard options.preview else { return nil }
        if groupPreviewRequested { return PreviewFixture.ruleGroupsPreview }
        if PreviewFlags.launch.contains("--attempt-fixture") { return PreviewFixture.attemptRules }
        if PreviewFlags.launch.contains("--many-rules") { return PreviewFixture.savedRules }
        if PreviewFlags.launch.contains("--simulation-fixture") { return PreviewFixture.simulationRules }
        if PreviewFlags.launch.contains("--saved-rules") { return PreviewFixture.rewriteRules }
        return nil
    }

    private var groupPreviewRequested: Bool {
        ["--group-manager-preview", "--group-editor-preview", "--group-review-preview",
         "--group-stale-preview"].contains(where: PreviewFlags.launch.contains)
    }

    var previewSimulationActive: Bool {
        previewLive && !previewSimulationStopped &&
            (PreviewFlags.launch.contains("--simulation-fixture") || PreviewFlags.launch.contains("--attempt-fixture"))
    }

    /// Seeds a preview window from its launch flags.
    func seedPreview() async {
        if options.preview {
            if PreviewFlags.launch.contains("--client-consent-preview") || PreviewFlags.launch.contains("--websocket-consent-preview") {
                openParcelSample(rememberFirstUse: false)
                if capture.isParcelSample { sheets.present(.cliAccess(.clientSetupPreview)) }
                return
            }
            if options.parcelSamplePreview {
                openParcelSample(rememberFirstUse: false)
                if capture.isParcelSample, options.redactedReportPreview || options.redactedReportViewer {
                    previewRedactedReport()
                    return
                }
                if capture.isParcelSample, PreviewFlags.launch.contains("--compare-requests")
                    || PreviewFlags.launch.contains("--compare-response") {
                    store.selectedID = store.order.last
                }
                if capture.isParcelSample, PreviewFlags.launch.contains("--cli-access-preview"),
                   let request = CLIAccessSheet.Request.offered(in: capture, allowsControl: false) {
                    sheets.present(.cliAccess(request))
                }
                return
            }
            let window = capture.windowGeneration
            let session = options.busy ? UUID().uuidString : PreviewFixture.session
            if !options.empty {
                let scratch = options.busy ? BusyPreview.scratchDirectory(ProcessInfo.processInfo.environment) : nil
                let root = scratch?.appendingPathComponent("Spool/Bodies", isDirectory: true) ?? BodySpoolPolicy.root
                let spool = try? BodySpool(root: root, id: UUID().uuidString)
                await PreviewFixture.seedWithBodies(store, bodies: spool,
                                                    headerFixture: options.headerFixture, session: session)
                guard !Task.isCancelled, capture.windowGeneration == window else { return }
                previewLive = options.startupPanelPreview == nil
                previewPaused = options.paused
            }
            let arguments = PreviewFlags.launch
            let conditions = PreviewFixture.requestConditions
            if arguments.contains("--java-trust-preview") {
                sheets.present(.certificate(.javaTrust))
            }
            if arguments.contains("--system-traffic-preview"), !options.empty {
                let service = FlowEvent(sessionID: session, type: .response, flowID: "parcel-service",
                                        method: "GET", url: "https://sync.parcel.test/status", status: 200,
                                        response: .init(headers: [Header("Content-Type", "application/json")]),
                                        origin: .init(pid: 818, path: "/usr/libexec/nsurlsessiond"))
                store.apply([.event(service)], from: session)
            }
            if arguments.contains("--tunnel-preview") || options.busy {
                PreviewTunnels.seed(store, fallbackSession: options.busy ? session : PreviewTunnels.session)
                previewLive = options.startupPanelPreview == nil
                previewPaused = options.paused
            }
            if arguments.contains("--multipart-fixture") {
                await PreviewFixture.seedMultipart(store, retain: true)
                guard !Task.isCancelled, capture.windowGeneration == window else { return }
                if arguments.contains("--saved-fixture") {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Parcel-Multipart-\(UUID().uuidString).mitten")
                    defer { try? FileManager.default.removeItem(at: url) }
                    do {
                        try await capture.saveCapture(to: url, includingBodies: !arguments.contains("--without-bodies"))
                        capture.closeWindow()
                        try await capture.openCapture(from: url)
                        previewLive = false
                    } catch { alerts.present(.file(error.localizedDescription)) }
                }
            }
            if arguments.contains("--rule-decisions"), !options.empty {
                PreviewFixture.seedRuleDecisions(store, session: session)
            }
            if arguments.contains("--rewrite-editor") || arguments.contains("--saved-rules") {
                PreviewFixture.seedRewriteSample(store, session: session)
            }
            if arguments.contains("--rewrite-evidence"), !options.empty {
                PreviewFixture.seedRewriteEvidence(store, session: session)
            }
            if !options.empty && (arguments.contains("--simulation-fixture") || arguments.contains("--simulation-editor")) {
                PreviewFixture.seedSimulation(store, session: session)
            }
            if arguments.contains("--graphql-fixture") {
                PreviewFixture.seedGraphQL(store)
            } else if arguments.contains("--graphql-ws-fixture") {
                PreviewFixture.seedGraphQLSubscription(store)
            } else if arguments.contains("--trace-fixture") {
                PreviewFixture.seedTrace(store)
                if let trace = store.valueTrace {
                    await trace.task?.value
                    if let hits = trace.result?.hits, !hits.isEmpty {
                        trace.open(arguments.contains("--trace-message") ? hits.count - 1 : 0, in: store)
                    }
                }
            } else if arguments.contains("--websocket-fixture") {
                PreviewFixture.seedWebSocket(store, closed: arguments.contains("--websocket-closed"))
                if arguments.contains("--websocket-eviction") {
                    await PreviewFixture.playWebSocketEviction(in: store)
                    guard !Task.isCancelled, capture.windowGeneration == window else { return }
                }
            }
            if arguments.contains("--stream-fixture") || arguments.contains("--ndjson-fixture") {
                await PreviewFixture.seedStream(store, format: arguments.contains("--ndjson-fixture") ? .ndjson : .sse,
                                          interrupted: arguments.contains("--stream-interrupted"),
                                          stored: arguments.contains("--stream-stored"))
                guard !Task.isCancelled, capture.windowGeneration == window else { return }
            }
            if let selected = arguments.value(after: "--select") {
                store.selectedID = selected
            }
            if arguments.contains("--saved-fixture") && !arguments.contains("--multipart-fixture") {
                do {
                    let url = try PreviewFixture.savedCapture(store)
                    defer { try? FileManager.default.removeItem(at: url) }
                    capture.closeWindow()
                    try await capture.openCapture(from: url)
                    previewLive = false
                } catch { alerts.present(.file(error.localizedDescription)) }
            }
            if arguments.contains("--baseline-fixture") || arguments.contains("--compare-baseline") {
                if !options.busy {
                    PreviewFixture.seedComparison(store, partial: arguments.contains("--partial-baseline"),
                                                  requests: arguments.contains("--compare-requests"),
                                                  json: arguments.contains("--compare-json"))
                    store.selectedID = PreviewFixture.comparisonPreviewID
                }
                if arguments.contains("--compare-baseline"), let presentation = store.presentationID {
                    // parcel-0 exceeds the comparison limit. Use the next complete JSON reply
                    // to exercise a real diff until the busy fixture evicts the baseline.
                    let busyBaseline = arguments.contains("--compare-json") ? "parcel-1" : "parcel-0"
                    let baseline = options.busy ? busyBaseline : PreviewFixture.baselinePreviewID
                    performResponseBaselineAction(.mark, for: ResponseReference(presentationID: presentation, flowID: baseline))
                    performResponseBaselineAction(.compare, for: store.selectedResponseReference)
                }
            }
            // Open the requested pair before asynchronous body search can hide its selection.
            if let query = arguments.value(after: "--traffic-filter") {
                store.setFilter(query)
            }
            if arguments.contains("--timing-fixture"), !options.empty {
                PreviewFixture.seedTiming(store, selected: arguments.value(after: "--select"))
            } else if arguments.contains("--attempt-fixture"), !options.empty {
                PreviewFixture.seedAttempts(store, session: session, selected: arguments.value(after: "--select"))
                if arguments.contains("--attempt-editor"), let rule = PreviewFixture.attemptRules.saved.first,
                   var draft = NetworkSimulationDraft(rule: rule) {
                    draft.conditions = conditions
                    sheets.present(.simulationRule(draft))
                }
            }
            if arguments.contains("--mock-editor"), let flow = store.selected {
                let anyApp = arguments.contains("--any-app")
                if var draft = try? SavedMockDraft(flow: flow, app: anyApp ? nil : PreviewFixture.target.appIdentity,
                                                   appTitle: anyApp ? "Any App" : PreviewFixture.target.name) {
                    if arguments.contains("--host-pattern") {
                        draft.target.isPattern = true
                        draft.target.host = "*.parcel.test"
                    }
                    draft.conditions = conditions
                    sheets.present(.mock(draft))
                }
            }
            if arguments.contains("--map-remote-editor") {
                let anyApp = arguments.contains("--any-app")
                let source = anyApp ? "https://api.parcel.test" : "http://localhost:31005"
                var draft = MapRemoteDraft(app: anyApp ? nil : PreviewFixture.target.appIdentity ?? "bundle:fixture",
                                           appTitle: anyApp ? "Any App" : PreviewFixture.target.name,
                                           port: anyApp ? nil : 31005,
                                           match: .exact(method: "POST", url: "\(source)/v1/orders?escape=%2F"),
                                           destination: "https://localhost:41005",
                                           destinationPath: "/dev/a%2Fb/%3f/%23/%25/%C3%A9/")
                if arguments.contains("--host-pattern") {
                    draft.target.isPattern = true
                    if anyApp { draft.target.host = "*.parcel.test" }
                    draft.target.path = "/v1/*"
                    draft.destinationPath = ""
                    if arguments.contains("--map-overlap") { draft.destination = source }
                    if arguments.contains("--map-cleartext") { draft.destination = "http://localhost:41005" }
                }
                sheets.present(.mapRemote(draft))
            }
            if arguments.contains("--rewrite-editor"), let flow = store.flows[PreviewFixture.rewriteSampleID] {
                let kind = arguments.value(after: "--rewrite-editor").flatMap(RewriteEdit.Kind.init(rawValue:)) ?? .json
                let request = kind == .query || (kind != .status && arguments.contains("--rewrite-request"))
                let edit = PreviewFixture.rewriteEdit(kind: kind, phase: request ? .request : .response)
                let match: SavedRule.Match = arguments.contains("--host-pattern")
                    ? .pattern(method: "POST", scheme: .https, host: "api.parcel.test", path: "/v1/*")
                    : .exact(method: "POST", url: PreviewFixture.rewriteSampleURL)
                let sample = RewriteRuleDraft.Sample(flow: flow, in: store)
                var draft = RewriteRuleDraft(sample: sample, match: match, edit: edit,
                                             preferExecutable: !arguments.contains("--any-app"))
                draft.conditions = conditions
                sheets.present(.rewriteRule(draft))
            }
            if arguments.contains("--simulation-editor"), let flow = store.flows[PreviewFixture.simulationSampleID],
               var draft = NetworkSimulationDraft(flow: flow, session: session) {
                draft.conditions = conditions
                sheets.present(.simulationRule(draft))
            }
            if options.compose { sheets.present(.replay(ReplayDraft())) }
            if arguments.contains("--saved-rules") || groupPreviewRequested { sheets.present(.rules) }
            if arguments.contains("--watch-ports") { sheets.present(.watchPorts) }
            if arguments.contains("--header-column-sheet") { sheets.present(.customColumn(headerPreference.columns.last)) }
            if arguments.contains("--certificate-setup") { sheets.present(.certificate(.setup)) }
            if arguments.contains("--public-certificate") { sheets.present(.certificate(.publicOnly)) }
            if arguments.contains("--local-project-setup") {
                sheets.present(.project(.setup(window: capture.windowGeneration, instance: UUID())))
            }
            if arguments.contains("--local-project-details") {
                sheets.present(.project(.details(LocalProjectDetails(
                    id: "preview", name: "Parcel API", proxyHost: "host.docker.internal", port: 9091,
                    origins: ["http://parcel-api:8080", "https://parcel-api:8443"],
                    file: URL(fileURLWithPath: "/tmp/mitten-preview-client.properties")))))
            }
            if arguments.contains("--flow-note"), let id = store.selectedID, let target = store.noteTarget(for: id),
               let window = launch.inspectorWindow {
                let editor = FlowNoteEditor(text: "Retry after the warehouse import finishes.", parent: sheetParent) { _ in }
                noteDraft = NoteDraft(window: capture.windowGeneration, target: target, editor: editor)
                window.beginSheet(editor.window) { _ in noteDraft = nil }
            }
            if arguments.contains("--breakpoint-rule"), let flow = store.selected {
                let match: SavedRule.Match = arguments.contains("--host-pattern")
                    ? .pattern(method: "GET", scheme: .https, host: "*.parcel.test", path: "/v1/*")
                    : .exact(method: flow.method ?? "POST", url: flow.url ?? "")
                let phase: PausePhase = arguments.contains("--breakpoint-response") ? .response : .request
                let action = SavedRule.Action.breakpoint(phases: [phase])
                var rule = arguments.contains("--any-app")
                    ? SavedRule(anyAppMatch: match, action: action)
                    : SavedRule(app: PreviewFixture.target.appIdentity ?? "bundle:fixture", match: match, action: action)
                if arguments.contains("--app-path") {
                    rule = SavedRule(executablePath: "/Applications/Parcel.app/Contents/MacOS/Parcel",
                                     match: match, action: action)
                }
                rule.enabled = true
                rule.conditions = conditions
                sheets.present(.breakpointRule(rule))
            }
            if arguments.contains("--breakpoints") || arguments.contains("--breakpoints-empty"),
               let flow = store.selected {
                previewHolds = arguments.contains("--breakpoints-empty") ? [] : PreviewFixture.breakpointHolds(flow)
                showBreakpoints(arguments.contains("--breakpoint-response") ? previewHolds.last?.id : previewHolds.first?.id)
            }
            if arguments.contains("--scope-cycle") { await PreviewFixture.cycleScopes(in: store) }
            if options.busy && previewLive && !previewPaused && store.sessionID == session && !Task.isCancelled {
                if options.redactedReportPreview || options.redactedReportViewer { previewRedactedReport() }
                busyPreviewRun = session
            } else if options.headerFixture {
                await PreviewFixture.playHeaderFixture(into: store)
            }
        }
    }

    private func previewRedactedReport() {
        guard let flows = RedactedReportCommands.snapshot(.filtered, in: store) else { return }
        presentReportProjection(flows, scope: .filtered, isPreview: !options.redactedReportViewer)
    }

    func runBusyPreview(_ id: String) async {
        let window = capture.windowGeneration
        let process = ProcessInfo.processInfo
        let ledger = process.environment["MITTEN_BUSY_LEDGER"].map { URL(fileURLWithPath: $0) }
            ?? (BusyPreview.scratchDirectory(process.environment) ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("mitten-busy-\(id).json")
        let workload = BusyPreview.parcel(id: id, bodies: store.bodies, allApps: store.target == nil,
                                          headerFixture: options.headerFixture, arguments: process.arguments,
                                          environment: process.environment)
        let bench = BusyBench.config.map { BusyBench.Run($0, store: store, window: launch.inspectorWindow) }
        bench?.seed(session: id)
        if let bench, bench.config.idle {
            await bench.idle()
            return
        }
        bench?.start()
        let issue: String?
        do {
            let receipt = try await BusyPreview.run(in: store, id: id, workload: workload, ledgerURL: ledger,
                                                   diagnostics: BusyPreview.diagnosticsEnabled(arguments: process.arguments,
                                                                                               environment: process.environment))
            let totals = receipt.retention
            let summary = "Busy socket fixture \(receipt.outcome.rawValue) run=\(id) pid=\(receipt.pid) seconds=\(receipt.seconds ?? 0)"
                + " with \(totals.rows) rows, \(totals.previewBytes) preview bytes, \(totals.evicted) evictions,"
                + " \(totals.storedBytes) stored body bytes, \(totals.releasedBodies) released bodies,"
                + " and selection \(totals.selection ?? "none"). Ledger \(ledger.path)\n"
            FileHandle.standardOutput.write(Data(summary.utf8))
            await bench?.finish(ledger: ledger)
            issue = receipt.outcome.issue
        } catch is CancellationError {
            return
        } catch {
            let message = "Busy preview could not open its socket or write its run ledger."
            FileHandle.standardError.write(Data("\(message) Run \(id): \(error.localizedDescription)\n".utf8))
            issue = message
        }
        guard busyPreviewRun == id, capture.windowGeneration == window, store.presentationID == id else { return }
        previewLive = false
        previewPaused = false
        busyPreviewIssue = issue
    }
}

extension PreviewFixture {
    static let simulationSampleID = "parcel-simulated-upload"
    static let simulationURL = "https://api.parcel.test/v1/orders/17/label"

    static let simulationRules: SavedRuleList.Fixture = {
        var shaped = SavedRule(executablePath: parcelPath, match: .exact(method: "POST", url: simulationURL),
                               action: .simulation(NetworkSimulationPreset.poorWiFi.simulation))
        shaped.enabled = true
        let offline = SavedRule(anyAppMatch: .pattern(scheme: .https, host: "labels.parcel.test", path: "/*"),
                                action: .simulation(NetworkSimulationPreset.offline.simulation))
        return SavedRuleList.Fixture(saved: [shaped, offline], active: [shaped])
    }()

    @MainActor
    static func seedSimulation(_ store: FlowStore, session: String) {
        guard store.sessionID == session, let rule = simulationRules.active.first else { return }
        let decision = RuleDecision(id: rule.id, scope: .executable, match: .exactURL, action: .simulation,
                                    phase: .request, outcome: .simulated)
        let request = FlowEvent(sessionID: session, type: .request, flowID: simulationSampleID,
                                method: "POST", url: simulationURL, started: 1072,
                                request: .init(headers: [Header("Content-Type", "application/pdf")],
                                               body: .init(kind: .unavailable, byteCount: 262_144)),
                                anyAppSimulationEligible: true, ruleExecutablePath: parcelPath,
                                ruleDecision: .init(decision),
                                simulationEvidence: rule.action.simulation.map(NetworkSimulation.EventField.init),
                                origin: .init(pid: target.pid, path: parcelPath))
        let response = FlowEvent(sessionID: session, type: .response, flowID: simulationSampleID, ended: 1076.8,
                                 status: 201, statusReason: "Created",
                                 response: .init(headers: [Header("Content-Length", "0")]))
        store.apply([.event(request), .event(response)], from: session)
        store.selectedID = simulationSampleID
    }

    static let rewriteSampleID = "parcel-rewrite-example"
    static let rewriteSampleURL = "https://api.parcel.test/v1/orders?mode=standard"

    @MainActor
    static func seedRewriteSample(_ store: FlowStore, session: String) {
        guard store.sessionID == session else { return }
        let text = #"{"features":{"express":false,"weekend":true},"order":17}"#
        let message = MessageSnapshot(headers: [Header("Content-Type", "application/json"),
                                                Header("X-Parcel-Mode", "standard")],
                                      body: .init(kind: .text, text: text, truncated: false, mime: "application/json",
                                                  byteCount: text.utf8.count, replayUTF8: true))
        let event = FlowEvent(sessionID: session, type: .response, flowID: rewriteSampleID,
                              method: "POST", url: rewriteSampleURL, started: 1070, ended: 1070.12,
                              status: 201, statusReason: "Created", request: message, response: message,
                              anyAppMockEligible: true, anyAppResponseBreakpointEligible: true,
                              ruleExecutablePath: parcelPath, origin: .init(pid: target.pid, path: parcelPath))
        store.apply([.event(event)], from: session)
        store.selectedID = rewriteSampleID
    }

    static func rewriteEdit(kind: RewriteEdit.Kind, phase: PausePhase) -> RewriteEdit {
        let field: (name: String, value: String) = switch kind {
        case .header: ("X-Parcel-Mode", "express")
        case .query: ("mode", "express")
        case .json: ("/features", #"{"express":true,"weekend":true}"#)
        case .status: ("", "503")
        }
        return RewriteEdit(phase: phase, kind: kind, name: field.name, value: field.value, remove: false)
    }

    static var requestConditions: RuleConditions? {
        guard PreviewFlags.launch.contains("--conditions-fixture") else { return nil }
        return RuleConditions(mode: .all, items: [
            .init(source: .header, name: "X-Environment", comparison: .equals, value: "staging"),
            .init(source: .query, name: "region", comparison: .equals, value: "eu"),
            .init(source: .json, name: "$.quantity", comparison: .greaterThan, value: "100")
        ])
    }

    static let rewriteRules: SavedRuleList.Fixture = {
        let exact = SavedRule(executablePath: parcelPath, match: .exact(method: "POST", url: rewriteSampleURL),
                              action: .rewrite(rewriteEdit(kind: .json, phase: .response)))
        var pattern = SavedRule(anyAppMatch: .pattern(method: "POST", scheme: .https,
                                                     host: "api.parcel.test", path: "/v1/*"),
                                action: .rewrite(rewriteEdit(kind: .header, phase: .request)))
        pattern.enabled = true
        pattern.conditions = requestConditions
        return SavedRuleList.Fixture(saved: [exact, pattern], active: [pattern])
    }()


    /// Display-only group reviews deliberately include earlier engine versions, several forwarding scopes
    /// and a dangling member. They never manufacture a session-owned review token.
    static let ruleGroupsPreview = ruleGroups(PreviewFlags.launch)

    private static func ruleGroups(_ arguments: PreviewFlags) -> SavedRuleList.Fixture {
        let long = arguments.contains("--group-long-targets")
        let sourcePath = long
            ? "/v1/orders/" + String(repeating: "warehouse-import/express%2Fservice/previous-deliveries/", count: 4) + "label-history/*"
            : "/v1/orders/*"
        let destinationPath = MapRemotePath(long
            ? "/dev/a%2Fb/%3f/%23/%25/%C3%A9/" + String(repeating: "warehouse-import/previous-deliveries/label-history/", count: 4) + "processing/confirmation"
            : "/dev/a%2Fb/%3f/%23/")!
        let anyApp = SavedRule(id: UUID(uuidString: "50415220-454C-4000-8000-000000000000")!,
                               anyAppMatch: .pattern(host: "*.parcel.test", path: sourcePath),
                               action: .mapRemote(origin: MapRemoteOrigin("http://delivery-preview.example.test")!,
                                                  destinationPath: destinationPath))
        let local = SavedRule(id: UUID(uuidString: "50415221-454C-4000-8000-000000000000")!,
                              app: target.appIdentity ?? "bundle:fixture", localhostPort: 31005,
                              match: .pattern(method: "POST", scheme: .http, host: "localhost", port: 31005, path: "/v1/*"),
                              action: .mapRemote(origin: MapRemoteOrigin("https://localhost:41005")!))
        let executable = SavedRule(id: UUID(uuidString: "50415222-454C-4000-8000-000000000000")!,
                                   executablePath: long ? "/Applications/Parcel Delivery and Warehouse Management.app/Contents/MacOS/Parcel Development Preview" : parcelPath,
                                   match: .pattern(method: "GET", scheme: .https, host: "labels.parcel.test", path: "/v1/*"),
                                   action: .mapRemote(origin: MapRemoteOrigin("https://label-preview.example.test")!))
        var retainedMap = SavedRule(id: UUID(uuidString: "50415223-454C-4000-8000-000000000000")!,
                                    anyAppMatch: .pattern(method: "GET", scheme: .https, host: "reports.parcel.test", path: "/*"),
                                    action: .mapRemote(origin: MapRemoteOrigin("https://report-preview.example.test")!))
        retainedMap.enabled = true
        let emptyLibrary = arguments.contains("--group-empty-library")
        let saved = emptyLibrary ? [] : savedRules.saved + [anyApp, local, executable, retainedMap]
        let active = emptyLibrary ? [] : savedRules.active + [retainedMap]
        let failing = SavedRuleGroup(id: UUID(uuidString: "50415230-454C-4000-8000-000000000000")!,
                                     name: "Failing", memberIDs: Set((Array(saved.prefix(7)) + Array(saved.suffix(5))).map(\.id)))
        let healthy = SavedRuleGroup(id: UUID(uuidString: "50415231-454C-4000-8000-000000000000")!,
                                     name: "Healthy", memberIDs: [])
        let missingID = UUID(uuidString: "50415299-454C-4000-8000-000000000000")!
        let missing = SavedRuleGroup(id: UUID(uuidString: "50415232-454C-4000-8000-000000000000")!,
                                     name: "Warehouse import", memberIDs: Set(saved.prefix(2).map(\.id)).union([missingID]))
        let longName = SavedRuleGroup(id: UUID(uuidString: "50415233-454C-4000-8000-000000000000")!,
                                      name: "Delivery and warehouse import across all Parcel services", memberIDs: Set(saved.suffix(3).map(\.id)))
        let groups = arguments.contains("--group-no-groups") ? [] : emptyLibrary ? [healthy] : [healthy, failing, missing, longName]
        let chosen = arguments.contains("--group-healthy") || emptyLibrary ? healthy
            : arguments.contains("--group-missing-member") ? missing : failing
        let page: SavedRuleGroups.PreviewPage
        if arguments.contains("--group-editor-preview") {
            page = arguments.contains("--group-new") || emptyLibrary ? .newGroup : .editor(chosen.id)
        } else if arguments.contains("--group-stale-preview") {
            page = .staleReview(chosen.id)
        } else if arguments.contains("--group-review-preview") {
            page = .review(chosen.id)
        } else { page = .manager }

        // The preview uses fixture-only projections. The live session computes and validates its own review.
        let reviews = groups.map { group in
            let target = saved.filter { group.memberIDs.contains($0.id) }.map { rule in
                var selected = rule
                selected.enabled = true
                return selected
            }
            let enabled = Set(saved.filter(\.enabled).map(\.id))
            let targetID = Set(target.map(\.id))
            let unconfirmed = target.filter { next in
                guard let previous = active.first(where: { $0.id == next.id }) else { return true }
                return !SavedRuleConfirmation(saved: next, active: previous).isCurrent
            }
            let existingID = Set(saved.map(\.id))
            let blockers = group.memberIDs.subtracting(existingID).map { "Missing rule \(RuleDecision.shortID($0)). Edit the group to remove it." }
            let forwarding = target.filter { rule in
                guard case .pattern = rule.match, case .mapRemote = rule.action else { return false }
                return !enabled.contains(rule.id) || unconfirmed.contains { $0.id == rule.id }
            }
            return RuleGroupReview(id: UUID(), group: group, target: target,
                                   additions: target.filter { !enabled.contains($0.id) },
                                   removals: saved.filter { $0.enabled && !targetID.contains($0.id) },
                                   retained: target.filter { enabled.contains($0.id) },
                                   activeRemovals: active.filter { !targetID.contains($0.id) },
                                   activeUpdates: active.filter { previous in unconfirmed.contains { $0.id == previous.id } },
                                   unconfirmed: unconfirmed, blockers: blockers, forwardingReviews: forwarding)
        }
        return SavedRuleList.Fixture(saved: saved, active: active, groups: groups, groupPage: page,
                                     groupReviews: Dictionary(uniqueKeysWithValues: reviews.map { ($0.group.id, $0) }))
    }

    static let savedRules: SavedRuleList.Fixture = {
        func id(_ number: UInt8) -> UUID {
            UUID(uuid: (0x50, 0x41, 0x52, number, 0x45, 0x4c, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0))
        }
        func mock(_ number: UInt8, _ method: String, _ path: String, _ status: Int, delay: Int? = nil) -> SavedRule {
            let url = "https://api.parcel.test/v1\(path)"
            let reply = ResponseMock.Reply(status: status, headers: [], body: "", delayMs: delay)
            var rule = SavedRule(id: id(number), anyAppMatch: .exact(method: method, url: url), action: .mock(reply: reply))
            rule.enabled = true
            return rule
        }

        let mocks = [
            mock(1, "GET", "/orders", 200),
            mock(2, "POST", "/orders", 422),
            mock(3, "GET", "/shipments/17", 200, delay: 500),
            mock(4, "PATCH", "/shipments/17", 409),
            mock(5, "GET", "/labels/receipt", 404),
            mock(6, "DELETE", "/orders/17", 204),
            mock(7, "POST", "/rates/delivery", 503, delay: 1_200),
            mock(8, "GET", "/warehouses/stock", 200),
            mock(9, "GET", "/orders/17/items/42/history?include=shipmentTracking&expand=warehouseStock"
                 + "&source=parcel-rules-preview&includePreviousWarehouseLocations=true", 200),
        ]
        var paused = mock(10, "POST", "/returns", 201)
        paused.enabled = false
        var pattern = SavedRule(id: id(11), anyAppMatch: .pattern(method: "GET", scheme: .https,
                                                                  host: "*.parcel.test", path: "/v1/tracking/*"),
                                action: .mock(reply: .init(status: 429, headers: [Header("Retry-After", "60")], body: "")))
        pattern.enabled = true
        var breakpoint = SavedRule(id: id(12), executablePath: parcelPath,
                                   match: .exact(method: "POST", url: "https://api.parcel.test/v1/dispatch"),
                                   action: .breakpoint(phases: [.request, .response]))
        breakpoint.enabled = true
        let previous = mock(13, "GET", "/subscriptions/events", 200)
        let saved = mock(13, "GET", "/subscriptions/events", 503, delay: 1_000)
        return SavedRuleList.Fixture(saved: mocks + [paused, pattern, breakpoint, saved],
                                     active: mocks + [pattern, breakpoint, previous])
    }()
}
#endif
