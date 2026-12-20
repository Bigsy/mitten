import AppKit
import SwiftUI

/// The live capture guide’s HTTPS step and the HTTPS inspection actions.
extension TrafficWindow {
    var liveGuideAvailable: Bool { liveGuide?.isCurrent(in: capture) == true }

    func rememberLiveGuide() {
        liveGuide = LiveGuideContext(capture)
    }

    func dismissLiveGuide() {
        liveGuide = nil
        skippedHTTPS = false
        capture.clearGuidedHTTPS()
    }

    func liveGuideBar(_ panel: CaptureSetupPanel.State?) -> some View {
        let first = capture.firstNativeTrafficID
        let https = capture.guidedHTTPS
        let paused = capture.currentPolicy?.paused == true
        let filtered = store.hasFilter || store.hasScope
        let progress: LiveCaptureGuide.Progress
        if let https {
            progress = https.observedID == nil ? .waitingHTTPS(https.grant.title, paused: paused) : .decoded(https.grant.title)
        } else {
            progress = LiveCaptureGuide.Progress.current(phase: capture.phase, panel: panel,
                issue: capture.issue?.action, firstTraffic: first != nil, paused: paused, filtered: filtered,
                skippedHTTPS: skippedHTTPS)
        }
        let revealID = https == nil ? capture.nativeTrafficRevealID : https?.revealID
        return LiveCaptureGuide(progress: progress,
            start: panel == nil && capture.phase == .idle && capture.issue == nil && capture.canRequestCapture &&
                transitionsAvailable ? startCaptureExplicitly : nil,
            cancel: capture.phase == .starting && panel?.actions.contains(.deferCapture) != true &&
                transitionsAvailable ? {
                    if capture.isParcelSample { cancelSampleCapture() }
                    else { capture.stop() }
                } : nil,
            reveal: transitionsAvailable ? revealID.map { id in {
                if store.flows[id] != nil { store.selectOriginal(id) }
            } } : nil,
            unlockHTTPS: progress.unlocksHTTPS && https == nil && captureCommandsAvailable &&
                capture.capturesApps ? unlockHTTPS : nil,
            skipHTTPS: capture.phase == .live && first != nil && !skippedHTTPS && https?.observedID == nil ? {
                skippedHTTPS = true
                capture.clearGuidedHTTPS()
            } : nil,
            dismiss: dismissLiveGuide)
    }

    /// The guide's HTTPS step: review the selected or newest live TLS connection, preferring one an app opened.
    /// Without a connection that qualifies, choose the development app instead.
    private func unlockHTTPS() {
        guard liveGuideAvailable, !skippedHTTPS, capture.guidedHTTPS == nil, captureCommandsAvailable,
              let session = capture.liveGuideSession else { return }
        let tls = { (flow: TrafficFlow) in GuidedHTTPSCandidate.isLiveTLS(flow, session: session) }
        var target = store.selected.flatMap { tls($0) ? $0 : nil }
        if target == nil {
            let newest = store.order.reversed().lazy.compactMap { store.flows[$0] }.filter(tls)
            target = newest.first { GuidedHTTPSCandidate.app(from: $0, session: session) != nil } ?? newest.first
        }
        if let flow = target {
            store.selectOriginal(flow.id)
            if let candidate = GuidedHTTPSCandidate.app(from: flow, session: session) ??
                GuidedHTTPSCandidate.service(from: flow, session: session), capture.acceptsGuidedHTTPS(candidate) {
                showCertificate(.guided(UUID(), candidate))
                return
            }
        }
        showCertificate(.guidedPicker(UUID(), session))
    }

    func guidedCertificateAdmission(id: UUID, session: String, candidate: GuidedHTTPSCandidate? = nil)
        -> CertificateSetup.GuideAdmission {
        let queued = { launch.document != nil || launch.parcelSampleRequest != nil }
        let current = {
            liveGuideAvailable && !skippedHTTPS && !queued() && sheets.current?.certificate?.id == id.uuidString &&
                capture.liveGuideSession == session && (candidate.map(capture.acceptsGuidedHTTPS) ?? true)
        }
        return .init(capture: capture, session: session, isCurrent: current, hasQueuedReplacement: queued)
    }

