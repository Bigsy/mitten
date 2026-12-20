import Darwin
import Foundation
import XCTest
@testable import Mitten

/// Wire bytes that call `onRead` with the offset of each read, which may cancel or fail it.
private struct WatchedSource: WireSource, @unchecked Sendable {
    let inner: WireSource
    let onRead: (Int) throws -> Void
    var length: Int { inner.length }
    func read(_ range: Range<Int>) throws -> Data {
        try onRead(range.lowerBound)
        return try inner.read(range)
    }
}

@MainActor
final class BodySaverTests: XCTestCase {
    private var fixture: SpoolFixture!

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    // MARK: Save Body

    private func destination(_ contents: String = "original") throws -> URL {
        let folder = fixture.base.appendingPathComponent("Saved", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("body.json")
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func assertIntact(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "original", file: file, line: line)
        // The temporary file is gone too.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["body.json"],
                       file: file, line: line)
    }

    func testSavedBytesEqualTheOriginsBytesAndThePlaintext() async throws {
        let spool = try fixture.spool()
        let plain = try CodingCorpus.plain
        for (name, header) in [("gzip", "gzip"), ("br", "br"), ("zstd", "zstd"), ("gzip,br", "gzip, br"), ("plain", nil as String?)] {
            let wire = try CodingCorpus.data(name)
            let id = "save-" + name.replacingOccurrences(of: ",", with: "-")
            let record = try spool.keep(wire, id, encoding: header.map { $0.replacingOccurrences(of: " ", with: "") })
            let request = BodyRequest(flowID: id, side: .response, stored: record.body, contentType: "application/json")
            let url = try destination()
            let captured = try await Task.detached { try BodySaver.save(request, from: spool, as: .asCaptured, to: url) }.value
            XCTAssertEqual(captured, wire.count, name)
            XCTAssertTrue(try Data(contentsOf: url) == wire, name)
            let decoded = try await Task.detached { try BodySaver.save(request, from: spool, as: .decoded, to: url) }.value
            XCTAssertEqual(decoded, plain.count, name)
            XCTAssertTrue(try Data(contentsOf: url) == plain, name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["body.json"])
        }
    }

