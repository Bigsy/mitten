import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class EngineStartupExitTests: XCTestCase {
    private let signalOutput = "macos-redirector exited with status None"
    private let exitOutput = "macos-redirector exited with status Some(1)"
    private let timeoutOutput = "failed to establish connection to macOS system extension"
    private let rejectionOutput = "Rejected local control peer: IPC peer is not the signed Mitten Network Extension"
    private let fixedRejectionPrefix = "Rejected local control peer: "

    func testExactFixedPeerCategoriesThroughExistingEnvelopes() {
        let categories = ["token unavailable", "requirement invalid", "lookup failed", "code missing",
                          "identity invalidated", "code changed", "signature unreadable", "unsigned",
                          "requirement unmet", "validity failed"]
        XCTAssertEqual(EngineMessages.ControlPeerRejection.allCases.map(\.rawValue), categories)
        for category in EngineMessages.ControlPeerRejection.allCases {
            let warning = fixedRejectionPrefix + category.rawValue
            for envelope in [warning, "[00:00:00.000] " + warning,
                             "Error starting proxy server: RuntimeError('" + warning + "')",
                             "RuntimeError(\"" + warning + "\")", "RuntimeError: " + warning] {
                let messages = EngineMessages()
                for byte in (envelope + "\r\n").utf8 { messages.append(Data([byte]), stream: 1) }
                XCTAssertNil(messages.latest, "A fixed warning alone is never failure")
                messages.append(Data((timeoutOutput + "\n").utf8), stream: 1)
                XCTAssertEqual(messages.latest, .redirectorStartup(.rejectedPeerCategoryTimeout(category)))
            }
        }
    }

    func testUnknownAndMalformedFixedCategoriesNeverGainPrecision() {
        let category = "code missing"
        for warning in [rejectionOutput, fixedRejectionPrefix + "unknown", fixedRejectionPrefix + category + ".",
                        fixedRejectionPrefix + category + " ", fixedRejectionPrefix + category.uppercased(),
                        fixedRejectionPrefix.lowercased() + category, fixedRejectionPrefix + "'" + category + "'",
                        fixedRejectionPrefix + category + " pid=123 /synthetic/private",
                        fixedRejectionPrefix + category + String(repeating: "x", count: 2048)] {
            let messages = EngineMessages()
            messages.append(Data((warning + "\n" + timeoutOutput + "\n").utf8), stream: 1)
            XCTAssertEqual(messages.latest, .redirectorStartup(warning.utf8.count > 2048 ? .controlTimeout : .rejectedPeerTimeout))
        }
        for warning in ["example: " + fixedRejectionPrefix + category, "not-" + fixedRejectionPrefix + category,
                        "[example] " + fixedRejectionPrefix + category, "'" + fixedRejectionPrefix + category + "'",
                        fixedRejectionPrefix + category + "\u{1b}[0m", fixedRejectionPrefix,
                        "RuntimeError('" + fixedRejectionPrefix + category + #"\nextra')"#] {
            let messages = EngineMessages()
            messages.append(Data((warning + "\n" + timeoutOutput + "\n").utf8), stream: 1)
            // Escaped extra content is an unknown warning in a known envelope; arbitrary prefixes are not warnings.
            let expected: EngineMessages.RedirectorStartup = warning.hasPrefix("RuntimeError(") ? .rejectedPeerTimeout : .controlTimeout
            XCTAssertEqual(messages.latest, .redirectorStartup(expected))
        }
    }

    func testPeerCategoryConflictsKeepGenericAdviceAndFailureConflictsStayConservative() {
        let known = fixedRejectionPrefix + "code missing", other = fixedRejectionPrefix + "unsigned"
        for warnings in [[known, known], [known, other], [other, known], [known, rejectionOutput], [rejectionOutput, known]] {
            for timeoutBetween in [false, true] {
                let messages = EngineMessages()
                messages.append(Data((warnings[0] + "\n").utf8), stream: 1)
                if timeoutBetween { messages.append(Data((timeoutOutput + "\n").utf8), stream: 1) }
                messages.append(Data((warnings[1] + "\n").utf8), stream: 1)
                let expected: EngineMessages.RedirectorStartup = warnings[0] == warnings[1]
                    ? .rejectedPeerCategoryTimeout(.codeMissing) : .rejectedPeerTimeout
                if timeoutBetween { XCTAssertEqual(messages.latest, .redirectorStartup(expected)) }
                messages.append(Data((timeoutOutput + "\n").utf8), stream: 1)
                XCTAssertEqual(messages.latest, .redirectorStartup(expected))
            }
        }
        for competing in [signalOutput, exitOutput, timeoutOutput] {
            for first in [true, false] {
                let messages = EngineMessages()
                if first { messages.append(Data((competing + "\n").utf8), stream: 0) }
                messages.append(Data((known + "\n" + timeoutOutput + "\n").utf8), stream: 1)
                if !first { messages.append(Data((competing + "\n").utf8), stream: 0) }
                XCTAssertEqual(messages.latest, .redirectorFailed)
            }
        }
    }

    func testFixedPeerCategoriesRespectStreamAndTimeoutOrder() {
        let warning = fixedRejectionPrefix + "code missing"
        for warningFirst in [true, false] {
            let messages = EngineMessages()
            if warningFirst { messages.append(Data((warning + "\n").utf8), stream: 0) }
            messages.append(Data((timeoutOutput + "\n").utf8), stream: 1)
            if !warningFirst { messages.append(Data((warning + "\n").utf8), stream: 0) }
            XCTAssertEqual(messages.latest, .redirectorStartup(.controlTimeout))
        }
        let late = EngineMessages()
        late.append(Data((timeoutOutput + "\n" + warning + "\n").utf8), stream: 1)
        XCTAssertEqual(late.latest, .redirectorStartup(.controlTimeout))
        let unrelated = EngineMessages()
        unrelated.append(Data((warning + "\n" + timeoutOutput + "\n").utf8), stream: 1)
        unrelated.append(Data((rejectionOutput + "\n").utf8), stream: 0)
        XCTAssertEqual(unrelated.latest, .redirectorStartup(.rejectedPeerCategoryTimeout(.codeMissing)))
        for sameCategory in [true, false] {
            let messages = EngineMessages()
            messages.append(Data((warning + "\n" + timeoutOutput + "\n").utf8), stream: 0)
            messages.append(Data((fixedRejectionPrefix + (sameCategory ? "code missing" : "unsigned") + "\n" + timeoutOutput + "\n").utf8), stream: 1)
            XCTAssertEqual(messages.latest, .redirectorStartup(sameCategory ? .rejectedPeerCategoryTimeout(.codeMissing) : .rejectedPeerTimeout))
        }
    }

    func testFixedPeerWarningAndTimeoutEOFTails() async throws {
        for output in [fixedRejectionPrefix + "code missing", fixedRejectionPrefix + "code missing\n" + timeoutOutput] {
            let messages = EngineMessages()
            let pipe = Pipe()
            messages.read([pipe])
            try pipe.fileHandleForWriting.write(contentsOf: Data(output.utf8))
            try pipe.fileHandleForWriting.close()
            await messages.finishReading()
            XCTAssertEqual(messages.latest, output.contains("\n") ? .redirectorStartup(.rejectedPeerCategoryTimeout(.codeMissing)) : nil)
        }
        let messages = EngineMessages()
        let pipe = Pipe()
        messages.read([pipe])
        try pipe.fileHandleForWriting.write(contentsOf: Data((fixedRejectionPrefix + "code missing\n" + timeoutOutput).utf8))
        await messages.finishReading()
        try pipe.fileHandleForWriting.close()
        XCTAssertNil(messages.latest, "An open writer cannot complete an apparent timeout")
    }

    func testRedirectorAdvisoriesRequirePreciseCompletePatterns() {
        let cases: [(String, EngineMessages.RedirectorStartup)] = [
            (signalOutput, .helperSignal),
            ("[00:00:00.000] Error starting proxy server: RuntimeError('" + signalOutput + "')", .helperSignal),
            ("RuntimeError(\"" + exitOutput + "\")", .helperExit),
            ("macos-redirector exited with status Some(255)", .helperExit),
            ("[00:00:00.000] " + timeoutOutput, .controlTimeout),
            ("[00:00:00.000] Error starting proxy server: RuntimeError('" + timeoutOutput + #"\n\nCaused by:\n    deadline has elapsed')"#, .controlTimeout)
        ]
        for (line, expected) in cases {
            let messages = EngineMessages()
            for byte in (line + "\r\n").utf8 { messages.append(Data([byte]), stream: 1) }
            XCTAssertEqual(messages.latest, .redirectorStartup(expected))
        }
        for line in ["macos-redirector exited with status 1", "macos-redirector exited with status Some(0)",
                     "macos-redirector exited with status Some(01)", "macos-redirector exited with status Some(256)",
                     "macos-redirector exited with status Some(-1)", "macos-redirector exited with status Some(secret)",
                     signalOutput + " extra", "not-" + signalOutput, "quoted '" + signalOutput + "'",
                     timeoutOutput + " but not a timeout", "example: " + signalOutput, "[example] " + timeoutOutput,
                     timeoutOutput + #"\n\nCaused by:\n    deadline has elapsed"#,
                     "Error starting proxy server: " + timeoutOutput + #"\n\nCaused by:\n    deadline has elapsed"#] {
            let messages = EngineMessages()
            messages.append(Data((line + "\n").utf8), stream: 1)
            XCTAssertEqual(messages.latest, .redirectorFailed, "Old or ambiguous output keeps its fallback")
        }
    }

    func testPeerRejectionIsAdvisoryOnlyWhenObservedBeforeTimeout() {
        let messages = EngineMessages()
        messages.append(Data(("[00:00:00.000] " + rejectionOutput + "\n").utf8), stream: 1)
        XCTAssertNil(messages.latest)
        messages.append(Data((timeoutOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(messages.latest, .redirectorStartup(.rejectedPeerTimeout))

        let wrapped = EngineMessages()
        wrapped.append(Data((rejectionOutput + "\nRuntimeError('" + timeoutOutput + #"\n\nCaused by:\n    deadline has elapsed')"# + "\n").utf8), stream: 1)
        XCTAssertEqual(wrapped.latest, .redirectorStartup(.rejectedPeerTimeout))
        let escaped = "RuntimeError('" + timeoutOutput + #"\n\nCaused by:\n    deadline has elapsed')"#
        for warned in [false, true] {
            for output in [[timeoutOutput, escaped], [escaped, timeoutOutput]] {
                let repeated = EngineMessages()
                if warned { repeated.append(Data((rejectionOutput + "\n").utf8), stream: 1) }
                for line in output { repeated.append(Data((line + "\n").utf8), stream: 1) }
                XCTAssertEqual(repeated.latest, .redirectorStartup(warned ? .rejectedPeerTimeout : .controlTimeout))
            }
        }

        let late = EngineMessages()
        late.append(Data((timeoutOutput + "\n" + rejectionOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(late.latest, .redirectorStartup(.controlTimeout))
        let unrelated = EngineMessages()
        unrelated.append(Data(("unrelated-" + rejectionOutput + "\n" + timeoutOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(unrelated.latest, .redirectorStartup(.controlTimeout))
        let prefixed = EngineMessages()
        prefixed.append(Data(("example: " + rejectionOutput + "\n" + timeoutOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(prefixed.latest, .redirectorStartup(.controlTimeout))
        for warningFirst in [true, false] {
            let separate = EngineMessages()
            let warning = Data((rejectionOutput + "\n").utf8), timeout = Data((timeoutOutput + "\n").utf8)
            if warningFirst {
                separate.append(warning, stream: 0); separate.append(timeout, stream: 1)
            } else {
                separate.append(timeout, stream: 1); separate.append(warning, stream: 0)
            }
            XCTAssertEqual(separate.latest, .redirectorStartup(.controlTimeout))
        }
    }

    func testMixedRedirectorEvidencePreservesSpecificErrorsAndAmbiguity() {
        let specific: [(String, EngineMessages.Kind)] = [
            ("MITTEN_EXTENSION_DAMAGED 8", .extensionDamaged(8)),
            ("MITTEN_EXTENSION_FAILED 11", .activationFailed(11)),
            ("MITTEN_PROXY_ERROR NEVPNErrorDomain 4", .proxyFailed),
            ("Mitten extension approval failed.", .approvalFailed),
            ("MITTEN_EXTENSION_POLICY_BLOCKED", .policyBlocked),
            ("Guarded redirector activation requires a restart.", .restartRequired),
            ("macOS System Extension shut down.", .extensionDisconnected)
        ]
        let fixed = EngineMessages.ControlPeerRejection.allCases.map { fixedRejectionPrefix + $0.rawValue + "\n" + timeoutOutput }
        for advisory in [signalOutput, exitOutput, timeoutOutput, rejectionOutput + "\n" + timeoutOutput] + fixed {
            for (line, expected) in specific {
                for output in [line + "\n" + advisory, advisory + "\n" + line] {
                    let messages = EngineMessages()
                    messages.append(Data((output + "\n").utf8), stream: 1)
                    XCTAssertEqual(messages.latest, expected)
                }
            }
        }
        let conflicting = EngineMessages()
        conflicting.append(Data((signalOutput + "\n" + exitOutput + "\n" + signalOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(conflicting.latest, .redirectorFailed)
        for statuses in [[1, 2], [2, 1], [1, 1]] {
            let messages = EngineMessages()
            for status in statuses {
                messages.append(Data(("macos-redirector exited with status Some(\(status))\n").utf8), stream: 1)
            }
            XCTAssertEqual(messages.latest, statuses[0] == statuses[1] ? .redirectorStartup(.helperExit) : .redirectorFailed)
        }
        let legacyThenPrecise = EngineMessages()
        legacyThenPrecise.append(Data(("macos-redirector exited\n" + signalOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(legacyThenPrecise.latest, .redirectorStartup(.helperSignal))
    }

    func testFinalRedirectorTailIsBoundedAndCannotInventWarningOrder() async throws {
        for (output, expected) in [(signalOutput, EngineMessages.RedirectorStartup.helperSignal),
                                   (exitOutput, .helperExit), (timeoutOutput, .controlTimeout)] {
            let messages = EngineMessages()
            let pipe = Pipe()
            messages.read([pipe])
            try pipe.fileHandleForWriting.write(contentsOf: Data(output.utf8))
            try pipe.fileHandleForWriting.close()
            await messages.finishReading()
            XCTAssertEqual(messages.latest, .redirectorStartup(expected))
        }
        let messages = EngineMessages()
        messages.append(Data(rejectionOutput.utf8), stream: 0)
        messages.append(Data(timeoutOutput.utf8), stream: 1)
        await messages.finishReading()
        XCTAssertNil(messages.latest)

        let truncated = EngineMessages()
        let prefix = String(repeating: "x", count: 2048 - signalOutput.utf8.count - 2) + ": " + signalOutput
        truncated.append(Data((prefix + " secret-synthetic\n").utf8), stream: 1)
        XCTAssertEqual(truncated.latest, .redirectorFailed)
        truncated.append(Data((exitOutput + "\n").utf8), stream: 1)
        XCTAssertEqual(truncated.latest, .redirectorStartup(.helperExit))
    }

    func testOpenWriterCannotCompleteAPreciseLookingTail() async throws {
        let messages = EngineMessages()
        let pipe = Pipe()
        messages.read([pipe])
        try pipe.fileHandleForWriting.write(contentsOf: Data(signalOutput.utf8))
        // This writer remains open, so the apparent suffix could still be extended.
        await messages.finishReading()
        try pipe.fileHandleForWriting.close()
        XCTAssertNil(messages.latest)
    }

    func testSpecificEOFTailsOutrankAdvisoriesInEitherStreamOrder() async throws {
        let cases: [(String, EngineMessages.Kind)] = [
            ("MITTEN_EXTENSION_DAMAGED 8", .extensionDamaged(8)),
            ("MITTEN_EXTENSION_FAILED 11", .activationFailed(11)),
            ("MITTEN_EXTENSION_POLICY_BLOCKED", .policyBlocked),
            ("MITTEN_PROXY_ERROR NEVPNErrorDomain 4", .proxyFailed),
            ("Mitten extension approval failed.", .approvalFailed),
            ("Guarded redirector activation requires a restart.", .restartRequired),
            ("macOS System Extension shut down.", .extensionDisconnected)
        ]
        for (specific, expected) in cases {
            for specificStream in [0, 1] {
                let messages = EngineMessages()
                let pipes = [Pipe(), Pipe()]
                messages.read(pipes)
                try pipes[specificStream].fileHandleForWriting.write(contentsOf: Data(specific.utf8))
                try pipes[1 - specificStream].fileHandleForWriting.write(contentsOf: Data(signalOutput.utf8))
                for pipe in pipes { try pipe.fileHandleForWriting.close() }
                await messages.finishReading()
                XCTAssertEqual(messages.latest, expected)
            }
        }
    }

    func testCappedFinalDrainDoesNotPromoteAnUnreadSuffix() async throws {
        let messages = EngineMessages()
        let pipe = Pipe()
        let ordinary = Data(repeating: 10, count: 8192)
        let tail = Data(repeating: 10, count: 8192 - signalOutput.utf8.count) + Data(signalOutput.utf8)
        messages.finalReadForTesting = { chunk in
            let data = chunk == 15 ? tail : chunk == 16 ? Data(" extra\n".utf8) : ordinary
            do { try pipe.fileHandleForWriting.write(contentsOf: data) }
            catch { XCTFail("Synthetic pipe write failed") }
        }
        messages.read([pipe])
        await messages.finishReading()
        try pipe.fileHandleForWriting.close()
        XCTAssertNil(messages.latest, "The exact-looking prefix at the drain cap has an unread suffix")
    }

    func testStartupAdvisoriesUseSafeRetryAndLeaveLiveAndSetupBehaviorAlone() throws {
        let fixed = EngineMessages.ControlPeerRejection.allCases.map { category in
            (fixedRejectionPrefix + category.rawValue + "\n" + timeoutOutput,
             "The capture engine timed out after rejecting a local connection (\(category.rawValue)). The cause and peer are unknown. Try starting capture again.")
        }
        let cases: [(String, String)] = [
            (signalOutput, "Mitten’s extension helper ended after a signal. Retry capture. If the problem persists, quit and reopen Mitten."),
            (exitOutput, "Mitten’s extension helper reported a startup failure. Retry capture. If the problem persists, quit and reopen Mitten."),
            (timeoutOutput, "The capture engine timed out waiting for the extension’s local connection. Try starting capture again."),
            (rejectionOutput + "\n" + timeoutOutput,
             "The capture engine timed out after rejecting a local connection. Try again with the complete signed app.")
        ] + fixed
        for (output, message) in cases {
            let capture = CaptureSession(savedRuleStore: nil)
            let session = capture.startForTesting(socket: try EventSocket())
            let current = try XCTUnwrap(capture.run)
            defer { capture.stop() }
            current.bytes.append(Data(("synthetic-secret=https://private.invalid/path pid=123\n" + output + "\n").utf8), stream: 1)
            let issue = capture.exitIssue(current, socketClosed: false)
            XCTAssertEqual(issue.message, message)
            XCTAssertEqual(issue.action, .retry)
            XCTAssertNil(issue.setupFailure)
            XCTAssertNil(CaptureSetupPanel.State.current(phase: .idle, startup: nil, failure: issue.setupFailure,
                                                        activation: nil, captureOff: false, showingFile: false))
            XCTAssertEqual(LiveCaptureGuide.Progress.current(phase: .idle, panel: nil, issue: issue.action,
                firstTraffic: false, paused: false, filtered: false, skippedHTTPS: false), .recovery)
            XCTAssertEqual(capture.exitIssue(current, socketClosed: false, startupFailure: .rulesUnavailable).action, .reinstall)
            capture.receiveForTesting([.init(sessionID: session, type: .ready)])
            XCTAssertEqual(capture.phase, .live)
            XCTAssertEqual(capture.exitIssue(current, socketClosed: false).message,
                           "The capture engine exited. Start again to reconnect.")
            XCTAssertEqual(capture.exitIssue(current, socketClosed: true).message,
                           "The engine’s event connection closed.")
        }
    }

    func testSyntheticProcessExitRetainsFinalAdvisoryWithoutNewline() async throws {
        try await syntheticProcessExitRetainsFinalAdvisory(output: signalOutput, expected: "ended after a signal")
    }

    func testSyntheticFastExitRetainsFixedCategoryAndRedactsRawOutput() async throws {
        try await syntheticProcessExitRetainsFinalAdvisory(
            output: "synthetic-secret=https://private.invalid/path pid=123\n" + fixedRejectionPrefix + "code missing\n" + timeoutOutput,
            expected: "The capture engine timed out after rejecting a local connection (code missing). The cause and peer are unknown. Try starting capture again.")
    }

    private func syntheticProcessExitRetainsFinalAdvisory(output: String, expected: String) async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let current = capture.beginRun()
        let child = Process()
        let pipes = [Pipe(), Pipe()]
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "printf '%s' \"$1\" >&2", "synthetic", output]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipes[0]
        child.standardError = pipes[1]
        current.bytes.read(pipes)
        current.child = child
        let exited = expectation(description: "synthetic diagnostic writer exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        defer { capture.stop(); if child.isRunning { child.terminate() } }
        await fulfillment(of: [exited], timeout: 3)
        await capture.childExited(current)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.run)
        XCTAssertEqual(capture.issue?.action, .retry)
        XCTAssertTrue(capture.issue?.message.contains(expected) == true)
        XCTAssertFalse(capture.issue?.message.contains("synthetic-secret") ?? true)
        XCTAssertFalse(capture.issue?.message.contains("private.invalid") ?? true)
        XCTAssertFalse(capture.issue?.message.contains("pid=123") ?? true)
    }

    private func socketEvidence(_ lines: (String) -> [String]) async throws -> EventSocket.StartupFailure? {
        let socket = try EventSocket()
        let session = UUID().uuidString
        defer { socket.stop() }
        socket.start(startupSession: session) { _, _ in }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(contentsOf: lines(session))
        // Sample unread input before the ordinary dispatch read callback needs to run.
        return await socket.startupFailureAfterExit()
    }

    func testAuthenticatedStartupFailureSurvivesPendingDeliveryAtExit() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        var acknowledge: (@Sendable () -> Void)?
        let admitted = expectation(description: "startup failure admitted behind the outstanding batch")
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledge = $0 }, observe: {
            if case .admitted(.event(let event), _, _) = $0, event.category == "rulesUnavailable" { admitted.fulfill() }
        }))
        let session = capture.startForTesting(socket: socket)
        let current = try XCTUnwrap(capture.run)
        let engine = try FakeEngine(path: socket.path)
        defer { acknowledge?(); capture.stop(); engine.close() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.diagnostic(session, "first"))
        socket.enqueueReadForTesting()
        socket.flushPreviewForTesting()
        await eventually { acknowledge != nil }

        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        await fulfillment(of: [admitted], timeout: 2)
        await capture.childExited(current)
        await eventually { capture.phase == .idle }
        XCTAssertEqual(capture.issue?.action, .reinstall)
        XCTAssertEqual(capture.issue?.message,
                       "Mitten Network Extension did not confirm the capture rules. Reinstall the complete signed app.")
    }

    func testOnlyExactSessionKnownPreReadyFailuresAreRetained() async throws {
        for failure in [EventSocket.StartupFailure.versionMismatch, .classifierUnavailable, .rulesUnavailable] {
            let retained = try await socketEvidence { [WireLine.diagnostic($0, failure.rawValue)] }
            XCTAssertEqual(retained, failure)
        }
        let foreign = try await socketEvidence { [WireLine.diagnostic("previous-session", "rulesUnavailable"),
                                                   WireLine.diagnostic($0, "secret-not-a-category")] }
        XCTAssertNil(foreign)
        let afterReady = try await socketEvidence { [WireLine.ready($0), WireLine.diagnostic($0, "rulesUnavailable")] }
        XCTAssertNil(afterReady)
        let beforeReady = try await socketEvidence { [WireLine.diagnostic($0, "rulesUnavailable"), WireLine.ready($0)] }
        XCTAssertEqual(beforeReady, .rulesUnavailable)
        let priority = try await socketEvidence { [WireLine.diagnostic($0, "rulesUnavailable"),
                                                    WireLine.diagnostic($0, "classifierUnavailable"),
                                                    WireLine.diagnostic($0, "versionMismatch")] }
        XCTAssertEqual(priority, .versionMismatch)
        let foreignReady = try await socketEvidence { [WireLine.ready("previous-session"),
                                                        WireLine.diagnostic($0, "classifierUnavailable")] }
        XCTAssertEqual(foreignReady, .classifierUnavailable)
    }

    func testExitNeverAuthenticatesAQueuedOrLatePeer() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let session = UUID().uuidString
        // The expected process has connected, but has never been authenticated by the listener.
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        socket.peerDidExit()
        socket.start(startupSession: session) { frames, _ in XCTAssertTrue(frames.isEmpty) }
        let retained = await socket.startupFailureAfterExit()
        XCTAssertNil(retained)
    }

    func testWrongPeerCannotSupplyExitEvidence() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let session = UUID().uuidString
        socket.start(peer: getpid() == 1 ? 2 : 1, startupSession: session) { frames, _ in XCTAssertTrue(frames.isEmpty) }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        XCTAssertFalse(socket.confirmPreviewConnection())
        let retained = await socket.startupFailureAfterExit()
        XCTAssertNil(retained)
    }

    func testEOFUsesRetainedFailureWhenDeliveryIsHeld() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        var acknowledge: (@Sendable () -> Void)?
        let ended = expectation(description: "reader reached EOF")
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledge = $0 }, observe: {
            if case .inputEnded(.eof) = $0 { ended.fulfill() }
        }))
        let session = capture.startForTesting(socket: socket)
        let current = try XCTUnwrap(capture.run)
        let engine = try FakeEngine(path: socket.path)
        defer { acknowledge?(); engine.close(); capture.stop() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.diagnostic(session, "first"))
        socket.enqueueReadForTesting()
        socket.flushPreviewForTesting()
        await eventually { acknowledge != nil }
        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        _ = shutdown(engine.fd, SHUT_WR)
        await fulfillment(of: [ended], timeout: 2)
        // Exercise the session's EOF resolver while the diagnostic batch remains held.
        capture.receive([], end: .eof, from: current)
        await eventually { capture.phase == .idle }
        XCTAssertEqual(capture.issue?.action, .reinstall)
    }

    func testStoppedRunCannotChangeReplacementDuringExitSettlement() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket)
        let previous = try XCTUnwrap(capture.run)
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close(); capture.stop() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        let exiting = Task { await capture.childExited(previous) }
        capture.stop()
        await eventually { capture.run == nil }
        let replacement = capture.startForTesting(socket: try EventSocket())
        capture.receiveForTesting([.init(sessionID: replacement, type: .ready)])
        await exiting.value
        XCTAssertEqual(capture.run?.id, replacement)
        XCTAssertEqual(capture.phase, .live)
        XCTAssertNil(capture.issue)
    }

    func testExitWithoutConnectionOrPipeEOFDoesNotWaitForWriters() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        _ = capture.startForTesting(socket: try EventSocket())
        let current = try XCTUnwrap(capture.run)
        let pipe = Pipe()
        current.bytes.read([pipe])
        defer { try? pipe.fileHandleForWriting.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("MITTEN_EXTENSION_POLICY_BLOCKED\nsecret-token=synthetic\n".utf8))
        let started = ContinuousClock.now
        await capture.childExited(current)
        await eventually { capture.phase == .idle }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertEqual(capture.issue?.action, .administrator)
        XCTAssertEqual(capture.issue?.message, "Your administrator blocks Mitten Network Extension.")
    }

    func testPipeCategoriesAndFragmentedLinesSurviveBoundedFinalDrain() async throws {
        let cases: [(String, EngineMessages.Kind)] = [
            ("MITTEN_EXTENSION_DAMAGED 8\n", .extensionDamaged(8)),
            ("MITTEN_EXTENSION_FAILED 11\n", .activationFailed(11)),
            ("MITTEN_PROXY_ERROR NEVPNErrorDomain 4\n", .proxyFailed),
            ("Mitten extension approval failed.\n", .approvalFailed),
            ("Guarded redirector activation requires a restart.\n", .restartRequired),
            ("macos system extension shut down\n", .extensionDisconnected)
        ]
        for (line, kind) in cases {
            let messages = EngineMessages()
            let pipes = [Pipe(), Pipe()]
            messages.read(pipes)
            // Stream fragments must stay separate; arbitrary/raw output is never an issue message.
            try pipes[0].fileHandleForWriting.write(contentsOf: Data("secret-token=synthetic\n".utf8))
            let bytes = Array(line.utf8)
            try pipes[1].fileHandleForWriting.write(contentsOf: Data(bytes.prefix(7)))
            try pipes[1].fileHandleForWriting.write(contentsOf: Data(bytes.dropFirst(7)))
            await messages.finishReading()
            XCTAssertEqual(messages.latest, kind)
            for pipe in pipes { try? pipe.fileHandleForWriting.close() }
        }
    }

    func testSyntheticProcessExitClassifiesStderrAndCleansUp() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let current = capture.beginRun()
        let child = Process()
        let pipes = [Pipe(), Pipe()]
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "printf 'MITTEN_EXTENSION_DAMAGED 8\\nsecret-token=synthetic\\n' >&2"]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipes[0]
        child.standardError = pipes[1]
        current.bytes.read(pipes)
        current.child = child
        let exited = expectation(description: "disposable child exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        await fulfillment(of: [exited], timeout: 3)
        await capture.childExited(current)
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.run)
        XCTAssertEqual(capture.issue?.setupFailure, .damaged)
        XCTAssertFalse(capture.issue?.message.contains("secret-token") ?? true)
    }

    func testFinalPipeDrainIsBoundedForAContinuingWriter() async throws {
        let messages = EngineMessages()
        let pipe = Pipe()
        messages.read([pipe])
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "while :; do printf 'synthetic-output-only\\n'; done"]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = FileHandle.nullDevice
        let exited = expectation(description: "writer stops when its pipe closes")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let started = ContinuousClock.now
        await messages.finishReading()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        await fulfillment(of: [exited], timeout: 3)
        XCTAssertFalse(child.isRunning)
        XCTAssertNil(messages.latest)
    }

    func testNativeLaunchFastExitKeepsSafeStderrAndRemovesRunResources() async throws {
        let directory = try PrivateFS.makeTempDirectory(prefix: "mitten-startup-test")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let executable = URL(fileURLWithPath: directory).appendingPathComponent("synthetic-engine")
        try Data("#!/bin/sh\nprintf 'MITTEN_EXTENSION_DAMAGED 8\\nsecret-token=synthetic\\n' >&2\n".utf8).write(to: executable)
        XCTAssertEqual(chmod(executable.path, 0o700), 0)
        for _ in 0..<10 {
            let capture = CaptureSession(savedRuleStore: nil)
            let current = capture.beginRun()
            current.policy = .empty()
            try capture.launch(current, executable: executable, directory: URL(fileURLWithPath: directory))
            let child = try XCTUnwrap(current.child)
            let socket = try XCTUnwrap(current.socket)
            let authorization = try XCTUnwrap(current.authorization)
            let bodies = current.bodies?.path
            let files = current.policyFiles
            defer { capture.stop(); if child.isRunning { child.terminate() } }
            await eventually("the fast native launch to settle") { capture.phase == .idle }
            XCTAssertFalse(child.isRunning)
            XCTAssertNil(capture.run)
            XCTAssertEqual(capture.issue?.setupFailure, .damaged)
            XCTAssertFalse(capture.issue?.message.contains("secret-token") ?? true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: authorization.path))
            for path in files { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
            if let bodies { await eventually { !FileManager.default.fileExists(atPath: bodies) } }
        }
    }

    func testAuthenticatedConnectionCannotAddDiagnosticsAfterExitSnapshot() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let session = UUID().uuidString
        socket.start(startupSession: session) { _, _ in }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        XCTAssertTrue(socket.confirmPreviewConnection())
        // Foundation's exit callback runs before the main actor's later diagnostic resolution.
        socket.peerDidExit()
        await socket.waitUntilClosed()
        engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        let later = await socket.startupFailureAfterExit()
        XCTAssertNil(later)
    }

    func testExitDrainReadsOnlyTheSampledBytePrefix() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let session = UUID().uuidString
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        let diagnostic = Data((WireLine.diagnostic(session, "rulesUnavailable") + "\n").utf8)
        socket.observePreview(.init(beforeExitInputSample: {
            XCTAssertEqual(engine.sendAvailable(Data(diagnostic.prefix(1))), 1)
        }, didSampleExitInput: { count in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(engine.sendAvailable(Data(diagnostic.dropFirst(1))), diagnostic.count - 1)
        }, observe: { _ in }))
        socket.start(startupSession: session) { _, _ in }
        XCTAssertTrue(socket.confirmPreviewConnection())
        socket.peerDidExit()
        let retained = await socket.startupFailureAfterExit()
        XCTAssertNil(retained, "Bytes appended beyond the sampled prefix cannot complete a diagnostic")
    }

    func testIdentityFailureSynchronouslyRejectsQueuedReadiness() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let previousPresentation = capture.store.presentationID
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket)
        let current = try XCTUnwrap(capture.run)
        capture.engineIdentityUnavailable(current)
        // A main-queue delivery can win the race against the asynchronous exit resolver.
        capture.receiveForTesting([.init(sessionID: session, type: .ready),
                                   .init(sessionID: session, type: .request, flowID: "rejected", started: 1)])
        XCTAssertEqual(capture.phase, .starting)
        XCTAssertEqual(capture.store.presentationID, previousPresentation)
        XCTAssertNil(capture.currentPolicy)
        XCTAssertTrue(capture.store.order.isEmpty)
        await eventually { capture.phase == .idle }
        XCTAssertEqual(capture.store.presentationID, previousPresentation)
        XCTAssertTrue(capture.store.order.isEmpty)
    }

    func testExitPreservesUnreadLiveSuffixAcrossSuspendedInputFence() async throws {
        for native in [false, true] {
            let socket = try EventSocket()
            defer { socket.stop() }
            let session = UUID().uuidString
            let engine = try FakeEngine(path: socket.path)
            defer { engine.close() }
            let prefix = Data((WireLine.diagnostic(session, "prefix") + "\n").utf8)
            let suffix = Data((WireLine.diagnostic(session, "suffix") + "\n").utf8)
            var acknowledge: (@Sendable () -> Void)?
            var order: [String] = []
            socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: {
                if acknowledge == nil { acknowledge = $0 } else { $0() }
            }, beforeInputFenceSample: {
                XCTAssertEqual(engine.sendAvailable(prefix), prefix.count)
            }, didSampleInputFence: { count in
                XCTAssertEqual(count, prefix.count)
                XCTAssertEqual(engine.sendAvailable(suffix), suffix.count)
            }, observe: { _ in }))
            socket.start(startupSession: native ? session : nil) { frames, _ in
                for case .event(let event) in frames { order.append(event.category ?? event.type.rawValue) }
            }
            XCTAssertTrue(socket.confirmPreviewConnection())
            engine.send(WireLine.ready(session))
            socket.enqueueReadForTesting()
            socket.flushPreviewForTesting()
            await eventually { acknowledge != nil }
            socket.fenceInput(id: UUID(), until: .now + .seconds(5)) { delivered in
                XCTAssertTrue(delivered)
                order.append("fence")
            }
            await eventually { socket.isInputFenceSuspendedForTesting }
            socket.peerDidExit()
            let failure = await socket.startupFailureAfterExit()
            XCTAssertNil(failure)
            XCTAssertTrue(socket.isInputFenceSuspendedForTesting)
            try XCTUnwrap(acknowledge)()
            await eventually { order.last == "fence" && !socket.hasPendingDeliveryForTesting }
            socket.enqueueReadForTesting()
            socket.flushPreviewForTesting()
            await eventually { order.last == "suffix" }
            XCTAssertEqual(order, ["ready", "prefix", "fence", "suffix"])
        }
    }

    func testIdentityFailureStopsLivingChildBeforeSettlement() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let session = capture.startForTesting(socket: try EventSocket())
        let current = try XCTUnwrap(capture.run)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak capture, weak current] _ in
            Task { @MainActor in
                guard let current else { return }
                await capture?.childExited(current)
            }
        }
        current.child = child
        try child.run()
        defer { capture.stop(); if child.isRunning { child.terminate() } }
        capture.engineIdentityUnavailable(current)
        capture.receiveForTesting([.init(sessionID: session, type: .ready)])
        XCTAssertEqual(capture.phase, .starting)
        await eventually("failed live child to terminate before settlement", timeout: .seconds(4)) { capture.phase == .idle }
        XCTAssertFalse(child.isRunning)
        XCTAssertNil(capture.run)
        XCTAssertNotNil(capture.issue)
        XCTAssertTrue(capture.store.order.isEmpty)
    }

    func testIdentityFailureKeepsStderrUntilLivingChildActuallyExits() async throws {
        try await identityFailureWithLivingChild(authenticatedFailure: false)
    }

    func testIdentityFailureRetainsAuthenticatedPriorityThroughLivingChildExit() async throws {
        try await identityFailureWithLivingChild(authenticatedFailure: true)
    }

    private func identityFailureWithLivingChild(authenticatedFailure: Bool) async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        socket.observePreview(.init(automaticFlush: false, observe: { _ in }))
        let session = capture.startForTesting(socket: socket)
        let current = try XCTUnwrap(capture.run)
        let child = Process()
        let input = Pipe(), ready = Pipe(), diagnostic = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", "-c", """
