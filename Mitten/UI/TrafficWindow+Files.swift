import AppKit
import SwiftUI

/// Capture files, saved filter transfer, HAR export and body saving.
extension TrafficWindow {
    struct FileOpen {
        let url: URL
        let context: CaptureSession.FileOpenContext

        /// A pending document blocks other startup work, but waits for the current modal to finish.
        @MainActor
        static func deliverDocument(from launch: MittenLaunch, capture: CaptureSession,
                                    canOpen: Bool, nativeModal: Bool, request: (Self) -> Void) -> Bool {
            guard launch.document != nil else { return false }
            guard canOpen, !nativeModal, let document = launch.takeDocument() else { return true }
            request(Self(url: document.url, context: document.context ?? capture.fileOpenContext))
            return true
        }

        func route(in phase: CaptureSession.Phase, confirm: (Self) -> Void,
                   open: (Self, Bool) -> Void) {
            if phase == .starting || phase == .live { confirm(self) }
            else { open(self, phase == .stopping) }
        }

        func answerConfirmation(open confirmed: Bool, perform: (Self, Bool) -> Void) {
            if confirmed { perform(self, true) }
        }
    }

    /// Save Body…: a warning first for a body Mitten kept only in part, then the panel, then the write,
    /// off the main thread, through a temporary file that replaces the destination in one step.
    func saveBody(_ flow: TrafficFlow, _ side: StoredRecord.Side) {
        guard bodySave == nil, transitionsAvailable, let spool = store.bodySpool(for: flow),
              let request = BodyRequest(flow: flow, side: side), let window = launch.inspectorWindow else { return }
        let generation = capture.windowGeneration
        let presentation = store.presentationID
        func isCurrent() -> Bool {
            capture.windowGeneration == generation && store.presentationID == presentation &&
                launch.inspectorWindow === window && window.isVisible
        }
        func choose() {
            CaptureFilePanels.saveBody(url: flow.url, request: request, for: window, isCurrent: isCurrent) { selection in
                filePanelVisible = false
                guard let (destination, mode, tags) = selection else { return }
                startSave(request, from: spool, as: mode, to: destination, tags: tags, isCurrent: isCurrent)
            }
        }
        filePanelVisible = true
        guard let warning = BodySaver.warning(for: request.stored) else { return choose() }
        let alert = NSAlert()
        alert.messageText = "Save an incomplete body?"
        alert.informativeText = warning
        alert.addButton(withTitle: "Save Anyway…")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { filePanelVisible = false; return }
            // The alert's sheet has to finish closing before the panel's opens.
            DispatchQueue.main.async { choose() }
        }
    }

    private func startSave(_ request: BodyRequest, from spool: BodySpool, as mode: BodySaveMode, to destination: URL,
                           tags: [String], isCurrent: @escaping () -> Bool) {
        let job = BodySaveJob(fileName: destination.lastPathComponent)
        bodySave = job
        job.task = Task { @MainActor in
            let result = await offMainResult {
                try BodySaver.save(request, from: spool, as: mode, to: destination, tags: tags)
            }
            if bodySave === job { bodySave = nil }
            if case .failure(let error) = result, !(error is CancellationError), isCurrent() {
                alerts.present(.bodySaveFailed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
    }

    func transferSavedFilters(_ action: SavedFilterTransfer.Action, restoreFocus: @escaping () -> Void) {
        guard transitionsAvailable, backgroundSheetJobsIdle, let window = launch.inspectorWindow else { return }
        let operation = UUID()
        let generation = capture.windowGeneration
        savedFilterTransfer = operation

        func windowIsCurrent() -> Bool {
            capture.windowGeneration == generation && launch.inspectorWindow === window && window.isVisible
        }

        func requireCurrentTransfer() throws {
            guard !Task.isCancelled, savedFilterTransfer == operation, windowIsCurrent(), !launch.hasNativeModal else {
                throw CancellationError()
            }
        }

        Task { @MainActor in
            defer {
                if savedFilterTransfer == operation {
                    savedFilterTransfer = nil
                    DispatchQueue.main.async {
                        if windowIsCurrent(), transitionsAvailable, NSApp.isActive,
                           NSApp.keyWindow == nil || NSApp.keyWindow === window {
                            if !window.isKeyWindow { window.makeKey() }
                            restoreFocus()
                        }
                    }
                }
            }
            do {
                try requireCurrentTransfer()
                let panel: NSSavePanel
                let folder: CaptureFilePanels.Folder
                switch action {
                case .importFile:
                    guard !savedFilters.loadFailed else { throw SavedFilters.Issue.unavailable }
                    panel = CaptureFilePanels.importSavedFilters()
                    folder = .importSavedFilters
                case .export:
                    guard !savedFilters.loadFailed, !savedFilters.filters.isEmpty else { return }
                    panel = CaptureFilePanels.exportSavedFilters()
                    folder = .exportSavedFilters
                }
                guard let url = await CaptureFilePanels.choose(panel, for: folder, in: window) else { return }
                try requireCurrentTransfer()

                switch action {
                case .importFile:
                    let proposal = try await savedFilters.prepareImport(from: url)
                    try requireCurrentTransfer()
                    let summary = CaptureFilePanels.savedFilterImportSummary(proposal)
                    guard await summary.beginSheetModal(for: window) == .alertFirstButtonReturn,
                          proposal.added > 0 else { return }
                    try requireCurrentTransfer()
                    try savedFilters.commitImport(proposal, beforeCommit: requireCurrentTransfer)
                case .export:
                    try await savedFilters.export(to: url, beforeCommit: requireCurrentTransfer)
                }
            } catch is CancellationError {
                return
            } catch {
                guard (try? requireCurrentTransfer()) != nil else { return }
                let alert = NSAlert()
                alert.messageText = "Saved Filters"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                _ = await alert.beginSheetModal(for: window)
            }
        }
    }

    func openCapture() {
        guard canOpenFiles, transitionsAvailable,
              let window = launch.inspectorWindow else { return }
        let panel = CaptureFilePanels.openCapture()
        let context = capture.fileOpenContext
        filePanelVisible = true
        CaptureFilePanels.choose(panel, for: .openCapture, in: window) { url in
            filePanelVisible = false
            guard let url else { return }
            requestOpen(url, context: context)
        }
    }

    func requestOpen(_ url: URL, context: CaptureSession.FileOpenContext) {
        if MittenLaunch.isReport(url) {
            // The existing Open Capture panel permits other extensions. Route a report before
            // checking capture replacement admission or presenting its stop confirmation.
            guard context.window == capture.windowGeneration else { return }
            launch.receiveReport(url)
            return
        }
        guard validateFileOpen(context) else { return }
        startup.suppressAutoStart()
        let file = FileOpen(url: url, context: context)
        file.route(in: capture.phase, confirm: { alerts.present(.confirmOpen($0)) }, open: openFile)
    }

    func openFile(_ file: FileOpen, stoppingCapture: Bool) {
        openingFile = true
        Task { @MainActor in
            defer { openingFile = false }
            guard validateFileOpen(file.context) else { return }
            do {
                try await capture.openCapture(from: file.url, inWindow: file.context.window, stoppingCapture: stoppingCapture)
                previewLive = false
            } catch is CancellationError {
                return
            } catch {
                if capture.windowGeneration == file.context.window { alerts.present(.file(error.localizedDescription)) }
            }
        }
    }

    private func validateFileOpen(_ context: CaptureSession.FileOpenContext) -> Bool {
        guard capture.windowGeneration == context.window else { return false }
        guard capture.acceptsFileOpen(context) else {
            alerts.present(.file(CaptureFileError.changed.localizedDescription))
            return false
        }
        return true
    }

    func saveCapture() {
        guard !capture.fileBusy, !filePanelVisible, store.hasRows, transitionsAvailable,
              let window = launch.inspectorWindow else { return }
        let (panel, options) = CaptureFilePanels.saveCapture(named: store.openedFileName ?? "Capture.mitten",
                                                            estimate: store.captureSizeEstimate(),
                                                            includesHAR: store.flows.values.contains(where: \.importedFromHAR),
                                                            omitsFilter: store.omitsCaptureFilter)
        let generation = capture.windowGeneration
        let presentation = store.presentationID
        filePanelVisible = true
        CaptureFilePanels.choose(panel, for: .saveCapture, in: window) { url in
            guard let url else { filePanelVisible = false; return }
            do {
                guard store.presentationID == presentation else { throw CaptureFileError.changed }
                let confirmed = try capture.confirmCaptureSave(includingBodies: options.includesBodies, inWindow: generation)
                Task { @MainActor in
                    defer { filePanelVisible = false }
                    do { try await capture.saveCapture(confirmed, to: url) }
                    catch { if capture.windowGeneration == generation { alerts.present(.file(error.localizedDescription)) } }
                }
            } catch {
                if capture.windowGeneration == generation { alerts.present(.file(error.localizedDescription)) }
                filePanelVisible = false
            }
        }
    }

    func exportHAR(_ scope: HARScope) {
        guard canOpenFiles, transitionsAvailable, let window = launch.inspectorWindow else { return }
        let flows = scope.snapshot(in: store)
        guard !flows.isEmpty else { return }

        let (panel, redact) = CaptureFilePanels.exportHAR(count: flows.count, includesHAR: flows.contains(where: \.importedFromHAR))
        let generation = capture.windowGeneration
        let presentation = store.presentationID
        filePanelVisible = true
        CaptureFilePanels.choose(panel, for: .harExport, in: window) { url in
            guard let url else { filePanelVisible = false; return }
            let archive = HARExport(flows: flows, redacted: redact.state == .on)
            Task { @MainActor in
                defer { filePanelVisible = false }
                do { try await capture.exportHAR(archive, to: url, inWindow: generation, inPresentation: presentation) }
                catch {
                    if !(error is CancellationError), capture.windowGeneration == generation,
                       store.presentationID == presentation { alerts.present(.file(error.localizedDescription)) }
                }
            }
        }
    }
}

/// A Save Body… under way, which the user can cancel. Cancelling leaves the destination as it was.
@MainActor
@Observable
final class BodySaveJob {
    let fileName: String
    @ObservationIgnored var task: Task<Void, Never>?

    init(fileName: String) {
        self.fileName = fileName
    }

    func cancel() {
        task?.cancel()
    }
}

struct BodySaveBar: View {
    let job: BodySaveJob

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Saving body to \(job.fileName)…")
                .font(Theme.control)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Cancel") { job.cancel() }
                .buttonStyle(FlatButtonStyle(kind: .quiet))
                .accessibilityLabel("Cancel saving the body")
        }
        .bannerStrip(vertical: 5, background: nil)
    }
}
