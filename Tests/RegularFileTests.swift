import Darwin
import XCTest
@testable import Mitten

/// Mitten/Support/RegularFile.swift: only regular files open, within a size limit, without blocking.
final class RegularFileTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func failure(_ body: () throws -> Any) -> RegularFile.Failure? {
        do { _ = try body(); return nil } catch { return error as? RegularFile.Failure }
    }

    func testARegularFileOpensAndReadsWhole() throws {
        let url = directory.appending(path: "body")
        let bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: url)
        let file = try RegularFile.open(url, limit: bytes.count)
        defer { file.close() }
        XCTAssertEqual(Int(file.info.st_size), bytes.count)
        XCTAssertEqual(try file.readBounded(limit: bytes.count), bytes)
    }

    func testAnEmptyFileReadsEmpty() throws {
        let url = directory.appending(path: "empty")
        try Data().write(to: url)
        let file = try RegularFile.open(url, limit: 0)
        defer { file.close() }
        XCTAssertEqual(try file.readBounded(limit: 0), Data())
    }

    func testSizeOverTheLimitIsRefusedAtOpen() throws {
        let url = directory.appending(path: "large")
        try Data(count: 11).write(to: url)
        XCTAssertEqual(failure { try RegularFile.open(url, limit: 10) }, .tooLarge)
        XCTAssertNoThrow(try RegularFile.open(url, limit: 11).close())
    }

    func testAReadPastTheLimitIsRefused() throws {
        let url = directory.appending(path: "grown")
        try Data(count: 100_000).write(to: url)
        let file = try RegularFile.open(url, limit: 100_000)
        defer { file.close() }
        XCTAssertEqual(failure { try file.readBounded(limit: 99_999) }, .tooLarge)
    }

    func testDirectoriesAndFIFOsAreNotRegular() throws {
        XCTAssertEqual(failure { try RegularFile.open(directory, limit: 1 << 20) }, .notRegular)
        let fifo = directory.appending(path: "fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        // No writer is attached: a blocking open would hang here.
        XCTAssertEqual(failure { try RegularFile.open(fifo, limit: 1 << 20) }, .notRegular)
    }

    func testAMissingFileIsUnopenable() {
        let missing = directory.appending(path: "missing")
        XCTAssertEqual(failure { try RegularFile.open(missing, limit: 1) }, .unopenable(POSIXError(.ENOENT)))
    }

    func testASymlinkToARegularFileIsFollowed() throws {
        let target = directory.appending(path: "target")
        try Data("abc".utf8).write(to: target)
        let link = directory.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let file = try RegularFile.open(link, limit: 3)
        defer { file.close() }
        XCTAssertEqual(try file.readBounded(limit: 3), Data("abc".utf8))
    }
}
