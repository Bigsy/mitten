import CryptoKit
import Darwin
import Foundation
import OSLog
import Synchronization

/// Where complete bodies live, for how long, and how much of them Mitten keeps. Change them here and nowhere else.
///
/// - Location: private directories under the per-user temporary directory. Local requests use a
///   separate directory so engine cleanup cannot remove their in-flight or retained bodies.
/// - Lifetime: a presentation's directory lasts until the presentation ends (next Start, Open Capture,
///   Close Window or any store reset) or Mitten quits. The engine can clean up its own directory
///   if Mitten dies. The next launch sweeps orphaned capture and replay directories.
/// - Encryption at rest: bodies are encrypted since slice 2 (2026-12-02).
///   Every read and write of a body goes through `BodySpool` here and the engine's writer, so the
///   format changes in one place on each side.
struct BodySpoolPolicy: Equatable, Sendable {
    var bodyLimit = 64 * 1024 * 1024
    var sessionLimit = 1024 * 1024 * 1024
    var ceiling = 1024 * 1024 * 1024 + 256 * 1024 * 1024
    var freeSpaceFloor = 2 * 1024 * 1024 * 1024
    var writerQueue = 32 * 1024 * 1024
    var replacementOverlapLimit: Int { min(bodyLimit, max(0, ceiling - sessionLimit)) }

    /// A directory without its owner lock is swept only once it is this old, so a directory that
    /// another instance is still creating survives.
    static let orphanAge: TimeInterval = 60
    /// How often a presentation touches its lock and directory. macOS's daily cleaner of temporary
    /// files removes items untouched for 3 days, and the engine reads a missing lock as a discarded
    /// presentation.
    static let lockRefresh: TimeInterval = 3600

    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("com.hedworth.Mitten", isDirectory: true)
            .appendingPathComponent("Bodies", isDirectory: true)
    }

    /// The policy for this process. Debug builds accept `MITTEN_BODY_LIMITS` for native checks.
    static let current: Self = {
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["MITTEN_BODY_LIMITS"], let policy = Self(engineLimits: text) {
            return policy
        }
        #endif
        return Self()
    }()

    /// The limits as the engine reads them from `MITTEN_BODY_LIMITS`.
    var engineLimits: String {
        "body=\(bodyLimit),ceiling=\(ceiling),floor=\(freeSpaceFloor),queue=\(writerQueue)"
    }

    init() {}

    init?(engineLimits text: String) {
        var values: [String: Int] = [:]
        for field in text.split(separator: ",") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let value = Int(pair[1]), value >= 0, values[String(pair[0])] == nil else { return nil }
            values[String(pair[0])] = value
        }
        guard Set(values.keys) == ["body", "ceiling", "floor", "queue"], let body = values["body"], body > 0,
              let ceiling = values["ceiling"], ceiling >= body, let queue = values["queue"], queue >= 64 * 1024 else { return nil }
        bodyLimit = body
        self.ceiling = ceiling
        sessionLimit = max(body, ceiling - min(256 * 1024 * 1024, ceiling / 5))
        freeSpaceFloor = values["floor"] ?? 0
        writerQueue = queue
    }
}

struct BodyFileName: Hashable, Sendable {
    let spoolID: String
    let name: String
}

struct BodyInode: Hashable, Sendable {
    let device: dev_t
    let number: ino_t

    init(_ info: stat) {
        device = info.st_dev
        number = info.st_ino
    }
}

