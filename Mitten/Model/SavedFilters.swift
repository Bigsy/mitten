import Darwin
import Foundation
import Observation

struct SavedFilter: Codable, Identifiable, Sendable {
    let name: String
    let query: String
    var id: String { name }

    fileprivate static func trimmedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static func byName(_ left: SavedFilter, _ right: SavedFilter) -> Bool {
        left.name.caseInsensitiveCompare(right.name) == .orderedAscending
    }

    fileprivate static func validated(_ entries: [SavedFilter]) -> [SavedFilter]? {
        let sorted = entries.sorted(by: byName)
        guard sorted.allSatisfy({
            !$0.name.isEmpty && $0.name == trimmedName($0.name) && !TrafficQuery($0.query).isEmpty
        }), !zip(sorted, sorted.dropFirst()).contains(where: {
            $0.name.caseInsensitiveCompare($1.name) == .orderedSame
        }) else { return nil }
        return sorted
    }
}

private struct SavedFilterLibraryDocument: Codable {
    static let currentVersion = 1
    var version = currentVersion
    let filters: [SavedFilter]
}

enum SavedFilterTransfer {
    enum Action { case importFile, export }

    enum Issue: LocalizedError {
        case invalid, version, tooLarge, readFailed, exportFailed, libraryDestination, libraryChanged

        var errorDescription: String? {
            switch self {
            case .invalid: "This file is not a valid saved filter library."
            case .version: "This saved filter version is unsupported. Upgrade Mitten or export again with a compatible version."
            case .tooLarge: "Saved filter transfer files must be \(ByteSize.text(SavedFilterTransfer.maximumBytes)) or smaller."
            case .readFailed: "The saved filter file could not be read."
            case .exportFailed: "The saved filters could not be exported."
            case .libraryDestination: "Choose a location outside the active saved filter library file."
            case .libraryChanged: "The saved filter library changed. Start the import again to review the updated counts."
            }
        }
    }

    static let maximumBytes = 16 * 1024 * 1024

    private struct Document: Codable {
        static let marker = "mitten-saved-filters"
        static let currentVersion = 1
        let format: String
        let version: Int
        let filters: [SavedFilter]

        init(filters: [SavedFilter]) {
            self.format = Self.marker
            self.version = Self.currentVersion
            self.filters = filters
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let marked = fields.contains(.format)
            format = marked ? try fields.decode(String.self, forKey: .format) : Self.marker
            guard format == Self.marker else { throw Issue.invalid }
            version = try fields.decode(Int.self, forKey: .version)
            guard version == (marked ? Self.currentVersion : SavedFilterLibraryDocument.currentVersion) else {
                throw Issue.version
            }
            filters = try fields.decode([SavedFilter].self, forKey: .filters)
        }
    }

    static func read(from url: URL) async throws -> [SavedFilter] {
        try await Task.detached {
            let data = try readFile(url)
            do {
                let document: Document
                do { document = try JSONDecoder().decode(Document.self, from: data) }
                catch Issue.version {
                    try validateJSONKeys(in: data)
                    throw Issue.version
                }
                try validateJSONKeys(in: data)
                guard let filters = SavedFilter.validated(document.filters) else { throw Issue.invalid }
                return filters
            } catch let issue as Issue {
                throw issue
            } catch {
                throw Issue.invalid
            }
        }.value
    }

