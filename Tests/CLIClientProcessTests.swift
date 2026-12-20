import Darwin
import Foundation
import XCTest
@testable import Mitten

final class CLIClientProcessTests: XCTestCase {
    func testPreservesArgumentsAndClosesUnlistedDescriptors() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let output = directory.appending(path: "received argument")
        let literal = String(repeating: "space \"quotes\" 'apos' ; $(touch unexpected)\n🧤", count: 1_000)
        let openFD = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(openFD, 0)
        defer { close(openFD) }
        let privateFD = fcntl(openFD, F_DUPFD, 70)
        XCTAssertGreaterThanOrEqual(privateFD, 70)
        defer { close(privateFD) }

        let script = """
            [ /dev/fd/0 -ef /dev/null ] && [ /dev/fd/1 -ef /dev/null ] &&
                [ /dev/fd/2 -ef /dev/null ] || exit 31
            [ ! -e "/dev/fd/$3" ] && [ ! -e /dev/fd/3 ] && [ ! -e /dev/fd/4 ] || exit 32
            [ "${MITTEN_GRANT+x}" != x ] && [ "$FIXTURE" = "client=value" ] || exit 33
            printf '%s' "$1" > "$2"
            printf 'discarded stdout'
            printf 'discarded stderr' >&2
            """
        let result = CLIClientProcess.run(executable: "/bin/sh",
                                          arguments: ["-c", script, "fixture", literal, output.path, String(privateFD)],
                                          environment: ["FIXTURE": "client=value"], deadline: .now + .seconds(5)) { true }

        XCTAssertEqual(result.state, "exited")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertNil(result.signal)
        XCTAssertTrue(result.cleanedUp)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), literal)
    }

    func testPassesOnlyTheRequestedCertificateDescriptor() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let certificate = directory.appending(path: "public certificate")
        try "public material\n".write(to: certificate, atomically: true, encoding: .utf8)
        let descriptor = open(certificate.path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        try FileManager.default.removeItem(at: certificate)

        let script = """
            IFS= read -r certificate < /dev/fd/3 || exit 34
            [ "$certificate" = 'public material' ] && [ ! -e "/dev/fd/$1" ] && [ ! -e /dev/fd/4 ]
            """
        let highDescriptor = fcntl(descriptor, F_DUPFD_CLOEXEC, 70)
        XCTAssertGreaterThanOrEqual(highDescriptor, 70)
        defer { close(highDescriptor) }
        let result = CLIClientProcess.run(executable: "/bin/sh",
                                          arguments: ["-c", script, "fixture", String(highDescriptor)], environment: [:],
                                          certificateFD: highDescriptor, deadline: .now + .seconds(5)) { true }
        XCTAssertEqual(result.state, "exited")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.cleanedUp)
    }

    func testMissingExecutableAndInvalidNullByteFailCleanly() {
        let missing = CLIClientProcess.run(executable: "/missing-\(UUID())", arguments: [], environment: [:],
                                           deadline: .now + .seconds(5)) { true }
        XCTAssertEqual(missing.state, "launchFailed")
        XCTAssertNil(missing.exitCode)
        XCTAssertTrue(missing.cleanedUp)

        let invalid = CLIClientProcess.run(executable: "/usr/bin/true", arguments: ["prefix\0suffix"],
                                           environment: [:], deadline: .now + .seconds(5)) {
            XCTFail("Invalid arguments reached the authorization check")
            return true
        }
        XCTAssertEqual(invalid.state, "launchFailed")
        XCTAssertTrue(invalid.cleanedUp)
    }

    func testRevocationAndExpiredDeadlinePreventSpawn() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let marker = directory.appending(path: "started")
        let arguments = ["-c", "printf started > \"$1\"", "fixture", marker.path]
        let denied = CLIClientProcess.run(executable: "/bin/sh", arguments: arguments, environment: [:],
                                          deadline: .now + .seconds(5)) { false }
        XCTAssertEqual(denied.state, "accessLost")
        XCTAssertTrue(denied.cleanedUp)
        let expired = CLIClientProcess.run(executable: "/bin/sh", arguments: arguments, environment: [:],
                                            deadline: .now - .seconds(1)) {
            XCTFail("Expired deadline reached the authorization check")
            return true
        }
        XCTAssertEqual(expired.state, "timedOut")
        XCTAssertTrue(expired.cleanedUp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testRevocationAndDeadlineStopRunningCommand() {
        let timedOut = CLIClientProcess.run(executable: "/bin/sleep", arguments: ["30"], environment: [:],
                                             deadline: .now + .milliseconds(100)) { true }
        XCTAssertEqual(timedOut.state, "timedOut")
        XCTAssertNil(timedOut.exitCode)
        XCTAssertNil(timedOut.signal)
        XCTAssertTrue(timedOut.cleanedUp)

        var checks = 0
        let revoked = CLIClientProcess.run(executable: "/bin/sleep", arguments: ["30"], environment: [:],
                                            deadline: .now + .seconds(5)) {
            checks += 1
            return checks == 1
        }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(revoked.state, "accessLost")
        XCTAssertNil(revoked.signal)
        XCTAssertTrue(revoked.cleanedUp)
    }

    func testKeepsExitAndSignalStatusSeparateFromGroupCleanup() throws {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let pidFile = directory.appending(path: "child-pid")
        let script = """
            /bin/sh -c 'printf "%s" "$$" > "$1"; exec /bin/sleep 30' fixture "$1" &
            while [ ! -s "$1" ]; do /bin/sleep 0.01; done
            exit 17
            """
        let background = CLIClientProcess.run(executable: "/bin/sh",
                                               arguments: ["-c", script, "fixture", pidFile.path], environment: [:],
                                               deadline: .now + .seconds(5)) { true }
        XCTAssertEqual(background.state, "exited")
        XCTAssertEqual(background.exitCode, 17)
        XCTAssertNil(background.signal)
        XCTAssertTrue(background.cleanedUp)
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        XCTAssertEqual(sysctl(&name, u_int(name.count), &process, &size, nil, 0), 0)
        XCTAssertTrue(size == 0 || Int32(process.kp_proc.p_stat) == SZOMB)

        let signalled = CLIClientProcess.run(executable: "/bin/sh", arguments: ["-c", "kill -TERM $$"],
                                              environment: [:], deadline: .now + .seconds(5)) { true }
        XCTAssertEqual(signalled.state, "signalled")
        XCTAssertNil(signalled.exitCode)
        XCTAssertEqual(signalled.signal, Int(SIGTERM))
        XCTAssertTrue(signalled.cleanedUp)
    }
}