/// A presentation's private spool directory. The engine writes bodies into it; Mitten deletes them.
///
/// The directory is 0700 and its files 0600, under a 0700 root that Time Machine and Spotlight skip.
/// Mitten holds an exclusive lock on `owner.lock` for as long as the presentation lasts, so the next
/// launch, or another running Mitten, can tell a live directory from an orphan.
final class BodySpool: @unchecked Sendable {
    static let lockName = "owner.lock"
    /// A new spool creates and locks its owner lock under this name, then renames it to `lockName`. Creating
    /// and locking in one open is not atomic: a sweep, here or in another Mitten, could take the lock between
    /// the two and remove the new directory as an orphan. Sweeps open only `lockName`, so they never see an
    /// unlocked owner lock. A sweep removes this name only with the rest of an orphan.
    static let unpublishedLockName = "owner.lock.new"
    /// The spool protocol this build reads, as the engine announces it in `ready`: 2 is encrypted at rest.
    static let protocolVersion = 2

    let id: String
    let directory: URL
    var path: String { directory.path }
    private let root: Int32
    private let descriptor: Int32
    private let lock: Int32
    private let queue = DispatchQueue(label: "Mitten body spool", qos: .utility)
    private let replacementLock = NSLock()
    private var discarded = false
    private var replaced = false
    private var opened = 0
    // Bound the extents that exports can keep alive across independent presentations.
    private static let exportReservation = Mutex(0)
    private static let exportLog = Logger(subsystem: "com.hedworth.Mitten", category: "body export")
    private struct ExportClone {
        let source: BodySpool
        let inode: BodyInode
        var unlinked = false
    }

    private var exportClones: [String: ExportClone] = [:]
    #if DEBUG
    private var unlinkAttempts = 0
    var unlinkAttemptsForTesting: Int { queue.sync { unlinkAttempts } }
    #endif
    private struct Pins {
        let bytes: Int
        var readers = 0
        var exports = 0
    }

    private var pins: [String: [BodyInode: Pins]] = [:]
    private var removalObservers: [String: NameReport] = [:]

    struct RemovalPins: Sendable {
        let inodes: [BodyInode: Int]
        let exportBytes: Int
    }

    enum NameRemoval: Sendable {
        case gone(RemovalPins)
        case failed(POSIXError, bytes: Int, pins: RemovalPins)
    }

    typealias NameReport = @MainActor @Sendable (String, NameRemoval) -> Void
    enum Disposal: Sendable {
        case inventoryFailed(POSIXError)
        case directory(Result<Void, POSIXError>)
    }

    typealias CleanupReport = @MainActor @Sendable (Result<Void, POSIXError>) -> Void
    /// The presentation key: random, held only in memory, handed to the engine on its standard input,
    /// and dropped with the directory. CryptoKit clears its storage when it is freed.
    private var key: SymmetricKey?
    private var refresher: DispatchSourceTimer?

    /// `key`, `lockRefresh` and `beforePublishingLock` are for tests; a presentation always gets a fresh random key.
    convenience init(root rootURL: URL = BodySpoolPolicy.root, id: String, key: SymmetricKey = SymmetricKey(size: .bits256),
                     lockRefresh: TimeInterval = BodySpoolPolicy.lockRefresh, beforePublishingLock: () -> Void = {}) throws {
        guard key.bitCount == 256 else { throw POSIXError(.EINVAL) }
        guard UUID(uuidString: id) != nil, !id.contains("/") else { throw POSIXError(.EINVAL) }
        try self.init(owning: Self.openRoot(rootURL), rootURL: rootURL, id: id, key: key, lockRefresh: lockRefresh,
                      beforePublishingLock: beforePublishingLock)
    }

