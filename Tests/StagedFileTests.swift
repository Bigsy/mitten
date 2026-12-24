import Darwin
import XCTest
@testable import Mitten

/// Mitten/Support/StagedFile.swift: private staging beside the destination, published by one rename.
final class StagedFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func listing() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func accessEntries(_ url: URL) throws -> String {
        let list = Process()
        let pipe = Pipe()
        list.executableURL = URL(fileURLWithPath: "/bin/ls")
        list.arguments = ["-le", url.path]
        list.standardOutput = pipe
        try list.run()
        list.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func testACommitPublishesAPrivateFileAndReplacesTheDestination() throws {
        let url = folder.appending(path: "capture.mitten")
        try Data("old".utf8).write(to: url)
        let staged = try StagedFile(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old", "nothing changes before the commit")
        XCTAssertEqual(try listing().count, 2)
        try staged.commit()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try listing(), ["capture.mitten"])
    }

    func testDiscardCleansUpWhileTheStageIsStillRetained() throws {
        let url = folder.appending(path: "capture.mitten")
        try Data("old".utf8).write(to: url)
        let staged = try StagedFile(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
        let name = try XCTUnwrap(listing().first { $0 != url.lastPathComponent })
        staged.discardReplacement()
        XCTAssertEqual(try listing(), ["capture.mitten"])
        // A later file using the same name must survive both a second discard and a commit attempt.
        let other = folder.appending(path: name)
        try Data("other".utf8).write(to: other)
        staged.discardReplacement()
        XCTAssertThrowsError(try staged.commit())
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "other")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old")
    }

    func testAFailedWriteOrAnUncommittedStageLeavesTheFolderAsItWas() throws {
        let url = folder.appending(path: "export.har")
        XCTAssertThrowsError(try StagedFile(to: url) { _ in throw CocoaError(.fileWriteUnknown) })
        XCTAssertEqual(try listing(), [])
        var staged: StagedFile? = try StagedFile(to: url) { try $0.write(contentsOf: Data("x".utf8)) }
        XCTAssertEqual(try listing().count, 1)
        _ = staged
        staged = nil
        XCTAssertEqual(try listing(), [])
    }

    func testTheStagingFileDropsAnInheritedReadGrant() throws {
        let grant = Process()
        grant.executableURL = URL(fileURLWithPath: "/bin/chmod")
        grant.arguments = ["+a", "group:everyone allow read,file_inherit,only_inherit", folder.path]
        try grant.run()
        grant.waitUntilExit()
        XCTAssertEqual(grant.terminationStatus, 0)
        let plain = folder.appending(path: "plain.txt")
        FileManager.default.createFile(atPath: plain.path, contents: Data("x".utf8))
        XCTAssertTrue(try accessEntries(plain).contains("allow read"), "the folder hands new files the grant")
        let url = folder.appending(path: "capture.mitten")
        try writeCaptureFileAtomically(to: url) { try $0.write(contentsOf: Data("{}".utf8)) }
        let entries = try accessEntries(url)
        XCTAssertFalse(entries.contains("allow read"), entries)
    }

    func testAccessThatCannotBeClearedFailsTheStagingUnlessTheVolumeHasNoACLs() throws {
        let original = StagedFile.clearAccess
        defer { StagedFile.clearAccess = original }
        let url = folder.appending(path: "filters.json")
        StagedFile.clearAccess = { _ in ENOMEM }
        XCTAssertThrowsError(try writeCaptureFileAtomically(to: url) { try $0.write(contentsOf: Data("[]".utf8)) }) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOMEM)
        }
        XCTAssertEqual(try listing(), [])
        StagedFile.clearAccess = { _ in EOPNOTSUPP }
        try writeCaptureFileAtomically(to: url) { try $0.write(contentsOf: Data("[]".utf8)) }
        XCTAssertEqual(try listing(), ["filters.json"])
    }

    func testTagsArePublishedWithTheBytes() throws {
        let url = folder.appending(path: "body.json")
        let staged = try StagedFile(to: url, tags: ["Red", "Review"]) { try $0.write(contentsOf: Data("{}".utf8)) }
        try staged.commit()
        XCTAssertEqual(Set(try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []), ["Red", "Review"])
    }

    func testALongNameStillStages() throws {
        let url = folder.appending(path: String(repeating: "é", count: 120) + ".json")
        try writeCaptureFileAtomically(to: url) { try $0.write(contentsOf: Data("{}".utf8)) }
        XCTAssertEqual(try listing(), [url.lastPathComponent])
    }

    func testOnlyFileURLsStage() {
        XCTAssertThrowsError(try StagedFile(to: URL(string: "https://example.com/a")!) { _ in })
    }
}