    func tunnelHTTPSActions(for flow: TrafficFlow) -> TunnelInspector.HTTPSActions? {
        guard liveGuideAvailable, !skippedHTTPS, let session = capture.liveGuideSession,
              GuidedHTTPSCandidate.isLiveTLS(flow, session: session) else { return nil }
        let app = GuidedHTTPSCandidate.app(from: flow, session: session)
        let service = GuidedHTTPSCandidate.service(from: flow, session: session)
        let review: (GuidedHTTPSCandidate) -> Void = { candidate in
            guard store.selected?.id == candidate.flowID, capture.acceptsGuidedHTTPS(candidate) else { return }
            showCertificate(.guided(UUID(), candidate))
        }
        return .init(appTitle: app == nil ? "Choose Development App…" : "Review This App…",
                     app: {
                         if let app { review(app) }
                         else if capture.liveGuideSession == session, store.selected?.id == flow.id {
                             showCertificate(.guidedPicker(UUID(), session))
                         }
                     },
                     service: service.map { candidate in { review(candidate) } },
                     enabled: captureCommandsAvailable)
    }

    func showInspection(_ scope: TrafficScope, flow: TrafficFlow? = nil) {
        let path = flow?.origin?.path ?? store.flows.values
            .filter { $0.appScope == scope && $0.origin?.path != nil }
            .max { ($0.started ?? 0) < ($1.started ?? 0) }?.origin?.path
        showCertificate(.inspection(.init(scope: scope, path: path, session: capture.liveGuideSession)))
    }

    func disableSidebarInspection(_ scope: TrafficScope) {
        guard !options.preview, captureCommandsAvailable, !inspectionDisabling,
              let target = capture.savedHTTPSInspection(for: scope) else { return }
        inspectionDisabling = true
        inspectionNotice = nil
        let window = capture.windowGeneration
        Task {
            defer { inspectionDisabling = false }
            do {
                try await capture.setHTTPSInspection(target, enabled: false)
                guard capture.windowGeneration == window else { return }
                let title = scope.displayTitle
                var message = "HTTPS inspection disabled for \(title)."
                if scope.kind == .app {
                    let domains = Set(store.flows.values.compactMap { flow -> String? in
                        guard flow.appScope == scope, let domain = flow.domainScope,
                              capture.isServiceHTTPSActive(domain) else { return nil }
                        return domain.key
                    })
                    if !domains.isEmpty {
                        let examples = domains.sorted().prefix(3).formatted(.list(type: .and))
                        message += domains.count > 3
                            ? " Separate domain approvals still apply, including \(examples)."
                            : " Separate domain approvals still apply to \(examples)."
                    } else if capture.currentPolicy?.httpsDomains.isEmpty == false ||
                                capture.currentPolicy?.httpsServices?.isEmpty == false {
                        message += " Separate domain approvals still apply to matching connections."
                    }
                    if capture.isAppHTTPSActive(scope) {
                        message += " Development HTTPS access for this app is still active."
                    }
                } else if capture.isServiceHTTPSActive(scope) {
                    message += " Test service HTTPS access is still active."
                }
                inspectionNotice = message
            } catch {
                guard capture.windowGeneration == window else { return }
                inspectionNotice = error.localizedDescription
            }
        }
    }

    func tunnelInspectionActions(for flow: TrafficFlow) -> TunnelInspector.InspectionActions? {
        if options.preview, flow.method == "TLS", flow.tunnel != nil, previewLive {
            return .init(app: {}, domain: {}, enabled: false)
        }
        guard let session = capture.liveGuideSession,
              GuidedHTTPSCandidate.isLiveTLS(flow, session: session) else { return nil }
        let action: (TrafficScope) -> Void = { scope in
            guard capture.liveGuideSession == session, store.selected?.id == flow.id else { return }
            showInspection(scope, flow: flow)
        }
        let app = flow.appScope.map { scope in { action(scope) } }
        let domain = flow.domainScope.map { scope in { action(scope) } }
        guard app != nil || domain != nil else { return nil }
        return .init(app: app, domain: domain, enabled: captureCommandsAvailable)
    }

    func inspectionFlow(for reference: ResponseReference) -> TrafficFlow? {
        guard captureCommandsAvailable, reference.presentationID == store.presentationID,
              let session = capture.liveGuideSession, let flow = store.flows[reference.flowID],
              GuidedHTTPSCandidate.isLiveTLS(flow, session: session) else { return nil }
        return flow
    }
}
