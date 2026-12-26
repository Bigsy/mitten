import CryptoKit
import Darwin
import Foundation

protocol SavedMockBodyKeyProvider {
    /// Only an absent item returns nil. A locked Keychain or unreadable item throws.
    func load() throws -> SymmetricKey?
    /// Called with the exclusive store lock held, after ruling out use of an earlier key.
    func create() throws -> SymmetricKey
}

/// App-owned storage and commit ordering. The saved-rule model supplies the metadata codec so it
/// owns rule validation. This store owns files, key lifetime and snapshot authority.
final class SavedMockBodyStore: @unchecked Sendable {
    static let editableLimit = 4 << 20
    static let bodyLimit = 16 << 20
    static let ruleLimit = 64

    struct Limits {
        var referenced = 256 << 20
        var total = 288 << 20
        var metadata = 40 << 20
        var freeSpaceFloor = 2 << 30
    }

    enum Failure: LocalizedError, Equatable {
        case invalidSnapshot, metadataLimit, snapshotChanged, uncertainCommit
        case missingKey, keychainUnavailable
        case bodyLimit, bodyBudget, diskLow, draftClosed, decodeBusy, storageBusy
        case unfinished(BodyDecoder.End)
        case bodyUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .invalidSnapshot: "The saved rules snapshot is damaged or unsupported."
            case .metadataLimit: "The saved rules snapshot exceeds its size limit."
            case .snapshotChanged: "Saved rules changed in another window or process. Reload them before saving."
            case .uncertainCommit: "Mitten could not confirm the save. Reload saved rules before retrying."
            case .missingKey: "The encryption key for saved mock bodies is missing."
            case .keychainUnavailable: "The login Keychain could not provide the key for saved mock bodies."
            case .bodyLimit: "The mock body exceeds its size limit."
            case .bodyBudget: "There is not enough space in the saved mock body store."
            case .diskLow: "The volume is low on free disk space."
            case .draftClosed: "This mock draft is no longer writable."
            case .decodeBusy: "Mitten is already preparing a mock body."
            case .storageBusy: "Saved rule storage is busy. Wait for the other operation to finish, then try again."
            case .unfinished(.capped): "The decoded mock body exceeds its size limit."
            case .unfinished(.exhausted): "The mock body reached the decoder work limit."
            case .unfinished: "The mock body did not decode completely."
            case .bodyUnavailable(let name): "Saved mock body \(name) is missing or damaged."
            }
        }
    }

    struct Reference: Codable, Equatable, Sendable {
        enum Mode: String, Codable, Sendable { case editable, readOnly }

        let name: String
        let bytes: Int
        let sha256: String
        let mode: Mode

        fileprivate var valid: Bool {
            SavedMockBodyStore.isName(name)
                && (1...SavedMockBodyStore.limit(for: mode)).contains(bytes)
                && sha256.isLowercaseSHA256
        }
    }

    struct Index {
        var ruleCount = 0
        var usesKey = false
        var bodies: [Reference] = []
    }

    struct Snapshot {
        struct Revision: Equatable {
            fileprivate let digest: SHA256.Digest?
        }

        let data: Data?
        let revision: Revision
        let index: Index
    }

    /// Injection points immediately before the corresponding durable operation.
    enum Checkpoint: Equatable {
        case keyCreated, syncBlob, syncBodies, syncMetadata, renameMetadata, syncCommit, syncRecovery
    }

    typealias Validate = (Data) throws -> Index

    private static let metadataName = "rules.v2.json"
    private static let ownerName = "owner.lock"
    private static let scratchPrefix = ".snapshot-"
    private static let decodeLock = NSLock()

    private let rules: SavedMockBodyFile
    private let bodies: SavedMockBodyFile
    private let staging: SavedMockBodyFile
    private let keys: any SavedMockBodyKeyProvider
    private let limits: Limits
    private let validate: Validate
    private let checkpoint: (Checkpoint) throws -> Void

    init(supportDirectory: URL, keys: any SavedMockBodyKeyProvider, limits: Limits = Limits(),
         checkpoint: @escaping (Checkpoint) throws -> Void = { _ in }, validate: @escaping Validate) throws {
        self.keys = keys
        self.limits = limits
        self.validate = validate
        self.checkpoint = checkpoint
        let root = try SavedMockBodyFile.support(supportDirectory)
        let rules = try root.directory("Rules", create: true)
        self.rules = rules
        _ = try rules.file(".metadata_never_index", flags: O_WRONLY | O_CREAT)
        var location = supportDirectory.appending(path: "Rules", directoryHint: .isDirectory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
        bodies = try rules.directory("Bodies", create: true)
        staging = try rules.directory("Staging", create: true)
    }

    /// The metadata can be displayed even when the Keychain or a body is unavailable.
    func load() throws -> Snapshot {
        try withStoreLock(LOCK_SH) { try loadLocked() }
    }

    /// Reread and sync the authoritative snapshot before collecting abandoned files. Call on
    /// startup, after an uncertain save, or on retry. Writers perform the same recovery first.
    func recover() throws -> Snapshot {
        try withStoreLock(LOCK_EX) { try prepareLocked().snapshot }
    }

    func makeDraft(reserving bytes: Int, basedOn revision: Snapshot.Revision) throws -> Draft {
        guard (0...Self.bodyLimit).contains(bytes) else { throw Failure.bodyLimit }
        return try withStoreLock(LOCK_EX) {
            let current = try prepareLocked().snapshot
            guard current.revision == revision else { throw Failure.snapshotChanged }
            let reservation = BodyFormat.diskSize(bytes)
            let usage = try diskUsage()
            guard reservation <= limits.total - usage.bodies else { throw Failure.bodyBudget }
            try checkFreeSpace(reserving: reservation + usage.reservations)
            let name = Self.newName()
            let directory = try staging.directory(name, create: true, exclusive: true)
            do {
                let owner = try directory.file(Self.ownerName, flags: O_RDWR | O_CREAT | O_EXCL | O_EXLOCK)
                try owner.write(Data(String(reservation).utf8))
                return Draft(store: self, directory: directory, owner: owner, name: name,
                             reservedBytes: bytes, revision: revision)
            } catch {
                try? removeDraft(name, directory: directory)
                throw error
            }
        }
    }

    /// Streams a currently referenced blob under a shared store lock. A consumer that stages
    /// output must discard it if this throws, including a digest failure after the last chunk.
    func read(_ reference: Reference, consume: (Data) throws -> Void) throws {
        try withStoreLock(LOCK_SH) {
            let index = try loadLocked().index
            guard index.bodies.contains(reference) else { throw Failure.bodyUnavailable("unreferenced") }
            guard let key = try loadKey() else { throw Failure.missingKey }
            try verify(reference, in: bodies, key: key, consume: consume)
        }
    }

    /// Compare the editor's revision, install any new immutable blobs, then replace the snapshot.
    /// A metadata-only edit supplies no drafts. Installed drafts keep their staging link and
    /// reservation until the caller closes them.
    func commit(_ data: Data, basedOn revision: Snapshot.Revision, installing drafts: [Draft] = []) throws -> Snapshot {
        guard data.count <= limits.metadata else { throw Failure.metadataLimit }
        let index = try checkedIndex(data)
        let ordered = drafts.sorted { $0.name < $1.name }
        guard Set(ordered.map(\.name)).count == ordered.count,
              ordered.allSatisfy({ $0.store === self && $0.revision == revision }) else {
            throw Failure.snapshotChanged
        }
        var locked = 0
        defer { for draft in ordered.prefix(locked).reversed() { draft.lock.unlock() } }
        for draft in ordered {
            guard draft.lock.try() else { throw Failure.storageBusy }
            locked += 1
        }

        return try withStoreLock(LOCK_EX) {
            let (current, key) = try prepareLocked(alwaysLoadKey: index.usesKey)
            guard current.revision == revision else { throw Failure.snapshotChanged }
            guard index.usesKey || !current.index.usesKey else { throw Failure.invalidSnapshot }
            guard !index.usesKey || key != nil else { throw Failure.missingKey }
            let old = Dictionary(uniqueKeysWithValues: current.index.bodies.map { ($0.name, $0) })
            let added = index.bodies.filter { old[$0.name] == nil }
            guard index.bodies.allSatisfy({ old[$0.name] == nil || old[$0.name] == $0 }),
                  Set(added.map(\.name)) == Set(ordered.map(\.name)),
                  ordered.allSatisfy({ $0.owner != nil && $0.reference != nil }) else {
                throw Failure.invalidSnapshot
            }
            try checkFreeSpace(reserving: data.count + diskUsage().reservations)
            if !added.isEmpty {
                guard let key else { throw Failure.missingKey }
                let references = Dictionary(uniqueKeysWithValues: added.map { ($0.name, $0) })
                for draft in ordered {
                    guard let reference = draft.reference, references[draft.name] == reference else {
                        throw Failure.invalidSnapshot
                    }
                    try install(reference, from: draft.directory, key: key)
                }
                try checkpoint(.syncBodies)
                try bodies.sync()
            }
            try replaceMetadata(data)

            // The new snapshot is durable. Failures here leave reclaimable files. Keep a successful
            // save successful and retry cleanup on the next lock.
            try? sweepBodies(keeping: Set(index.bodies.map(\.name)))
            return snapshot(data: data, index: index)
        }
    }

    private func withStoreLock<T>(_ operation: Int32, _ action: () throws -> T) throws -> T {
        // Open a fresh description for each flock. Sharing one fd would make callers in the
        // same process share or convert each other's locks. Report contention without
        // waiting, including when the caller is on the main actor.
        let file = try rules.file("store.lock", flags: O_RDWR | O_CREAT)
        do { try file.lock(operation | LOCK_NB) }
        catch let error as POSIXError where error.code == .EWOULDBLOCK { throw Failure.storageBusy }
        return try withExtendedLifetime(file, action)
    }

    private func loadLocked() throws -> Snapshot {
        let file: SavedMockBodyFile
        do { file = try rules.file(Self.metadataName) }
        catch let error as POSIXError where error.code == .ENOENT { return snapshot(data: nil, index: Index()) }
        guard file.info.st_size <= limits.metadata else { throw Failure.metadataLimit }
        let data = try file.read(limit: limits.metadata)
        return snapshot(data: data, index: try checkedIndex(data))
    }

    private func checkedIndex(_ data: Data) throws -> Index {
        guard let index = try? validate(data), (0...Self.ruleLimit).contains(index.ruleCount),
              index.bodies.count <= index.ruleCount,
              index.bodies.allSatisfy(\.valid),
              Set(index.bodies.map(\.name)).count == index.bodies.count else {
            throw Failure.invalidSnapshot
        }
        guard index.usesKey || index.bodies.isEmpty else { throw Failure.invalidSnapshot }
        guard index.bodies.reduce(0, { $0 + BodyFormat.diskSize($1.bytes) }) <= limits.referenced else {
            throw Failure.bodyBudget
        }
        return index
    }

    private func snapshot(data: Data?, index: Index) -> Snapshot {
        Snapshot(data: data, revision: .init(digest: data.map { SHA256.hash(data: $0) }), index: index)
    }

    private func prepareLocked(alwaysLoadKey: Bool = false) throws -> (snapshot: Snapshot, key: SymmetricKey?) {
        let current = try loadLocked()
        // An earlier process may have renamed v2 and lost its directory sync. Reestablish
        // durability before relying on the new snapshot to remove anything.
        try checkpoint(.syncRecovery)
        try rules.sync()
        let key = try recoveryKey(for: current.index, alwaysLoadKey: alwaysLoadKey)
        try sweepDrafts()
        try sweepBodies(keeping: Set(current.index.bodies.map(\.name)))
        for name in try rules.entries where name.hasPrefix(Self.scratchPrefix)
            && Self.isName(String(name.dropFirst(Self.scratchPrefix.count))) {
            try rules.unlink(name)
        }
        return (current, key)
    }

    private func recoveryKey(for index: Index, alwaysLoadKey: Bool) throws -> SymmetricKey? {
        // A write that needs the key must check for an item even before the first body is saved.
        if alwaysLoadKey, let key = try loadKey() { return key }
        guard try index.usesKey || hasEncryptedFiles() else { return nil }
        guard !alwaysLoadKey, let key = try loadKey() else { throw Failure.missingKey }
        return key
    }

    private func loadKey() throws -> SymmetricKey? {
        do {
            let key = try keys.load()
            guard key == nil || key?.bitCount == 256 else { throw Failure.keychainUnavailable }
            return key
        } catch {
            throw Failure.keychainUnavailable
        }
    }

    private func stageKey(for revision: Snapshot.Revision) throws -> SymmetricKey {
        try withStoreLock(LOCK_EX) {
            let (current, key) = try prepareLocked(alwaysLoadKey: true)
            guard current.revision == revision else { throw Failure.snapshotChanged }
            if let key { return key }
            let created: SymmetricKey
            do { created = try keys.create() }
            catch { throw Failure.keychainUnavailable }
            guard created.bitCount == 256 else { throw Failure.keychainUnavailable }
            try checkpoint(.keyCreated)
            return created
        }
    }

    private func hasEncryptedFiles() throws -> Bool {
        if try !bodies.entries.isEmpty { return true }
        for name in try staging.entries where Self.isName(name) {
            let directory = try staging.directory(name)
            if try directory.entry(name) != nil { return true }
        }
        return false
    }

    private func install(_ reference: Reference, from directory: SavedMockBodyFile, key: SymmetricKey) throws {
        try verify(reference, in: directory, key: key) { _ in }
        // linkat never overwrites an immutable name. The draft still owns its inode until the
        // commit succeeds, so a failed save can be retried without reopening the capture.
        guard linkat(directory.fd, reference.name, bodies.fd, reference.name, 0) == 0 else {
            throw POSIXError.current
        }
        try checkpoint(.syncBlob)
        try bodies.file(reference.name).sync()
    }

    private func verify(_ reference: Reference, in directory: SavedMockBodyFile, key: SymmetricKey,
                        consume: (Data) throws -> Void) throws {
        let reader: BodyReader
        let unavailable = Failure.bodyUnavailable(reference.name)
        do {
            let file = try directory.file(reference.name)
            guard file.info.st_size == BodyFormat.diskSize(reference.bytes) else { throw unavailable }
            let fd = fcntl(file.fd, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { throw unavailable }
            reader = try BodyReader(descriptor: fd, file: .init(spoolID: "", name: reference.name),
                                    info: file.info, key: key, release: {})
        } catch {
            throw unavailable
        }
        guard reader.length == reference.bytes else { throw unavailable }
        var hash = SHA256()
        for index in 0..<reader.chunkCount {
            try Task.checkCancellation()
            guard let chunk = try? reader.chunk(index) else { throw unavailable }
            hash.update(data: chunk)
            try consume(chunk)
        }
        guard hash.finalize().hex() == reference.sha256 else { throw unavailable }
    }

    private func replaceMetadata(_ data: Data) throws {
        let name = Self.scratchPrefix + Self.newName()
        let file = try rules.file(name, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { try? rules.unlink(name) }
        try file.write(data)
        try checkpoint(.syncMetadata)
        try file.sync()
        try checkpoint(.renameMetadata)
        guard renameat(rules.fd, name, rules.fd, Self.metadataName) == 0 else { throw POSIXError.current }
        do {
            try checkpoint(.syncCommit)
            try rules.sync()
        } catch {
            throw Failure.uncertainCommit
        }
    }

    private func sweepBodies(keeping names: Set<String>) throws {
        for name in try bodies.entries where Self.isName(name) && !names.contains(name) {
            guard let info = try bodies.entry(name) else { continue }
            if info.st_mode & S_IFMT == S_IFDIR {
                // A directory is never a body. Remove an empty impostor without recursing
                // into unexplained contents. Disk accounting includes anything left behind.
                try? bodies.unlink(name, directory: true)
            } else {
                try bodies.unlink(name)
            }
        }
    }

    private func sweepDrafts() throws {
        for name in try staging.entries where Self.isName(name) {
            let directory = try staging.directory(name)
            let owner: SavedMockBodyFile
            do { owner = try directory.file(Self.ownerName) }
            catch let error as POSIXError where error.code == .ENOENT {
                // Creation and cancellation hold the store lock, including before the owner
                // exists. A directory without an owner is leftover from an interrupted operation.
                try removeDraft(name, directory: directory)
                continue
            }
            do { try owner.lock(LOCK_EX | LOCK_NB) }
            catch let error as POSIXError where error.code == .EWOULDBLOCK { continue }
            try withExtendedLifetime(owner) { try removeDraft(name, directory: directory) }
        }
    }

    private func removeDraft(_ name: String, directory: SavedMockBodyFile) throws {
        try directory.unlink(name)
        try directory.unlink(Self.ownerName)
        try staging.unlink(name, directory: true)
    }

    private func closeDraft(_ draft: Draft) throws {
        guard let owner = draft.owner else { return }
        defer { draft.owner = nil }
        try withExtendedLifetime(owner) { try removeDraft(draft.name, directory: draft.directory) }
    }

    private func diskUsage() throws -> (bodies: Int, reservations: Int) {
        let cap = limits.total + 1
        var invalidBytes = 0
        var files: [BodyInode: Int] = [:]
        for name in try bodies.entries {
            guard let info = try bodies.entry(name) else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                files[BodyInode(info)] = Int(info.st_size)
            case S_IFDIR:
                invalidBytes += bodies.damagedDirectoryBytes(name, limit: cap - invalidBytes)
            default:
                break
            }
        }
        var draftBytes = 0
        var reservations = 0
        // A linked draft and final file share an inode. Charge the draft's full reservation
        // once, including after a successful or uncertain commit.
        for name in try staging.entries where Self.isName(name) {
            let directory = try staging.directory(name)
            let data = try directory.file(Self.ownerName).read(limit: 16)
            guard let bytes = Int(String(decoding: data, as: UTF8.self)),
                  (0...BodyFormat.diskSize(Self.bodyLimit)).contains(bytes) else { throw Failure.bodyBudget }
            let body = try directory.entry(name)
            var actual = 0
            if let body {
                files.removeValue(forKey: BodyInode(body))
                actual = min(Int(body.st_size), limits.total + 1)
            }
            draftBytes += max(bytes, actual)
            reservations += bytes
        }
        // Count files up to the limit plus one so corrupt, arbitrarily large files cannot
        // overflow the sum or turn a full store into an apparently empty one.
        let finalBytes = files.values.reduce(invalidBytes) { min(cap, $0 + min($1, cap)) }
        return (finalBytes + draftBytes, reservations)
    }

    private func checkFreeSpace(reserving bytes: Int) throws {
        // Charge the whole write allowance of live drafts. Their contents can grow without
        // taking the store lock after this check.
        let info = try BodySpool.volumeSpace(rules.fd)
        let required = UInt64(limits.freeSpaceFloor) + UInt64(bytes)
        let block = UInt64(info.f_bsize)
        guard block > 0, info.f_bavail >= (required + block - 1) / block else { throw Failure.diskLow }
    }

    private static func isName(_ name: String) -> Bool {
        UUID(uuidString: name)?.uuidString.lowercased() == name
    }

    private static func newName() -> String { UUID().uuidString.lowercased() }
    private static func limit(for mode: Reference.Mode) -> Int { mode == .editable ? editableLimit : bodyLimit }

    final class Draft: @unchecked Sendable {
        fileprivate let lock = NSLock()
        fileprivate let store: SavedMockBodyStore
        fileprivate let directory: SavedMockBodyFile
        fileprivate var owner: SavedMockBodyFile?
        fileprivate let name: String
        fileprivate let revision: Snapshot.Revision
        fileprivate var reference: Reference?
        private let reservedBytes: Int
        private var finished = false

        fileprivate init(store: SavedMockBodyStore, directory: SavedMockBodyFile, owner: SavedMockBodyFile,
                         name: String, reservedBytes: Int, revision: Snapshot.Revision) {
            self.store = store
            self.directory = directory
            self.owner = owner
            self.name = name
            self.reservedBytes = reservedBytes
            self.revision = revision
        }

        /// Stage a stream of decoded bytes once. Callers return the decoder's real outcome and
        /// classify the content from its bytes and media type. Empty output has no file.
        func stage(_ produce: ((Data) throws -> Void) throws -> (BodyDecoder.End, Reference.Mode)) throws -> Reference? {
            guard SavedMockBodyStore.decodeLock.try() else { throw Failure.decodeBusy }
            defer { SavedMockBodyStore.decodeLock.unlock() }
            return try withDraftLock {
                guard owner != nil, !finished else { throw Failure.draftClosed }
                // Get any key before calling the producer, which may hold a shared read lock.
                let key = reservedBytes > 0 ? try store.stageKey(for: revision) : nil
                var file: SavedMockBodyFile?
                defer { withExtendedLifetime(file) {} }
                var writer: BodyWriter?
                var bytes = 0
                var hash = SHA256()
                do {
                    let (outcome, mode) = try produce { piece in
                        try Task.checkCancellation()
                        guard !piece.isEmpty else { return }
                        guard piece.count <= reservedBytes - bytes, let key else { throw Failure.bodyLimit }
                        if writer == nil {
                            let created = try directory.file(name, flags: O_WRONLY | O_CREAT | O_EXCL)
                            file = created
                            writer = try BodyWriter(descriptor: created.fd, name: name, key: key)
                        }
                        try writer?.write(piece)
                        bytes += piece.count
                        hash.update(data: piece)
                    }
                    guard outcome == .complete else { throw Failure.unfinished(outcome) }
                    guard bytes <= SavedMockBodyStore.limit(for: mode) else { throw Failure.bodyLimit }
                    try writer?.finish()
                    try Task.checkCancellation()
                    finished = true
                    guard bytes > 0 else { return nil }
                    let reference = Reference(name: name, bytes: bytes, sha256: hash.finalize().hex(), mode: mode)
                    self.reference = reference
                    return reference
                } catch {
                    if file != nil { try? directory.unlink(name) }
                    throw error
                }
            }
        }

        /// Read the staged bytes after the original capture lease has ended.
        func read(consume: (Data) throws -> Void) throws {
            try withDraftLock {
                guard owner != nil, finished else { throw Failure.draftClosed }
                guard let reference else { return }
                guard let key = try store.loadKey() else { throw Failure.missingKey }
                try store.verify(reference, in: directory, key: key, consume: consume)
            }
        }

        func cancel() throws {
            try withDraftLock {
                guard owner != nil else { return }
                // On contention the draft still owns its staging files. Once the last
                // reference goes away, a later recovery can reclaim them.
                try store.withStoreLock(LOCK_EX) { try store.closeDraft(self) }
            }
        }

        private func withDraftLock<T>(_ action: () throws -> T) throws -> T {
            guard lock.try() else { throw Failure.storageBusy }
            defer { lock.unlock() }
            return try action()
        }
    }
}
