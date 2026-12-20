import Darwin
import Foundation
import SystemExtensions
import XCTest
@testable import Mitten

/// Waits out the engine's real policy, heartbeat and recovery timers, several seconds per test. A class apart
/// from CaptureEverythingTests so parallel testing can run these beside the rest.
@MainActor
final class CaptureEngineTimeoutTests: LiveCaptureTestCase {
    func testSavedRulesRefusalPreservesActiveSnapshotAndLostAnswerRecoversBeforeRepublishing() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: temporaryRuleStore())
        defer { capture.stop(); _ = socket }
        let first = parcelRule()
        try await capture.saveRule(first)
        let incoming = await engine.command()
        engine.answer(try XCTUnwrap(incoming), session: id)
        await eventually(timeout: .seconds(2)) { capture.activeRules.first?.id == first.id }

        var edited = first
        edited.action = .mock(reply: .init(status: 504, headers: [], body: ""))
        try await capture.saveRule(edited)
        let editCommand = await engine.command()
        engine.answer(try XCTUnwrap(editCommand), session: id, error: "invalidRules")
        await eventually(timeout: .seconds(2)) { if case .refused = capture.ruleStatus { return true }; return false }
        guard case .mock(let previous)? = capture.activeRules.first?.action else { return XCTFail("Expected the original mock") }
        XCTAssertEqual(previous.status, 503)

        let replacementSocket = try EventSocket()
        var replacementID: String?
        capture.makePolicyRecoveryEngine = { replacementID = $0; return (replacementSocket, nil) }
        try await capture.saveRule(edited)
        let missingAnswer = await engine.command()
        XCTAssertEqual(missingAnswer?["type"] as? String, "setRules")
        await eventually("the replacement run", timeout: .seconds(8)) { replacementID != nil }
        XCTAssertEqual(capture.ruleStatus, .unconfirmed)
        XCTAssertNil(capture.rulePublicationRevision)
        let newID = try XCTUnwrap(replacementID)
        let replacement = try FakeEngine(path: replacementSocket.path, receiveTimeout: 12)
        let pause = Task { await capture.setPaused(true) }
        await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.paused == true }
        replacement.send(WireLine.ready(newID))
        let incomingPause = await replacement.command()
        let command = try XCTUnwrap(incomingPause)
        XCTAssertEqual(command["type"] as? String, "setPolicy")
        XCTAssertEqual(command["paused"] as? Bool, true)
        replacement.answer(command, session: newID)
        let outcome = await pause.value
        XCTAssertEqual(outcome, .installed(revision: 2))
        let incomingRules = await replacement.command()
        let rules = try XCTUnwrap(incomingRules)
        XCTAssertEqual(rules["type"] as? String, "setRules")
        XCTAssertEqual(rules["policyRevision"] as? Int, 2)
        XCTAssertTrue(capture.activeRules.isEmpty)
        replacement.answer(rules, session: newID)
        await eventually(timeout: .seconds(2)) { capture.ruleStatus == .confirmed }
        guard case .mock(let active)? = capture.activeRules.first?.action else { return XCTFail("Expected the republished mock") }
        XCTAssertEqual(active.status, 504)
    }

    func testThePolicyTimerRestartsCaptureWhileHeartbeatIsHealthy() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(heartbeat: true)
        defer { capture.stop(); _ = socket }
        let recoverySocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, nil) }
        let answerPings = Task {
            var answered = 0
            while let command = await engine.command() {
                if command["type"] as? String == "ping" {
                    engine.answer(command, session: id)
                    answered += 1
                }
            }
            return answered
        }
        let started = ContinuousClock.now
        let sending = Task { await capture.setPaused(true) }
        await eventually("the recovery run", timeout: .seconds(12)) { recoveryID != nil }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, EngineControl.policyTimeout)
        XCTAssertNil(capture.currentPolicy)
        let newID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
        replacement.send(WireLine.ready(newID))
        let outcome = await sending.value
        XCTAssertEqual(outcome, .installed(revision: 1))
        XCTAssertEqual(capture.currentPolicy?.paused, true)
        let answered = await answerPings.value
        XCTAssertGreaterThan(answered, 0)
    }

    /// A busy engine is not pinged as well: its frames show the event loop runs. Pings resume once it goes quiet.
    func testEngineFramesStandInForPingsUntilTheEngineGoesQuiet() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(heartbeat: true)
        defer { capture.stop(); _ = socket }
        var pings = 0
        let answering = Task {
            while let command = await engine.command() {
                guard command["type"] as? String == "ping" else { continue }
                pings += 1
                engine.answer(command, session: id)
            }
        }
        defer { answering.cancel() }
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(6) {
            engine.send(WireLine.diagnostic(id, "busy"))
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(pings, 1, "only the first ping goes out while frames keep arriving")
        await eventually("a ping once the engine is quiet", timeout: .seconds(4)) { pings > 1 }
        XCTAssertEqual(capture.phase, .live)
        XCTAssertNil(capture.issue)
    }

    func testThreeMissedHeartbeatsStopCapture() async throws {
        let (capture, engine, _, socket) = try await liveAllApps(heartbeat: true)
        defer { capture.stop(); _ = socket; _ = engine }
        // The engine reads pings but never answers, like a stalled event loop.
        var pings = 0
        let started = ContinuousClock.now
        while capture.phase == .live, ContinuousClock.now - started < .seconds(9) {
            if let command = await engine.command(), command["type"] as? String == "ping" { pings += 1 }
        }
        XCTAssertGreaterThanOrEqual(pings, CaptureSession.heartbeatMisses)
        await eventually("the heartbeat issue", timeout: .seconds(1)) { capture.issue != nil }
        XCTAssertEqual(capture.issue?.message, "Mitten’s capture engine stopped responding. Every app now connects directly.")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(9))
    }
}