    private init(owning root: Int32, rootURL: URL, id: String, key: SymmetricKey,
                 lockRefresh: TimeInterval = BodySpoolPolicy.lockRefresh, beforePublishingLock: () -> Void = {}) throws {
        guard mkdirat(root, id, 0o700) == 0 else {
            let error = POSIXError.current
            close(root)
            throw error
        }
        var opened: [Int32] = [root]
        do {
            let descriptor = openat(root, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError.current }
            opened.append(descriptor)
            let lock = openat(descriptor, Self.unpublishedLockName,
                              O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw POSIXError.current }
            opened.append(lock)
            beforePublishingLock()
            // The lock belongs to the open file, so it holds across the rename. Never replace an existing name.
            guard renameatx_np(descriptor, Self.unpublishedLockName, descriptor, Self.lockName, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError.current
            }
            self.root = root
            self.descriptor = descriptor
            self.lock = lock
        } catch {
            if opened.count > 2 {
                unlinkat(opened[1], Self.unpublishedLockName, 0)
                close(opened[2])
            }
            if opened.count > 1 { close(opened[1]) }
            unlinkat(root, id, AT_REMOVEDIR)
            close(root)
            throw error
        }
        self.id = id
        self.key = key
        directory = rootURL.appendingPathComponent(id, isDirectory: true)
        let refresher = DispatchSource.makeTimerSource(queue: queue)
        refresher.schedule(deadline: .now() + lockRefresh, repeating: lockRefresh,
                           leeway: .milliseconds(Int(min(60, lockRefresh / 10) * 1000)))
        refresher.setEventHandler { [weak self] in self?.refreshLock() }
        refresher.activate()
        self.refresher = refresher
    }

    deinit {
        _ = try? removeAll()
        close(descriptor)
        close(root)
    }

