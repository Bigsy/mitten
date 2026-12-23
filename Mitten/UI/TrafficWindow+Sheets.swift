import AppKit
import SwiftUI

/// The kinds of sheet and alert the window queues.
extension TrafficWindow {
    enum ProjectSheet: Identifiable {
        case setup(window: UUID, instance: UUID), details(LocalProjectDetails)
        var id: String {
            switch self {
            case .setup(_, let instance): instance.uuidString
            case .details(let details): details.id
            }
        }
    }
    enum CertificateSheet: Identifiable {
        case setup, publicOnly, javaTrust, scope(TrafficScope), picked(TrafficScope, DevelopmentAppGrant)
        case guided(UUID, GuidedHTTPSCandidate)
        case guidedPicker(UUID, String)
        case inspection(CertificateSetup.Inspection)
        var id: String {
            switch self {
            case .setup: "setup"
            case .publicOnly: "public"
            case .javaTrust: "javaTrust"
            case .scope(let scope): scope.id
            case .picked(let scope, _): "picked:" + scope.id
            case .guided(let id, _): id.uuidString
            case .guidedPicker(let id, _): id.uuidString
            case .inspection(let inspection): "inspection:" + inspection.scope.id
            }
        }
    }

    enum WindowSheet: Identifiable {
        case certificate(CertificateSheet)
        case project(ProjectSheet)
        case replay(ReplayDraft)
        case mock(SavedMockDraft)
        case mapRemote(MapRemoteDraft)
        case breakpointRule(SavedRule)
        case rewriteRule(RewriteRuleDraft)
        case simulationRule(NetworkSimulationDraft)
        case rules
        case customColumn(TrafficCustomColumn?)
        case watchPorts
        case cliAccess(CLIAccessSheet.Request)
        case redactedReport(RedactedReportSession)
        case pausedTraffic

        var id: String {
            switch self {
            case .certificate(let sheet): "certificate:" + sheet.id
            case .project(let sheet): "project:" + sheet.id
            case .replay(let draft): "replay:" + draft.id.uuidString
            case .mock(let draft): "mock:" + draft.id.uuidString
            case .mapRemote(let draft): "mapRemote:" + draft.id.uuidString
            case .breakpointRule(let rule): "breakpointRule:" + rule.id.uuidString
            case .rewriteRule(let draft): "rewriteRule:" + draft.id.uuidString
            case .simulationRule(let draft): "simulationRule:" + draft.id.uuidString
            case .rules: "rules"
            case .customColumn(let column): "column:" + (column?.id.uuidString ?? "add")
            case .watchPorts: "watchPorts"
            case .cliAccess: "cliAccess"
            case .redactedReport(let session): "redactedReport:" + session.id.uuidString
            case .pausedTraffic: "pausedTraffic"
            }
        }

        var certificate: CertificateSheet? {
            guard case .certificate(let sheet) = self else { return nil }
            return sheet
        }

        var redactedReport: RedactedReportSession? {
            guard case .redactedReport(let session) = self else { return nil }
            return session
        }

        var project: ProjectSheet? {
            guard case .project(let sheet) = self else { return nil }
            return sheet
        }

        var isPausedTraffic: Bool {
            guard case .pausedTraffic = self else { return false }
            return true
        }
    }

    enum WindowAlert {
        case requestFailed(String)
        case mockFailed(String)
        case file(String)
        case confirmOpen(FileOpen)
        case bodySaveFailed(String)
        case watchPort(String)
        case report(String)

        var title: String {
            switch self {
            case .requestFailed: "Could not prepare request"
            case .mockFailed: "Could not prepare mock"
            case .file: "Capture File"
            case .confirmOpen: "Stop capture and open this file?"
            case .bodySaveFailed: "Could Not Save Body"
            case .watchPort: "Could Not Change Watched Port"
            case .report: "Redacted Report"
            }
        }

        var message: String {
            switch self {
            case .requestFailed(let message), .mockFailed(let message), .file(let message), .bodySaveFailed(let message),
                 .watchPort(let message), .report(let message): message
            case .confirmOpen(let file): file.url.lastPathComponent
            }
        }

