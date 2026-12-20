import XCTest
@testable import Mitten

@MainActor
final class SavedFiltersTests: XCTestCase {
    func testRoundTripPreservesRawQueryAndDisplaySpelling() throws {
        let file = try scratchFile()
        let query = #"  MeThOd:POST header:"X-Test: SYNTHETIC-secret" body:"unfinished literal  "#
        let library = SavedFilters(file: file)
        try library.save(name: "  Zèbre  \n", query: query)
        try library.save(name: "Alpha", query: query)

        let reopened = SavedFilters(file: file)
        XCTAssertEqual(reopened.filters.map(\.name), ["Alpha", "Zèbre"])
        XCTAssertEqual(reopened.filter(named: "Zèbre")?.query, query)
        XCTAssertEqual(reopened.filter(named: "Alpha")?.query, query)
        XCTAssertEqual(try permissions(of: file), 0o600)

        try reopened.remove(named: "Zèbre")
        let afterRemoval = SavedFilters(file: file)
        XCTAssertEqual(afterRemoval.filters.map(\.name), ["Alpha"])
        XCTAssertEqual(afterRemoval.filters.first?.query, query)
        XCTAssertEqual(try permissions(of: file), 0o600)
    }

    func testValidationUsesTheTrafficParserAndProtectsDuplicateNames() throws {
        let file = try scratchFile()
        let library = SavedFilters(file: file)
        XCTAssertThrowsError(try library.save(name: " \n\t ", query: "method:GET")) {
            XCTAssertEqual($0 as? SavedFilters.Issue, .emptyName)
        }
        XCTAssertThrowsError(try library.save(name: "Example", query: #"header: body:"""#)) {
            XCTAssertEqual($0 as? SavedFilters.Issue, .emptyQuery)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        try library.save(name: "Parcel", query: "status:unfinished")
        let original = try Data(contentsOf: file)
        XCTAssertThrowsError(try library.save(name: " pARCEL ", query: "method:GET")) {
            XCTAssertEqual($0 as? SavedFilters.Issue, .duplicateName)
        }
        XCTAssertEqual(library.filters.first?.query, "status:unfinished")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCorruptAndUnsupportedDocumentsArePreserved() throws {
        let file = try scratchFile()
        let readable = SavedFilters(file: file)
        try readable.save(name: "Parcel", query: "app:Parcel")

        for damaged in ["{corrupt", #"{"version":2,"filters":[]}"#] {
            let data = Data(damaged.utf8)
            try data.write(to: file)
            let reopened = SavedFilters(file: file)
            XCTAssertTrue(reopened.loadFailed)
            XCTAssertThrowsError(try reopened.save(name: "Different", query: "status:200")) {
                XCTAssertEqual($0 as? SavedFilters.Issue, .unavailable)
            }
            XCTAssertThrowsError(try readable.remove(named: "Parcel"))
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual(readable.filters.map(\.name), ["Parcel"])
        }
    }

    func testFailedWriteKeepsLastReadableLibraryAndCanBeRetried() throws {
        let file = try scratchFile()
        let library = SavedFilters(file: file)
        let directory = file.deletingLastPathComponent()
        try library.save(name: "Parcel", query: "app:Parcel")
        let bytes = try Data(contentsOf: file)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try library.save(name: "Pending", query: "status:201")) {
            XCTAssertEqual($0 as? SavedFilters.Issue, .writeFailed)
        }
        XCTAssertEqual(library.filters.map(\.name), ["Parcel"])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try library.save(name: "Pending", query: "status:201")
        XCTAssertEqual(library.filters.map(\.name), ["Parcel", "Pending"])
    }

    func testEachPreviewUsesAnIsolatedLibrary() throws {
        let first = SavedFilters(preview: true)
        try first.save(name: "Preview", query: "app:Parcel")
        let second = SavedFilters(preview: true)
        XCTAssertTrue(second.filters.isEmpty)
        XCTAssertFalse(second.loadFailed)
    }

    func testTransferPreservesQueriesAndSkipsByName() async throws {
        let source = SavedFilters(file: try scratchFile())
        let destinationFile = try scratchFile()
        let destination = SavedFilters(file: destinationFile)
        let export = try scratchFile().deletingLastPathComponent().appending(path: "Mitten Saved Filters.json")
        let exactQuery = " \tMeThOd:POST header:\"X-Test: SYNTHETIC\\\\token\" body:\"decomposed e\u{301} 🐈  \n"
        try source.save(name: "Étiquette", query: exactQuery)
        try source.save(name: "Shared query", query: exactQuery)
        try source.save(name: "Parcel", query: "status:unfinished")
        try source.save(name: "Canonically equivalent", query: "body:cafe\u{301}")
        try source.save(name: "Aardvark", query: "method:GET")
        try destination.save(name: "PARCEL", query: "status:unfinished")
        try destination.save(name: "Canonically Equivalent", query: "body:café")
        try destination.save(name: "Zulu", query: "method:POST")
        let beforeImport = try Data(contentsOf: destinationFile)

        try await source.export(to: export)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: export)) as? [String: Any])
        XCTAssertEqual(Set(document.keys), ["format", "version", "filters"])
        XCTAssertEqual(document["format"] as? String, "mitten-saved-filters")
        XCTAssertEqual(document["version"] as? Int, 1)
        let entries = try XCTUnwrap(document["filters"] as? [[String: String]])
        XCTAssertTrue(entries.allSatisfy { Set($0.keys) == ["name", "query"] })
        XCTAssertEqual(try permissions(of: export), 0o600)

