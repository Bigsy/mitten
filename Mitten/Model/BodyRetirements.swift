import Foundation

/// Body files that Mitten has let go of but that still take up space.
///
/// Deleting a file is asynchronous and can fail, and a reader or an export can hold a file open after it is
/// unlinked. Each file keeps its charge here until it is really gone. The store counts these charges against
/// its body budget, so new bodies never overcommit the disk. Failed deletions are retried.
@MainActor
final class BodyRetirements {
    enum State {
        case removing
        case failed(POSIXError, DispatchTime)
        case retrying(POSIXError)
        case unlinked(Set<BodyInode>)
    }

    struct File {
        let spool: BodySpool
        var bytes: Int
        let evicted: Bool
        var exportBytes = 0
        var state = State.removing
    }

    /// A pass over a spool's directory for files that no row describes.
    private struct Inventory {
        enum Kind {
            case unreferenced(keeping: Set<String>)
            case discard
        }

        let id = UUID()
        let spool: BodySpool
        let kind: Kind
        let capture: Bool
        var failure: (error: POSIXError, failedAt: DispatchTime)?
    }

    private(set) var files: [BodyFileName: File] = [:]
    private(set) var bytes = 0
    /// The part of `bytes` that exports keep alive.
    private(set) var exportBytes = 0
    /// The one retired file whose replacement may briefly exist beside it.
    private(set) var overlap: BodyFileName?
    private var inventories: [UUID: Inventory] = [:]
    /// Capture spools whose engine can still write to them, by session.
    private var detached: [String: BodySpool] = [:]
    private var failedDirectories: [String: (spool: BodySpool, error: POSIXError, failedAt: DispatchTime)] = [:]
    private var retryScheduled = false
    private var releaseScheduled = false

    /// An export now holds more of the retired bytes, which leaves less room for retained bodies.
    var exportsGrew: () -> Void = {}
    /// Space may have been freed.
    var released: () -> Void = {}

    var overlapBytes: Int { overlap.flatMap { files[$0]?.bytes } ?? 0 }
    /// Until these files have been seen, their size is unknown.
    var checkingCaptureFiles: Bool { !detached.isEmpty || inventories.values.contains(where: \.capture) }
    var spools: [BodySpool] {
        detached.values + inventories.values.map(\.spool) + failedDirectories.values.map(\.spool) + files.values.map(\.spool)
    }
    var cleanupFailed: Bool {
        files.values.contains {
            switch $0.state {
            case .failed, .retrying: true
            case .removing, .unlinked: false
            }
        }
    }

    /// Deletes a file, keeping its charge until it is gone.
    func retire(_ name: String, bytes: Int, in spool: BodySpool, evicted: Bool = false) {
        if charge(name, bytes: bytes, in: spool, evicted: evicted) {
            spool.delete([name], report: removalReport(spool))
        }
    }

    /// Charges for a file that something else will delete. False if it is already charged.
    @discardableResult
    func charge(_ name: String, bytes: Int, in spool: BodySpool, evicted: Bool = false) -> Bool {
        let file = BodyFileName(spoolID: spool.id, name: name)
        if let previous = files[file] {
            if bytes > previous.bytes {
                files[file]?.bytes = bytes
                self.bytes += bytes - previous.bytes
            }
            return false
        }
        files[file] = File(spool: spool, bytes: bytes, evicted: evicted)
        self.bytes += bytes
        return true
    }

    /// Lets the replacement for this retired file be written before the file's last reader closes.
    func allowOverlap(_ file: BodyFileName) { overlap = file }

    /// Deletes every file in a spool, then its directory.
    func discard(_ spool: BodySpool, capture: Bool = false) {
        take(Inventory(spool: spool, kind: .discard, capture: capture))
    }

    /// Deletes a capture spool's files other than `names`.
    func removeUnreferenced(in spool: BodySpool, keeping names: Set<String>) {
        take(Inventory(spool: spool, kind: .unreferenced(keeping: names), capture: true))
    }

    /// Holds a spool that its engine can still write to. `discardDetached` deletes it once the engine has exited.
    func detach(_ spool: BodySpool, session: String) { detached[session] = spool }

    func detachedSpool(_ session: String) -> BodySpool? { detached[session] }

    func discardDetached(_ session: String) {
        if let spool = detached.removeValue(forKey: session) { discard(spool, capture: true) }
    }

    func waitForCaptureInventories() async throws {
        let pending = inventories.values.filter { $0.capture && $0.failure == nil }
        let spools = Dictionary(grouping: pending, by: { $0.spool.id }).values.compactMap { $0.first?.spool }
        for spool in spools {
            try Task.checkCancellation()
            try await spool.waitForPendingCleanup()
        }
    }

