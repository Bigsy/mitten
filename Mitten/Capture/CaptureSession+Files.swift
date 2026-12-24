import Foundation

extension CaptureSession {
    struct FileOpenContext: Equatable {
        let window: UUID
        let presentation: String?
        let startingRun: String?
    }

    var fileOpenContext: FileOpenContext {
        FileOpenContext(window: windowGeneration, presentation: store.presentationID,
                        startingRun: phase == .starting ? run?.id : nil)
    }

    func acceptsFileOpen(_ context: FileOpenContext) -> Bool {
        guard windowGeneration == context.window else { return false }
        if store.presentationID == context.presentation { return true }
        // Readiness can replace the presentation while a confirmation is on screen. Accept
        // that transition only if it started from the presentation the file open actually saw.
        guard let lastReady else { return false }
        return context.startingRun == lastReady.run && store.presentationID == lastReady.run &&
            context.presentation == lastReady.previousPresentation
    }

    var isParcelSample: Bool {
        parcelSamplePresentation != nil && parcelSamplePresentation == store.presentationID
    }

    /// The fixed, small v1 resource can be read and adopted in one main-actor turn.
    func openParcelSample(rememberFirstUse: Bool) throws {
        guard canOpenParcelSample else { throw CaptureFileError.changed }
        guard let url = Bundle.main.url(forResource: "Parcel Sample", withExtension: "mitten"),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 else {
            throw CaptureFileError.invalid
        }
        let file = try CaptureFile.read(from: url, storedLimit: 0)
        try store.restore(file.capture, name: url.lastPathComponent)
        parcelSamplePresentation = store.presentationID
        setupBaseline = nil
        if issue?.setupFailure != .restartRequired { issue = nil }
        if rememberFirstUse { skipFirstUse() }
    }

    func openCapture(from url: URL, inWindow generation: UUID? = nil, stoppingCapture: Bool = false) async throws {
        guard generation == nil || generation == windowGeneration else { throw CaptureFileError.changed }
        guard !fileBusy, phase == .idle || stoppingCapture else { throw CaptureFileError.changed }
        let window = windowGeneration
        let presentation = store.presentationID
        fileBusy = true
        defer { fileBusy = false }
        if cliAccess?.controlsCapture == true && run == nil { cliAccess?.revoke() }
        // Stop leaves the retained rows in place. Only a fully validated file may replace them.
        if let current = run {
            await waitForStop(current)
        } else {
            cancelPolicyRequests(with: .stopped)
        }
        try Task.checkCancellation()
        guard windowGeneration == window, store.presentationID == presentation else { throw CaptureFileError.changed }
        let read = readCapture
        let root = store.localBodySpoolRoot
        let limit = store.storedLimit
        let file = try await runCaptureFileWork {
            let file = try read(url, root, limit)
            if Task.isCancelled {
                file.spool?.discardNow()
                throw CancellationError()
            }
            return file
        }
        var adopted = false
        defer { if !adopted { file.spool?.discardNow() } }
        try Task.checkCancellation()
        guard windowGeneration == window, phase == .idle, store.presentationID == presentation else {
            throw CaptureFileError.changed
        }
        if file.storedBytes > 0 {
            // A close or Stop can queue an inventory whose byte counts the import needs.
            try await waitForFileWork(Task { try await store.retirements.waitForCaptureInventories() })
            try Task.checkCancellation()
            guard windowGeneration == window, phase == .idle, store.presentationID == presentation else {
                throw CaptureFileError.changed
            }
        }
        try store.restore(file, name: url.lastPathComponent)
        recordSavedCLIAdoption(file)
        parcelSamplePresentation = nil
        adopted = true
        setupBaseline = nil
        issue = nil
    }

    struct ConfirmedCaptureSave: Sendable {
        fileprivate let window: UUID
        fileprivate let presentation: String?
        fileprivate let file: CaptureFile.Snapshot
    }

    func confirmCaptureSave(includingBodies: Bool, inWindow generation: UUID? = nil) throws -> ConfirmedCaptureSave {
        guard generation == nil || generation == windowGeneration else { throw CaptureFileError.changed }
        guard !fileBusy else { throw CaptureFileError.changed }
        guard store.retainedCount > 0 else { throw CaptureFileError.empty }
        try Task.checkCancellation()
        let file = try store.captureSnapshot(includingBodies: includingBodies)
        return ConfirmedCaptureSave(window: windowGeneration, presentation: store.presentationID, file: file)
    }

    func saveCapture(to url: URL, includingBodies: Bool = true, inWindow generation: UUID? = nil) async throws {
        try await saveCapture(confirmCaptureSave(includingBodies: includingBodies, inWindow: generation), to: url)
    }

    func saveCapture(_ confirmed: ConfirmedCaptureSave, to url: URL) async throws {
        guard !fileBusy, windowGeneration == confirmed.window, store.presentationID == confirmed.presentation else {
            throw CaptureFileError.changed
        }
        fileBusy = true
        defer { fileBusy = false }
        let beforeCommit = beforeCaptureCommit
        let staged = try await runCaptureFileWork {
            let staged = try confirmed.file.stage(to: url)
            try Task.checkCancellation()
            try beforeCommit()
            try Task.checkCancellation()
            return staged
        }
        defer { staged.discardReplacement() }
        try Task.checkCancellation()
        // Commit in the same actor turn as the identity check. Eviction within the
        // same presentation leaves the snapshot valid.
        guard windowGeneration == confirmed.window, store.presentationID == confirmed.presentation else {
            throw CaptureFileError.changed
        }
        try staged.commit()
    }

    private func runCaptureFileWork<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await waitForFileWork(Task.detached(priority: .userInitiated, operation: operation))
    }

    private func waitForFileWork<T: Sendable>(_ work: Task<T, Error>) async throws -> T {
        cancelFileWork = { work.cancel() }
        defer { cancelFileWork = nil }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func exportHAR(_ archive: HARExport, to url: URL, inWindow generation: UUID, inPresentation presentation: String?,
                   beforeWrite: @escaping @Sendable () throws -> Void = {}) async throws {
        guard generation == windowGeneration, presentation == store.presentationID, !fileBusy else {
            throw CaptureFileError.changed
        }
        try Task.checkCancellation()
        fileBusy = true
        defer { fileBusy = false }

        // Rows and previews were copied when the panel opened. Acquire file ownership on
        // confirmation, before yielding to eviction or presentation teardown.
        var groups: [String: (spool: BodySpool, records: [String: StoredBody])] = [:]
        var routes: [String: String] = [:]
        for flow in archive.flows where flow.tunnel == nil && !flow.importedFromHAR {
            guard let current = store.flows[flow.id], current.isLocallySent == flow.isLocallySent,
                  let spool = store.bodySpool(for: current) else { continue }
            for side in StoredRecord.Side.allCases {
                guard let request = BodyRequest(flow: flow, side: side), request.stored.complete,
                      BodyRequest(flow: current, side: side)?.stored == request.stored else { continue }
                groups[spool.id, default: (spool, [:])].records[request.name] = request.stored
                routes[request.name] = spool.id
            }
        }

        var snapshots: [String: BodySpool.ExportSnapshot] = [:]
        defer {
            for snapshot in snapshots.values { snapshot.discard() }
        }
        for (id, group) in groups {
            try Task.checkCancellation()
            snapshots[id] = try group.spool.makeExportSnapshot(for: group.records)
        }
        try await offMain { [snapshots, routes] in
            try Task.checkCancellation()
            try beforeWrite()
            try archive.write(to: url) { request in
                guard let route = routes[request.name] else { return nil }
                return try snapshots[route]?.open(request.name)
            }
        }
    }
}
