import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLICaptureControlTests: XCTestCase {
    private let host = "api.parcel.test"

    private func session() -> CaptureSession {
        let name = "com.hedworth.Mitten.CLIControlTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        return CaptureSession(defaults: defaults, savedRuleStore: nil)
    }

    private func grant(_ capture: CaptureSession, lifetime: Duration = .seconds(300)) throws -> CLIInspector {
        try CLIInspector.startControl(capture: capture, host: "API.PARCEL.TEST.", allowsError: true, lifetime: lifetime)
        return try XCTUnwrap(capture.cliAccess)
    }

    private func command(_ action: String) -> CLIRequest {
        CLIRequest(action: action, operationID: UUID().uuidString)
    }

    private func result(_ request: CLIRequest, in access: CLIInspector) -> CLIReply {
        access.reply(.init(action: "captureResult", operationID: request.operationID))
    }

    private func request(_ session: String, _ id: String, host: String? = nil) -> FlowEvent {
        .init(sessionID: session, type: .request, flowID: id, method: "GET",
              url: "https://\(host ?? self.host)/orders", started: 1)
    }

    private func retainedRows(in capture: CaptureSession) {
        capture.store.begin("old")
        capture.store.apply([.event(request("old", "old-row"))], from: "old")
        capture.store.end()
    }

    private func fakeEngine(in capture: CaptureSession) throws -> EventSocket {
        let socket = try EventSocket()
        capture.prepareCLIEngineForTesting = { _ in (socket, .empty()) }
        return socket
    }

    private func attach(to capture: CaptureSession, socket: EventSocket) async throws -> (FakeEngine, String) {
        await eventually("engine attachment") { capture.run?.socket === socket }
        let run = try XCTUnwrap(capture.run)
        XCTAssertTrue(run.startedByCLI)
        return (try FakeEngine(path: socket.path), run.id)
    }

    private func policyCommand(from engine: FakeEngine, paused: Bool) async throws -> [String: Any] {
        let wireCommand = await engine.command()
        let command = try XCTUnwrap(wireCommand)
        XCTAssertEqual(command["type"] as? String, "setPolicy")
        XCTAssertEqual(command["paused"] as? Bool, paused)
        return command
    }

    func testCompanionListenerRevokesAndBlocksAllAppsSharing() async throws {
        let capture = session()
        let socket = try EventSocket()
        let id = capture.startForTesting(socket: socket)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        engine.send(WireLine.ready(id))
        await eventually { capture.phase == .live }
        try CLIInspector.start(capture: capture, host: host, allowsError: false)
        for enabled in [true, false] {
            let change = Task { await capture.setProxyListener(enabled: enabled) }
            let received = await engine.command()
            let command = try XCTUnwrap(received)
            XCTAssertNil(capture.cliAccess)
            XCTAssertThrowsError(try CLIInspector.start(capture: capture, host: host, allowsError: false))
            engine.answer(command, session: id)
            let success = await change.value
            XCTAssertTrue(success)
            XCTAssertEqual(capture.canShareWithCLI, !enabled)
        }
        try CLIInspector.start(capture: capture, host: host, allowsError: false)
    }

    func testListenerControlIsBoundToApprovedPortAndOwnedRun() async throws {
        let capture = session()
        defer { capture.stop() }
        capture.extensionActivation = .restartRequired
        XCTAssertThrowsError(try grant(capture))
        let context = try XCTUnwrap(capture.cliControlContext)
        for invalid in [0, 1023, 65536] {
            XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
                context: context, replaceStoppedCapture: false, listenerPort: invalid))
            XCTAssertNil(capture.cliAccess)
        }
        let socket = try fakeEngine(in: capture)
        try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
            context: context, replaceStoppedCapture: false, listenerPort: 19234)
        let access = try XCTUnwrap(capture.cliAccess)
        XCTAssertEqual(access.reply(.init(action: "status")).scope?.mode, "proxyListener")
        capture.startProxyListener(port: 19234, requirePassword: false, cliOwner: access)
        XCTAssertNil(capture.run)
        let start = command("captureStart")
        XCTAssertEqual(access.reply(start).operation?.state, "pending")
        let (engine, id) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        XCTAssertEqual(capture.mode, .proxyListener)
        XCTAssertTrue(capture.allAppsStarts.isEmpty)
        capture.receiveForTesting([FlowEvent(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 9191)])
        XCTAssertEqual(result(start, in: access).operation?.state, "pending")
        capture.receiveForTesting([FlowEvent(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 19234)])
        guard case .password = capture.listener?.access else { return XCTFail("CLI listener must require credentials") }
        XCTAssertEqual(result(start, in: access).operation?.state, "succeeded")
        XCTAssertEqual(access.reply(.init(action: "status")).scope?.mode, "proxyListener")
        capture.receiveForTesting([request(id, "visible"), request(id, "hidden", host: "other.test")])
        XCTAssertEqual(access.reply(.init(action: "list")).rows.count, 1)
        let stop = command("captureStop")
        XCTAssertNil(access.reply(stop).error)
        await eventually("listener stopped") { capture.run == nil }
        XCTAssertEqual(result(stop, in: access).operation?.state, "succeeded")
        XCTAssertEqual(result(stop, in: access).scope?.mode, "proxyListener")
        XCTAssertNil(capture.listenerPort)
        XCTAssertEqual(access.reply(command("captureStart")).error, "captureUnavailable")
    }

    func testListenerResumeRetainsAppliedHTTPButStopCancelsAnUndeliveredBatch() async throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try fakeEngine(in: capture)
        try CLIInspector.startControl(capture: capture, host: "127.0.0.1", allowsError: false,
            context: XCTUnwrap(capture.cliControlContext), replaceStoppedCapture: false, listenerPort: 19234)
        let access = try XCTUnwrap(capture.cliAccess)
        let start = command("captureStart")
        XCTAssertEqual(access.reply(start).operation?.state, "pending")
        let (engine, id) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        engine.send(WireLine.ready(id, #","mode":"proxyListener","listenerPort":19234"#))
        await eventually { self.result(start, in: access).operation?.state == "succeeded" }

        for (action, paused) in [("capturePause", true), ("captureResume", false)] {
            let change = command(action)
            XCTAssertEqual(access.reply(change).operation?.state, "pending")
            let wire = try await policyCommand(from: engine, paused: paused)
            engine.answer(wire, session: id)
            await eventually { self.result(change, in: access).operation?.state == "succeeded" }
            XCTAssertEqual(result(change, in: access).scope?.state, paused ? "paused" : "live")
        }

        // Reproduce the two possible orderings without depending on a wall-clock delay.
        func sendOrder(_ flow: String) {
            engine.send(
                WireLine.event("request", id, #","flowID":"\#(flow)","method":"POST","url":"http://127.0.0.1:18080/v1/orders","started":1"#),
                WireLine.event("response", id, #","flowID":"\#(flow)","status":201,"ended":2"#))
        }
        sendOrder("applied")
        await eventually { capture.store.flows["applied"]?.status == 201 && !socket.hasPendingDeliveryForTesting }
        let rows = access.reply(.init(action: "list"))
        XCTAssertNil(rows.error)
        XCTAssertTrue(rows.rows.isEmpty)
        let queued = expectation(description: "second response reached the reader before Stop")
        socket.observePreview(.init(automaticFlush: false, observe: {
            if case .admitted(.event(let event), _, _) = $0, event.type == .response, event.flowID == "queued" {
                queued.fulfill()
            }
        }))
        sendOrder("queued")
        await fulfillment(of: [queued], timeout: 2)
        let stop = command("captureStop")
        XCTAssertNil(access.reply(stop).error)
        await eventually { capture.run == nil }
        socket.flushPreviewForTesting()
        XCTAssertEqual(result(stop, in: access).operation?.state, "succeeded")
        XCTAssertEqual(capture.store.flows["applied"]?.status, 201)
        XCTAssertNil(capture.store.flows["queued"])
    }

    func testOneRunUsesConfirmedReadinessAndPolicyAndSettlesBeforeStop() async throws {
        let capture = session()
        defer { capture.stop() }
        retainedRows(in: capture)
        let context = try XCTUnwrap(capture.cliControlContext)
        XCTAssertTrue(context.requiresReplacement)
        XCTAssertThrowsError(try grant(capture))
        try CLIInspector.startControl(capture: capture, host: "API.PARCEL.TEST.", allowsError: true,
                                      context: context, replaceStoppedCapture: true)
        let access = try XCTUnwrap(capture.cliAccess)
        let socket = try fakeEngine(in: capture)
        let status = CLIRequest(action: "status")
        let permission = access.reply(status)
        XCTAssertTrue(access.controlsCapture)
        XCTAssertEqual(permission.scope?.state, "ready")
        XCTAssertEqual(permission.scope?.captureControl, true)
        XCTAssertEqual(permission.scope?.host, host)
        XCTAssertEqual(permission.scope?.mode, "allApps")
        XCTAssertEqual(permission.scope?.field, "error")
        XCTAssertNil(permission.scope?.runOrigin)
        XCTAssertNil(permission.operation)
        XCTAssertEqual(capture.store.presentationID, "old")
        XCTAssertEqual(access.reply(.init(action: "list")).error, "denied")

        let start = command("captureStart")
        let pending = access.reply(start)
        XCTAssertEqual(pending.scope?.state, "starting")
        XCTAssertEqual(pending.operation?.id, start.operationID)
        XCTAssertEqual(pending.operation?.action, start.action)
        XCTAssertEqual(pending.operation?.state, "pending")
        XCTAssertEqual(access.reply(start).operation, pending.operation)
        XCTAssertEqual(access.reply(command("captureStart")).error, "captureBusy")
        XCTAssertEqual(access.reply(command("capturePause")).error, "captureBusy")
        let (engine, id) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        XCTAssertEqual(result(start, in: access).operation?.state, "pending")
        XCTAssertEqual(capture.store.presentationID, "old")
        engine.send(WireLine.ready(id))
        await eventually("confirmed start") { self.result(start, in: access).operation?.state == "succeeded" }
        XCTAssertEqual(result(start, in: access).scope?.state, "live")
        XCTAssertEqual(result(start, in: access).scope?.session, permission.scope?.session)
        XCTAssertTrue(capture.captureOff)
        XCTAssertTrue(capture.defaults.bool(forKey: CaptureSession.captureOffKey))
        XCTAssertFalse(capture.defaults.bool(forKey: CaptureSession.firstUseDecisionKey))
        XCTAssertNil(capture.store.flows["old-row"])
        XCTAssertTrue(access.reply(.init(action: "list")).rows.isEmpty)
        capture.receiveForTesting([request(id, "scoped"), request(id, "hidden", host: "other.test")])
        XCTAssertEqual(access.reply(.init(action: "list")).rows.count, 1)
        let offeredAlias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        let offered = access.reply(.init(action: "offer", ids: [offeredAlias], operationID: UUID().uuidString))
        XCTAssertEqual(offered.offer?.state, "offered")
        let offeredTarget = try XCTUnwrap(access.offers.pending)
        XCTAssertEqual(access.offeredFlow(offeredTarget)?.id, "scoped")

        let pause = command("capturePause")
        XCTAssertEqual(access.reply(pause).operation?.state, "pending")
        let pauseWire = try await policyCommand(from: engine, paused: true)
        XCTAssertEqual(result(pause, in: access).scope?.state, "live")
        XCTAssertNil(access.reply(status).operation)
        XCTAssertEqual(access.reply(command("captureResume")).error, "captureBusy")
        XCTAssertEqual(result(start, in: access).error, "staleOperation")
        XCTAssertEqual(access.reply(start).error, "staleOperation")
        engine.answer(pauseWire, session: id)
        await eventually("confirmed pause") { self.result(pause, in: access).operation?.state == "succeeded" }
        XCTAssertEqual(result(pause, in: access).scope?.state, "paused")
        capture.receiveForTesting([.init(sessionID: id, type: .response, flowID: "scoped", ended: 2, status: 200)])
        XCTAssertEqual(access.reply(.init(action: "list")).rows.first?.status, 200)

        let resume = command("captureResume")
        XCTAssertEqual(access.reply(resume).operation?.state, "pending")
        let resumeWire = try await policyCommand(from: engine, paused: false)
        XCTAssertEqual(result(resume, in: access).scope?.state, "paused")
        engine.answer(resumeWire, session: id)
        await eventually("confirmed resume") { self.result(resume, in: access).operation?.state == "succeeded" }
        XCTAssertEqual(result(resume, in: access).scope?.state, "live")

        let current = try XCTUnwrap(capture.run)
        var rule = SavedRule(app: "bundle:com.example.Parcel", match: .exact(method: "GET", url: "https://api.parcel.test/orders"),
                             action: .mock(reply: .init(status: 503, headers: [], body: "")))
        rule.enabled = true
        capture.savedRules = [rule]
        // Hold the process-exit side independently from the fake engine socket.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        current.child = child
        let stop = command("captureStop")
        XCTAssertEqual(access.reply(stop).operation?.state, "pending")
        XCTAssertEqual(access.reply(status).scope?.state, "stopping")
        XCTAssertNil(access.offers.pending)
        XCTAssertNil(access.offeredFlow(offeredTarget))
        XCTAssertEqual(access.reply(.init(action: "offer", ids: [offeredAlias], operationID: UUID().uuidString)).error, "denied")
        XCTAssertEqual(access.reply(.init(action: "list")).error, "denied")
        _ = await engine.endOfFile()
        XCTAssertEqual(result(stop, in: access).operation?.state, "pending")
        child.terminate()
        await eventually("test process exit") { !child.isRunning }
        await capture.childExited(current)
        await eventually("settled stop") { self.result(stop, in: access).operation?.state == "succeeded" }
        XCTAssertEqual(result(stop, in: access).scope?.state, "stopped")
        XCTAssertEqual(capture.savedRules.first?.enabled, true)
        XCTAssertEqual(access.reply(command("captureStart")).error, "captureUnavailable")
        XCTAssertTrue(capture.cliAccess === access)
        capture.store.reset()
        XCTAssertNil(capture.cliAccess)
    }

    func testStopSupersedesStartOrPendingPause() async throws {
        for ready in [false, true] {
            let capture = session()
            defer { capture.stop() }
            let socket = try fakeEngine(in: capture)
            let access = try grant(capture)
            let start = command("captureStart")
            XCTAssertEqual(access.reply(start).operation?.state, "pending")
            let (engine, id) = try await attach(to: capture, socket: socket)
            defer { engine.close() }
            var superseded = start
            if ready {
                engine.send(WireLine.ready(id))
                await eventually("live capture") { capture.phase == .live }
                superseded = command("capturePause")
                XCTAssertEqual(access.reply(superseded).operation?.state, "pending")
                _ = try await policyCommand(from: engine, paused: true)
            }
            let stop = command("captureStop")
            XCTAssertEqual(access.reply(stop).operation?.state, "pending")
            XCTAssertEqual(result(superseded, in: access).error, "staleOperation")
            await eventually("settled stop") { self.result(stop, in: access).operation?.state == "succeeded" }
            XCTAssertEqual(result(stop, in: access).scope?.state, "stopped")
        }
    }

    func testExpiryAndRevocationFenceSetupAndPausedRun() async throws {
        for expire in [false, true] {
            for ready in [false, true] {
                let capture = session()
                defer { capture.stop() }
                let socket = try fakeEngine(in: capture)
                var releasePreparation: CheckedContinuation<Void, Never>?
                if !ready {
                    capture.prepareCLIEngineForTesting = { _ in
                        await withCheckedContinuation { releasePreparation = $0 }
                        return (socket, .empty())
                    }
                }
                let access = try grant(capture, lifetime: expire ? .seconds(1) : .seconds(30))
                XCTAssertEqual(access.reply(command("captureStart")).operation?.state, "pending")
                var engine: FakeEngine?
                defer { engine?.close() }
                if ready {
                    let (peer, id) = try await attach(to: capture, socket: socket)
                    engine = peer
                    peer.send(WireLine.ready(id))
                    await eventually("live capture") { capture.phase == .live }
                    let pause = command("capturePause")
                    XCTAssertEqual(access.reply(pause).operation?.state, "pending")
                    peer.answer(try await policyCommand(from: peer, paused: true), session: id)
                    await eventually("paused capture") { capture.currentPolicy?.paused == true }
                } else {
                    await eventually("preparation underway") { releasePreparation != nil }
                }
                if !expire { access.revoke() }
                await eventually("grant removed") { capture.cliAccess == nil }
                XCTAssertFalse(FileManager.default.fileExists(atPath: access.grantPath))
                if !ready {
                    XCTAssertEqual(capture.phase, .stopping)
                    releasePreparation?.resume()
                    releasePreparation = nil
                }
                await eventually("run settled") { capture.run == nil }
                XCTAssertEqual(access.reply(command("captureStart")).error, "staleSession")
            }
        }
    }

    func testUnexpectedPolicyDisconnectCannotRestartUnderTheGrant() async throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try fakeEngine(in: capture)
        let access = try grant(capture)
        let start = command("captureStart")
        XCTAssertEqual(access.reply(start).operation?.state, "pending")
        let (engine, id) = try await attach(to: capture, socket: socket)
        engine.send(WireLine.ready(id))
        await eventually("live capture") { capture.phase == .live }
        let pause = command("capturePause")
        XCTAssertEqual(access.reply(pause).operation?.state, "pending")
        _ = try await policyCommand(from: engine, paused: true)
        defer { engine.close() }
        // Drop the control channel's pending acknowledgement before ending the socket.
        // This goes through the uncertain-outcome recovery path that normally restarts capture.
        capture.run?.control?.close()
        await eventually("run settled") { capture.run == nil }
        XCTAssertEqual(result(pause, in: access).operation?.state, "failed")
        XCTAssertEqual(result(pause, in: access).scope?.state, "failed")
        XCTAssertEqual(capture.allAppsStarts.count, 1)
        XCTAssertFalse(capture.recoveringPolicy)
    }

    func testUnauthorizedAndMalformedCommandsAndUncompletedSetup() async throws {
        let capture = session()
        defer { capture.stop() }
        XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: "https://api.parcel.test", allowsError: false))
        XCTAssertThrowsError(try grant(capture, lifetime: .zero))
        XCTAssertThrowsError(try grant(capture, lifetime: .seconds(301)))
        try capture.openParcelSample(rememberFirstUse: false)
        XCTAssertFalse(capture.canOfferCLICapture)
        try CLIInspector.start(capture: capture, host: host, allowsError: false)
        let readOnly = try XCTUnwrap(capture.cliAccess)
        XCTAssertNil(readOnly.reply(.init(action: "status")).scope?.captureControl)
        for action in ["captureStart", "capturePause", "captureResume", "captureStop", "captureResult"] {
            XCTAssertEqual(readOnly.reply(command(action)).error, "denied")
        }
        XCTAssertThrowsError(try grant(capture))
        capture.closeWindow()
        let access = try grant(capture)
        XCTAssertThrowsError(try grant(capture))
        let id = UUID().uuidString
        for request in [CLIRequest(action: "captureStart"), .init(action: "captureStart", operationID: "broken"),
                        .init(action: "captureStart", ids: [id], operationID: id),
                        .init(action: "captureStart", status: "4xx", operationID: id),
                        .init(action: "captureStart", limit: 21, operationID: id),
                        .init(action: "captureStart", cursor: 2, operationID: id),
                        .init(action: "captureStart", field: "error", operationID: id),
                        .init(action: "captureStart", runID: id, operationID: id),
                        .init(action: "captureStart", timeoutSeconds: 1, operationID: id),
                        .init(action: "status", operationID: id)] {
            XCTAssertEqual(access.reply(request).error, "invalidRequest")
        }
        XCTAssertEqual(access.reply(command("captureResult")).error, "staleOperation")
        XCTAssertNil(capture.run)
        capture.prepareCLIEngineForTesting = { _ in nil }
        let start = command("captureStart")
        XCTAssertEqual(access.reply(start).operation?.state, "pending")
        await eventually("failed setup settled") { capture.run == nil }
        XCTAssertEqual(result(start, in: access).operation?.state, "failed")
        XCTAssertEqual(access.reply(command("captureStart")).error, "captureUnavailable")
    }

    func testStoppedContentEditsAndFileOpeningInvalidateTheApproval() async throws {
        let capture = session()
        defer { capture.stop() }
        retainedRows(in: capture)
        let context = try XCTUnwrap(capture.cliControlContext)
        XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
            context: context, replaceStoppedCapture: false))
        try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
                                      context: context, replaceStoppedCapture: true)
        let access = try XCTUnwrap(capture.cliAccess)
        let socket = try fakeEngine(in: capture)
        XCTAssertEqual(access.reply(command("captureStart")).operation?.state, "pending")
        let (engine, id) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        capture.store.selectedID = "old-row"
        let target = try XCTUnwrap(capture.store.noteTarget(for: "old-row"))
        XCTAssertTrue(capture.store.beginNoteEditing(target))
        capture.receiveForTesting([.init(sessionID: id, type: .ready)])
        await eventually("opening an editor revoked the grant") { capture.run == nil }
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(capture.store.presentationID, "old")
        XCTAssertNil(capture.store.flows["old-row"]?.note)
        XCTAssertFalse(capture.canOfferCLICapture)
        try capture.store.applyNote("keep this", to: target)
        capture.store.endNoteEditing(target)
        XCTAssertEqual(capture.store.flows["old-row"]?.note, "keep this")
        XCTAssertFalse(capture.canOfferCLICapture)
        try capture.store.applyNote("", to: target)
        XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
            context: context, replaceStoppedCapture: true))

        let newContext = try XCTUnwrap(capture.cliControlContext)
        try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
                                      context: newContext, replaceStoppedCapture: true)
        let missing = URL(fileURLWithPath: "/tmp/\(UUID()).mitten")
        do {
            try await capture.openCapture(from: missing)
            XCTFail("Opening a missing file unexpectedly succeeded")
        } catch {}
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(capture.store.presentationID, "old")

        let localContext = try XCTUnwrap(capture.cliControlContext)
        try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
                                      context: localContext, replaceStoppedCapture: true)
        _ = capture.store.upsert(request("old", "new-local"), id: "new-local",
                                 initial: TrafficFlow(id: "new-local", isLocallySent: true))
        XCTAssertNil(capture.cliAccess)
        XCTAssertFalse(capture.canOfferCLICapture)
        XCTAssertNotNil(capture.store.flows["new-local"])
    }

    func testUserRunAndWindowReplacementAreNeverOwnedByOldGrant() async throws {
        let capture = session()
        defer { capture.stop() }
        let readyGrant = try grant(capture)
        let manualSocket = try EventSocket()
        let manual = capture.startForTesting(socket: manualSocket)
        XCTAssertNil(capture.cliAccess)
        readyGrant.revoke()
        XCTAssertEqual(capture.run?.id, manual)
        XCTAssertFalse(capture.run?.startedByCLI ?? true)
        capture.stop()
        await eventually("manual run settled") { capture.run == nil }
        let context = try XCTUnwrap(capture.cliControlContext)
        let access = try grant(capture)
        let socket = try fakeEngine(in: capture)
        XCTAssertEqual(access.reply(command("captureStart")).operation?.state, "pending")
        let (engine, _) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        capture.closeWindow()
        await eventually("window close stopped owned run") { capture.run == nil }
        XCTAssertNil(capture.cliAccess)
        XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: host, allowsError: false,
            context: context, replaceStoppedCapture: true))
        let nextSocket = try EventSocket()
        let next = capture.startForTesting(socket: nextSocket)
        access.revoke()
        XCTAssertEqual(capture.run?.id, next)
    }

    func testAnUnexpectedPresentationChangeRevokesAnOwnedRun() async throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try fakeEngine(in: capture)
        let access = try grant(capture)
        XCTAssertEqual(access.reply(command("captureStart")).operation?.state, "pending")
        let (engine, id) = try await attach(to: capture, socket: socket)
        defer { engine.close() }
        engine.send(WireLine.ready(id))
        await eventually("live capture") { capture.phase == .live }
        capture.store.begin("replacement")
        await eventually("owned run halted") { capture.run == nil }
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(capture.store.presentationID, "replacement")
        XCTAssertEqual(access.reply(.init(action: "list")).error, "staleSession")
    }
}