    // Foundation's JSON decoder accepts duplicate keys and trailing commas.
    // Inspect punctuation and key spellings before decoding the document schema.
    private static func validateJSONKeys(in data: Data) throws {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw Issue.invalid }
        var objects: [Set<String>] = []
        let decoder = JSONDecoder()
        var index = data.startIndex
        var previous: UInt8?
        while index < data.endIndex {
            let byte = data[index]
            index += 1
            switch byte {
            case 9, 10, 13, 32: continue
            case 123: objects.append([])
            case 125, 93:
                guard previous != 44 else { throw Issue.invalid }
                if byte == 125, !objects.isEmpty { objects.removeLast() }
            case 34:
                let start = index - 1
                var escaped = false
                while index < data.endIndex, data[index] != 34 {
                    if data[index] == 92 {
                        escaped = true
                        index += 1
                    }
                    index += 1
                }
                guard index < data.endIndex else { throw Issue.invalid }
                let end = index + 1
                index = end
                while index < data.endIndex, [9, 10, 13, 32].contains(data[index]) { index += 1 }
                if index < data.endIndex, data[index] == 58, !objects.isEmpty {
                    let key = escaped ? try decoder.decode(String.self, from: data[start..<end])
                        : String(decoding: data[(start + 1)..<(end - 1)], as: UTF8.self)
                    guard objects[objects.count - 1].insert(key).inserted else { throw Issue.invalid }
                }
            default: break
            }
            previous = byte
        }
    }

    private static func readFile(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw Issue.readFailed }
        do {
            let file = try RegularFile.open(url, limit: maximumBytes)
            defer { file.close() }
            return try file.readBounded(limit: maximumBytes)
        } catch RegularFile.Failure.tooLarge {
            throw Issue.tooLarge
        } catch {
            throw Issue.readFailed
        }
    }

    fileprivate static func stage(_ filters: [SavedFilter], to url: URL) async throws -> StagedFile {
        try await Task.detached {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(Document(filters: filters))
                guard data.count <= maximumBytes else { throw Issue.tooLarge }
                return try StagedFile(to: url) { try $0.write(contentsOf: data) }
            } catch let issue as Issue {
                throw issue
            } catch {
                throw Issue.exportFailed
            }
        }.value
    }
}

@MainActor
@Observable
final class SavedFilters {
    enum Issue: LocalizedError {
        case emptyName, duplicateName, emptyQuery, unavailable, writeFailed

        var errorDescription: String? {
            switch self {
            case .emptyName: "Enter a name."
            case .duplicateName: "A saved filter already has this name."
            case .emptyQuery: "Enter a traffic filter before saving."
            case .unavailable: "The saved filter library could not be read."
            case .writeFailed: "The saved filter library could not be updated."
            }
        }
    }

    struct Import {
        let added: Int
        let alreadyPresent: Int
        let namesInUse: Int
        fileprivate let revision: UUID
        fileprivate let merged: [SavedFilter]
    }

    private let file: URL?
    private let previewFile: URL?
    @ObservationIgnored private var originalData: Data?
    @ObservationIgnored private var revision = UUID()
    private(set) var filters: [SavedFilter] = []
    private(set) var loadFailed = false

    convenience init(preview: Bool) {
        if preview {
            let scratch = URL.temporaryDirectory.appending(path: "mitten-preview-filters-\(UUID()).json")
            self.init(file: scratch, previewFile: scratch)
        } else {
            self.init(file: try? CaptureRuntime.supportDirectory().appending(path: "SavedFilters.json"))
        }
    }

    init(file: URL?, previewFile: URL? = nil) {
        self.file = file
        self.previewFile = previewFile
        do {
            guard let file else { throw Issue.unavailable }
            guard let data = try Self.read(file) else { return }
            let document = try JSONDecoder().decode(SavedFilterLibraryDocument.self, from: data)
            guard document.version == SavedFilterLibraryDocument.currentVersion,
                  let sorted = SavedFilter.validated(document.filters) else { throw Issue.unavailable }
            originalData = data
            filters = sorted
        } catch {
            loadFailed = true
        }
    }

    deinit {
        if let previewFile { try? FileManager.default.removeItem(at: previewFile) }
    }

    func filter(named name: String) -> SavedFilter? {
        filters.first { $0.name == name }
    }

