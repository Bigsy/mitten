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
}