import os, signal
def stop(signum, frame):
    os.write(2, b'MITTEN_EXTENSION_DAMAGED 8\\n')
    os._exit(0)
signal.signal(signal.SIGTERM, stop)
os.write(1, b'R')
os.read(0, 1)
"""]
        child.environment = ["PATH": "/usr/bin:/bin"]
        child.standardInput = input
        child.standardOutput = ready
        child.standardError = diagnostic
        current.child = child
        current.bytes.read([diagnostic])
        let prematureDrain = DispatchSemaphore(value: 0)
        current.bytes.finalReadForTesting = { chunk in
            if chunk == 0 && child.isRunning { prematureDrain.signal() }
        }
        let installed = expectation(description: "synthetic child installed its termination handler")
        ready.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            handle.readabilityHandler = nil
            if bytes == Data("R".utf8) { installed.fulfill() }
        }
        child.terminationHandler = { [weak capture, weak current] _ in
            socket.peerDidExit()
            Task { @MainActor in
                guard let current else { return }
                await capture?.childExited(current)
            }
        }
        try child.run()
        defer {
            ready.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            capture.stop()
            if child.isRunning { child.terminate() }
        }
        await fulfillment(of: [installed], timeout: 3)
        let engine = authenticatedFailure ? try FakeEngine(path: socket.path) : nil
        defer { engine?.close() }
        if let engine {
            XCTAssertTrue(socket.confirmPreviewConnection())
            engine.send(WireLine.diagnostic(session, "rulesUnavailable"))
        }
        capture.engineIdentityUnavailable(current)
        capture.receiveForTesting([.init(sessionID: session, type: .ready)])
        XCTAssertEqual(capture.phase, .starting)
        await eventually("identity-failed child exit to retain its final diagnostic", timeout: .seconds(4)) {
            capture.phase == .idle
        }
        XCTAssertEqual(prematureDrain.wait(timeout: .now()), .timedOut)
        XCTAssertFalse(child.isRunning)
        XCTAssertNil(capture.run)
        XCTAssertEqual(current.bytes.latest, .extensionDamaged(8))
        if authenticatedFailure {
            XCTAssertEqual(capture.issue?.action, .reinstall)
            XCTAssertEqual(capture.issue?.message,
                           "Mitten Network Extension did not confirm the capture rules. Reinstall the complete signed app.")
        } else {
            XCTAssertEqual(capture.issue?.setupFailure, .damaged)
        }
        XCTAssertTrue(capture.store.order.isEmpty)
    }
}