    func mockRunKey() -> SymmetricKey? {
        queue.sync {
            guard !discarded, let key else { return nil }
            let info = Data("Mitten mock publication v1\0\(id.lowercased())".utf8)
            return HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: info, outputByteCount: 32)
        }
    }

    /// Writes the presentation key to the engine's standard input, then closes it. The key never
    /// appears in the engine's arguments or environment, which other processes of this user can read.
    /// False if the presentation has ended or the engine is not reading.
    @discardableResult
    func handOffKey(to handle: FileHandle) -> Bool {
        defer { try? handle.close() }
        guard let key = queue.sync(execute: { discarded ? nil : key }) else { return false }
        let fd = handle.fileDescriptor
        // An engine that has already exited must not take Mitten down with SIGPIPE.
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return false }
        return key.withUnsafeBytes { (try? writeAll(fd, $0)) != nil }
    }

    /// Writes one complete body, encrypted, as the engine would. An empty body has no file.
    @discardableResult
    func write(_ name: String, contents: Data) throws -> Int {
        guard Self.isBodyName(name) else { throw POSIXError(.EINVAL) }
        guard !contents.isEmpty else { return 0 }
        // The reader refuses a file over the per-body cap, so never write one.
        guard BodyFormat.diskSize(contents.count) <= BodySpoolPolicy.current.bodyLimit else { throw POSIXError(.EFBIG) }
        let writer = try startWrite(name)
        try writer.append(contents)
        return try writer.finish()
    }

    /// A single caller owns this writer from creation to finish or abort. Spool disposal may unlink
    /// its descriptor at any time, including while an append is in progress.
    func startWrite(_ name: String) throws -> IncrementalWriter {
        guard Self.isBodyName(name) else { throw POSIXError(.EINVAL) }
        let (fd, key) = try queue.sync { () throws -> (Int32, SymmetricKey) in
            guard !discarded, let key else { throw POSIXError(.ENOENT) }
            let fd = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError.current }
            return (fd, key)
        }
        do {
            return try IncrementalWriter(fd: fd, name: name, key: key, spool: self)
        } catch {
            close(fd)
            delete([name])
            throw error
        }
    }

    final class IncrementalWriter {
        private var fd: Int32
        private let name: String
        private let spool: BodySpool
        private var writer: BodyWriter
        private var bytes = 0

        var diskBytes: Int { writer.diskBytes }

        fileprivate init(fd: Int32, name: String, key: SymmetricKey, spool: BodySpool) throws {
            self.fd = fd
            self.name = name
            self.spool = spool
            writer = try BodyWriter(descriptor: fd, name: name, key: key)
        }

        deinit { abort() }

        func append(_ data: Data) throws {
            guard fd >= 0, data.count <= BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit) - bytes else {
                throw POSIXError(.EFBIG)
            }
            do {
                try writer.write(data)
                bytes += data.count
            } catch {
                abort()
                throw error
            }
        }

        func finish() throws -> Int {
            guard fd >= 0 else { throw POSIXError(.EINVAL) }
            do { try writer.finish() }
            catch { abort(); throw error }
            close(fd)
            fd = -1
            return writer.diskBytes
        }

        func abort() {
            guard fd >= 0 else { return }
            close(fd)
            fd = -1
            spool.delete([name])
        }
    }

    func hasSpaceForReplay(_ bytes: Int) -> Bool {
        // The filesystem check need not wait behind body writes or cleanup on the spool queue.
        var info = statfs()
        return statfs(path, &info) == 0 && Self.hasFreeSpace(info, reserving: bytes)
    }

    private static func hasFreeSpace(_ info: statfs, reserving bytes: Int = 0) -> Bool {
        guard info.f_bsize > 0 else { return false }
        let threshold = UInt64(BodySpoolPolicy.current.freeSpaceFloor) + UInt64(bytes)
        return info.f_bavail > threshold / UInt64(info.f_bsize)
    }


    /// A successful unlink only settles the name. Report again when an unlinked reader closes.
    private func remove(_ name: String, report: NameReport?) {
        #if DEBUG
        unlinkAttempts += 1
        #endif
        if unlinkat(descriptor, name, 0) != 0 {
            let error = POSIXError.current
            if error.code != .ENOENT {
                guard let report else { return }
                let pins = removalPins(name)
                var info = stat()
                if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    let bytes = info.st_mode & S_IFMT == S_IFREG ? Int(info.st_size) : 0
                    DispatchQueue.main.async { report(name, .failed(error, bytes: bytes, pins: pins)) }
                    return
                }
                if errno != ENOENT {
                    DispatchQueue.main.async { report(name, .failed(error, bytes: BodySpoolPolicy.current.bodyLimit, pins: pins)) }
                    return
                }
            }
        }
        exportClones[name]?.unlinked = true
        releaseUnlinkedClone(name)
        if let report, pins[name] != nil { removalObservers[name] = report }
        reportRemoval(name, to: report)
    }

    private func removalPins(_ name: String) -> RemovalPins {
        let extents = pins[name] ?? [:]
        return RemovalPins(inodes: extents.mapValues(\.bytes),
                           exportBytes: extents.values.reduce(0) { $0 + ($1.exports > 0 ? $1.bytes : 0) })
    }

    /// Hold off new pins until the synchronous archive replacement resolves. Readers
    /// wait outside the spool queue so cleanup and pin releases can still run.
    func prepareForReplacement() -> [String: Int] {
        replacementLock.lock()
        return queue.sync { pins.mapValues { $0.values.reduce(0) { $0 + $1.bytes } } }
    }

    func finishReplacement(committing: Bool) {
        if committing { queue.sync { replaced = true } }
        replacementLock.unlock()
    }

    private func reportRemoval(_ name: String, to report: NameReport? = nil) {
        guard let report = report ?? removalObservers[name] else { return }
        let pins = removalPins(name)
        if pins.inodes.isEmpty { removalObservers.removeValue(forKey: name) }
        DispatchQueue.main.async { report(name, .gone(pins)) }
    }

    /// Deletes these body names, for evicted rows and released bodies.
    func delete(_ names: [String], report: NameReport? = nil, completion: @escaping @Sendable () -> Void = {}) {
        queue.async {
            for name in names where Self.isBodyName(name) { self.remove(name, report: report) }
            completion()
        }
    }

    /// After the engine has exited: deletes files that no `stored` record describes.
    func removeUnreferenced(keeping names: Set<String>, report: NameReport? = nil, completion: CleanupReport? = nil) {
        queue.async {
            let result: Result<Void, POSIXError>
            do throws(POSIXError) {
                if !self.discarded {
                    for name in try Self.entries(self.descriptor) where Self.isBodyName(name) && !names.contains(name) {
                        self.remove(name, report: report)
                    }
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            if let completion { DispatchQueue.main.async { completion(result) } }
        }
    }

    /// Ends the presentation. Inspect unreported names once, including names whose removal fails.
    /// The directory descriptor stays valid for individual name retries.
    func discard(known names: Set<String> = [], report: NameReport? = nil,
                 completion: (@MainActor @Sendable (Disposal) -> Void)? = nil) {
        queue.async {
            let result: Disposal
            do throws(POSIXError) { result = .directory(try self.removeAll(known: names, report: report)) }
            catch { result = .inventoryFailed(error) }
            if let completion { DispatchQueue.main.async { completion(result) } }
        }
    }

    /// Directory metadata gets its own retry. Body names are retried by their accounting owner.
    func retryDirectoryRemoval(report: @escaping CleanupReport) {
        queue.async {
            unlinkat(self.descriptor, Self.lockName, 0)
            let result = self.removeDirectory()
            DispatchQueue.main.async { report(result) }
        }
    }

    /// Ends the presentation now, waiting for any work already queued on the spool.
    func discardNow() {
        queue.sync { _ = try? removeAll() }
    }

    /// Quit: ends every presentation together and waits until `deadline` at most. Deleting is quick (about 0.25 s
    /// for 1 GiB of bodies), but a spool's queue can still be busy with earlier work. Keys are held only in memory,
    /// so files left when the process exits cannot be read, and a later launch's sweep removes them.
    /// True when every spool finished in time.
    @discardableResult
    static func discardAll(_ spools: [BodySpool], by deadline: DispatchTime) -> Bool {
        let group = DispatchGroup()
        for spool in spools {
            spool.queue.async(group: group) { _ = try? spool.removeAll() }
        }
        return group.wait(timeout: deadline) == .success
    }

    #if DEBUG
    @MainActor var pendingCleanupQueuedForTesting: (() -> Void)?
    #endif

    /// Lets inventory work already queued on this spool deliver its results on the main actor.
    @MainActor
    func waitForPendingCleanup() async throws {
        let (reports, settled) = AsyncStream<Void>.makeStream()
        queue.async {
            DispatchQueue.main.async { settled.finish() }
        }
        #if DEBUG
        pendingCleanupQueuedForTesting?()
        #endif
        // Cancelling the iterator releases the import even while the old spool is still busy.
        var iterator = reports.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    #if DEBUG
    /// Waits for earlier deletions. For tests.
    func settle() {
        queue.sync {}
    }
    #endif

    /// How many times a body was opened for reading. For tests: the table, scrolling and filtering never read.
    var openCount: Int {
        queue.sync { opened }
    }

    /// Owns the encrypted clones. Only the body being read needs a file descriptor.
    final class ExportSnapshot: Sendable {
        private let scratch: Mutex<BodySpool?>
        private let bodies: [String: Result<Int, any Error>]

        fileprivate init(scratch: BodySpool?, bodies: [String: Result<Int, any Error>] = [:]) {
            self.scratch = Mutex(scratch)
            self.bodies = bodies
        }

        deinit { discard() }

        /// Includes failed checks so a native archive can distinguish corruption from a missing source.
        func contains(_ name: String) -> Bool { bodies[name] != nil }

        /// A missing or ineligible body has no reader. An unsafe file or failed verification throws.
        func open(_ name: String) throws -> BodyReader? {
            guard BodySpool.isBodyName(name) else { throw POSIXError(.EINVAL) }
            guard let body = bodies[name] else { return nil }
            let length = try body.get()
            guard let spool = scratch.withLock({ $0 }) else { return nil }
            do {
                let reader = try spool.open(name)
                guard reader.length == length else { throw BodyReader.Failure.corrupt }
                return reader
            } catch let error as POSIXError where error.code == .ENOENT {
                return nil
            }
        }

        func discard() {
            scratch.withLock {
                $0?.discardExportFiles()
                $0 = nil
            }
        }

        #if DEBUG
        var scratchForTesting: BodySpool? { scratch.withLock { $0 } }
        #endif
    }

    /// Clone eligible ciphertext while deletion and presentation disposal wait on the same queue.
    /// The scratch directory has its own lifetime, with the original key and unchanged body names.
    func makeExportSnapshot(for records: [String: StoredBody], includeIncomplete: Bool = false,
                            measureVolume: ((Int32) throws -> statfs)? = nil,
                            didClone: () -> Void = {}) throws -> ExportSnapshot {
        replacementLock.lock()
        defer { replacementLock.unlock() }
        return try withUnsafeCurrentTask { task in
            try queue.sync { () throws -> ExportSnapshot in
                if task?.isCancelled == true { throw CancellationError() }
                guard !discarded, !replaced, let key else { return ExportSnapshot(scratch: nil) }
                var scratch: BodySpool?
                var bodies: [String: Result<Int, any Error>] = [:]
                do {
                    for (name, body) in records where body.onDisk && (body.complete || includeIncomplete) {
                        if task?.isCancelled == true { throw CancellationError() }
                        guard Self.isBodyName(name) else { throw POSIXError(.EINVAL) }
                        let fd: Int32
                        let info: stat
                        do throws(POSIXError) {
                            (fd, info) = try openBodyFile(name)
                        } catch {
                            if error.code != .ENOENT { bodies[name] = .failure(error) }
                            continue
                        }
                        defer { close(fd) }
                        // clonefile copies file flags. Refuse a source whose clone might resist unlink.
                        let protected = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK)
                        guard info.st_flags & protected == 0 else {
                            bodies[name] = .failure(POSIXError(.EPERM))
                            continue
                        }
                        guard info.st_size == body.diskBytes else {
                            bodies[name] = .failure(BodyReader.Failure.corrupt)
                            continue
                        }
                        let destination: BodySpool
                        if let scratch {
                            destination = scratch
                        } else {
                            // APFS shares the source data blocks. The clone needs room for metadata,
                            // while future capture writes still do their own free-space checks.
                            let volume = try (measureVolume ?? Self.volumeSpace)(root)
                            guard Self.hasFreeSpace(volume) else { throw POSIXError(.ENOSPC) }
                            let scratchRoot = fcntl(root, F_DUPFD_CLOEXEC, 0)
                            guard scratchRoot >= 0 else { throw POSIXError.current }
                            destination = try BodySpool(owning: scratchRoot, rootURL: directory.deletingLastPathComponent(),
                                                        id: UUID().uuidString, key: key)
                            scratch = destination
                        }
                        try cloneForExport(fd, name: name, info: info, to: destination)
                        bodies[name] = .success(body.bytes)
                        didClone()
                    }
                    if task?.isCancelled == true { throw CancellationError() }
                    return ExportSnapshot(scratch: scratch, bodies: bodies)
                } catch {
                    scratch?.discardExportFiles()
                    throw error
                }
            }
        }
    }

    static func volumeSpace(_ fd: Int32) throws -> statfs {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { throw POSIXError.current }
        return info
    }

    /// The source queue serializes clone creation and unlink. The scratch spool is still private
    /// to this builder. Every clone of one immutable source contributes to the same extent charge.
    private func cloneForExport(_ fd: Int32, name: String, info: stat, to scratch: BodySpool) throws {
        let inode = BodyInode(info)
        let bytes = Int(info.st_size)
        let firstClone = (pins[name]?[inode]?.exports ?? 0) == 0
        if firstClone {
            try Self.exportReservation.withLock { reserved in
                guard bytes <= BodySpoolPolicy.current.sessionLimit - reserved else { throw POSIXError(.ENOSPC) }
                reserved += bytes
            }
        }
        guard fclonefileat(fd, scratch.descriptor, name, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
            let error = POSIXError.current
            if firstClone { Self.exportReservation.withLock { $0 -= bytes } }
            throw error
        }
        pins[name, default: [:]][inode, default: Pins(bytes: bytes)].exports += 1
        scratch.exportClones[name] = ExportClone(source: self, inode: inode)
    }

    private func discardExportFiles() {
        queue.sync { removeExportFiles() }
    }

    /// After the snapshot owner goes away, the retry keeps this spool and its outstanding charges
    /// alive. A scratch reader only keeps the charge of the clone it has open.
    private func removeExportFiles(retrying: Bool = false) {
        do {
            try removeAll(known: Set(exportClones.keys)).get()
            guard exportClones.values.allSatisfy(\.unlinked) else { throw POSIXError(.EBUSY) }
        } catch {
            if !retrying { Self.exportLog.error("Retrying body snapshot cleanup after \(error.localizedDescription, privacy: .public)") }
            queue.asyncAfter(deadline: .now() + .seconds(1)) { self.removeExportFiles(retrying: true) }
        }
    }

    private func releaseUnlinkedClone(_ name: String) {
        guard pins[name] == nil, let clone = exportClones[name], clone.unlinked else { return }
        exportClones.removeValue(forKey: name)
        clone.source.queue.async { clone.source.releasePin(name, inode: clone.inode, export: true) }
    }

    private func openBodyFile(_ name: String) throws(POSIXError) -> (Int32, stat) {
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError.current }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size <= off_t(BodySpoolPolicy.current.bodyLimit) else {
            close(fd)
            throw POSIXError(.EPERM)
        }
        return (fd, info)
    }

    /// Opens and registers the descriptor before unlink can run. Verification happens off the spool queue.
    func open(_ name: String) throws -> BodyReader {
        guard Self.isBodyName(name) else { throw POSIXError(.EINVAL) }
        let (fd, info, key) = try replacementLock.withLock {
            try queue.sync { () throws -> (Int32, stat, SymmetricKey) in
                guard !discarded, !replaced, let key else { throw POSIXError(.ENOENT) }
                opened += 1
                let (fd, info) = try openBodyFile(name)
                pins[name, default: [:]][BodyInode(info), default: Pins(bytes: Int(info.st_size))].readers += 1
                return (fd, info, key)
            }
        }
        let file = BodyFileName(spoolID: id, name: name)
        let inode = BodyInode(info)
        return try BodyReader(descriptor: fd, file: file, info: info, key: key) {
            self.queue.async { self.releasePin(name, inode: inode, export: false) }
        }
    }

    private func releasePin(_ name: String, inode: BodyInode, export: Bool) {
        guard var extent = pins[name]?[inode] else { return }
        if export {
            extent.exports -= 1
            if extent.exports == 0 { Self.exportReservation.withLock { $0 -= extent.bytes } }
        } else {
            extent.readers -= 1
        }
        if extent.readers == 0 && extent.exports == 0 {
            pins[name]?.removeValue(forKey: inode)
            if pins[name]?.isEmpty == true { pins.removeValue(forKey: name) }
        } else {
            pins[name]?[inode] = extent
        }
        releaseUnlinkedClone(name)
        reportRemoval(name)
    }

    /// Touches the lock and the directory, so the system's cleaner of old temporary files leaves a
    /// long presentation alone.
    private func refreshLock() {
        guard !discarded else { return }
        _ = futimens(lock, nil)
        _ = futimens(descriptor, nil)
    }

    private func removeAll(known names: Set<String> = [], report: NameReport? = nil) throws(POSIXError) -> Result<Void, POSIXError> {
        if !discarded {
            discarded = true
            key = nil
            refresher?.cancel()
            close(lock)
        }
        // A still-running engine notices the missing lock and discards anything it writes after this.
        unlinkat(descriptor, Self.lockName, 0)
        let entries = try Self.entries(descriptor).filter(Self.isBodyName)
        for name in names.union(entries) where Self.isBodyName(name) { remove(name, report: report) }
        return removeDirectory()
    }

    private func removeDirectory() -> Result<Void, POSIXError> {
        var entry = stat()
        guard fstatat(root, id, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            let error = POSIXError.current
            return error.code == .ENOENT ? .success(()) : .failure(error)
        }
        var owned = stat()
        guard fstat(descriptor, &owned) == 0 else { return .failure(POSIXError.current) }
        guard BodyInode(entry) == BodyInode(owned) else { return .failure(POSIXError(.ESTALE)) }
        guard unlinkat(root, id, AT_REMOVEDIR) != 0 else { return .success(()) }
        let error = POSIXError.current
        return error.code == .ENOENT ? .success(()) : .failure(error)
    }

    // MARK: Root and sweep

    /// Opens the root, creating it and its parent as private directories. Refuses a symlink, a
    /// directory of another user, or one that others can read.
    static func openRoot(_ url: URL) throws -> Int32 {
        // The per-user temporary directory itself is trusted; create the last two levels privately.
        let base = url.deletingLastPathComponent().deletingLastPathComponent()
        var descriptor = Darwin.open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError.current }
        for component in [url.deletingLastPathComponent().lastPathComponent, url.lastPathComponent] {
            if mkdirat(descriptor, component, 0o700) != 0 && errno != EEXIST {
                close(descriptor)
                throw POSIXError.current
            }
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(descriptor)
            guard next >= 0 else { throw POSIXError.current }
            var info = stat()
            guard fstat(next, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                close(next)
                throw POSIXError(.EPERM)
            }
            descriptor = next
        }
        // Every time, so a root left by an earlier build gets them too. The per-user temporary
        // directory is neither indexed nor backed up today; these hold if the root ever moves.
        let marker = openat(descriptor, ".metadata_never_index", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if marker >= 0 { close(marker) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
        return descriptor
    }

    /// At launch: deletes every presentation directory whose owner has gone.
    static func sweep(root url: URL = BodySpoolPolicy.root, now: Date = Date()) {
        let root = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return }
        for name in (try? entries(root)) ?? [] where UUID(uuidString: name) != nil {
            let directory = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { continue }
            defer { close(directory) }
            // Taking the lock succeeds only when its owner has gone. Hold it until the directory is gone.
            let lock = openat(directory, lockName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            defer { if lock >= 0 { close(lock) } }
            if lock >= 0 {
                // Orphaned.
            } else if errno == ENOENT {
                var details = stat()
                guard fstat(directory, &details) == 0,
                      now.timeIntervalSince1970 - Double(details.st_mtimespec.tv_sec) > BodySpoolPolicy.orphanAge else { continue }
            } else {
                // Held by a running Mitten, or not ours to judge.
                continue
            }
            guard let names = try? entries(directory) else { continue }
            for entry in names where isBodyName(entry) || entry == lockName || entry == unpublishedLockName {
                unlinkat(directory, entry, 0)
            }
            unlinkat(root, name, AT_REMOVEDIR)
        }
    }

    static func entries(_ descriptor: Int32) throws(POSIXError) -> [String] {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw POSIXError.current }
        guard let stream = fdopendir(copy) else {
            let error = POSIXError.current
            close(copy)
            throw error
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw POSIXError.current }
                return names
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
    }

    /// A flow ID that is safe as a file name: 1 to 128 ASCII letters, digits and dashes, starting with a
    /// letter or digit. The engine writes only mitmproxy's lowercase UUIDs.
    static func isFlowID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count), bytes[0] != 45 else { return false }
        return bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
    }

    static func isBodyName(_ name: String) -> Bool {
        for side in [".request", ".response"] where name.hasSuffix(side) {
            return isFlowID(String(name.dropLast(side.count)))
        }
        return false
    }
}
