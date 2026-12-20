import AppKit
import SwiftUI

/// Owns only the projected report and the work that prepares or publishes it. The source store
/// remains independently usable throughout the lifetime of this sheet.
@MainActor
@Observable
final class RedactedReportSession {
    nonisolated let id = UUID()
    let window: UUID
    let isPreview: Bool
    private(set) var report: RedactedReport?
    private(set) var busy = true
    private(set) var failure: String?
    private(set) var saved = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var panel: NSSavePanel?

    init(window: UUID, isPreview: Bool) {
        self.window = window
        self.isPreview = isPreview
    }

    func prepare(make: @escaping @Sendable () throws -> RedactedReport, current: @escaping () -> Bool) {
        task = Task { @MainActor in
            defer { busy = false; task = nil }
            do {
                let frozen = try await offMain(make)
                try Task.checkCancellation()
                guard current() else { return }
                report = frozen
            } catch RedactedReport.Error.tooManyRows {
                guard !Task.isCancelled, current() else { return }
                failure = "A report can contain up to 5,000 traffic rows. Narrow the filter and try again."
            } catch {
                guard !Task.isCancelled, current() else { return }
                failure = isPreview
                    ? "The selected traffic could not be prepared as a redacted report."
                    : "This file could not be read as a supported redacted report."
            }
        }
    }

    func save(in sheet: NSWindow, current: @escaping () -> Bool, canCommit: @escaping () -> Bool) {
        guard isPreview, let report, !busy, !saved, current() else { return }
        guard canCommit() else {
            failure = "Close the other dialog and try saving again."
            return
        }
        busy = true
        failure = nil
        task = Task { @MainActor in
            defer { busy = false; panel = nil; task = nil }
            guard !Task.isCancelled, current() else { return }
            guard canCommit() else {
                failure = "Close the other dialog and try saving again."
                return
            }
            let chooser = CaptureFilePanels.saveRedactedReport()
            panel = chooser
            let response = await chooser.beginSheetModal(for: sheet)
            panel = nil
            guard !Task.isCancelled, current(), response == .OK, let url = chooser.url else { return }
            guard MittenLaunch.isReport(url) else {
                failure = "Choose a file with the .mittenreport extension."
                return
            }
            do {
                // AppKit can signal completion before detaching the save sheet.
                try await Self.waitForPanelDetachment(chooser, from: sheet, current: current)
                try Task.checkCancellation()
                guard current() else { return }
                guard canCommit() else {
                    failure = "Close the other dialog and try saving again."
                    return
                }
                let staged = try await offMain { try RedactedReportFile.stage(report, to: url) }
                try Self.publish(staged, current: { current() && canCommit() })
                saved = true
            } catch is CancellationError {
                if !Task.isCancelled, current() { failure = "Close the other dialog and try saving again." }
            } catch {
                guard !Task.isCancelled, current() else { return }
                failure = "The report could not be saved. Choose a new, writable file name."
            }
        }
    }

    static func waitForPanelDetachment(_ panel: NSWindow, from sheet: NSWindow, current: () -> Bool) async throws {
        while sheet.attachedSheet === panel {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // The last admission and exclusive publish are synchronous on the main actor.
    // Once publication succeeds, cancellation must not turn success into failure.
    static func publish(_ staged: StagedFile, current: () -> Bool) throws {
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        try staged.commitNew()
    }

    func cancel() {
        task?.cancel()
        panel?.cancel(nil)
    }
}

struct RedactedReportSheet: View {
    let session: RedactedReportSession
    let parentSize: CGSize
    let save: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(title: session.isPreview ? "Review Redacted Report" : "Redacted Report",
                      subtitle: session.isPreview ? "Review the snapshot before saving" : "Read-only diagnostic report") {
            if let report = session.report {
                RedactedReportView(report: report, isPreview: session.isPreview)
            } else if let failure = session.failure {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Report unavailable", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 15, weight: .semibold))
                    Text(failure)
                }
                .accessibilityIdentifier("report-unavailable")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView(session.isPreview ? "Preparing report…" : "Opening report…")
                    .accessibilityIdentifier("report-preparing")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } footer: {
            if session.report != nil {
                if session.busy {
                    ProgressView().controlSize(.small)
                    Text("Saving report…")
                } else if session.saved {
                    Label("Report saved", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("report-saved")
                } else if let failure = session.failure {
                    Text(failure)
                        .foregroundStyle(Theme.ink)
                        .accessibilityIdentifier("report-save-failed")
                }
            }
            Spacer()
            Button(session.isPreview && !session.saved ? "Cancel" : "Done") {
                session.cancel()
                dismiss()
            }
            .buttonStyle(FlatButtonStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("report-close")
            if session.isPreview, let save {
                Button("Save Report…", action: save)
                    .buttonStyle(FlatButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.report == nil || session.busy || session.saved)
                    .accessibilityIdentifier("report-save")
            }
        }
        .frame(width: min(940, max(620, parentSize.width - 40)),
               height: min(630, max(420, parentSize.height - 60)))
        .onDisappear { session.cancel() }
    }
}
