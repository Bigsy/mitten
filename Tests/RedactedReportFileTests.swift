import Darwin
import XCTest
@testable import Mitten

final class RedactedReportFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var destination: URL { folder.appending(path: "Redacted Report.mittenreport") }

    private func report() throws -> RedactedReport {
        try RedactedReport.project([
            TrafficFlow(id: "private-id", method: "GET", url: "https://private.test/path?token=private-value", status: 200)
        ], scope: .selection)
    }

    private func listing(_ url: URL? = nil) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: (url ?? folder).path).sorted()
    }

    private func canonical(_ report: RedactedReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(report)
        bytes.append(10)
        return bytes
    }

    func testCanonicalPrivateReportRoundTrips() throws {
        let report = try report()
        let staged = try RedactedReportFile.stage(report, to: destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try listing().count, 1)
        try staged.commitNew()
        let actual = try Data(contentsOf: destination)
        XCTAssertEqual(actual, try canonical(report))
        XCTAssertFalse(String(decoding: actual, as: UTF8.self).contains("private"))
        XCTAssertEqual(try RedactedReportFile.read(from: destination), report)
        XCTAssertEqual(try listing(), [destination.lastPathComponent])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertTrue(try destination.resourceValues(forKeys: [.tagNamesKey]).tagNames?.isEmpty ?? true)
    }

    func testFiveThousandRowsRoundTripWithinTheIndependentFileLimit() throws {
        let flows = (0..<RedactedReport.rowLimit).map {
            TrafficFlow(id: "private-\($0)", method: "GET", url: "https://private.test/\($0)", status: 101)
        }
        let report = try RedactedReport.project(flows, scope: .filtered)
        try RedactedReportFile.stage(report, to: destination).commitNew()
        XCTAssertLessThanOrEqual(try Data(contentsOf: destination).count, RedactedReportFile.maximumBytes)
        XCTAssertEqual(try RedactedReportFile.read(from: destination), report)
    }

    func testRejectsNoncanonicalUnrecognizedAndInvalidFieldsWithNeutralErrors() throws {
        let valid = String(decoding: try canonical(report()), as: UTF8.self)
        let modified = [
            valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1"),
            valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"private-value\":true"),
            valid.replacingOccurrences(of: "\"ordinal\":1", with: "\"ordinal\":1,\"ordinal\":1"),
            valid.replacingOccurrences(of: "\"ordinal\":1", with: "\"ordinal\":9000"),
            valid.replacingOccurrences(of: "\"ordinal\":1", with: "\"ordinal\":1.0"),
            valid.replacingOccurrences(of: "\"ordinal\":1", with: "\"ordinal\":1,\"private-value\":\"secret\""),
            valid.replacingOccurrences(of: "\"status\":200", with: "\"status\":900"),
            valid.replacingOccurrences(of: "\"method\":\"GET\"", with: "\"method\":\"private-value\""),
            valid.replacingOccurrences(of: "\"method\":\"GET\"", with: "\"method\":\"G\\u0045T\""),
            valid.replacingOccurrences(of: "\"endpointGroup\":1", with: "\"endpointGroup\":2"),
            valid.replacingOccurrences(of: "\"headers\":{", with: "\"headers\":{\"private-value\":true,"),
            valid.replacingOccurrences(of: "\"body\":{", with: "\"body\":{\"preview\":\"missing\","),
            valid.replacingOccurrences(of: "\"scope\":\"selection\"", with: "\"scope\":\"private-value\""),
            valid.replacingOccurrences(of: RedactedReport.formatIdentifier, with: CaptureFile.formatName),
            valid.replacingOccurrences(of: ":", with: ": "),
            String(valid.dropLast()), valid + "\n", "\u{feff}" + valid
        ]
        for invalid in modified {
            XCTAssertNotEqual(invalid, valid)
            try Data(invalid.utf8).write(to: destination)
            XCTAssertThrowsError(try RedactedReportFile.read(from: destination)) {
                XCTAssertEqual($0 as? RedactedReportFile.Error, .invalid)
                XCTAssertFalse($0.localizedDescription.contains("private-value"))
            }
        }
    }

    func testRejectsOversizedRecordDeepNestingAndTooManyRows() throws {
        let valid = String(decoding: try canonical(report()), as: UTF8.self)
        let oversized = valid.replacingOccurrences(of: "\"ordinal\":1", with:
            "\"ordinal\":1,\"extra\":\"" + String(repeating: "x", count: RedactedReportFile.recordLimit) + "\"")
        let nested = valid.replacingOccurrences(of: "\"ordinal\":1", with:
            "\"ordinal\":1,\"extra\":" + String(repeating: "{\"a\":", count: 20) + "0" + String(repeating: "}", count: 20))
        let rowStart = try XCTUnwrap(valid.range(of: "\"rows\":[")).upperBound
        let rowEnd = try XCTUnwrap(valid.range(of: "],\"scope\":")).lowerBound
        let row = String(valid[rowStart..<rowEnd])
        let tooMany = String(valid[..<rowStart]) + Array(repeating: row, count: RedactedReport.rowLimit + 1).joined(separator: ",") + String(valid[rowEnd...])
        for invalid in [oversized, nested, tooMany] {
            try Data(invalid.utf8).write(to: destination)
            XCTAssertThrowsError(try RedactedReportFile.read(from: destination)) {
                XCTAssertEqual($0 as? RedactedReportFile.Error, .invalid)
            }
        }
    }

    func testRejectsNonregularSymlinkOversizedAndGrowingInputs() throws {
        let payload = try canonical(report())
        let target = folder.appending(path: "target.mittenreport")
        try payload.write(to: target)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)
        XCTAssertThrowsError(try RedactedReportFile.read(from: destination))
        try FileManager.default.removeItem(at: destination)
        XCTAssertEqual(mkfifo(destination.path, 0o600), 0)
        XCTAssertThrowsError(try RedactedReportFile.read(from: destination))
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertThrowsError(try RedactedReportFile.read(from: destination))
        try FileManager.default.removeItem(at: destination)
        try payload.write(to: destination)
        XCTAssertThrowsError(try RedactedReportFile.read(from: destination, afterSizeCheck: {
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data([10]))
        })) { XCTAssertEqual($0 as? RedactedReportFile.Error, .cannotRead) }
        let oversized = try FileHandle(forWritingTo: destination)
        try oversized.truncate(atOffset: UInt64(RedactedReportFile.maximumBytes + 1))
        try oversized.close()
        XCTAssertThrowsError(try RedactedReportFile.read(from: destination)) {
            XCTAssertEqual($0 as? RedactedReportFile.Error, .invalid)
        }
    }

    func testReportAndCaptureExtensionsStaySeparate() throws {
        let captureName = folder.appending(path: "regular.mitten")
        try canonical(report()).write(to: captureName)
        XCTAssertThrowsError(try RedactedReportFile.read(from: captureName))
        XCTAssertThrowsError(try RedactedReportFile.stage(report(), to: captureName))
        try canonical(report()).write(to: destination)
        XCTAssertThrowsError(try CaptureFile.read(from: destination, spoolRoot: folder.appending(path: "scratch")))
    }

    func testExclusiveStageDoesNotReplaceExistingFileSymlinkOrHardLink() throws {
        let report = try report()
        let old = Data("existing".utf8)
        let target = folder.appending(path: "other-file")
        try old.write(to: target)
        for create in [
            { try old.write(to: self.destination) },
            { try FileManager.default.createSymbolicLink(at: self.destination, withDestinationURL: target) },
            { try FileManager.default.linkItem(at: target, to: self.destination) },
            { try FileManager.default.createSymbolicLink(at: self.destination, withDestinationURL: self.folder.appending(path: "absent")) }
        ] {
            let staged = try RedactedReportFile.stage(report, to: destination)
            try create()
            var before = stat()
            XCTAssertEqual(lstat(destination.path, &before), 0)
            XCTAssertThrowsError(try staged.commitNew()) { XCTAssertEqual(($0 as? POSIXError)?.code, .EEXIST) }
            var after = stat()
            XCTAssertEqual(lstat(destination.path, &after), 0)
            XCTAssertEqual(before.st_dev, after.st_dev)
            XCTAssertEqual(before.st_ino, after.st_ino)
            XCTAssertEqual(try Data(contentsOf: target), old)
            if FileManager.default.fileExists(atPath: destination.path) {
                XCTAssertEqual(try Data(contentsOf: destination), old)
            }
            try FileManager.default.removeItem(at: destination)
        }
        XCTAssertEqual(try listing(), [target.lastPathComponent])
    }

    func testConcurrentExclusiveWritersCanOnlyPublishOneFile() async throws {
        let destination = destination
        let report = try report()
        do {
            let first = try RedactedReportFile.stage(report, to: destination)
            let second = try RedactedReportFile.stage(report, to: destination)
            let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                for staged in [first, second] {
                    group.addTask { (try? staged.commitNew()) != nil }
                }
                var successes = 0
                for await success in group { if success { successes += 1 } }
                return successes
            }
            XCTAssertEqual(successes, 1)
        }
        XCTAssertEqual(try RedactedReportFile.read(from: destination), report)
        XCTAssertEqual(try listing(), [destination.lastPathComponent])
    }

    func testDirectorySwapFailsCommitAndCleansTheOriginalStage() throws {
        let parent = folder.appending(path: "chosen")
        let moved = folder.appending(path: "moved")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let destination = parent.appending(path: "report.mittenreport")
        do {
            let staged = try RedactedReportFile.stage(report(), to: destination)
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            try Data("existing".utf8).write(to: destination)
            XCTAssertThrowsError(try staged.commitNew())
        }
        XCTAssertEqual(try listing(moved), [])
        XCTAssertEqual(try listing(parent), [destination.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
    }

    func testStagingSourceMetadataChangesAndHardLinksCannotBePublished() throws {
        let destination = destination
        for modify in [
            { (source: URL) in
                let file = try FileHandle(forWritingTo: source)
                defer { try? file.close() }
                try file.truncate(atOffset: 0)
            },
            { (source: URL) in
                try FileManager.default.linkItem(at: source, to: self.folder.appending(path: "extra-link"))
            }
        ] {
            do {
                let staged = try RedactedReportFile.stage(report(), to: destination)
                let hidden = try XCTUnwrap(listing().first(where: { $0.hasPrefix(".mitten-report-") }))
                try modify(folder.appending(path: hidden).appending(path: "report"))
                XCTAssertThrowsError(try staged.commitNew())
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertFalse(try listing().contains(where: { $0.hasPrefix(".mitten-report-") }))
        }
    }

    func testReplacingTheStagingSourceDoesNotPublishOrRemoveTheReplacement() throws {
        let replacement = Data("existing".utf8)
        let source: URL
        do {
            let staged = try RedactedReportFile.stage(report(), to: destination)
            let hidden = try XCTUnwrap(listing().first(where: { $0.hasPrefix(".mitten-report-") }))
            source = folder.appending(path: hidden).appending(path: "report")
            try FileManager.default.moveItem(at: source, to: folder.appending(path: "moved-source"))
            try replacement.write(to: source)
            XCTAssertThrowsError(try staged.commitNew())
        }
        XCTAssertEqual(try Data(contentsOf: source), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testReplacingTheStagingDirectoryDoesNotFollowOrRemoveTheNewEntry() throws {
        let unrelated = folder.appending(path: "unrelated")
        let moved = folder.appending(path: "moved")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let sentinel = unrelated.appending(path: "report")
        try Data("existing".utf8).write(to: sentinel)
        let hidden: URL
        do {
            let staged = try RedactedReportFile.stage(report(), to: destination)
            hidden = folder.appending(path: try XCTUnwrap(listing().first(where: { $0.hasPrefix(".mitten-report-") })))
            try FileManager.default.moveItem(at: hidden, to: moved)
            try FileManager.default.createSymbolicLink(at: hidden, withDestinationURL: unrelated)
            XCTAssertThrowsError(try staged.commitNew())
        }
        XCTAssertEqual(try listing(moved), [])
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("existing".utf8))
        var info = stat()
        XCTAssertEqual(lstat(hidden.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAccessClearingFailureAtEitherStageLeavesNoFiles() throws {
        let original = StagedFile.clearAccess
        defer { StagedFile.clearAccess = original }
        for failureAt in [1, 2] {
            var calls = 0
            StagedFile.clearAccess = { fd in
                calls += 1
                return calls == failureAt ? ENOMEM : original(fd)
            }
            XCTAssertThrowsError(try RedactedReportFile.stage(report(), to: destination)) {
                XCTAssertEqual($0 as? RedactedReportFile.Error, .cannotSave)
            }
            XCTAssertEqual(try listing(), [])
        }
    }

    func testDiscardFailedWriteAndCancelledCommitCleanStaging() async throws {
        XCTAssertThrowsError(try RedactedReportFile.stage(RedactedReport(scope: .filtered, rows: []), to: destination))
        XCTAssertThrowsError(try StagedFile(newFileAt: destination) { _ in throw CancellationError() })
        XCTAssertEqual(try listing(), [])
        do {
            let staged = try RedactedReportFile.stage(report(), to: destination)
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let task = Task.detached {
                var iterator = stream.makeAsyncIterator()
                _ = await iterator.next()
                do {
                    try staged.commitNew()
                    return false
                } catch is CancellationError {
                    return true
                } catch {
                    return false
                }
            }
            task.cancel()
            continuation.finish()
            let cancelled = await task.value
            XCTAssertTrue(cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
        XCTAssertEqual(try listing(), [])
        do {
            let staged = try RedactedReportFile.stage(report(), to: destination)
            withExtendedLifetime(staged) { XCTAssertEqual(try? listing().count, 1) }
        }
        XCTAssertEqual(try listing(), [])
    }

    func testReportDropsInheritedAccessBeforeStagingAndAfterPublication() throws {
        let grant = Process()
        grant.executableURL = URL(fileURLWithPath: "/bin/chmod")
        grant.arguments = ["+a", "group:everyone allow read,file_inherit,directory_inherit,only_inherit", folder.path]
        try grant.run()
        grant.waitUntilExit()
        XCTAssertEqual(grant.terminationStatus, 0)
        let plain = folder.appending(path: "plain")
        try Data("plain".utf8).write(to: plain)
        func access(_ url: URL) throws -> String {
            let list = Process()
            let pipe = Pipe()
            list.executableURL = URL(fileURLWithPath: "/bin/ls")
            list.arguments = ["-led", url.path]
            list.standardOutput = pipe
            try list.run()
            list.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        XCTAssertTrue(try access(plain).contains("allow read"))
        let staged = try RedactedReportFile.stage(report(), to: destination)
        let stagingName = try XCTUnwrap(listing().first(where: { $0.hasPrefix(".mitten-report-") }))
        let stagingDirectory = folder.appending(path: stagingName)
        XCTAssertFalse(try access(stagingDirectory).split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("0:")
        })
        XCTAssertFalse(try access(stagingDirectory.appending(path: "report")).contains("allow read"))
        try staged.commitNew()
        XCTAssertFalse(try access(destination).contains("allow read"))
    }
}
