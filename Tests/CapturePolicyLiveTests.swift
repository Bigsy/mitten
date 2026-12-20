import Darwin
import Foundation
import SystemExtensions
import XCTest
@testable import Mitten

@MainActor
final class CapturePolicyLiveTests: LiveCaptureTestCase {
    func testTrustObservedWhileApprovingAppRestoresPreviouslySavedService() async throws {
        let defaults = scratchDefaults()
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        let service = DevelopmentServiceGrant(domain: "origin.mitten.test", endpoint: "192.0.2.1:8443",
                                              leafSHA256: String(repeating: "a", count: 64))
        saved.services = [service]
        try saved.save(to: defaults)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: temporaryRuleStore())
        let socket = try EventSocket()
        let id = capture.startForTesting(.allApps(policy: CapturePolicyDocument(revision: 1, development: true)), socket: socket, bodies: nil)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
        engine.send(WireLine.ready(id))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        await capture.confirmDevelopmentTrustForTesting(false)
        XCTAssertFalse(capture.developmentCATrusted)
        XCTAssertNil(capture.currentPolicy?.httpsServices)

        let trust = Task { await capture.confirmDevelopmentTrustForTesting(true) }
        let incomingRestoration = await engine.command()
        let restoration = try XCTUnwrap(incomingRestoration)
        XCTAssertEqual((restoration["httpsServices"] as? [[String: Any]])?.first?["domain"] as? String, service.domain)
        let approval = Task { await capture.applyPolicy(.grantDevelopmentApp(Self.parcel)) }
        await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.httpsApps == [Self.parcel.app] }
        engine.answer(restoration, session: id)
        let incomingApproval = await engine.command()
        let app = try XCTUnwrap(incomingApproval)
        XCTAssertEqual((app["httpsServices"] as? [[String: Any]])?.first?["domain"] as? String, service.domain)
        engine.answer(app, session: id)
        await trust.value
        let outcome = await approval.value
        XCTAssertEqual(outcome, .installed(revision: 3))
        XCTAssertEqual(capture.currentPolicy?.httpsServices, [service])
        XCTAssertEqual(capture.currentPolicy?.httpsApps, [Self.parcel.app])
    }

    func testFirstAllAppsReadyKeepsRequestsComposedWhileCaptureWasOffOrStarting() async throws {
        let capture = CaptureSession()
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/"
        try capture.store.sendRequest(draft)
        let beforeStart = try XCTUnwrap(capture.store.selectedID)

        let socket = try EventSocket()
        let engineSocketID = capture.startForTesting(socket: socket, bodies: nil)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
        try capture.store.sendRequest(draft)
        let composed = try XCTUnwrap(capture.store.selectedID)
        XCTAssertTrue(try XCTUnwrap(capture.store.flows[composed]).isLocallySent)

        engine.send(WireLine.ready(engineSocketID))
        await eventually("capture to go live", timeout: .seconds(2)) { capture.phase == .live }
        XCTAssertEqual(capture.store.presentationID, engineSocketID)
        XCTAssertTrue(capture.store.flows[beforeStart]?.isLocallySent == true)
        XCTAssertEqual(capture.store.selectedID, composed)
        await eventually("the composed request to end", timeout: .seconds(2)) { capture.store.flows[composed]?.ended != nil }
    }

    func testReadyOnlyAcceptsAFileOpenFromThePresentationItReplaced() async throws {
        let capture = CaptureSession()
        let socket = try EventSocket()
        let id = capture.startForTesting(socket: socket, bodies: nil)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
        let stale = capture.fileOpenContext
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/"
        try capture.store.sendRequest(draft)
        let valid = capture.fileOpenContext
        XCTAssertFalse(capture.acceptsFileOpen(stale))
        XCTAssertTrue(capture.acceptsFileOpen(valid))

        engine.send(WireLine.ready(id))
        await eventually("capture to go live", timeout: .seconds(2)) { capture.phase == .live }
        XCTAssertEqual(capture.store.presentationID, id)
        XCTAssertFalse(capture.acceptsFileOpen(stale))
        XCTAssertTrue(capture.acceptsFileOpen(valid))
    }

    func testSetupRetryKeepsRequestsFromTheEarlierAttempt() async throws {
        let capture = CaptureSession()
        PreviewFixture.seed(capture.store)
        try capture.store.restore(capture.store.snapshot(), name: "Previous.mitten")
        let firstSocket = try EventSocket()
        let firstID = capture.startForTesting(socket: firstSocket, bodies: nil)
        let firstEngine = try FakeEngine(path: firstSocket.path, receiveTimeout: 12)
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/"
        try capture.store.sendRequest(draft)
        let composed = try XCTUnwrap(capture.store.selectedID)
        firstEngine.send(WireLine.diagnostic(firstID, "rulesUnavailable"))
        await eventually("capture to stop", timeout: .seconds(2)) { capture.phase == .idle }
        XCTAssertNotNil(capture.issue)

        let retrySocket = try EventSocket()
        let id = capture.startForTesting(socket: retrySocket, bodies: nil)
        defer { capture.stop() }
        let engine = try FakeEngine(path: retrySocket.path, receiveTimeout: 12)
        engine.send(WireLine.ready(id))
        await eventually("capture to go live", timeout: .seconds(2)) { capture.phase == .live }
        XCTAssertNil(capture.store.openedFileName)
        XCTAssertEqual(capture.store.order, [composed])
        XCTAssertEqual(capture.store.selectedID, composed)
    }

    func testPolicyWritersComposeAcrossAnAcknowledgement() async throws {
        for pauseFirst in [true, false] {
            let grant = PolicyGrant(app: "path:/fixture", executable: "/fixture", binding: "unsigned")
            let seed = CapturePolicyDocument(revision: 1, apps: [grant], httpsApps: [grant.app], httpsDomains: ["api.example.com"])
            let (capture, engine, id, socket) = try await liveAllApps(policy: seed)
            defer { capture.stop(); _ = socket }

            let first = Task { await self.observationChange(capture, pause: pauseFirst) }
            let received = await engine.command()
            let firstCommand = try XCTUnwrap(received)
            let second = Task { await self.observationChange(capture, pause: !pauseFirst) }
            await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.system == true && capture.desiredPolicy?.paused == true }
            XCTAssertEqual(capture.currentPolicy, seed)
            XCTAssertTrue(capture.pausePending)
            XCTAssertTrue(capture.systemVisibilityPending)
            XCTAssertEqual(firstCommand["revision"] as? Int, 2)
            XCTAssertEqual(firstCommand["paused"] as? Bool, pauseFirst)
            XCTAssertEqual(firstCommand["system"] as? Bool, !pauseFirst)
            XCTAssertEqual(Set(firstCommand.keys), ["v", "id", "type", "revision", "apps", "httpsApps", "httpsDomains", "system", "paused"])

            engine.answer(firstCommand, session: id)
            let following = await engine.command()
            let secondCommand = try XCTUnwrap(following)
            let firstResult = await first.value
            XCTAssertEqual(firstResult, .installed(revision: 2))
            XCTAssertEqual(capture.currentPolicy?.revision, 2)
            XCTAssertEqual(capture.currentPolicy?.paused, pauseFirst)
            XCTAssertEqual(capture.currentPolicy?.system, !pauseFirst)
            XCTAssertEqual(capture.pausePending, !pauseFirst)
            XCTAssertEqual(capture.systemVisibilityPending, pauseFirst)

            XCTAssertEqual(secondCommand["revision"] as? Int, 3)
            XCTAssertEqual(secondCommand["paused"] as? Bool, true)
            XCTAssertEqual(secondCommand["system"] as? Bool, true)
            XCTAssertEqual(secondCommand["httpsApps"] as? [String], [grant.app])
            XCTAssertEqual(secondCommand["httpsDomains"] as? [String], seed.httpsDomains)
            engine.answer(secondCommand, session: id)
            let secondResult = await second.value
            XCTAssertEqual(secondResult, .installed(revision: 3))
            XCTAssertEqual(capture.currentPolicy, capture.desiredPolicy)
            XCTAssertFalse(capture.pausePending)
            XCTAssertFalse(capture.systemVisibilityPending)
        }
    }

    private func observationChange(_ capture: CaptureSession, pause: Bool) async -> CaptureSession.PolicyOutcome {
        if pause { return await capture.setPaused(true) }
        return await capture.setShowSystemProcesses(true)
    }

    func testFullControlQueueLeavesObservationUnchanged() async throws {
        let (capture, engine, _, socket) = try await liveAllApps()
        defer { capture.stop(); _ = engine }
        // Fill the actual socket's command buffer while the engine is still sending events.
        for size in [64 * 1024, 4096, 256, 16, 1] {
            let fill = Data(repeating: 10, count: size)
            for _ in 0..<1024 {
                let failure = await withCheckedContinuation { result in socket.write(fill) { result.resume(returning: $0) } }
                if failure == .full { break }
                XCTAssertNil(failure)
            }
        }
        let outcome = await capture.setPaused(true)
        XCTAssertEqual(outcome, .unavailable("Mitten could not send the capture change. Try again."))
        XCTAssertEqual(capture.currentPolicy, .empty())
        XCTAssertEqual(capture.desiredPolicy, .empty())
        XCTAssertEqual(capture.phase, .live)
        XCTAssertFalse(capture.recoveringPolicy)
    }

    func testRefusalRebasesAQueuedChangeAndUnsentPolicyKeepsItsRevision() async throws {
        let (capture, engine, id, socket) = try await liveAllApps()
        defer { capture.stop(); _ = socket }

        let refusing = Task { await capture.setPaused(true) }
        let first = await engine.command()
        let firstCommand = try XCTUnwrap(first)
        let waiting = Task { await capture.setShowSystemProcesses(true) }
        await eventually(timeout: .seconds(2)) { capture.systemVisibilityPending }
        engine.answer(firstCommand, session: id, error: "busy")
        let following = await engine.command()
        let secondCommand = try XCTUnwrap(following)
        let refused = await refusing.value
        XCTAssertEqual(refused, .refused("busy"))
        XCTAssertEqual(capture.currentPolicy, .empty())
        XCTAssertEqual(secondCommand["revision"] as? Int, 2)
        XCTAssertEqual(secondCommand["paused"] as? Bool, false)

        engine.answer(secondCommand, session: id)
        let installed = await waiting.value
        XCTAssertEqual(installed, .installed(revision: 2))
        let oversized = (0..<64).map { index in
            PolicyGrant(app: "bundle:example.app\(index)", roots: ["/" + String(repeating: "a", count: 8192)],
                        binding: "unsigned")
        }
        let unsent = await capture.applyPolicy(.acceptance(CapturePolicyDocument(revision: 1, apps: oversized)))
        XCTAssertEqual(unsent, .refused("The policy exceeds the command limit."))
        XCTAssertEqual(capture.currentPolicy?.system, true)
        XCTAssertEqual(capture.currentPolicy?.revision, 2)
        XCTAssertEqual(capture.currentPolicy, capture.desiredPolicy)
        XCTAssertNotNil(capture.policyError)

        let pause = Task { await capture.setPaused(true) }
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        XCTAssertEqual(command["id"] as? String, "4")
        XCTAssertEqual(command["revision"] as? Int, 3)
        engine.answer(command, session: id)
        let result = await pause.value
        XCTAssertEqual(result, .installed(revision: 3))
        XCTAssertNil(capture.policyError)
    }

    func testAnUncertainOutcomeRecoversTheLatestIntentAndWaitsForReady() async throws {
        let (capture, engine, id, socket) = try await liveAllApps()
        defer { capture.stop(); _ = socket }
        let recoverySocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, nil) }
        engine.send(#"{"v":1,"type":"tunnel","sessionID":"\#(id)","flowID":"retained","state":"open","protocol":"tls","key":"example.test","port":443,"started":1}"#)
        await eventually(timeout: .seconds(2)) { capture.store.flows["retained"] != nil }
        capture.store.selectedID = "retained"

        let pause = Task { await capture.setPaused(true) }
        let received = await engine.command()
        let originalCommand = try XCTUnwrap(received)
        let showSystem = Task { await capture.setShowSystemProcesses(true) }
        await eventually(timeout: .seconds(2)) { capture.systemVisibilityPending }
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually(timeout: .seconds(2)) { recoveryID != nil }
        let newID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
        XCTAssertTrue(capture.recoveringPolicy)
        XCTAssertNil(capture.currentPolicy)
        XCTAssertEqual(capture.desiredPolicy?.system, true)
        XCTAssertEqual(capture.desiredPolicy?.paused, true)
        XCTAssertEqual(capture.phase, .starting)

        let resume = Task { await capture.setPaused(false) }
        await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.paused == false }
        // A late answer with the old run's command ID cannot confirm the replacement run.
        replacement.answer(originalCommand, session: id)
        replacement.send(WireLine.ready(newID))
        let receivedResume = await replacement.command()
        let resumeCommand = try XCTUnwrap(receivedResume)
        let pauseResult = await pause.value
        let systemResult = await showSystem.value
        XCTAssertEqual(pauseResult, .installed(revision: 1))
        XCTAssertEqual(systemResult, .installed(revision: 1))
        XCTAssertEqual(capture.currentPolicy, CapturePolicyDocument(revision: 1, system: true, paused: true))
        XCTAssertEqual(capture.store.selected?.id, "retained")
        XCTAssertTrue(capture.pausePending)
        XCTAssertTrue(capture.recoveringPolicy)
        XCTAssertNil(capture.rulePublicationRevision)
        XCTAssertEqual(resumeCommand["paused"] as? Bool, false)
        XCTAssertEqual(resumeCommand["system"] as? Bool, true)

        let hideSystem = Task { await capture.setShowSystemProcesses(false) }
        await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.system == false }
        replacement.answer(resumeCommand, session: newID)
        let resumeResult = await resume.value
        XCTAssertEqual(resumeResult, .installed(revision: 2))
        let receivedHide = await replacement.command()
        let hideCommand = try XCTUnwrap(receivedHide)
        XCTAssertEqual(hideCommand["type"] as? String, "setPolicy")
        XCTAssertEqual(hideCommand["system"] as? Bool, false)
        XCTAssertNil(capture.rulePublicationRevision)
        replacement.answer(hideCommand, session: newID, error: "busy")
        let hideResult = await hideSystem.value
        XCTAssertEqual(hideResult, .refused("busy"))
        XCTAssertFalse(capture.recoveringPolicy)
        XCTAssertEqual(capture.currentPolicy, capture.desiredPolicy)
        XCTAssertEqual(capture.rulePublicationRevision, 2)
    }

    func testPolicyRecoveryKeepsCompleteBodiesInBothRunsThroughReplayAndEviction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldSpool = try BodySpool(root: directory, id: UUID().uuidString)
        let newSpool = try BodySpool(root: directory, id: UUID().uuidString)
        let store = FlowStore(rowLimit: 2)
        let (capture, engine, id, socket) = try await liveAllApps(store: store, bodies: oldSpool)
        defer { capture.closeWindow(); _ = socket }
        let oldFlow = try exchange("old", engine: engine, session: id, spool: oldSpool)
        await eventually(timeout: .seconds(2)) { store.flows[oldFlow]?.response.stored != nil }
        store.selectedID = oldFlow

        let recoverySocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, newSpool) }
        let pause = Task { await capture.setPaused(true) }
        _ = await engine.command()
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually(timeout: .seconds(2)) { recoveryID != nil }
        let newID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
        replacement.send(WireLine.ready(newID, #","spool":2"#))
        let outcome = await pause.value
        XCTAssertEqual(outcome, .installed(revision: 1))
        XCTAssertEqual(store.selectedID, oldFlow)

        let newFlow = try exchange("new", engine: replacement, session: newID, spool: newSpool)
        await eventually(timeout: .seconds(2)) { store.flows[newFlow]?.response.stored != nil }
        for (id, text, expectedSpool) in [(oldFlow, "old", oldSpool), (newFlow, "new", newSpool)] {
            store.selectedID = id
            let flow = try XCTUnwrap(store.flows[id])
            let actualSpool = try XCTUnwrap(store.bodySpool(for: flow))
            XCTAssertTrue(actualSpool === expectedSpool)
            for side: StoredRecord.Side in [.request, .response] {
                let bytes = Data("\(text) \(side.rawValue)".utf8)
                XCTAssertEqual(try actualSpool.open("\(id).\(side.rawValue)").read(0..<bytes.count), bytes)
            }
            let draft = try await store.editRequest(id)
            XCTAssertEqual(draft.body, "\(text) request")
        }
        XCTAssertEqual(store.visibleRows.map(\.size), ["23 B", "23 B"])
        XCTAssertGreaterThan(store.storedBytes, 0)

        store.selectedID = newFlow
        replacement.send(#"{"v":1,"type":"tunnel","sessionID":"\#(newID)","flowID":"evict","state":"open","protocol":"tls","key":"example.test","port":443,"started":3}"#)
        await eventually(timeout: .seconds(2)) { store.flows[oldFlow] == nil && !FileManager.default.fileExists(atPath: oldSpool.path) }
        XCTAssertEqual(store.selectedID, newFlow)
        XCTAssertGreaterThan(store.storedBytes, 0)
        capture.closeWindow()
        await eventually(timeout: .seconds(2)) { capture.phase == .idle && !FileManager.default.fileExists(atPath: newSpool.path) }
        XCTAssertEqual(store.storedBytes, 0)
        XCTAssertEqual(store.reservedReplayBytes, 0)
    }

    func testRecoveryKeepsBodyAvailabilityForPreviewOnlyAndReleasedRows() async throws {
        for hadSpool in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-availability-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let spool = try BodySpool(root: directory, id: UUID().uuidString)
            let store = FlowStore(storedLimit: 1)
            let (capture, engine, id, socket) = try await liveAllApps(store: store, bodies: hadSpool ? spool : nil)
            defer { capture.closeWindow(); _ = socket }
            engine.send(#"{"v":1,"type":"request","sessionID":"\#(id)","flowID":"preview-only","method":"GET","url":"http://example.test","started":1,"request":{"body":{"kind":"empty"}}}"#)
            engine.send(#"{"v":1,"type":"response","sessionID":"\#(id)","flowID":"preview-only","status":200,"ended":2,"response":{"body":{"kind":"binary","byteCount":50}}}"#)
            let releasedID = hadSpool ? try exchange("released", engine: engine, session: id, spool: spool) : nil
            await eventually(timeout: .seconds(2)) {
                store.flows["preview-only"]?.status == 200 &&
                    (releasedID == nil || releasedID.flatMap { store.flows[$0]?.response.stored?.released } == true)
            }
            let previous = try XCTUnwrap(store.flows["preview-only"])
            let expected: CompleteBodies = hadSpool ? .kept : .unavailable
            XCTAssertEqual(store.completeBodies(for: previous), expected)

            let recoverySocket = try EventSocket()
            var recoveryID: String?
            capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, hadSpool ? nil : spool) }
            let pause = Task { await capture.setPaused(true) }
            _ = await engine.command()
            Darwin.shutdown(engine.fd, SHUT_RDWR)
            await eventually(timeout: .seconds(2)) { recoveryID != nil }
            let newID = try XCTUnwrap(recoveryID)
            let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
            replacement.send(WireLine.ready(newID, #","spool":2"#))
            let outcome = await pause.value
            XCTAssertEqual(outcome, .installed(revision: 1))

            XCTAssertNotEqual(store.completeBodies, expected)
            let old = try XCTUnwrap(store.flows[previous.id])
            XCTAssertEqual(store.completeBodies(for: old), expected)
            XCTAssertNil(store.bodySpool(for: old))
            if let releasedID {
                let released = try XCTUnwrap(store.flows[releasedID])
                XCTAssertEqual(store.completeBodies(for: released), .kept)
                XCTAssertEqual(released.response.stored?.released, true)
                XCTAssertNil(store.bodySpool(for: released))
                store.selectedID = releasedID
                do {
                    _ = try await store.editRequest(releasedID)
                    XCTFail("Reopened a released request body")
                } catch let error as ReplayProblem {
                    XCTAssertEqual(error.message, "The complete request body was released.")
                }
            }
        }
    }

    private func exchange(_ text: String, engine: FakeEngine, session: String, spool: BodySpool) throws -> String {
        let id = UUID().uuidString.lowercased()
        let headers = [Header("Content-Type", "text/plain; charset=utf-8")]
        let snapshot = MessageSnapshot(headers: headers, body: .init(kind: .unavailable, mime: "text/plain"))
        let request = FlowEvent(sessionID: session, type: .request, flowID: id, method: "POST",
                                url: "https://example.test/\(text)", started: 1, request: snapshot)
        let response = FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200, response: snapshot)
        let records = try [StoredRecord.Side.request, .response].map { side in
            let bytes = Data("\(text) \(side.rawValue)".utf8)
            return try spool.keep(bytes, id, side: side)
        }
        let stored = FlowEvent(sessionID: session, type: .stored, bodies: records)
        for event in [request, response, stored] {
            engine.send(String(decoding: try JSONEncoder().encode(event), as: UTF8.self))
        }
        return id
    }

    // MARK: Policy, recovery and tunnel edge cases

    func testAStartingPolicyMustCarryItsBindings() throws {
        let directory = try makeTemporaryDirectory()
        let seed = directory.appending(path: "seed.json")
        let defaults = scratchDefaults()
        defaults.set(seed.path, forKey: CaptureSession.acceptancePolicyKey)
        // Without a saved binding, every Start would read the team of whatever code is on disk now.
        try Data(#"{"apps":[{"app":"path:/usr/bin/curl"}],"httpsApps":["path:/usr/bin/curl"]}"#.utf8).write(to: seed)
        XCTAssertThrowsError(try CaptureSession.initialPolicy(defaults: defaults))
        try Data(#"{"apps":[{"app":"bundle:com.apple.calculator","roots":["/System/Applications/Calculator.app"]}]}"#.utf8).write(to: seed)
        XCTAssertThrowsError(try CaptureSession.initialPolicy(defaults: defaults))
        try Data(#"{"apps":[{"app":"path:/usr/bin/curl","binding":"unsigned"}],"httpsApps":["path:/usr/bin/curl"]}"#.utf8).write(to: seed)
        XCTAssertEqual(try CaptureSession.initialPolicy(defaults: defaults).apps.first?.binding, "unsigned")
        // The interactive load resolves it once, from the code on disk, as enabling it will.
        let fixture = directory.appending(path: "fixture")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: fixture)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", fixture.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        try Data(#"{"apps":[{"app":"path:\#(fixture.path)"}]}"#.utf8).write(to: seed)
        XCTAssertEqual(try AcceptancePolicy.read(seed, revision: 2).apps.first?.binding, "unsigned")
    }

    func testAnExecutableAliasBecomesItsCanonicalPath() throws {
        let directory = try makeTemporaryDirectory()
        let alias = directory.appending(path: "curl-alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "/usr/bin/curl")
        let file = directory.appending(path: "policy.json")
        try Data(#"{"apps":[{"app":"path:\#(alias.path)","binding":"unsigned"}],"httpsApps":["path:\#(alias.path)"]}"#.utf8).write(to: file)
        let policy = try AcceptancePolicy.read(file, revision: 2)
        XCTAssertEqual(policy.apps.first?.app, "path:/usr/bin/curl")
        XCTAssertEqual(policy.apps.first?.executable, "/usr/bin/curl")
        XCTAssertEqual(policy.httpsApps, ["path:/usr/bin/curl"])
    }

    func testStopWithAnOutstandingPolicyNeverRestartsCapture() async throws {
        for close in [false, true] {
            let (capture, engine, id, socket) = try await liveAllApps()
            let starts = capture.allAppsStarts.count
            let sending = Task { await capture.setPaused(true) }
            let received = await engine.command()
            let command = try XCTUnwrap(received)
            let queued = Task { await capture.setShowSystemProcesses(true) }
            await eventually(timeout: .seconds(2)) { capture.systemVisibilityPending }
            if close { capture.closeWindow() } else { capture.stop() }
            engine.answer(command, session: id)
            let outcome = await sending.value
            let queuedOutcome = await queued.value
            XCTAssertEqual(outcome, .stopped)
            XCTAssertEqual(queuedOutcome, .stopped)
            await eventually(timeout: .seconds(2)) { capture.phase == .idle }
            XCTAssertEqual(capture.allAppsStarts.count, starts, close ? "Close Window" : "Stop")
            XCTAssertNil(capture.currentPolicy)
            XCTAssertNil(capture.desiredPolicy)
            _ = socket
        }
    }

    func testStopDuringRecoveryFencesLateReadyAndAReplacementRun() async throws {
        let (capture, engine, _, socket) = try await liveAllApps()
        defer { capture.stop(); _ = socket }
        let recoverySocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, nil) }
        let sending = Task { await capture.setPaused(true) }
        _ = await engine.command()
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually(timeout: .seconds(2)) { recoveryID != nil }
        let oldID = try XCTUnwrap(recoveryID)
        let abandoned = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
        capture.stop()
        abandoned.send(WireLine.ready(oldID))
        let result = await sending.value
        XCTAssertEqual(result, .stopped)
        await eventually(timeout: .seconds(2)) { capture.phase == .idle }

        let newSocket = try EventSocket()
        let newID = capture.startForTesting(socket: newSocket, bodies: nil)
        let newEngine = try FakeEngine(path: newSocket.path, receiveTimeout: 12)
        newEngine.send(WireLine.ready(newID))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        XCTAssertEqual(capture.currentPolicy, .empty())
        XCTAssertEqual(capture.desiredPolicy, .empty())
        XCTAssertFalse(capture.recoveringPolicy)
    }

    func testStopWhileTheRecoveredRunIsInstallingPolicyKeepsPublicationClosed() async throws {
        let (capture, engine, _, socket) = try await liveAllApps()
        defer { capture.stop(); _ = socket }
        let recoverySocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, nil) }
        let pause = Task { await capture.setPaused(true) }
        _ = await engine.command()
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually(timeout: .seconds(2)) { recoveryID != nil }
        let newID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
        let showSystem = Task { await capture.setShowSystemProcesses(true) }
        await eventually(timeout: .seconds(2)) { capture.desiredPolicy?.system == true }
        replacement.send(WireLine.ready(newID))
        let received = await replacement.command()
        let command = try XCTUnwrap(received)
        let installed = await pause.value
        XCTAssertEqual(installed, .installed(revision: 1))
        XCTAssertNil(capture.rulePublicationRevision)

        capture.stop()
        replacement.answer(command, session: newID)
        let stopped = await showSystem.value
        XCTAssertEqual(stopped, .stopped)
        await eventually(timeout: .seconds(2)) { capture.phase == .idle }
        XCTAssertNil(capture.rulePublicationRevision)
        XCTAssertNil(capture.currentPolicy)
        XCTAssertEqual(capture.allAppsStarts.count, 1)
    }

    func testAProviderTimeoutAnswerSaysCaptureStopped() async throws {
        let (capture, engine, id, socket) = try await liveAllApps()
        defer { capture.stop(); _ = socket }
        let sending = Task { await capture.setShowSystemProcesses(true) }
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        engine.answer(command, session: id, error: "providerTimeout")
        let outcome = await sending.value
        XCTAssertEqual(outcome, .providerTimeout)
        XCTAssertNil(capture.currentPolicy)
        XCTAssertNotEqual(capture.phase, .live)
        XCTAssertNotNil(capture.issue)
        XCTAssertTrue(capture.allAppsStarts.isEmpty)
    }

    func testScopedPolicyRecoveryRequiresAProviderThatAcknowledgesTheScope() async throws {
        for capable in [true, false] {
            let capture = CaptureSession()
            let socket = try EventSocket()
            let id = capture.startForTesting(.allApps(policy: Self.developmentPolicy()), socket: socket, bodies: nil)
            let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
            engine.send(WireLine.ready(id, #","scopedLocalhost":true"#))
            await eventually(timeout: .seconds(2)) { capture.phase == .live }
            defer { capture.stop(); _ = socket }
            let recoverySocket = try EventSocket()
            var recoveryID: String?
            capture.makePolicyRecoveryEngine = { recoveryID = $0; return (recoverySocket, nil) }
            let grant = Task { await capture.applyPolicy(.grantLocalhost(Self.parcel, 31005)) }
            let command = await engine.command()
            XCTAssertEqual((command?["localhostPorts"] as? [String: Int])?[Self.parcel.app], 31005)
            XCTAssertNil(capture.currentPolicy?.localhostPorts)
            Darwin.shutdown(engine.fd, SHUT_RDWR)
            await eventually(timeout: .seconds(2)) { recoveryID != nil }
            XCTAssertEqual(capture.allAppsStarts.last??.localhostPorts?[Self.parcel.app], 31005)
            let newID = try XCTUnwrap(recoveryID)
            let replacement = try FakeEngine(path: recoverySocket.path, receiveTimeout: 12)
            replacement.send(WireLine.ready(newID, #","scopedLocalhost":\#(capable)"#))
            let result = await grant.value
            XCTAssertEqual(result, capable ? .installed(revision: 1) : .superseded)
            XCTAssertEqual(capture.currentPolicy?.localhostPorts?[Self.parcel.app], capable ? 31005 : nil)
            XCTAssertEqual(capture.currentPolicy?.httpsApps, [Self.parcel.app])
            XCTAssertEqual(capture.supportsScopedLocalhost, capable)
        }
    }

    func testTheLiveGraceCoversTheQuiesceAcknowledgementAndTheCloseGrace() {
        // Engine/mitten_events.py: PROVIDER_LIMIT 2 s, then CLOSE_GRACE 1.5 s.
        XCTAssertGreaterThan(EngineShutdown.liveGrace, .milliseconds(3500))
    }

    func testPolicyFilesGoWithTheRun() async throws {
        let capture = CaptureSession()
        let socket = try EventSocket()
        let directory = URL(fileURLWithPath: socket.rulesPath).deletingLastPathComponent()
        _ = capture.startForTesting(.allApps(writePolicyFiles: true), socket: socket, bodies: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "routing.json").path))
        capture.stop()
        await eventually("the policy directory's removal", timeout: .seconds(1)) { !FileManager.default.fileExists(atPath: directory.path) }

        // A failure between the two writes leaves neither.
        let scratch = try makeTemporaryDirectory()
        try Data().write(to: scratch.appending(path: "routing.json"))
        XCTAssertThrowsError(try CaptureSession.writePolicyFiles(.empty(), in: scratch))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appending(path: "policy.json").path))
    }
}
