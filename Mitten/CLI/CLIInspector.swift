import Foundation

/// One short-lived, user-approved view of a single presentation. Never pass a raw
/// flow, engine identifier, filename or grant to the terminal.
@MainActor
final class CLIInspector {
    static let journalCapacity = CLIReply.journalCapacity
    let offers = CLIOffers()
    private weak var capture: CaptureSession?
    private let presentation: String?
    private let live: Bool
    private let control: CLICaptureControl?
    var controlsCapture: Bool { control != nil }
    var controlledListenerPort: Int? { control?.context.listenerPort }
    private let saved: SavedSnapshot?
    var isSavedCapture: Bool { saved != nil || webSockets?.saved != nil }
    private var webSockets: CLIWebSocketGrant?
    var webSocketPermissions: CLIWebSocketPermissions? { webSockets?.permissions }
    private let setup: CLISetupGrant?
    let allowsClientChecks: Bool
    private var clientObservation: CLIClientObservation?
    private var usedClientRuns = Set<String>()
    var clientSetupOrigin: ClientSetup.Origin? { setup?.origin }
    var clientSetupRuntime: ClientSetup.Runtime? { setup?.runtime }
    var clientSetupPort: Int? { setup?.receipt.port }
    private let session = UUID().uuidString
    let host: String
    let allowsError: Bool
    let allowsRuleExplanation: Bool
    private let explanationContext: ExplanationContext?
    private let markedOrigin: CLIRunObservation.Origin?
    var runOrigin: String? { markedOrigin?.url }
    private var observation: CLIRunObservation?
    #if DEBUG
    var isDeliveringRunPrefixForTesting: Bool { observation?.isDeliveringPrefix == true }
    var recordedRowCountForTesting: Int { rows.count }
    func delayExpiryCleanupForTesting() { timer?.cancel() }
    #endif
    private let deadline: ContinuousClock.Instant
    private var timer: Task<Void, Never>?
    private var transport: CLITransport?
    private(set) var grantPath = ""
    private var tlsFailure: String?

    // An initially unclassified TCP row may later become an opaque TLS tunnel.
    private var pendingClassification = Set<String>()
    private var rows: [String: CLIRow] = [:]
    private var sources: [String: String] = [:]
    private var nextSequence = 1
    private var cursor = Int.random(in: 1...1_000_000_000)
    private var changes: [Change] = []

    private struct Change {
        let row: CLIRow
        let previous: CLIRow?
    }

    private struct ExplanationContext {
        let window: UUID
        weak var run: CaptureSession.Run?
    }

    private struct SavedSnapshot {
        let context: CaptureSession.SavedCLIContext
        let rows: [CLISavedRow]
        let byAlias: [String: CLISavedRow]
    }

    /// Read-only sharing of a live All Apps run. Agent-controlled captures never qualify.
    static func canExplain(in capture: CaptureSession) -> Bool {
        guard capture.canShareWithCLI, capture.phase == .live, capture.capturesApps,
              !capture.fileBusy, !capture.isParcelSample, let run = capture.run,
              !run.startedByCLI, run.project == nil, run.policy != nil else { return false }
        return true
    }

    static func canonicalHost(_ input: String) -> String? {
        guard input.utf8.count <= 254, input.utf8.allSatisfy({ $0 < 128 }), !input.contains("%") else { return nil }
        return AppIdentity.domainKey(input)
    }