        let proposal = try await destination.prepareImport(from: export)
        XCTAssertEqual(proposal.added, 3)
        XCTAssertEqual(proposal.alreadyPresent, 1)
        XCTAssertEqual(proposal.namesInUse, 1)
        XCTAssertEqual(try Data(contentsOf: destinationFile), beforeImport)
        XCTAssertThrowsError(try destination.commitImport(proposal) { throw CancellationError() }) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(try Data(contentsOf: destinationFile), beforeImport)
        XCTAssertEqual(destination.filters.count, 3)

        try destination.commitImport(proposal)
        let committed = try Data(contentsOf: destinationFile)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: committed) as? [String: Any])
        XCTAssertEqual(Set(stored.keys), ["version", "filters"])
        XCTAssertEqual(try permissions(of: destinationFile), 0o600)
        let reopened = SavedFilters(file: destinationFile)
        XCTAssertEqual(reopened.filters.map(\.name), [
            "Aardvark", "Canonically Equivalent", "Étiquette", "PARCEL", "Shared query", "Zulu"
        ])
        XCTAssertEqual(reopened.filter(named: "Étiquette").map { Array($0.query.utf8) }, Array(exactQuery.utf8))
        XCTAssertEqual(reopened.filter(named: "Shared query").map { Array($0.query.utf8) }, Array(exactQuery.utf8))
        XCTAssertEqual(reopened.filter(named: "Canonically Equivalent").map { Array($0.query.utf8) }, Array("body:café".utf8))

        let repeatImport = try await reopened.prepareImport(from: export)
        XCTAssertEqual(repeatImport.added, 0)
        XCTAssertEqual(repeatImport.alreadyPresent, 4)
        XCTAssertEqual(repeatImport.namesInUse, 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: destinationFile.path)
        try reopened.commitImport(repeatImport)
        XCTAssertEqual(try Data(contentsOf: destinationFile), committed)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: destinationFile.path)[.systemFileNumber] as? Int,
                       attributes[.systemFileNumber] as? Int)
    }

    func testLegacyTransferAndCompleteValidation() async throws {
        let legacyFile = try scratchFile()
        let legacyBytes = Data(#"{"version":1,"filters":[{"name":"Old Mac","query":" status:unfinished "}]}"#.utf8)
        try legacyBytes.write(to: legacyFile)
        let destinationFile = try scratchFile()
        let destination = SavedFilters(file: destinationFile)
        let legacy = try await destination.prepareImport(from: legacyFile)
        XCTAssertEqual(legacy.added, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationFile.path))
        try destination.commitImport(legacy)
        XCTAssertEqual(destination.filter(named: "Old Mac")?.query, " status:unfinished ")
        XCTAssertEqual(try Data(contentsOf: legacyFile), legacyBytes)
        let original = try Data(contentsOf: destinationFile)

        let invalid: [(String, SavedFilterTransfer.Issue)] = [
            (#"{"version":2,"filters":[]}"#, .version),
            (#"{"format":"mitten-saved-filters","version":2,"filters":[]}"#, .version),
            (#"{"format":"other","version":1,"filters":[]}"#, .invalid),
            (#"{"format":"mitten-saved-filters","\u0066ormat":"other","version":1,"filters":[]}"#, .invalid),
            (#"{"format":"other","format":"mitten-saved-filters","version":1,"filters":[]}"#, .invalid),
            (#"{"format":null,"version":1,"filters":[]}"#, .invalid),
            (#"{"format":1,"version":1,"filters":[]}"#, .invalid),
            (#"{"version":"1","filters":[]}"#, .invalid),
            (#"{"version":true,"filters":[]}"#, .invalid),
            (#"{"version":1.5,"filters":[]}"#, .invalid),
            (#"{"version":1,"version":2,"filters":[]}"#, .invalid),
            (#"{"version":2,"version":1,"filters":[]}"#, .invalid),
            (#"{"version":1}"#, .invalid),
            (#"{"version":1,"filters":[],}"#, .invalid),
            (#"{"version":1,"filters":{}}"#, .invalid),
            (#"{"version":1,"filters":[{"name":"Alpha"},{"name":"Beta","query":42}]}"#, .invalid),
            (#"{"version":1,"filters":[{"name":"Valid","query":"host:parcel.test"},{"name":"Bad","query":"header: "}]}"#, .invalid),
            (#"{"version":1,"filters":[{"name":" Parcel","query":"status:201"}]}"#, .invalid),
            (#"{"version":1,"filters":[{"name":"","query":"status:201"}]}"#, .invalid),
            (#"{"version":1,"filters":[{"name":"Parcel","query":"status:201","query":"status:422"}]}"#, .invalid),
            (#"{"version":1,"filters":[{"name":"Parcel","query":"status:201"},{"name":"pARCEL","query":"status:201"}]}"#, .invalid),
            ("{malformed", .invalid)
        ]
        for (contents, issue) in invalid {
            try Data(contents.utf8).write(to: legacyFile)
            do {
                _ = try await destination.prepareImport(from: legacyFile)
                XCTFail("The invalid file produced an import proposal.")
            } catch {
                XCTAssertEqual(error as? SavedFilterTransfer.Issue, issue)
            }
            XCTAssertEqual(destination.filters.map(\.name), ["Old Mac"])
            XCTAssertEqual(try Data(contentsOf: destinationFile), original)
        }
        try XCTUnwrap(String(data: legacyBytes, encoding: .utf8)?.data(using: .utf16LittleEndian)).write(to: legacyFile)
        do {
            _ = try await destination.prepareImport(from: legacyFile)
            XCTFail("Import accepted a file encoded as UTF-16.")
        } catch {
            XCTAssertEqual(error as? SavedFilterTransfer.Issue, .invalid)
        }
        XCTAssertEqual(try Data(contentsOf: destinationFile), original)
    }

    func testTransferPreservesUnreadableAndChangedStorageAndCanRetryFailedWrite() async throws {
        let input = try scratchFile()
        try Data(#"{"version":1,"filters":[{"name":"Incoming","query":"status:422"}]}"#.utf8).write(to: input)
        let target = try scratchFile()
        let directory = target.deletingLastPathComponent()
        for unavailable in ["Unreadable", #"{"version":7,"filters":[]}"#] {
            let bytes = Data(unavailable.utf8)
            try bytes.write(to: target)
            let library = SavedFilters(file: target)
            do {
                _ = try await library.prepareImport(from: input)
                XCTFail("An unavailable library produced an import proposal.")
            } catch {
                XCTAssertEqual(error as? SavedFilters.Issue, .unavailable)
            }
            XCTAssertEqual(try Data(contentsOf: target), bytes)
        }
        try FileManager.default.removeItem(at: target)
        let library = SavedFilters(file: target)
        try library.save(name: "Existing", query: "method:GET")
        let initial = try await library.prepareImport(from: input)
        try library.save(name: "New local", query: "method:POST")
        let edited = try Data(contentsOf: target)
        XCTAssertThrowsError(try library.commitImport(initial)) {
            XCTAssertEqual($0 as? SavedFilterTransfer.Issue, .libraryChanged)
        }
        XCTAssertEqual(try Data(contentsOf: target), edited)

        let proposal = try await library.prepareImport(from: input)
        let external = edited + Data("\n".utf8)
        try external.write(to: target)
        XCTAssertThrowsError(try library.commitImport(proposal)) {
            XCTAssertEqual($0 as? SavedFilterTransfer.Issue, .libraryChanged)
        }
        XCTAssertEqual(try Data(contentsOf: target), external)
        XCTAssertEqual(library.filters.map(\.name), ["Existing", "New local"])
        try edited.write(to: target)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try library.commitImport(proposal)) {
            XCTAssertEqual($0 as? SavedFilters.Issue, .writeFailed)
        }
        XCTAssertEqual(try Data(contentsOf: target), edited)
        XCTAssertEqual(library.filters.map(\.name), ["Existing", "New local"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try library.commitImport(proposal)
        XCTAssertEqual(library.filters.map(\.name), ["Existing", "Incoming", "New local"])
    }

    func testTransferSizeLimitAndExportDestinationGuards() async throws {
        let file = try scratchFile()
        let library = SavedFilters(file: file)
        try library.save(name: "Parcel", query: "host:parcel.test")
        let original = try Data(contentsOf: file)
        let directory = file.deletingLastPathComponent()
        let symlink = directory.appending(path: "Linked.json")
        let hardLink = directory.appending(path: "Hard Linked.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        try FileManager.default.linkItem(at: file, to: hardLink)
        for destination in [file, symlink, hardLink, directory.appending(path: "../\(directory.lastPathComponent)/SavedFilters.json")] {
            do {
                try await library.export(to: destination)
                XCTFail("Export accepted a path to the private library.")
            } catch {
                XCTAssertEqual(error as? SavedFilterTransfer.Issue, .libraryDestination)
            }
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        let transfer = directory.appending(path: "Transfer.json")
        let previousExport = Data("prior export".utf8)
        try previousExport.write(to: transfer)
        do {
            try await library.export(to: transfer) { throw CancellationError() }
            XCTFail("Export committed after cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(try Data(contentsOf: transfer), previousExport)

        try Data(repeating: 0x20, count: SavedFilterTransfer.maximumBytes + 1).write(to: transfer)
        for (input, issue) in [(transfer, SavedFilterTransfer.Issue.tooLarge), (directory, .readFailed)] {
            do {
                _ = try await library.prepareImport(from: input)
                XCTFail("Import accepted invalid input.")
            } catch {
                XCTAssertEqual(error as? SavedFilterTransfer.Issue, issue)
            }
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        let largeFile = try scratchFile()
        // The private loader has no transfer limit. Keep the query short so the parser needn't
        // tokenize a large string just to check the export byte limit.
        let name = String(repeating: "X", count: SavedFilterTransfer.maximumBytes)
        let large = SavedFilters(file: largeFile)
        try large.save(name: name, query: "method:GET")
        let reopened = SavedFilters(file: largeFile)
        XCTAssertFalse(reopened.loadFailed)
        XCTAssertEqual(reopened.filters.first?.name.utf8.count, SavedFilterTransfer.maximumBytes)
        try previousExport.write(to: transfer)
        do {
            try await reopened.export(to: transfer)
            XCTFail("Export wrote more than the transfer limit.")
        } catch {
            XCTAssertEqual(error as? SavedFilterTransfer.Issue, .tooLarge)
        }
        XCTAssertEqual(try Data(contentsOf: transfer), previousExport)
    }

    func testAppliedQueryUsesExistingSearchAndCaptureLifetimes() async throws {
        let file = try scratchFile()
        let directory = file.deletingLastPathComponent()
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: directory.appending(path: "spools")))
        let store = capture.store
        let library = SavedFilters(file: file)
        let name = "Synthetic preset title"
        let query = #"  MeThOd:POST header:content-type body:"delivery delayed"  "#
        let scope = try XCTUnwrap(TrafficScope.domain("https://parcel.test"))
        let response = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                       body: BodyPreview(kind: .text, text: "Delivery delayed"))
        let flows = [
            TrafficFlow(id: "match", method: "POST", url: "https://parcel.test/orders", status: 422, response: response),
            TrafficFlow(id: "other-method", method: "GET", url: "https://parcel.test/orders", status: 422, response: response),
            TrafficFlow(id: "other-scope", method: "POST", url: "https://example.test/orders", status: 422, response: response)
        ]
        try store.restore(.init(flows: flows, filter: "", scope: .all, evicted: 0, released: 0), name: "Fixture")
        store.setScope(scope)
        store.selectedID = "match"
        store.setFilter(query)
        let typedRows = store.visibleRows
        let typedSelection = HARScope.selection.snapshot(in: store).map(\.id)
        let typedFiltered = HARScope.filtered.snapshot(in: store).map(\.id)
        XCTAssertEqual(typedSelection, ["match"])
        XCTAssertEqual(typedFiltered, ["match"])

        try library.save(name: name, query: store.filter)
        store.setFilter("status:599")
        XCTAssertNil(store.selected)
        let saved = try XCTUnwrap(library.filter(named: name))
        store.setFilter(saved.query)
        XCTAssertEqual(store.visibleRows, typedRows)
        XCTAssertEqual(store.scope, scope)
        XCTAssertEqual(HARScope.selection.snapshot(in: store).map(\.id), typedSelection)
        XCTAssertEqual(HARScope.filtered.snapshot(in: store).map(\.id), typedFiltered)
        store.end()
        XCTAssertEqual(store.filter, query)

        let previews = directory.appending(path: "Previews.mitten")
        let complete = directory.appending(path: "Complete.mitten")
        try await capture.saveCapture(to: previews, includingBodies: false)
        try await capture.saveCapture(to: complete, includingBodies: true)
        let har = directory.appending(path: "Selected.har")
        try await capture.exportHAR(HARExport(flows: HARScope.selection.snapshot(in: store)), to: har,
                                    inWindow: capture.windowGeneration, inPresentation: store.presentationID)
        for output in [previews, complete, har] {
            let contents = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            XCTAssertFalse(contents.contains(name))
            if output == har { XCTAssertFalse(contents.contains("MeThOd:POST")) }
        }

        capture.closeWindow()
        XCTAssertEqual(library.filter(named: name)?.query, query)
        try library.remove(named: name)
        for output in [previews, complete] {
            try await capture.openCapture(from: output)
            XCTAssertEqual(store.filter, query)
            XCTAssertEqual(store.scope, scope)
            XCTAssertEqual(store.order, flows.map(\.id))
            XCTAssertEqual(store.visibleRows.map(\.id), ["match"])
            XCTAssertTrue(library.filters.isEmpty)
        }
        try await capture.openCapture(from: har)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.retainedCount, 1)
        XCTAssertTrue(library.filters.isEmpty)
        capture.closeWindow()
    }

    private func scratchFile() throws -> URL {
        let directory = try makeTemporaryDirectory()
        return directory.appending(path: "SavedFilters.json")
    }

    private func permissions(of file: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    }
}