    func save(name: String, query: String) throws {
        let name = SavedFilter.trimmedName(name)
        guard !name.isEmpty else { throw Issue.emptyName }
        guard !TrafficQuery(query).isEmpty else { throw Issue.emptyQuery }
        guard !filters.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw Issue.duplicateName
        }
        try write((filters + [SavedFilter(name: name, query: query)]).sorted(by: SavedFilter.byName))
    }

    func remove(named name: String) throws {
        guard let index = filters.firstIndex(where: { $0.name == name }) else { return }
        var next = filters
        next.remove(at: index)
        try write(next)
    }

    func prepareImport(from url: URL) async throws -> Import {
        guard !loadFailed, let file else { throw Issue.unavailable }
        let source = try await SavedFilterTransfer.read(from: url)
        try checkDisk(file, changed: SavedFilterTransfer.Issue.libraryChanged)
        // Both libraries are sorted and contain unique names.
        var merged: [SavedFilter] = []
        var existing = filters.startIndex
        var added = 0
        var alreadyPresent = 0
        var namesInUse = 0
        for incoming in source {
            while existing < filters.endIndex, SavedFilter.byName(filters[existing], incoming) {
                merged.append(filters[existing])
                existing += 1
            }
            if existing < filters.endIndex, filters[existing].name.caseInsensitiveCompare(incoming.name) == .orderedSame {
                if filters[existing].query.utf8.elementsEqual(incoming.query.utf8) { alreadyPresent += 1 }
                else { namesInUse += 1 }
            } else {
                merged.append(incoming)
                added += 1
            }
        }
        merged.append(contentsOf: filters[existing...])
        return Import(added: added, alreadyPresent: alreadyPresent, namesInUse: namesInUse,
                      revision: revision, merged: merged)
    }

    func commitImport(_ proposal: Import, beforeCommit: () throws -> Void = {}) throws {
        let changed = SavedFilterTransfer.Issue.libraryChanged
        guard proposal.revision == revision else { throw changed }
        guard proposal.added > 0 else { return }
        try write(proposal.merged, changed: changed, beforeCommit: beforeCommit)
    }

    func export(to url: URL, beforeCommit: () throws -> Void = {}) async throws {
        guard !loadFailed, !filters.isEmpty, let file else { throw Issue.unavailable }
        try checkExportDestination(url, library: file)
        try checkDisk(file, changed: Issue.unavailable)
        let exportedRevision = revision
        let staged = try await SavedFilterTransfer.stage(filters, to: url)
        try beforeCommit()
        guard exportedRevision == revision else { throw Issue.unavailable }
        try checkDisk(file, changed: Issue.unavailable)
        try checkExportDestination(url, library: file)
        do { try staged.commit() }
        catch { throw SavedFilterTransfer.Issue.exportFailed }
    }

    private func checkExportDestination(_ destination: URL, library: URL) throws {
        let local = library.resolvingSymlinksInPath().standardizedFileURL
        let requested = destination.resolvingSymlinksInPath().standardizedFileURL
        var localInfo = stat()
        var requestedInfo = stat()
        let sameFile = stat(local.path, &localInfo) == 0 && stat(requested.path, &requestedInfo) == 0 &&
            localInfo.st_dev == requestedInfo.st_dev && localInfo.st_ino == requestedInfo.st_ino
        guard local != requested, !sameFile else { throw SavedFilterTransfer.Issue.libraryDestination }
    }

    private func write(_ next: [SavedFilter], changed: Error = Issue.unavailable,
                       beforeCommit: () throws -> Void = {}) throws {
        guard !loadFailed, let file else { throw Issue.unavailable }
        let data: Data
        do {
            data = try JSONEncoder().encode(SavedFilterLibraryDocument(filters: next))
            try writeCaptureFileAtomically(to: file, beforeCommit: {
                try checkDisk(file, changed: changed)
                try beforeCommit()
            }) { try $0.write(contentsOf: data) }
        } catch let issue as Issue {
            throw issue
        } catch let issue as SavedFilterTransfer.Issue {
            throw issue
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Issue.writeFailed
        }
        originalData = data
        revision = UUID()
        filters = next
    }

    private func checkDisk(_ file: URL, changed: Error) throws {
        // Keep the last readable library if the document changed outside this process.
        guard (try? Self.read(file) == originalData) == true else { throw changed }
    }

    private static func read(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}
