import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ConfiguredTerminalLaunchTests: XCTestCase {
    private let proxy = "http://mitten:abcdefghijklmnopqrstuvwxyzABCDEF@127.0.0.1:23456"
    private let pem = Data("test public certificate\n".utf8)
    private let origin = ClientSetup.Origin("https://parcel.example:8443")!

    func testShellReceivesOnlyItsOwnSettingsAndExitReleasesItsFiles() async throws {
        let home = try makeTemporaryDirectory()
        for profile in [".zshenv", ".zshrc", ".zprofile"] {
            try Data("print PROFILE_WAS_LOADED\n".utf8).write(to: home.appending(path: profile))
        }
        let input = Pipe()
        let output = Pipe()
        let process = Process()
        defer { if process.isRunning { process.terminate() } }
        var launcher: URL?
        var unrelatedPeer: FileHandle?
        let session = try ConfiguredTerminalLaunch(origin: origin, proxyURL: proxy, certificatePEM: pem) { command, complete in
            launcher = command
            let directory = command.deletingLastPathComponent()
            let certificate = directory.appending(path: "mitten-ca.pem")
            XCTAssertEqual(try? self.permissions(directory), 0o700)
            XCTAssertEqual(try? self.permissions(command), 0o700)
            XCTAssertEqual(try? self.permissions(certificate), 0o600)
            XCTAssertEqual(try? Data(contentsOf: certificate), self.pem)
            XCTAssertFalse((try? String(contentsOf: command, encoding: .utf8))?.contains(self.proxy) ?? true)
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if fd >= 0 {
                unrelatedPeer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                let socket = directory.appending(path: "handoff.sock").path
                XCTAssertEqual(UnixSocket.withAddress(socket, { connect(fd, $0, $1) }), 0)
                XCTAssertEqual(fcntl(fd, F_SETFL, O_NONBLOCK), 0)
            }
            process.executableURL = command
            process.environment = ["HOME": home.path, "PATH": "/example/bin:relative:/usr/bin:/bin", "TERM": "xterm-256color",
                                   "MITTEN_GRANT": "original-grant", "NODE_OPTIONS": "original-node-options",
                                   "https_proxy": "original-proxy", "no_proxy": "*", "HISTFILE": "/example/history"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                complete(true)
            } catch {
                XCTFail("Could not launch the test shell: \(error)")
                complete(false)
            }
        }
        defer { session.close() }
        try await session.open()
        let rejected = try XCTUnwrap(unrelatedPeer)
        var byte: UInt8 = 0
        XCTAssertEqual(read(rejected.fileDescriptor, &byte, 1), 0, "An unrelated process received data from the handoff")
        XCTAssertTrue(session.isRunning)
        let command = try XCTUnwrap(launcher)
        let directory = command.deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: command.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "handoff.sock").path))
        ConfiguredTerminalLaunch.reapStaleRuns()
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "mitten-ca.pem").path))

        let verify = #"""
        if [[ $HTTPS_PROXY == http://mitten:*@127.0.0.1:23456 && -n ${NO_PROXY+x} && -z $NO_PROXY &&
              $NODE_USE_ENV_PROXY == 1 && -r $NODE_EXTRA_CA_CERTS && $CURL_CA_BUNDLE == $NODE_EXTRA_CA_CERTS &&
              ! -v MITTEN_GRANT && ! -v NODE_OPTIONS && ! -v https_proxy && ! -v no_proxy && ! -v HISTFILE &&
              $PWD == $HOME && $PATH == /example/bin:* && $PATH != *relative* && $TERM == xterm-256color && -o interactive ]]; then
            print CONFIGURED_OK
        fi
        exit

        """#
        try input.fileHandleForWriting.write(contentsOf: Data(verify.utf8))
        try input.fileHandleForWriting.close()
        guard await eventually("the shell exits", until: { !process.isRunning }) else { return }
        XCTAssertFalse(session.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let transcript = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(transcript.contains(origin.url))
        XCTAssertTrue(transcript.contains("CONFIGURED_OK"))
        XCTAssertFalse(transcript.contains("PROFILE_WAS_LOADED"))
        XCTAssertFalse(transcript.contains(proxy))
    }

    func testAnUnclaimedLaunchTimesOutAndRemovesItsFiles() async throws {
        var launcher: URL?
        let session = try ConfiguredTerminalLaunch(origin: origin, proxyURL: proxy, certificatePEM: pem,
                                                   timeout: .milliseconds(100)) { command, complete in
            launcher = command
            complete(true)
        }
        do {
            try await session.open()
            XCTFail("The shell did not connect")
        } catch ConfiguredTerminalLaunch.Failure.didNotStart {}
        let directory = try XCTUnwrap(launcher).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        session.close()
        XCTAssertFalse(session.isRunning)
    }

    func testStaleSweepLeavesUnexpectedContentsAlone() throws {
        // An open launch establishes the private scratch root normally.
        let session = try ConfiguredTerminalLaunch(origin: origin, proxyURL: proxy, certificatePEM: pem) { _, _ in }
        defer { session.close() }
        let prefix = "mitten-client-terminal.\(getuid())/run"
        let stale = URL(fileURLWithPath: try PrivateFS.makeTempDirectory(prefix: prefix), isDirectory: true)
        let unknown = URL(fileURLWithPath: try PrivateFS.makeTempDirectory(prefix: prefix), isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: stale)
            try? FileManager.default.removeItem(at: unknown)
        }
        for run in [stale, unknown] {
            try PrivateFS.writeExclusive(Data(), to: run.appending(path: "owner.lock").path)
            try PrivateFS.writeExclusive(pem, to: run.appending(path: "mitten-ca.pem").path)
        }
        let document = unknown.appending(path: "work.txt")
        try PrivateFS.writeExclusive(Data("local work".utf8), to: document.path)

        ConfiguredTerminalLaunch.reapStaleRuns()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.appending(path: "mitten-ca.pem").path))
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }
}
