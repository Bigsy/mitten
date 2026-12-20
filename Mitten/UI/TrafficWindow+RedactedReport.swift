import AppKit
import SwiftUI

/// Shared admission for the File menu and command dispatch.
struct RedactedReportCommands: Equatable {
    let canOpen: Bool
    let selection: Bool
    let filtered: Bool
    var canCreate: Bool { selection || filtered }

    @MainActor
    init(store: FlowStore, available: Bool) {
        canOpen = available
        selection = available && !store.awaitingContentResults && store.selectedMembership == .included
        filtered = available && store.canExportFilteredRows
    }

    func allows(_ scope: RedactedReport.Scope) -> Bool {
        switch scope {
        case .selection: selection
        case .filtered: filtered
        }
    }

    /// Copies value snapshots in the table's retained order. Unlike HAR, opaque rows are eligible.
    @MainActor
    static func snapshot(_ scope: RedactedReport.Scope, in store: FlowStore) -> [TrafficFlow]? {
        guard RedactedReportCommands(store: store, available: true).allows(scope) else { return nil }
        switch scope {
        case .selection:
            guard let id = store.selectedID, let flow = store.flows[id] else { return nil }
            return [flow]
        case .filtered:
            let rows = store.visibleRows
            guard !rows.isEmpty, rows.count <= RedactedReport.rowLimit else { return nil }
            let flows = rows.compactMap { store.flows[$0.id] }
            guard flows.count == rows.count else { return nil }
            return flows
        }
    }
}

extension TrafficWindow {
    struct ReportOpen: Sendable {
        let url: URL
        let window: UUID

        /// Deliver each report exactly once, without asking the capture to open a file or change phase.
        @MainActor
        static func deliverDocument(from launch: MittenLaunch, capture: CaptureSession,
                                    canOpen: Bool, nativeModal: Bool, request: (Self) -> Void) -> Bool {
            guard launch.reportDocument != nil else { return false }
            guard canOpen, !nativeModal, let document = launch.takeReportDocument() else { return true }
            let generation = document.window ?? capture.windowGeneration
            guard generation == capture.windowGeneration else { return true }
            request(Self(url: document.url, window: generation))
            return true
        }
    }

    func createRedactedReport(_ scope: RedactedReport.Scope) {
        let available = transitionsAvailable && backgroundSheetJobsIdle
        guard RedactedReportCommands(store: store, available: available).allows(scope) else { return }
        if scope == .filtered, store.visibleRows.count > RedactedReport.rowLimit {
            let session = RedactedReportSession(window: capture.windowGeneration, isPreview: true)
            presentReport(session) { throw RedactedReport.Error.tooManyRows }
            return
        }
        guard let flows = RedactedReportCommands.snapshot(scope, in: store) else { return }
        presentReportProjection(flows, scope: scope, isPreview: true)
    }

    func presentReportProjection(_ flows: [TrafficFlow], scope: RedactedReport.Scope, isPreview: Bool) {
        let session = RedactedReportSession(window: capture.windowGeneration, isPreview: isPreview)
        presentReport(session) { try RedactedReport.project(flows, scope: scope) }
    }

    func openRedactedReport() {
        guard !options.preview, transitionsAvailable, backgroundSheetJobsIdle,
              let window = launch.inspectorWindow else { return }
        let generation = capture.windowGeneration
        filePanelVisible = true
        let panel = CaptureFilePanels.openRedactedReport()
        panel.beginSheetModal(for: window) { response in
            filePanelVisible = false
            guard response == .OK, let url = panel.url, capture.windowGeneration == generation,
                  launch.inspectorWindow === window, window.isVisible else { return }
            launch.receiveReport(url)
            // Document delivery waits until the panel detaches.
            reconcileStartup()
        }
    }

    func presentReportDocument(_ url: URL, in generation: UUID) {
        guard generation == capture.windowGeneration, MittenLaunch.isReport(url) else { return }
        let session = RedactedReportSession(window: generation, isPreview: false)
        presentReport(session) { try RedactedReportFile.read(from: url) }
    }

    private func presentReport(_ session: RedactedReportSession,
                               make: @escaping @Sendable () throws -> RedactedReport) {
        sheets.present(.redactedReport(session))
        session.prepare(make: make) {
            capture.windowGeneration == session.window && sheets.current?.redactedReport === session
        }
    }

    func saveRedactedReport(_ session: RedactedReportSession) {
        guard !options.preview, let parent = launch.inspectorWindow,
              let sheet = parent.attachedSheet else { return }
        let admission = RedactedReportSaveAdmission(
            window: session.window, session: session.id, parent: parent, sheet: sheet
        )
        session.save(in: sheet, current: {
            admission.isCurrent(
                window: capture.windowGeneration, session: sheets.current?.redactedReport?.id,
                parent: launch.inspectorWindow
            )
        }, canCommit: {
            admission.canCommit(
                window: capture.windowGeneration, session: sheets.current?.redactedReport?.id,
                parent: launch.inspectorWindow, otherModal: NSApp.modalWindow != nil || !alerts.isEmpty ||
                    store.baselineComparison != nil
            )
        })
    }
}

/// A native sheet and its original traffic window must still own the save at publication.
@MainActor
struct RedactedReportSaveAdmission {
    let window: UUID
    let session: UUID
    let parent: NSWindow
    let sheet: NSWindow

    func isCurrent(window: UUID, session: UUID?, parent: NSWindow?) -> Bool {
        self.window == window && self.session == session && self.parent === parent &&
            self.parent.isVisible && self.parent.attachedSheet === sheet
    }

    func canCommit(window: UUID, session: UUID?, parent: NSWindow?, otherModal: Bool) -> Bool {
        isCurrent(window: window, session: session, parent: parent) && !otherModal && sheet.attachedSheet == nil
    }
}