    private func removalReport(_ spool: BodySpool, discover: Bool = false) -> BodySpool.NameReport {
        { [weak self, weak spool] name, outcome in
            guard let self, let spool else { return }
            let file = BodyFileName(spoolID: spool.id, name: name)
            if discover, self.files[file] == nil {
                switch outcome {
                case .failed(_, let bytes, _):
                    self.charge(name, bytes: bytes, in: spool)
                case .gone(let pins) where !pins.inodes.isEmpty:
                    self.charge(name, bytes: pins.inodes.values.reduce(0, +), in: spool)
                case .gone:
                    break
                }
            }
            self.settle(file, outcome: outcome)
        }
    }

    private func settle(_ file: BodyFileName, outcome: BodySpool.NameRemoval) {
        guard let body = files[file] else { return }
        let held: Int
        switch outcome {
        case .failed(let error, _, let pins):
            held = pins.exportBytes
            files[file]?.state = .failed(error, .now())
            scheduleRetry()
        case .gone(let pins):
            held = pins.exportBytes
            if pins.inodes.isEmpty {
                files.removeValue(forKey: file)
                bytes -= body.bytes
                if overlap == file { overlap = nil }
            } else {
                files[file]?.state = .unlinked(Set(pins.inodes.keys))
            }
        }
        files[file]?.exportBytes = held
        exportBytes += held - body.exportBytes
        if held > body.exportBytes { exportsGrew() }
        scheduleReleased()
    }

    private func scheduleReleased() {
        // A retired directory can report many names at once. Recheck after applying their outcomes.
        guard !releaseScheduled else { return }
        releaseScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            releaseScheduled = false
            released()
        }
    }

    private func take(_ inventory: Inventory) {
        let spool = inventory.spool
        let id = inventory.id
        inventories[id] = inventory
        inventories[id]?.failure = nil
        let report = removalReport(spool, discover: inventory.capture)
        switch inventory.kind {
        case .unreferenced(let kept):
            spool.removeUnreferenced(keeping: kept, report: report) { [weak self] result in
                self?.settleInventory(id, result: result)
            }
        case .discard:
            let names = Set(files.keys.filter { $0.spoolID == spool.id }.map(\.name))
            spool.discard(known: names, report: report) { [weak self] result in
                guard let self else { return }
                switch result {
                case .inventoryFailed(let error):
                    self.settleInventory(id, result: .failure(error))
                case .directory(let removal):
                    self.settleInventory(id, result: .success(()))
                    self.settleDirectory(spool, result: removal)
                }
            }
        }
    }

    private func settleInventory(_ id: UUID, result: Result<Void, POSIXError>) {
        switch result {
        case .success:
            inventories.removeValue(forKey: id)
            scheduleReleased()
        case .failure(let error):
            // Unknown files can still be linked. Keep capture admission paused until we see the names.
            inventories[id]?.failure = (error, .now())
            scheduleRetry()
        }
    }

    private func settleDirectory(_ spool: BodySpool, result: Result<Void, POSIXError>) {
        switch result {
        case .success:
            failedDirectories.removeValue(forKey: spool.id)
        case .failure(let error):
            failedDirectories[spool.id] = (spool, error, .now())
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            self?.retry()
        }
    }

    private func retry() {
        retryScheduled = false
        let failed = files.compactMap { file, body -> (BodyFileName, DispatchTime)? in
            guard case .failed(_, let since) = body.state else { return nil }
            return (file, since)
        }.sorted { $0.1 < $1.1 }
        for (file, _) in failed.prefix(64) {
            guard let body = files[file], case .failed(let error, _) = body.state else { continue }
            files[file]?.state = .retrying(error)
            body.spool.delete([file.name], report: removalReport(body.spool))
        }
        let directories = failedDirectories.values.sorted { $0.failedAt < $1.failedAt }.prefix(16)
        for failure in directories {
            let spool = failure.spool
            failedDirectories.removeValue(forKey: spool.id)
            spool.retryDirectoryRemoval { [weak self] result in
                self?.settleDirectory(spool, result: result)
            }
        }
        let incomplete = inventories.values.compactMap { inventory -> (Inventory, DispatchTime)? in
            inventory.failure.map { (inventory, $0.failedAt) }
        }.sorted { $0.1 < $1.1 }
        for (inventory, _) in incomplete.prefix(16) { take(inventory) }
        if failed.count > 64 || !failedDirectories.isEmpty || incomplete.count > 16 { scheduleRetry() }
        released()
    }
}