    func testSavedBodiesArePrivate() throws {
        let url = try destination()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 2, complete: true))
        // A body can hold credentials: new and replaced files are the user's alone, as HAR exports are.
        try BodySaver.save(request, source: WireBytes(Data("{}".utf8)), as: .decoded, to: url)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        let fresh = url.deletingLastPathComponent().appendingPathComponent("new.json")
        try BodySaver.save(request, source: WireBytes(Data("{}".utf8)), as: .decoded, to: fresh)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fresh.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try String(contentsOf: fresh, encoding: .utf8), "{}")
    }

    func testSavedBodiesPublishSelectedTagsWithTheFile() throws {
        var replaced = try destination()
        var metadata = URLResourceValues()
        metadata.tagNames = ["Old"]
        try replaced.setResourceValues(metadata)
        let fresh = replaced.deletingLastPathComponent().appendingPathComponent("new.json")
        let body = Data("{}".utf8)
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: body.count, complete: true))
        for url in [replaced, fresh] {
            try BodySaver.save(request, source: WireBytes(body), as: .decoded, to: url, tags: ["Red", "Review"])
            XCTAssertEqual(try Data(contentsOf: url), body)
            // Read through a fresh URL so a prior resource-value lookup can't cache metadata across the rename.
            let tags = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames
            XCTAssertEqual(Set(tags ?? []), ["Red", "Review"])
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fresh.deletingLastPathComponent().path)),
                       ["body.json", "new.json"])
    }

    func testFailedAndCancelledSavesLeaveTheDestinationIntact() async throws {
        let spool = try fixture.spool()
        let url = try destination()
        let gzip = try CodingCorpus.data("gzip")
        func request(_ encoding: String?, bytes: Int, complete: Bool = true) -> BodyRequest {
            BodyRequest(flowID: "flow-a", side: .response, stored: StoredBody(bytes: bytes, complete: complete, encoding: encoding))
        }
        // Damaged coded data.
        var corrupt = gzip
        corrupt[corrupt.count / 2] ^= 0x5A
        XCTAssertThrowsError(try BodySaver.save(request("gzip", bytes: corrupt.count), source: WireBytes(corrupt), as: .decoded, to: url)) {
            XCTAssertEqual($0 as? BodySaver.Problem, .notDecoded("Could not decode gzip: the data is not valid gzip"))
        }
        try assertIntact(url)
        // A body kept whole that ends early.
        XCTAssertThrowsError(try BodySaver.save(request("gzip", bytes: gzip.count / 2), source: WireBytes(gzip.prefix(gzip.count / 2)),
                                                as: .decoded, to: url)) {
            XCTAssertEqual($0 as? BodySaver.Problem, .notDecoded("Could not decode gzip: the data ends early"))
        }
        try assertIntact(url)
        // Over the decoded cap.
        XCTAssertThrowsError(try BodySaver.save(request("gzip", bytes: gzip.count), source: WireBytes(gzip), as: .decoded, to: url,
                                                decodedLimit: 1 << 20)) {
            XCTAssertEqual($0 as? BodySaver.Problem, .tooLarge(1 << 20))
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, "The decoded body is larger than 1 MiB. Save it as captured instead.")
        }
        try assertIntact(url)
        // A read that fails part-way.
        let large = try CodingCorpus.data("large")
        XCTAssertGreaterThan(large.count, 2 * BodyLoader.readStep)
        let failing = WatchedSource(inner: WireBytes(large)) { offset in if offset > 0 { throw POSIXError(.EIO) } }
        XCTAssertThrowsError(try BodySaver.save(request(nil, bytes: large.count), source: failing, as: .asCaptured, to: url))
        try assertIntact(url)
        // A file in the spool damaged on disk.
        let record = try spool.keep(gzip, "flow-a", encoding: "gzip")
        let path = spool.directory.appendingPathComponent(record.name)
        var bytes = try Data(contentsOf: path)
        bytes[100] ^= 0xFF
        try bytes.write(to: path)
        let damaged = BodyRequest(flowID: "flow-a", side: .response, stored: record.body)
        let result = await Task.detached { try BodySaver.save(damaged, from: spool, as: .asCaptured, to: url) }.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is BodySaver.Problem || $0 is BodyLoader.Problem, "\($0)") }
        try assertIntact(url)
        // Cancelled part-way, as the Cancel button does.
        var original = url
        var metadata = URLResourceValues()
        metadata.tagNames = ["Keep"]
        try original.setResourceValues(metadata)
        let largeRequest = request(nil, bytes: large.count)
        let cancelled = await Task.detached {
            let cancelling = WatchedSource(inner: WireBytes(large)) { offset in if offset > 0 { withUnsafeCurrentTask { $0?.cancel() } } }
            return try BodySaver.save(largeRequest, source: cancelling, as: .decoded, to: url, tags: ["Review"])
        }.result
        XCTAssertThrowsError(try cancelled.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        try assertIntact(url)
        XCTAssertEqual(try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]).tagNames, ["Keep"])
    }

    func testAKeptPrefixWarnsAndSavesWhatWasKept() throws {
        let complete = StoredBody(bytes: 10, complete: true)
        XCTAssertNil(BodySaver.warning(for: complete))
        let prefix = StoredBody(bytes: 64 << 20, complete: false, reason: .bodyLimit)
        XCTAssertEqual(BodySaver.warning(for: prefix), prefix.label() + ". Mitten saves only the part it kept.")
        XCTAssertTrue(BodySaver.warning(for: prefix)!.hasPrefix("First 64 MiB kept: body larger than"))
        XCTAssertEqual(BodySaver.warning(for: StoredBody(bytes: 900, complete: false, reason: .interrupted)),
                       "First 900 bytes kept: the transfer ended early. Mitten saves only the part it kept.")
        // A kept prefix of a coded body decodes as far as it goes.
        let plain = try CodingCorpus.plain, gzip = try CodingCorpus.data("gzip")
        let kept = gzip.prefix(gzip.count / 2)
        let url = try destination()
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: kept.count, complete: false, reason: .bodyLimit, encoding: "gzip"))
        let written = try BodySaver.save(request, source: WireBytes(kept), as: .decoded, to: url)
        let saved = try Data(contentsOf: url)
        XCTAssertEqual(saved.count, written)
        XCTAssertTrue(written > 0 && plain.starts(with: saved))
    }

    func testSuggestedNames() {
        let json = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true, encoding: "gzip"),
                               contentType: "application/json")
        XCTAssertEqual(BodySaver.suggestedName(url: "https://api.test/v1/orders?page=2", request: json, mode: .decoded), "orders.json")
        XCTAssertEqual(BodySaver.suggestedName(url: "https://api.test/v1/orders?page=2", request: json, mode: .asCaptured), "orders.json.gz")
        let stacked = BodyRequest(flowID: "f", side: .request, stored: StoredBody(bytes: 1, complete: true, encoding: "gzip, br"))
        XCTAssertEqual(BodySaver.suggestedName(url: "https://api.test/", request: stacked, mode: .asCaptured), "request.gz.br")
        XCTAssertEqual(BodySaver.suggestedName(url: "https://api.test/data.csv", request: stacked, mode: .decoded), "data.csv")
    }

    func testSavedBodiesClearAnInheritedReadGrant() throws {
        let folder = fixture.base.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let grant = Process()
        grant.executableURL = URL(fileURLWithPath: "/bin/chmod")
        grant.arguments = ["+a", "group:everyone allow read,file_inherit,only_inherit", folder.path]
        try grant.run()
        grant.waitUntilExit()
        XCTAssertEqual(grant.terminationStatus, 0)
        func entries(_ url: URL) throws -> String {
            let list = Process()
            let pipe = Pipe()
            list.executableURL = URL(fileURLWithPath: "/bin/ls")
            list.arguments = ["-le", url.path]
            list.standardOutput = pipe
            try list.run()
            list.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        // A file created plainly in this folder inherits the grant: the test's premise.
        let plain = folder.appendingPathComponent("plain.txt")
        FileManager.default.createFile(atPath: plain.path, contents: Data("x".utf8))
        XCTAssertTrue(try entries(plain).contains("allow read"))
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 2, complete: true))
        let fresh = folder.appendingPathComponent("body.json")
        try BodySaver.save(request, source: WireBytes(Data("{}".utf8)), as: .decoded, to: fresh)
        let freshEntries = try entries(fresh)
        XCTAssertFalse(freshEntries.contains("allow read"), freshEntries)
        try BodySaver.save(request, source: WireBytes(Data("[]".utf8)), as: .decoded, to: plain)
        let replacedEntries = try entries(plain)
        XCTAssertFalse(replacedEntries.contains("allow read"), replacedEntries)
        XCTAssertEqual(try String(contentsOf: plain, encoding: .utf8), "[]")
    }

    func testSaveBodyFailsCleanlyWhenItCannotClearAccessAndToleratesVolumesWithoutACLs() throws {
        let original = BodySaver.clearAccess
        defer { BodySaver.clearAccess = original }
        let url = try destination()
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 2, complete: true))
        // No access list could be made: the save fails and leaves the destination as it was.
        BodySaver.clearAccess = { _ in ENOMEM }
        XCTAssertThrowsError(try BodySaver.save(request, source: WireBytes(Data("{}".utf8)), as: .decoded, to: url)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOMEM)
        }
        try assertIntact(url)
        // A volume without extended ACLs has nothing to inherit: the save goes ahead, private by mode.
        BodySaver.clearAccess = { _ in EOPNOTSUPP }
        try BodySaver.save(request, source: WireBytes(Data("{}".utf8)), as: .decoded, to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{}")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
    }
}
