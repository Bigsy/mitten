import Darwin
import XCTest
@testable import Mitten

/// Mitten/Support/PrivateFS.swift: exclusive 0600 files, private temporary directories and private-directory checks.
final class PrivateFSTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        return info.st_mode & 0o7777
    }

    private func code(_ body: () throws -> Void) -> POSIXErrorCode? {
        do { try body(); return nil } catch { return (error as? POSIXError)?.code }
    }

    func testAnExclusiveFileIsNewAndPrivate() throws {
        let path = directory.appending(path: "policy.json").path
        try PrivateFS.writeExclusive(Data("{}".utf8), to: path)
        XCTAssertEqual(mode(path), 0o600)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("{}".utf8))
        XCTAssertEqual(code { try PrivateFS.writeExclusive(Data(), to: path) }, .EEXIST)
    }

    func testAnExclusiveFileRefusesSymlinks() throws {
        let target = directory.appending(path: "target").path
        let link = directory.appending(path: "link").path
        XCTAssertEqual(symlink(target, link), 0)
        XCTAssertEqual(code { _ = try PrivateFS.createExclusive(link) }, .EEXIST, "a dangling link is refused")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
    }

    func testAnExclusiveFileTakesExtraFlags() throws {
        let path = directory.appending(path: "scratch").path
        let file = try PrivateFS.createExclusive(path, flags: O_RDWR)
        try file.write(contentsOf: Data("ab".utf8))
        try file.seek(toOffset: 0)
        XCTAssertEqual(try file.readToEnd(), Data("ab".utf8))
    }

    func testTemporaryDirectoriesArePrivateAndDistinct() throws {
        let one = try PrivateFS.makeTempDirectory(prefix: "mitten-test")
        let two = try PrivateFS.makeTempDirectory(prefix: "mitten-test")
        defer { rmdir(one); rmdir(two) }
        XCTAssertNotEqual(one, two)
        XCTAssertTrue(one.hasPrefix("/tmp/mitten-test."))
        XCTAssertEqual(one.count, "/tmp/mitten-test.".count + 8)
        XCTAssertEqual(mode(one), 0o700)
    }

    func testAPrivateDirectoryIsMadeAndChecked() throws {
        let made = directory.appending(path: "made")
        try PrivateFS.ensurePrivateDirectory(made, create: true, repairMode: false)
        XCTAssertEqual(mode(made.path), 0o700)
        try PrivateFS.ensurePrivateDirectory(made, create: true, repairMode: false)
        try PrivateFS.ensurePrivateDirectory(made, create: false, repairMode: false)
        XCTAssertEqual(code { try PrivateFS.ensurePrivateDirectory(self.directory.appending(path: "missing"), create: false, repairMode: false) }, .EACCES)
    }

    func testALooseModeIsRefusedOrRepaired() throws {
        let loose = directory.appending(path: "loose")
        XCTAssertEqual(mkdir(loose.path, 0o755), 0)
        XCTAssertEqual(chmod(loose.path, 0o755), 0)
        XCTAssertEqual(code { try PrivateFS.ensurePrivateDirectory(loose, create: true, repairMode: false) }, .EACCES)
        XCTAssertEqual(mode(loose.path), 0o755)
        try PrivateFS.ensurePrivateDirectory(loose, create: true, repairMode: true)
        XCTAssertEqual(mode(loose.path), 0o700)
    }

    func testSymlinksAndFilesAreNotPrivateDirectories() throws {
        let real = directory.appending(path: "real")
        try PrivateFS.ensurePrivateDirectory(real, create: true, repairMode: false)
        let link = directory.appending(path: "link")
        XCTAssertEqual(symlink(real.path, link.path), 0)
        for repair in [false, true] {
            XCTAssertEqual(code { try PrivateFS.ensurePrivateDirectory(link, create: true, repairMode: repair) }, .EACCES)
        }
        let plain = directory.appending(path: "plain")
        try Data().write(to: plain)
        XCTAssertEqual(code { try PrivateFS.ensurePrivateDirectory(plain, create: true, repairMode: true) }, .EACCES)
    }
}