    /// Scope is the requested HTTPS host (all ports), not the address of a server
    /// behind a reverse proxy. Reject ambiguous authority spellings.
    static func requestedHost(_ flow: TrafficFlow) -> String? {
        if let tunnel = flow.tunnel {
            guard flow.method == "TLS", let sni = tunnel.sni else { return nil }
            return canonicalHost(sni)
        }
        guard let url = flow.copyableURL, url.hasPrefix("https://") else { return nil }
        let authority = url.utf8.dropFirst(8).prefix(261).prefix { $0 != 47 && $0 != 63 && $0 != 35 }
        guard !authority.isEmpty, authority.count <= 260 else { return nil }
        let text = String(decoding: authority, as: UTF8.self)
        guard let parts = text.wholeMatch(of: #/(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9_.-]+)(?::([0-9]+))?/#) else { return nil }
        if let port = parts.2, Int(port).map({ (1...65535).contains($0) }) != true { return nil }
        return canonicalHost(String(parts.1))
    }

    static func start(capture: CaptureSession, host: String, allowsError: Bool,
                      allowsRuleExplanation: Bool = false,
                      lifetime: Duration = .seconds(300)) throws {
        guard let key = canonicalHost(host) else { throw CaptureFileError.changed }
        try start(capture: capture, host: key, allowsError: allowsError,
                  allowsRuleExplanation: allowsRuleExplanation, markedOrigin: nil, lifetime: lifetime)
    }

    static func startMarkedRuns(capture: CaptureSession, lifetime: Duration = .seconds(300)) throws {
        guard let origin = capture.cliRunOrigin, capture.run?.socket?.claimProjectReadiness() == true else {
            throw CaptureFileError.changed
        }
        try start(capture: capture, host: CLIRunObservation.Origin.host, allowsError: false, markedOrigin: origin,
                  lifetime: lifetime)
    }

    /// A distinct grant for one user-opened native snapshot. Never enables a
    /// legacy action or stores an alias-to-source relationship.
    static func startSaved(capture: CaptureSession, context: CaptureSession.SavedCLIContext,
                           host: String, lifetime: Duration = .seconds(300)) throws {
        guard capture.cliAccess == nil, capture.matchesSavedCLIContext(context),
              lifetime > .zero, lifetime <= .seconds(300),
              let host = CLISavedHost.canonical(host) else { throw CaptureFileError.changed }
        let rows = try CLISavedProjection.make(in: capture.store, host: host)
        guard capture.matchesSavedCLIContext(context) else { throw CaptureFileError.changed }
        let inspector = CLIInspector(capture: capture, presentation: context.presentation, host: host,
                                     allowsError: false, markedOrigin: nil, lifetime: lifetime,
                                     saved: SavedSnapshot(context: context, rows: rows,
                                                          byAlias: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })))
        try inspector.publish(in: capture)
    }

    private static func start(capture: CaptureSession, host: String, allowsError: Bool,
                              allowsRuleExplanation: Bool = false,
                              markedOrigin: CLIRunObservation.Origin?, lifetime: Duration) throws {
        guard capture.cliAccess == nil, let presentation = capture.store.presentationID,
              capture.canShareWithCLI,
              !allowsRuleExplanation || (markedOrigin == nil && canExplain(in: capture) &&
                                         lifetime > .zero && lifetime <= .seconds(300)) else {
            throw CaptureFileError.changed
        }
        let inspector = CLIInspector(capture: capture, presentation: presentation, host: host,
                                     allowsError: allowsError, allowsRuleExplanation: allowsRuleExplanation,
                                     markedOrigin: markedOrigin, lifetime: lifetime)
        try inspector.publish(in: capture)
        if !inspector.live {
            for id in capture.store.order {
                if let flow = capture.store.flows[id], requestedHost(flow) == host { inspector.record(flow) }
            }
        }
    }

    static func startControl(capture: CaptureSession, host: String, allowsError: Bool,
                             lifetime: Duration = .seconds(300)) throws {
        guard let context = capture.cliControlContext else { throw CaptureFileError.changed }
        try startControl(capture: capture, host: host, allowsError: allowsError, context: context,
                         replaceStoppedCapture: false, lifetime: lifetime)
    }

    static func startControl(capture: CaptureSession, host: String, allowsError: Bool,
                             context: CaptureSession.CLIControlContext, replaceStoppedCapture: Bool,
                             listenerPort: Int? = nil,
                             lifetime: Duration = .seconds(300)) throws {
        guard let key = canonicalHost(host), lifetime > .zero, lifetime <= .seconds(300),
              capture.canStartCLIControl(listenerPort: listenerPort),
              capture.cliControlContext == context, !context.requiresReplacement || replaceStoppedCapture else {
            throw CaptureFileError.changed
        }
        var approved = context
        approved.listenerPort = listenerPort
        let inspector = CLIInspector(capture: capture, presentation: context.presentation, host: key,
                                     allowsError: allowsError, markedOrigin: nil, lifetime: lifetime, control: approved)
        try inspector.publish(in: capture)
    }

    static func startClientSetup(capture: CaptureSession, origin: ClientSetup.Origin,
                                 runtime: ClientSetup.Runtime, allowsClientChecks: Bool = false,
                                 lifetime: Duration = .seconds(300)) throws {
        guard capture.cliAccess == nil, !capture.fileBusy, lifetime > .zero, lifetime <= .seconds(300),
              let setup = CLISetupGrant(capture: capture, origin: origin, runtime: runtime)
        else { throw CaptureFileError.changed }
        let inspector = CLIInspector(capture: capture, presentation: capture.store.presentationID,
                                     host: origin.host, allowsError: false, markedOrigin: nil,
                                     lifetime: lifetime, setup: setup, allowsClientChecks: allowsClientChecks)
        try inspector.publish(in: capture)
    }

    static func canShareWebSockets(in capture: CaptureSession) -> Bool {
        if capture.savedCLIContext != nil { return true }
        guard capture.canShareWithCLI, capture.phase == .live, let run = capture.run,
              !run.startedByCLI, run.project == nil, capture.currentPolicy != nil else { return false }
        return capture.capturesApps || capture.mode == .proxyListener
    }

    static func startWebSockets(capture: CaptureSession, host: String, permissions: CLIWebSocketPermissions,
                                lifetime: Duration = .seconds(300)) throws {
        guard capture.cliAccess == nil, canShareWebSockets(in: capture), let key = CLIWebSocketHost.canonical(host),
              let presentation = capture.store.presentationID, lifetime > .zero, lifetime <= .seconds(300),
              permissions.valid(saved: capture.savedCLIContext != nil) else { throw CaptureFileError.changed }
        let inspector = CLIInspector(capture: capture, presentation: presentation, host: key,
                                     allowsError: false, markedOrigin: nil, lifetime: lifetime)
        inspector.webSockets = CLIWebSocketGrant(capture: capture, host: key, permissions: permissions)
        try inspector.publish(in: capture)
    }

    func replyWebSocket(_ request: CLIWebSocketRequest) async -> CLIWebSocketReply {
        guard let webSockets else { return .init(error: "denied") }
        guard let capture, capture.cliAccess === self,
              capture.store.presentationID == presentation, webSockets.isCurrent(in: capture) else {
            revoke(afterCurrentDenial: true)
            return .init(error: "staleSession")
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { revoke(afterCurrentDenial: true); return .init(error: "expired") }
        guard request.isValid, !Task.isCancelled else { return .init(error: "invalidRequest") }
        let scope = CLIWebSocketScope(host: host, saved: isSavedCapture, permissions: webSockets.permissions,
                                      expiresIn: min(300, Int(remaining.components.seconds) + 1))
        let reply = await webSockets.reply(request, in: capture, scope: scope)
        let current = capture.cliAccess === self && webSockets.isCurrent(in: capture)
        guard current, ContinuousClock.now < deadline else {
            revoke(afterCurrentDenial: true)
            if request.action.receipt != nil { return .init(error: "unconfirmed") }
            return .init(error: current ? "expired" : "staleSession")
        }
        return reply
    }

    private func publish(in capture: CaptureSession) throws {
        let endpoint: CLITransport
        if webSockets != nil {
            endpoint = try CLITransport(webSocketHandler: { [weak self] request in
                guard let self else { return .init(error: "denied") }
                return await self.replyWebSocket(request)
            })
        } else if setup != nil {
            endpoint = try CLITransport(allowsClientChecks: allowsClientChecks, setupHandler: { [weak self] request in
                self?.replySetup(request) ?? CLISetupReply(error: "denied")
            })
        } else if isSavedCapture {
            endpoint = try CLITransport(savedHandler: { [weak self] request in
                self?.replySaved(request) ?? CLISavedReply(error: "denied")
            })
        } else {
            endpoint = try CLITransport { [weak self] request in
                self?.reply(request) ?? CLIReply(error: "denied")
            }
        }
        transport = endpoint
        grantPath = endpoint.grantPath
        capture.cliAccess = self
        capture.store.cliObserver = self
        timer = Task { [weak self, deadline] in
            do { try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous) } catch { return }
            self?.revoke()
        }
    }

    private init(capture: CaptureSession, presentation: String?, host: String, allowsError: Bool,
                 allowsRuleExplanation: Bool = false,
                 markedOrigin: CLIRunObservation.Origin?, lifetime: Duration,
                 control context: CaptureSession.CLIControlContext? = nil, saved: SavedSnapshot? = nil,
                 setup: CLISetupGrant? = nil, allowsClientChecks: Bool = false) {
        self.capture = capture
        self.presentation = presentation
        self.live = capture.phase == .live
        self.control = context.map(CLICaptureControl.init)
        self.saved = saved
        self.setup = setup
        self.allowsClientChecks = allowsClientChecks && setup != nil
        self.host = host
        self.allowsError = allowsError
        self.allowsRuleExplanation = allowsRuleExplanation
        self.explanationContext = allowsRuleExplanation ? capture.run.map {
            ExplanationContext(window: capture.windowGeneration, run: $0)
        } : nil
        self.markedOrigin = markedOrigin
        self.deadline = .now + lifetime
    }

    func revoke(afterCurrentDenial: Bool = false) {
        let owned = control?.run
        let capture = capture
        removeGrant(afterCurrentDenial: afterCurrentDenial)
        if let capture, let owned { capture.stopCLIControl(owned) }
    }

    func removeGrant(afterCurrentDenial: Bool = false) {
        transport?.stop(afterCurrentDenial: afterCurrentDenial)
        transport = nil
        webSockets?.stop()
        offers.invalidate()
        timer?.cancel()
        observation?.releaseInputFence()
        observation = nil
        clientObservation = nil
        usedClientRuns.removeAll()
        if let capture, capture.cliAccess === self {
            if capture.store.cliObserver === self { capture.store.cliObserver = nil }
            capture.cliAccess = nil
        }
    }

    func presentationEnded() {
        offers.invalidate()
        // CaptureSession has already cut off reads for a controlled stop/failure.
        if control?.keepsTerminalGrant != true { revoke() }
    }

    func stoppedContentChanged() {
        if isSavedCapture { revoke(); return }
        if let control, control.state == .ready || control.state == .starting { revoke() }
    }

    func noteTLSFailure(_ category: String, host candidate: String?) {
        if markedOrigin == nil, isInspectingLive, let candidate, Self.canonicalHost(candidate) == host,
           category == "clientTLS" || category == "serverTLS" { tlsFailure = category }
    }

    func noteInputLoss() {
        observation?.noteInputLoss()
        clientObservation?.lostInput()
    }

    func observe(_ flow: TrafficFlow, event: FlowEvent, inserted: Bool) {
        if isSavedCapture { revoke(); return }
        if webSockets != nil { return }
        if setup != nil {
            if let clientObservation, event.sessionID == presentation, .now < deadline {
                clientObservation.observe(flow, event: event, inserted: inserted)
            }
            return
        }
        guard isInspectingLive, (control?.run?.id ?? presentation) == event.sessionID,
              !flow.isLocallySent, flow.replayOf == nil else { return }
        if markedOrigin != nil {
            observation?.observe(flow, event: event, inserted: inserted)
            return
        }
        if inserted {
            if event.type == .tunnel && event.state == "open" {
                pendingClassification.insert(flow.id)
            } else if event.type != .request { return }
        } else if rows[flow.id] == nil && !pendingClassification.contains(flow.id) { return }
        if flow.tunnel != nil && flow.method != "TLS" { return }
        pendingClassification.remove(flow.id)
        guard Self.requestedHost(flow) == host else { remove(flow.id); return }
        record(flow)
    }

    private func record(_ flow: TrafficFlow) {
        let previous = rows[flow.id]
        let alias = previous?.id ?? UUID().uuidString
        // Number only admitted rows. Neither the global arrival counter nor a
        // reference to an unshared original may reveal unrelated requests.
        var row = CLIRow(flow, alias: alias)
        row.sequence = previous?.sequence ?? nextSequence
        if previous == nil { nextSequence += 1 }
        if !isInspectingLive, let original = flow.replayOf { row.replayOf = rows[original]?.id }
        guard previous != row else { return }
        rows[flow.id] = row
        sources[alias] = flow.id
        append(row, replacing: previous)
    }

    func remove(_ id: String) {
        webSockets?.forget(id)
        clientObservation?.removed(id)
        if isSavedCapture { revoke(); return }
        if markedOrigin != nil {
            observation?.remove(id)
            return
        }
        pendingClassification.remove(id)
        guard let row = rows.removeValue(forKey: id) else { return }
        sources.removeValue(forKey: row.id)
        var removed = row
        removed.state = "removed"
        append(removed)
    }

    private func append(_ row: CLIRow, replacing previous: CLIRow? = nil) {
        if changes.count == Self.journalCapacity { changes.removeFirst() }
        let previousMatch = previous.flatMap {
            $0.method != row.method || $0.status != row.status || $0.mocked != row.mocked ||
                $0.mapped != row.mapped || $0.streamed != row.streamed ? $0 : nil
        }
        changes.append(Change(row: row, previous: previousMatch))
        cursor += 1
    }

    func replySetup(_ request: CLIRequest) -> CLISetupReply {
        guard let setup else { return CLISetupReply(error: "denied") }
        guard let capture, capture.cliAccess === self, setup.isCurrent(in: capture) else {
            revoke(afterCurrentDenial: true)
            return CLISetupReply(error: "staleSession")
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { revoke(afterCurrentDenial: true); return CLISetupReply(error: "expired") }
        guard CLISetupWire.valid(request, allowsClientChecks: allowsClientChecks),
              request.action == "clientCheck" || (request.setupOrigin == setup.origin.url &&
                                                  request.setupRuntime == setup.runtime.rawValue)
        else { return CLISetupReply(error: "denied") }
        let scope = CLIStatus(host: host, state: "live", session: session, mode: "proxyListener",
                              field: nil, expiresIn: min(300, Int(remaining.components.seconds) + 1),
                              tlsFailure: nil, hostInspectionActive: true)
        var reply = CLISetupReply(scope: scope, clientSetup: setup.receipt)
        switch request.action {
        case "clientSetupObserve":
            // A new run replaces the previous observation. Never let a retry
            // reuse an old public ID for a different set of exchanges.
            guard let id = request.runID, usedClientRuns.count < 64,
                  usedClientRuns.insert(id).inserted else { return CLISetupReply(error: "denied") }
            let active = CLIClientObservation(id: id, origin: setup.origin)
            clientObservation = active
            reply.clientMarker = active.marker
        case "clientCheck":
            guard let active = clientObservation, active.result.id == request.runID else {
                return CLISetupReply(error: "denied")
            }
            reply.clientCheck = active.result
        default: break
        }
        return reply
    }

    func reply(_ request: CLIRequest) -> CLIReply {
        guard !isSavedCapture, webSockets == nil, setup == nil, request.action != "clientSetupPlan",
              request.setupOrigin == nil, request.setupRuntime == nil else { return CLIReply(error: "denied") }
        guard request.version == 1 else { return CLIReply(error: "unsupportedVersion") }
        guard let capture, capture.cliAccess === self, hasCurrentAccess(in: capture) else {
            revoke(afterCurrentDenial: true)
            return CLIReply(error: "staleSession")
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { revoke(afterCurrentDenial: true); return CLIReply(error: "expired") }
        guard request.valid else { return CLIReply(error: "invalidRequest") }
        if request.action == "flowExplain" {
            // Deny before any alias or source lookup, for every legacy and ineligible grant.
            guard allowsRuleExplanation, explanationContext != nil, Self.canExplain(in: capture) else {
                return CLIReply(error: "denied")
            }
        }
        if let control {
            let scope = controlScope(in: capture)
            if request.action == "status" { return CLIReply(scope: scope) }
            if request.isCaptureAction { return replyForCapture(request, in: capture, control: control) }
            guard isInspectingLive, !request.isRunAction else { return CLIReply(error: "denied") }
            return replyForRows(request, capture: capture, scope: scope)
        }
        guard !request.isCaptureAction else { return CLIReply(error: "denied") }
        let mode = capture.mode == .proxyListener ? "proxyListener" : (capture.capturesApps ? "allApps" : "project")
        let hostGrant = live && mode != "project"
            ? capture.isHTTPSInspectionActive(.domain(host)) : nil
        let scope = CLIStatus(host: host, state: live ? (capture.currentPolicy?.paused == true ? "paused" : "live") : "offline",
                              session: session, mode: live ? mode : "parcel",
                              field: allowsError ? "error" : nil, expiresIn: Int(remaining.components.seconds) + 1,
                              tlsFailure: tlsFailure, hostInspectionActive: hostGrant, runOrigin: runOrigin)
        if request.action == "status" { return CLIReply(scope: scope) }
        if request.action == "flowExplain" { return replyForExplanation(request, capture: capture, scope: scope) }
        if request.action == "offer" { return replyForOffer(request, capture: capture, scope: scope) }
        if request.isRunAction {
            guard let markedOrigin else { return CLIReply(error: "denied") }
            return replyForRun(request, origin: markedOrigin, scope: scope, socket: capture.run?.socket)
        }
        guard markedOrigin == nil else { return CLIReply(error: "denied") }
        return replyForRows(request, capture: capture, scope: scope)
    }

    func replySaved(_ request: CLIRequest) -> CLISavedReply {
        guard request.version == 1 else { return CLISavedReply(error: "unsupportedVersion") }
        guard let saved else { return CLISavedReply(error: "denied") }
        guard let capture, capture.cliAccess === self,
              hasCurrentAccess(in: capture) else {
            revoke(afterCurrentDenial: true)
            return CLISavedReply(error: "staleSession")
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { revoke(afterCurrentDenial: true); return CLISavedReply(error: "expired") }
        guard ["savedStatus", "savedList", "savedShow", "savedDiff"].contains(request.action) else {
            return CLISavedReply(error: "denied")
        }
        guard CLISavedWire.valid(request) else { return CLISavedReply(error: "invalidRequest") }
        let scope = CLISavedScope(host: host, state: "offline", session: session, mode: "savedCapture",
                                  expiresIn: min(300, Int(remaining.components.seconds) + 1))
        switch request.action {
        case "savedStatus": return CLISavedReply(scope: scope)
        case "savedList":
            let matching = saved.rows.reversed().lazy.filter { CLISavedWire.matches($0, request: request) }
            let page = Array(matching.prefix(request.limit + 1))
            return CLISavedReply(scope: scope, rows: Array(page.prefix(request.limit)),
                                 truncated: page.count > request.limit)
        default:
            let rows = request.ids.compactMap { saved.byAlias[$0] }
            guard rows.count == request.ids.count else { return CLISavedReply(error: "notFound") }
            return CLISavedReply(scope: scope, rows: rows)
        }
    }

    private func replyForExplanation(_ request: CLIRequest, capture: CaptureSession, scope: CLIStatus) -> CLIReply {
        guard let run = explanationContext?.run,
              capture.run === run, capture.store.sessionID == run.id,
              capture.store.presentationID == run.id,
              let alias = request.ids.first, let source = sources[alias],
              let admitted = rows[source], admitted.id == alias,
              let flow = capture.store.flows[source], flow.id == source,
              !flow.isLocallySent, flow.replayOf == nil, !flow.importedFromHAR,
              Self.requestedHost(flow) == host else { return CLIReply(error: "notFound") }

        var row = CLIRow(flow, alias: alias, includesApp: false)
        row.sequence = admitted.sequence
        var decisions: [CLIExplanation.Decision] = []
        var queue = CLIExplanation.HoldQueue(state: .unavailable, phases: nil)
        // A tunnel identifies a connection, never an HTTP exchange held by the engine.
        if flow.tunnel == nil, admitted.method != "TLS", flow.method != "TLS" {
            for (phase, retained) in [(PausePhase.request, flow.ruleDecisions?.request),
                                      (PausePhase.response, flow.ruleDecisions?.response)] {
                // Conversion limits observations to the CLI v1 vocabulary.
                guard let retained, retained.isValid, retained.phase == phase,
                      let wirePhase = CLIExplanation.Phase(rawValue: phase.rawValue),
                      let action = CLIExplanation.Action(rawValue: retained.action.rawValue),
                      let outcome = CLIExplanation.Outcome(rawValue: retained.outcome.rawValue) else { continue }
                decisions.append(.init(phase: wirePhase, action: action, outcome: outcome))
            }
            if let phases = run.control?.observedQueuePhases(for: source, in: run.id) {
                queue = .init(state: .observed, phases: phases.compactMap { .init(rawValue: $0.rawValue) })
            }
        }
        return CLIReply(scope: scope, rows: [row], explanation: .init(decisions: decisions, holdQueue: queue))
    }

    private func replyForRows(_ request: CLIRequest, capture: CaptureSession, scope: CLIStatus) -> CLIReply {
        if request.action == "offer" { return replyForOffer(request, capture: capture, scope: scope) }
        switch request.action {
        case "list", CLIRequest.FilterAction.list.rawValue, CLIRequest.FilterAction.flagList.rawValue:
            let ordered = capture.store.order.reversed().lazy.compactMap { self.rows[$0] }.filter(request.matches)
            let page = Array(ordered.prefix(request.limit + 1))
            return CLIReply(scope: scope, rows: Array(page.prefix(request.limit)), cursor: cursor,
                            truncated: page.count > request.limit)
        case "watch", CLIRequest.FilterAction.watch.rawValue, CLIRequest.FilterAction.flagWatch.rawValue:
            guard let start = request.cursor else { return CLIReply(scope: scope, cursor: cursor) }
            guard start >= cursor - changes.count, start <= cursor else { return CLIReply(error: "cursorLost") }
            let tracksMembership = request.filterAction?.isWatch == true
            let page = changes.suffix(cursor - start).compactMap { change -> CLIRow? in
                if request.matches(change.row) { return change.row }
                // Return the precise previously matching projection, never the out-of-filter update.
                guard tracksMembership, var removed = change.previous, request.matches(removed) else { return nil }
                removed.state = "removed"
                return removed
            }
            return CLIReply(scope: scope, rows: page, cursor: cursor)
        case "show", "diff", "body":
            let selected = request.ids.compactMap { sources[$0].flatMap { rows[$0] } }
            guard selected.count == request.ids.count else { return CLIReply(error: "notFound") }
            if request.action != "body" { return CLIReply(scope: scope, rows: selected) }
            guard allowsError, request.field == "error" else { return CLIReply(error: "denied") }
            guard let id = sources[request.ids[0]], let flow = capture.store.flows[id],
                  Self.requestedHost(flow) == host, let value = Self.responseError(flow) else {
                return CLIReply(error: "unavailable")
            }
            return CLIReply(scope: scope, rows: selected, value: value)
        default: return CLIReply(error: "invalidRequest")
        }
    }

    private func replyForOffer(_ request: CLIRequest, capture: CaptureSession, scope: CLIStatus) -> CLIReply {
        guard let spelling = request.operationID, let id = UUID(uuidString: spelling),
              let alias = request.ids.first else { return CLIReply(error: "invalidRequest") }
        if let previous = offers.previous(id) {
            guard previous.alias == alias else { return CLIReply(error: "invalidRequest") }
            return CLIReply(scope: scope, offer: CLIOfferReceipt(id: spelling, state: "offered"))
        }
        // A terminal marked result is frozen evidence. Never reveal subsequent eviction over the wire.
        let source = markedOrigin == nil ? sources[alias] : observation?.sourceForOffer(alias)
        guard let source, let presentation = capture.store.presentationID else { return CLIReply(error: "notFound") }
        guard offers.accept(id: id, alias: alias, source: source, window: capture.windowGeneration,
                            presentation: presentation, deadline: deadline) else { return CLIReply(error: "offerLimit") }
        return CLIReply(scope: scope, offer: CLIOfferReceipt(id: spelling, state: "offered"))
    }

    /// UI-only resolution. No row, membership or user action is returned to the CLI.
    func offeredFlow(_ target: CLIOffers.Target) -> TrafficFlow? {
        guard !isSavedCapture else { return nil }
        _ = offers.revision
        guard let capture, capture.cliAccess === self, hasCurrentAccess(in: capture),
              ContinuousClock.now < deadline, offers.isCurrent(target),
              capture.windowGeneration == target.window, capture.store.presentationID == target.presentation,
              control == nil || isInspectingLive else { return nil }
        let retainedSource = markedOrigin == nil ? sources[target.alias] : observation?.retainedSourceForOffer(target.alias)
        guard retainedSource == target.source else { return nil }
        return capture.store.flows[target.source]
    }

    /// Wire readers bind to the stored record, independently of an evictable decoded preview.
    func offeredBodyIsCurrent(_ target: CLIOffers.Target, request: BodyRequest, spoolID: String?) -> Bool {
        guard let capture, let flow = offeredFlow(target), capture.store.bodySpool(for: flow)?.id == spoolID else {
            return false
        }
        return BodyRequest(flow: flow, side: request.side) == request
    }

    private func replyForRun(_ request: CLIRequest, origin: CLIRunObservation.Origin, scope: CLIStatus,
                             socket: EventSocket?) -> CLIReply {
        if request.action == "runBegin", let seconds = request.timeoutSeconds {
            guard observation?.isActive != true else { return CLIReply(error: "runBusy") }
            offers.invalidate()
            let now = ContinuousClock.now
            guard now < deadline else { revoke(afterCurrentDenial: true); return CLIReply(error: "expired") }
            let run = CLIRunObservation(origin: origin, deadline: min(deadline, now + .seconds(seconds)))
            observation = run
            return CLIReply(scope: scope, run: run.readiness(at: now))
        }
        guard let run = observation, request.runID.flatMap(UUID.init(uuidString:)) == run.id else {
            return CLIReply(error: "staleRun")
        }
        switch request.action {
        case "runEnd":
            guard let socket else { return CLIReply(error: "staleSession") }
            let summary = run.end(on: socket) { [weak self, weak run, weak socket] delivered in
                guard let self, let run, run.isDeliveringPrefix, self.observation === run, let socket, let capture = self.capture,
                      capture.cliAccess === self, capture.run?.socket === socket else { return }
                guard ContinuousClock.now < self.deadline, self.hasCurrentAccess(in: capture) else {
                    self.revoke()
                    return
                }
                run.completeInputFence(delivered: delivered)
            }
            return CLIReply(scope: scope, run: summary)
        case "runCancel":
            offers.invalidate()
            return CLIReply(scope: scope, run: run.cancel())
        case "runList": return run.list(scope: scope)
        default: return CLIReply(error: "invalidRequest")
        }
    }

    /// An explicit field read is the only operation that visits a body. Never
    /// substitute a partial preview, a mapped response, or a whole JSON object.
    static func responseError(_ flow: TrafficFlow) -> String? {
        guard flow.tunnel == nil, flow.status != nil, flow.error == nil, !flow.interrupted,
              flow.mappedOrigin == nil, flow.mocked != true, flow.response.harBody == nil,
              let body = flow.response.body, body.kind == .text, body.truncated != true,
              body.replayUTF8 == true, body.mime?.lowercased() == "application/json",
              let text = body.text, text.utf8.count <= 16_384, body.byteCount == text.utf8.count else { return nil }
        var parser = HARJSON(preview: text)
        var result: String?
        do {
            try parser.object(["error"]) { json, _ in result = try json.string(limit: 2048) }
            try parser.verifyEnd()
        } catch { return nil }
        guard let result, result.unicodeScalars.allSatisfy({ $0.properties.isPrintableForCLI }) else { return nil }
        return result
    }
}

extension CLIInspector {
    private var isInspectingLive: Bool {
        guard setup == nil, webSockets == nil, ContinuousClock.now < deadline else { return false }
        guard let control else { return live }
        guard let capture, control.state == .running, let run = control.run,
              capture.cliAccess === self, capture.run === run, !run.ended, capture.phase == .live,
              capture.store.presentationID == run.id, capture.store.sessionID == run.id,
              capture.currentPolicy != nil else { return false }
        return true
    }

    private func hasCurrentAccess(in capture: CaptureSession) -> Bool {
        if let saved { return capture.matchesSavedCLIContext(saved.context) }
        if let context = explanationContext {
            guard Self.canExplain(in: capture), capture.windowGeneration == context.window,
                  let run = context.run, capture.run === run, !run.ended else { return false }
        }
        guard let control else {
            return capture.store.presentationID == presentation && capture.canShareWithCLI &&
                live == (capture.phase == .live) &&
                (markedOrigin == nil || (capture.cliRunOrigin == markedOrigin &&
                                         capture.run?.socket?.claimProjectReadiness() == true))
        }
        guard capture.windowGeneration == control.context.window, control.matchesTarget(in: capture) else { return false }
        switch control.state {
        case .ready: return capture.run == nil && capture.matchesCLIControlContext(control.context)
        case .starting:
            return control.run != nil && capture.run === control.run && capture.matchesCLIControlContext(control.context)
        case .running:
            guard let run = control.run else { return false }
            return capture.run === run && !run.ended && capture.store.presentationID == run.id &&
                capture.store.sessionID == run.id && capture.currentPolicy != nil
        case .stopping: return control.run != nil && capture.run === control.run
        case .stopped, .failed:
            return capture.store.presentationID == control.terminalPresentation &&
                (capture.run == nil || capture.run === control.run)
        }
    }

    func controlDidBegin(_ run: CaptureSession.Run) {
        guard let control, control.state == .starting else { return }
        control.run = run
    }

    func canCommitControlStart(_ run: CaptureSession.Run, in capture: CaptureSession) -> Bool {
        guard let control, control.state == .starting, control.run === run, capture.cliAccess === self,
              capture.run === run, !run.ended, ContinuousClock.now < deadline else { return false }
        return control.matchesTarget(in: capture) && capture.matchesCLIControlContext(control.context)
    }

    func controlDidGoLive(_ run: CaptureSession.Run, in capture: CaptureSession) {
        guard let control, control.state == .starting, control.run === run, capture.run === run,
              control.matchesTarget(in: capture), capture.listenerPort == controlledListenerPort,
              capture.cliAccess === self, capture.phase == .live, !run.ended,
              capture.store.sessionID == run.id, capture.store.presentationID == run.id,
              capture.currentPolicy?.paused == false, ContinuousClock.now < deadline else { revoke(); return }
        control.state = .running
        control.complete(succeeded: true)
    }

    func captureWillFinish(_ run: CaptureSession.Run, in capture: CaptureSession, failed: Bool) {
        offers.invalidate()
        guard let control, control.run === run else { removeGrant(); return }
        control.terminalPresentation = capture.store.presentationID
        if control.state != .stopping || failed {
            control.state = .failed
            control.complete(succeeded: false)
        }
    }

    func controlDidSettle(_ run: CaptureSession.Run) {
        guard let control, control.run === run, control.state == .stopping else { return }
        control.state = .stopped
        control.complete(succeeded: true)
    }

    private func controlScope(in capture: CaptureSession) -> CLIStatus {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let state = control?.state.rawValue ?? "failed"
        let inspecting = isInspectingLive
        return CLIStatus(host: host, state: inspecting ? (capture.currentPolicy?.paused == true ? "paused" : "live") : state,
                         session: session, mode: controlledListenerPort == nil ? "allApps" : "proxyListener",
                         field: allowsError ? "error" : nil,
                         expiresIn: max(0, Int(remaining.components.seconds) + 1), tlsFailure: inspecting ? tlsFailure : nil,
                         hostInspectionActive: inspecting ? capture.isHTTPSInspectionActive(.domain(host)) : nil,
                         captureControl: true)
    }

    private func replyForCapture(_ request: CLIRequest, in capture: CaptureSession, control: CLICaptureControl) -> CLIReply {
        guard let operationID = request.operationID, let id = UUID(uuidString: operationID) else {
            return CLIReply(error: "invalidRequest")
        }
        if let previous = control.operation, UUID(uuidString: previous.id) == id {
            guard request.action == "captureResult" || request.action == previous.action else {
                return CLIReply(error: "staleOperation")
            }
            let scope = controlScope(in: capture)
            guard previous.state != "succeeded" || CLICaptureControl.Action(rawValue: previous.action)?.confirmedScope == scope.state else {
                return CLIReply(error: "staleOperation")
            }
            return CLIReply(scope: scope, operation: previous)
        }
        guard let action = CLICaptureControl.Action(rawValue: request.action), !control.usedOperations.contains(id) else {
            return CLIReply(error: "staleOperation")
        }
        let interruptsStartOrPolicy = action == .stop && (control.state == .starting || control.state == .running)
        if control.operation?.state == "pending", !interruptsStartOrPolicy { return CLIReply(error: "captureBusy") }
        // Bound the replay history. Reserve Stop even after a client has exhausted other mutations.
        guard action == .stop || control.usedOperations.count < 256 else { return CLIReply(error: "captureUnavailable") }
        switch action {
        case .start:
            guard control.state == .ready, capture.canStartCLIControl(listenerPort: controlledListenerPort),
                  capture.matchesCLIControlContext(control.context) else {
                return CLIReply(error: "captureUnavailable")
            }
            control.begin(action, id: id, spelling: operationID)
            control.state = .starting
            if let port = controlledListenerPort {
                capture.startProxyListener(port: port, cliOwner: self)
            } else {
                capture.startAllApps(allowExtensionInstallation: false, cliOwner: self)
            }
        case .pause, .resume:
            guard isInspectingLive, let run = control.run else { return CLIReply(error: "captureUnavailable") }
            control.begin(action, id: id, spelling: operationID)
            changePause(action == .pause, id: operationID, in: capture, run: run, control: control)
        case .stop:
            guard interruptsStartOrPolicy, let run = control.run, capture.run === run, !run.ended else {
                return CLIReply(error: "captureUnavailable")
            }
            control.begin(action, id: id, spelling: operationID)
            control.state = .stopping
            capture.stopCLIControl(run)
        }
        return CLIReply(scope: controlScope(in: capture), operation: control.operation)
    }

    private func changePause(_ paused: Bool, id: String, in capture: CaptureSession,
                             run: CaptureSession.Run, control: CLICaptureControl) {
        let admitted: () -> Bool = { [weak self, weak control, weak run] in
            guard let self, let control, let run else { return false }
            return self.isInspectingLive && control.run === run && control.operation?.id == id &&
                control.operation?.state == "pending"
        }
        Task { [weak capture] in
            guard let capture, admitted() else { return }
            let result = await capture.applyPolicy(.pause(paused), whileAdmitted: admitted)
            guard admitted() else { return }
            let confirmed = capture.currentPolicy.map { result == .installed(revision: $0.revision) && $0.paused == paused }
            control.complete(succeeded: confirmed == true)
        }
    }
}

extension CaptureSession {
    var suggestedCLIHost: String? {
        let flow = isParcelSample ? store.flows[Self.parcelOriginalID] : store.selected
        return flow.flatMap(CLIInspector.requestedHost)
    }

    var canShareWithCLI: Bool {
        if phase == .idle { return isParcelSample && run == nil && !fileBusy }
        guard phase == .live, let run, !run.ended else { return false }
        // A companion would add an unverified client source to an All Apps grant.
        if capturesApps && (listenerCommandInFlight || listenerPort != nil) { return false }
        return store.sessionID == run.id && store.presentationID == run.id
    }

    var cliRunOrigin: CLIRunObservation.Origin? {
        guard phase == .live, canShareWithCLI, let run, localProjectDetails?.id == run.id,
              let request = run.project?.request, request.compose == nil, let port = request.https else { return nil }
        return CLIRunObservation.Origin(port: port)
    }
}

private extension Unicode.Scalar.Properties {
    var isPrintableForCLI: Bool {
        switch generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: false
        default: true
        }
    }
}

extension CLIRow {
    init(_ flow: TrafficFlow, alias: String, includesApp: Bool = true) {
        let verb = flow.method ?? ""
        let state: String
        if let tunnel = flow.tunnel {
            state = tunnel.state == "open" ? "opaque" : (tunnel.state == "error" ? "opaqueError" : "opaqueClosed")
        } else if flow.isErrored { state = "failed" }
        else { state = flow.isPending ? "pending" : "decoded" }
        let app = includesApp ? flow.origin?.name.cliDisplayName : nil
        self.init(id: alias,
                  method: flow.tunnel != nil ? "TLS" : (!flow.methodTruncated && Self.httpMethods.contains(verb) ? verb : "OTHER"),
                  state: state, status: flow.status, milliseconds: flow.milliseconds, app: app,
                  mocked: flow.mocked == true, mapped: flow.mappedOrigin != nil, streamed: flow.requestStreamed == true)
    }
}

private extension String {
    var cliDisplayName: String? {
        guard utf8.count <= 80, !hasPrefix("PID "), !contains("/"),
              unicodeScalars.allSatisfy({ $0.properties.isPrintableForCLI }) else { return nil }
        return self
    }
}

private extension CLIRequest {
    var isRunAction: Bool { ["runBegin", "runEnd", "runCancel", "runList"].contains(action) }
    var isCaptureAction: Bool { action == "captureResult" || CLICaptureControl.Action(rawValue: action) != nil }

    var valid: Bool {
        if action == "flowExplain" {
            return ids.count == 1 && ids[0].utf8.count == 36 && UUID(uuidString: ids[0]) != nil &&
                limit == 20 && status == nil && method == nil && state == nil && flag == nil &&
                cursor == nil && field == nil && runID == nil && timeoutSeconds == nil && operationID == nil
        }
        if action == "offer" {
            return ids.count == 1 && ids[0].utf8.count == 36 && UUID(uuidString: ids[0]) != nil &&
                limit == 20 && status == nil && method == nil && state == nil && flag == nil && cursor == nil && field == nil &&
                runID == nil && timeoutSeconds == nil && operationID.flatMap(UUID.init(uuidString:)) != nil
        }
        let filterAction = self.filterAction
        if filterAction?.requiresFlag == true {
            guard let flag, CLIRow.filterFlags.contains(flag) else { return false }
        } else if flag != nil { return false }
        switch filterAction {
        case .list, .flagList:
            guard method != nil || state != nil || flag != nil, method.map(CLIRow.filterMethods.contains) ?? true,
                  state.map(CLIRow.listStates.contains) ?? true else { return false }
        case .watch, .flagWatch:
            guard method != nil || flag != nil, method.map(CLIRow.filterMethods.contains) ?? true,
                  state == nil, limit == 20 else { return false }
        case nil:
            guard method == nil, state == nil else { return false }
        }
        if isCaptureAction {
            return ids.isEmpty && limit == 20 && status == nil && cursor == nil && field == nil && runID == nil &&
                timeoutSeconds == nil && operationID.flatMap(UUID.init(uuidString:)) != nil
        }
        guard operationID == nil else { return false }
        if isRunAction {
            guard ids.isEmpty, limit == 20, status == nil, cursor == nil, field == nil else { return false }
            if action == "runBegin" { return runID == nil && timeoutSeconds.map { (1...60).contains($0) } == true }
            return timeoutSeconds == nil && runID.flatMap(UUID.init(uuidString:)) != nil
        }
        guard filterAction != nil || ["status", "list", "watch", "show", "diff", "body"].contains(action),
              runID == nil, timeoutSeconds == nil else { return false }
        let isWatch = action == "watch" || filterAction?.isWatch == true
        guard (1...100).contains(limit), ids.count == (action == "diff" ? 2 : ["show", "body"].contains(action) ? 1 : 0),
              cursor == nil || isWatch, field == nil || action == "body" else { return false }
        guard let status else { return true }
        return (isWatch || action == "list" || filterAction == .list || filterAction == .flagList) && status.wholeMatch(of: #/[1-5](?:xx|[0-9]{2})/#) != nil
    }
}