        var isFileConfirmation: Bool {
            guard case .confirmOpen = self else { return false }
            return true
        }
    }

    @ViewBuilder func windowSheet(_ sheet: WindowSheet) -> some View {
        switch sheet {
        case .cliAccess(let request):
            CLIAccessSheet(capture: capture, request: request, canApproveControl: { cliControlWindowAvailable },
                           canOpenOffer: {
                               backgroundSheetJobsIdle && noteDraft == nil && !filePanelVisible && !capture.fileBusy &&
                                   NSApp.modalWindow == nil && launch.inspectorWindow?.attachedSheet?.attachedSheet == nil
                           })
        case .customColumn(let original):
            CustomColumnSheet(column: original) { replacement in
                var columns = headerPreference.columns
                if let original {
                    guard let index = columns.firstIndex(of: original) else { return }
                    if let replacement { columns[index] = replacement }
                    else { columns.remove(at: index) }
                } else if let replacement {
                    columns.append(replacement)
                }
                headerPreference.setColumns(columns)
            }
        case .replay(let draft):
            ReplayEditor(draft: draft, send: {
                guard !offlineOnly, launch.parcelSampleRequest == nil else { throw CaptureFileError.changed }
                return try await store.sendEditedRequest($0)
            })
        case .mock(let draft): MockEditor(draft: draft, capture: capture, isNew: true)
        case .mapRemote(let draft): MapRemoteEditor(draft: draft, capture: capture)
        case .rewriteRule(let draft): RewriteRuleEditor(draft: draft, capture: capture, previewOnly: options.preview)
        case .simulationRule(let draft):
            NetworkSimulationEditor(draft: draft, capture: capture, previewOnly: options.preview)
        case .watchPorts:
            #if DEBUG
            WatchPortsSheet(capture: capture, fixture: options.preview ? PreviewFixture.listeningPorts : nil)
            #else
            WatchPortsSheet(capture: capture)
            #endif
        case .rules:
            #if DEBUG
            SavedRuleList(capture: capture, fixture: savedRulesPreview)
            #else
            SavedRuleList(capture: capture)
            #endif
        case .breakpointRule(let rule): BreakpointRuleEditor(rule: rule, capture: capture)
        case .project(.setup(let window, let instance)):
            LocalProjectSetupSheet { request in
                sheets.current?.project?.id == instance.uuidString && launch.acceptsProjectSetup(in: window, capture: capture)
                    && capture.startLocalProject(request)
            }
        case .project(.details(let details)):
            LocalProjectDetailsSheet(details: details, active: capture.localProjectDetails?.id == details.id)
        case .redactedReport(let session):
            RedactedReportSheet(session: session,
                                save: session.isPreview ? { saveRedactedReport(session) } : nil)
        case .pausedTraffic: BreakpointQueue(holds: holds, selection: $breakpointSelection, act: actOnBreakpoint)
        case .certificate: EmptyView()
        }
    }

    @ViewBuilder func certificateSheet(_ sheet: CertificateSheet) -> some View {
        switch sheet {
        case .setup: CertificateSetup(capture: capture, publicOnly: false)
        case .publicOnly: CertificateSetup(capture: capture, publicOnly: true)
        case .javaTrust: JavaTrustSheet(engine: capture.executable, preview: options.preview)
        case .scope(let scope): CertificateSetup(capture: capture, publicOnly: false, scope: scope)
        case .picked(let scope, let grant):
            CertificateSetup(capture: capture, publicOnly: false, scope: scope, pickedGrant: grant)
        case .guided(let id, let candidate):
            let admission = guidedCertificateAdmission(id: id, session: candidate.session, candidate: candidate)
            CertificateSetup(capture: capture, publicOnly: false, guided: candidate, guideAdmission: admission)
        case .guidedPicker(let id, let session):
            CertificateSetup(capture: capture, publicOnly: false,
                             guideAdmission: guidedCertificateAdmission(id: id, session: session))
        case .inspection(let inspection):
            CertificateSetup(capture: capture, publicOnly: false, inspection: inspection)
        }
    }
}
