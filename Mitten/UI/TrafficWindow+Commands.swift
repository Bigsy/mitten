import SwiftUI

extension TrafficWindow {
    /// Carries out a menu command in this window.
    func perform(_ command: TrafficCommand) {
        guard sheets.current?.redactedReport == nil else { return }
        switch command {
        case .openCapture: openCapture()
        case .saveCapture: saveCapture()
        case .exportHAR(let scope): exportHAR(scope)
        case .createRedactedReport(let scope): createRedactedReport(scope)
        case .openRedactedReport: openRedactedReport()
        case .newRequest: newRequest()
        case .sidebar: toggleSidebar()
        case .focusSidebar: sidebarVisible = true; sidebarFocusRequest += 1
        case .apps: store.setScope(.all)
        case .pin: pins.toggle(store.scope)
        case .filter: filterFocusRequest += 1
        case .toggleCapture:
            guard !options.preview, captureCommandsAvailable else { return }
            if capture.phase == .idle { startCaptureExplicitly() }
            else if let grant = capture.cliAccess, grant.controlsCapture { grant.revoke() }
            else { capture.stop() }
        case .pause:
            guard captureCommandsAvailable else { return }
            if previewLive { previewPaused.toggle() }
            else if let policy = capture.currentPolicy, !capture.pausePending {
                Task { await capture.setPaused(!policy.paused) }
            }
        case .certificate:
            showCertificate(.setup)
        case .publicCertificate:
            showCertificate(.publicOnly)
        case .cliAccess: showCLIAccess()
        case .localProject: showProject()
        case .watchPorts: showWatchedPorts()
        case .grow: resize(36)
        case .shrink: resize(-36)
        case .responseBaseline(let action):
            performResponseBaselineAction(action, for: store.selectedResponseReference)
        case .headerColumn:
            if transitionsAvailable, headerPreference.columns.count < TrafficHeaderColumnPreference.limit { sheets.present(.customColumn(nil)) }
        }
    }
}
