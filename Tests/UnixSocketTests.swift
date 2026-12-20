import Darwin
import XCTest
@testable import Mitten

/// Mitten/Support/UnixSocket.swift: guarded socket addresses and the kernel's peer PID.
final class UnixSocketTests: XCTestCase {
    func testAListenerAndAClientMeetAndTheKernelNamesThePeer() throws {
        let directory = try PrivateFS.makeTempDirectory(prefix: "mitten-socket-test")
        let path = directory + "/s"
        defer { unlink(path); rmdir(directory) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        XCTAssertEqual(UnixSocket.withAddress(path) { Darwin.bind(listener, $0, $1) }, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(client, 0)
        defer { close(client) }
        XCTAssertEqual(UnixSocket.withAddress(path) { Darwin.connect(client, $0, $1) }, 0)
        let accepted = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { close(accepted) }
        XCTAssertEqual(UnixSocket.peerPID(accepted), getpid())
        XCTAssertEqual(UnixSocket.peerPID(client), getpid())
    }

    func testAPathThatDoesNotFitIsRefusedBeforeTheCall() {
        XCTAssertEqual(UnixSocket.pathLimit, 103)
        var called = false
        let fits = "/" + String(repeating: "a", count: UnixSocket.pathLimit - 1)
        XCTAssertEqual(UnixSocket.withAddress(fits) { _, length in
            called = true
            XCTAssertEqual(Int(length), MemoryLayout<sockaddr_un>.size)
            return 0
        }, 0)
        XCTAssertTrue(called)
        called = false
        XCTAssertEqual(UnixSocket.withAddress(fits + "a") { _, _ in called = true; return 0 }, -1)
        XCTAssertEqual(errno, ENAMETOOLONG)
        XCTAssertFalse(called)
    }

    func testARelativePathIsRefused() {
        var called = false
        XCTAssertEqual(UnixSocket.withAddress("relative/socket") { _, _ in called = true; return 0 }, -1)
        XCTAssertEqual(errno, EINVAL)
        XCTAssertFalse(called)
    }

    func testAnUnconnectedSocketHasNoPeer() {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        XCTAssertNil(UnixSocket.peerPID(fd))
        XCTAssertNil(UnixSocket.peerPID(-1))
    }
}
