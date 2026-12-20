import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ConfiguredTerminalSessionTests: XCTestCase {
    private final class Shell: TerminalLaunch {
        var isRunning = false
        var closed = false
        var gate: CheckedContinuation<Void, Never>?
        var deferLaunch = false
        var fail = false

        func open() async throws {
            if deferLaunch { await withCheckedContinuation { gate = $0 } }
            if fail { throw CocoaError(.fileReadUnknown) }
            isRunning = true
        }
        func close() { closed = true; isRunning = false }
    }

    private let origin = ClientSetup.Origin("https://localhost:18443")!

    private func listener() throws -> CaptureSession {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let id = capture.startForTesting(.proxyListener(port: 19234), socket: try EventSocket())
        capture.run?.certificate = .init(der: Data([4, 5, 6]), publicURL: URL(fileURLWithPath: "/unused"))
        capture.run?.policy?.development = true
        capture.run?.policy?.httpsDomains = [origin.host]
        capture.developmentCATrusted = true
        capture.receiveForTesting([.init(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 19234)])
        return capture
    }

    func testRequiresCurrentApprovedScopeAndKeepsExistingCapture() async throws {
        let capture = try listener()
        defer { capture.stop() }
        let session = capture.run?.id
        let terminal = capture.configuredTerminal
        let first = try XCTUnwrap(ConfiguredTerminalSession.scope(in: capture, origin: origin))
        capture.currentPolicy?.httpsDomains = []
        XCTAssertNil(ConfiguredTerminalSession.scope(in: capture, origin: origin))
        terminal.start(in: capture, reviewed: first) { _, _, _ in XCTFail("Unapproved"); return Shell() }
        capture.currentPolicy?.httpsDomains = [origin.host]
        capture.listener = .init(port: 19234, access: .password("replacement"))
        terminal.start(in: capture, reviewed: first) { _, _, _ in XCTFail("Stale listener"); return Shell() }
        let shell = Shell()
        let updated = try XCTUnwrap(ConfiguredTerminalSession.scope(in: capture, origin: origin))
        terminal.start(in: capture, reviewed: updated) { selected, proxy, pem in
            XCTAssertEqual(selected, self.origin)
            XCTAssertFalse(proxy.contains("replacement"))
            XCTAssertTrue(proxy.contains("@127.0.0.1:"))
            XCTAssertEqual(pem, capture.run?.certificate?.pem)
            return shell
        }
        await eventually { shell.isRunning && !terminal.opening }
        terminal.start(in: capture, reviewed: updated) { _, _, _ in XCTFail("Duplicate"); return Shell() }
        shell.isRunning = false
        await eventually { terminal.origin == nil && shell.closed }
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(capture.run?.id, session)
        XCTAssertNil(terminal.issue)
    }

    func testRevocationStopsOnlyTheOwnedSession() async throws {
        for action in ["trust", "pause", "approval", "listener", "window", "disconnect"] {
            let capture = try listener()
            defer { capture.stop() }
            let scope = try XCTUnwrap(ConfiguredTerminalSession.scope(in: capture, origin: origin))
            let terminal = capture.configuredTerminal
            let shell = Shell()
            terminal.start(in: capture, reviewed: scope) { _, _, _ in shell }
            await eventually { shell.isRunning }
            switch action {
            case "trust": capture.developmentCATrusted = false
            case "pause": capture.currentPolicy?.paused = true
            case "approval": capture.currentPolicy?.httpsDomains = []
            case "listener": capture.listener = nil
            case "window": capture.closeWindow()
            default: terminal.stop()
            }
            await eventually(action) { shell.closed && terminal.origin == nil }
            if action != "window" { XCTAssertEqual(capture.phase, .live) }
        }
    }

    func testStaleCallbackCannotCloseReplacementAndFailuresAreRecoverable() async throws {
        let capture = try listener()
        defer { capture.stop() }
        let scope = try XCTUnwrap(ConfiguredTerminalSession.scope(in: capture, origin: origin))
        let terminal = capture.configuredTerminal
        let old = Shell()
        old.deferLaunch = true
        old.fail = true
        terminal.start(in: capture, reviewed: scope) { _, _, _ in old }
        await eventually { old.gate != nil }
        terminal.stop()
        XCTAssertTrue(old.closed)
        let failed = Shell()
        failed.fail = true
        terminal.start(in: capture, reviewed: scope) { _, _, _ in failed }
        await eventually { failed.closed && terminal.issue != nil }
        let fresh = Shell()
        terminal.start(in: capture, reviewed: scope) { _, _, _ in fresh }
        await eventually { fresh.isRunning }
        old.gate?.resume()
        await Task.yield()
        XCTAssertEqual(terminal.origin, origin)
        XCTAssertNil(terminal.issue)
        XCTAssertFalse(fresh.closed)
    }

    func testSearchableGuidesCannotWidenCLIRuntimes() {
        for (tool, query) in [(ClientSetup.Tool.java, "JVM"), (.python, "urllib"), (.orbstack, "docker")] {
            XCTAssertTrue(tool.matches(query))
            XCTAssertNil(ClientSetup.Runtime(rawValue: tool.rawValue))
            let guide = tool.guide(origin: origin, context: .preview)
            XCTAssertEqual(guide.command != nil, tool == .java)
            XCTAssertNotNil(guide.configuration)
            XCTAssertFalse(guide.trust.contains("--cacert"))
            XCTAssertEqual(guide.nextStep.contains("printed marker"), tool == .java)
        }
    }
}
