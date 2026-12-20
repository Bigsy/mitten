import CryptoKit
import Darwin
import Foundation
import SystemExtensions
import XCTest
@testable import Mitten

@MainActor
final class SavedRulePublicationTests: LiveCaptureTestCase {
    func testAnyAppMockPublishesWithoutAnAppGrantAndReopensDisabled() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(policy: .init(revision: 1, development: true),
                                                                  ruleStore: storage)
        defer { capture.stop(); _ = socket }
        var flow = TrafficFlow(id: "parcel")
        flow.method = "GET"
        flow.url = "http://parcel.test/orders"
        flow.status = 204
        flow.response.headers = []
        flow.response.body = .init(kind: .empty)
        flow.anyAppRuleSession = "previous-capture"
        do {
            _ = try await capture.prepareMock(flow: flow, app: nil, appTitle: "Any App")
            XCTFail("An earlier capture must not seed a live mock.")
        } catch let error as ReplayProblem {
            XCTAssertEqual(error.message, "Select a request from the current capture.")
        }

        flow.anyAppRuleSession = id
        var draft = try await capture.prepareMock(flow: flow, app: nil, appTitle: "Any App")
        XCTAssertTrue(try draft.savedRule().isAnyApp)
        draft.status = "503"
        try await capture.saveMock(draft)

        let published = await engine.command()
        let command = try XCTUnwrap(published)
        XCTAssertEqual(command["type"] as? String, "setRules")
        XCTAssertEqual(command["policyRevision"] as? Int, 1)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["scope"] as? String, "anyApp")
        XCTAssertNil(rules.first?["app"])
        XCTAssertNil(rules.first?["route"])
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [draft.id] }
        let saved = try XCTUnwrap(storage.rules(in: storage.bodies.load()).first)
        XCTAssertTrue(saved.isAnyApp)
        XCTAssertFalse(saved.enabled)
        XCTAssertNil(saved.app)
    }

    func testMockFromCaptureAppendsAndEditingKeepsTheSavedRule() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        // The fake engine startup does not set up a publication directory for encrypted mock bodies.
        let run = try XCTUnwrap(capture.run)
        let publicationRoot = try makeTemporaryDirectory(mode: 0o700).appending(path: "MockBodies")
        run.mockBodies = try MockBodyRun(id: id, key: SymmetricKey(size: .bits256), rootURL: publicationRoot)

        func confirmRules(_ expected: [UUID]) async throws {
            let published = await engine.command()
            engine.answer(try XCTUnwrap(published, "Expected a rule publication (\(capture.ruleStatus))"), session: id)
            await eventually(timeout: .seconds(2)) {
                capture.ruleStatus == .confirmed && capture.activeRules.map(\.id) == expected
            }
        }

        let url = "https://api.parcel.test/orders?escape=%2F"
        let pattern = SavedRule.Match.pattern(host: "*.parcel.test", path: "/*")
        let priorAction = SavedRule.Action.mock(reply: .init(status: 504, headers: [], body: "", delayMs: 1500))
        let disabledPattern = SavedRule(anyAppMatch: pattern, action: priorAction)
        var exact = SavedRule(anyAppMatch: .exact(method: "POST", url: url), action: priorAction)
        exact.enabled = true
        try await capture.saveRule(disabledPattern)
        try await capture.saveRule(exact)
        try await confirmRules([exact.id])
        XCTAssertEqual(capture.savedRules.count, 2)

        var flow = TrafficFlow(id: "parcel-order", method: "POST", url: url, status: 422)
        flow.anyAppRuleSession = id
        flow.response = .init(headers: [Header("Content-Type", "text/plain")],
                              body: .init(kind: .text, text: "captured reply", replayUTF8: true))
        let sameTarget = try await capture.prepareMock(flow: flow, app: nil, appTitle: "Any App")
        XCTAssertTrue(sameTarget.rule.isAnyApp)
        XCTAssertTrue(sameTarget.rule.match.matchesExactly(method: "POST", url: url))
        XCTAssertTrue(sameTarget.enabled)
        XCTAssertEqual(sameTarget.status, "422")
        XCTAssertEqual(sameTarget.delay, "")
        XCTAssertEqual(sameTarget.headers, "Content-Type: text/plain")
        XCTAssertEqual(sameTarget.body, "captured reply")
        try await capture.saveMock(sameTarget)
        try await confirmRules([exact.id, sameTarget.id])
        XCTAssertEqual(capture.savedRules.map(\.id), [disabledPattern.id, exact.id, sameTarget.id])

        let capturedURL = "https://api.parcel.test/shipments"
        flow.url = capturedURL
        var anotherTarget = try await capture.prepareMock(flow: flow, app: nil, appTitle: "Any App")
        XCTAssertTrue(anotherTarget.rule.match.matchesExactly(method: "POST", url: capturedURL))
        XCTAssertTrue(anotherTarget.enabled)
        let editedURL = "https://api.parcel.test/tracking"
        anotherTarget.target.url = editedURL
        try await capture.saveMock(anotherTarget)
        let enabledIDs = [exact.id, sameTarget.id, anotherTarget.id]
        try await confirmRules(enabledIDs)

        let original = try XCTUnwrap(capture.savedRules.first { $0.id == sameTarget.id })
        let reference = try XCTUnwrap(original.action.mockReply?.bodyFile)
        var edit = try await capture.editMock(original, appTitle: "Any App")
        XCTAssertEqual(edit.id, original.id)
        XCTAssertEqual(edit.body, "captured reply")
        edit.status = "503"
        try await capture.saveMock(edit)
        try await confirmRules(enabledIDs)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, true, true, true])

        let loaded = try storage.rules(in: storage.bodies.load())
        guard loaded.count == 4 else { return XCTFail("Expected four saved mocks") }
        XCTAssertEqual(loaded.map(\.id), [disabledPattern.id] + enabledIDs)
        XCTAssertEqual(loaded.map { $0.action.mockReply?.status }, [504, 504, 503, 422])
        XCTAssertEqual(loaded.map { $0.action.mockReply?.delayMs }, [1500, 1500, nil, nil])
        XCTAssertEqual(loaded.map(\.enabled), [false, false, false, false])
        XCTAssertTrue(loaded[0].match.matches(method: "POST", url: editedURL))
        XCTAssertFalse(loaded[0].match.matchesExactly(method: "POST", url: editedURL))
        XCTAssertTrue(loaded[1].match.matchesExactly(method: "POST", url: url))
        XCTAssertTrue(loaded[2].match.matchesExactly(method: "POST", url: url))
        XCTAssertTrue(loaded[3].match.matchesExactly(method: "POST", url: editedURL))
        XCTAssertEqual(loaded[2].action.mockReply?.bodyFile, reference)
    }

    func testAnyAppBreakpointPublishesBothPhasesWithoutAnAppGrant() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let match = SavedRule.Match.exact(method: "POST", url: "https://parcel.test/orders")
        var rule = SavedRule(anyAppMatch: match, action: .breakpoint(phases: [.request, .response]))
        rule.enabled = true
        try await capture.saveRule(rule)

        let published = await engine.command()
        let command = try XCTUnwrap(published)
        XCTAssertEqual(command["type"] as? String, "setRules")
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["scope"] as? String, "anyApp")
        XCTAssertNil(rules.first?["app"])
        XCTAssertEqual((rules.first?["action"] as? [String: [String]])?["break"], ["request", "response"])
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [rule.id] }

        let snapshot = try storage.bodies.load()
        let saved = try XCTUnwrap(storage.rules(in: snapshot).first)
        XCTAssertTrue(saved.isAnyApp)
        XCTAssertFalse(saved.enabled)
        guard case .breakpoint(let phases) = saved.action else { return XCTFail("Expected a saved breakpoint.") }
        XCTAssertEqual(phases, [.request, .response])
        rule.action = .breakpoint(phases: [.response, .response])
        XCTAssertThrowsError(try storage.save([rule], basedOn: snapshot)) {
            XCTAssertEqual($0 as? SavedRuleStore.StoreError, .invalidPhases)
        }
    }

    func testAnyAppMapRemotePublishesWithoutAnAppGrant() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let match = SavedRule.Match.exact(method: "POST", url: "https://parcel.test/orders?escape=%2F")
        let destination = try XCTUnwrap(MapRemoteOrigin("https://destination.test"))
        let path = try XCTUnwrap(MapRemotePath("/dev"))
        let draft = MapRemoteDraft(app: nil, appTitle: "Any App", port: nil, match: match,
                                   destination: destination.url, destinationPath: path.escaped, enabled: true)
        let rule = try draft.savedRule()
        try await capture.saveRule(rule)

        let published = await engine.command()
        let command = try XCTUnwrap(published)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["scope"] as? String, "anyApp")
        XCTAssertNil(rules.first?["app"])
        XCTAssertNil(rules.first?["localhostPort"])
        XCTAssertEqual(rules.first?["action"] as? [String: String],
                       ["mapRemote": destination.url, "destinationPath": path.escaped])
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [rule.id] }

        let saved = try XCTUnwrap(storage.rules(in: storage.bodies.load()).first)
        XCTAssertTrue(saved.isAnyApp)
        XCTAssertFalse(saved.enabled)
        XCTAssertTrue(saved.match.matchesExactly(method: "POST", url: "https://parcel.test/orders?escape=%2F"))
    }

    func testPatternMapPublishesOnlyAfterValidationAndKeepsLastConfirmationUntilAcknowledgement() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        let match = SavedRule.Match.pattern(method: "POST", scheme: .https, host: "*.parcel.test", path: "/orders/a%2Fb/*")
        let destination = try XCTUnwrap(MapRemoteOrigin("https://staging.test"))
        var rule = SavedRule(executablePath: executable, match: match, action: .mapRemote(origin: destination))
        rule.enabled = true
        try await capture.saveRule(rule)
        let first = await engine.command()
        let command = try XCTUnwrap(first)
        let published = try XCTUnwrap((command["rules"] as? [[String: Any]])?.first)
        XCTAssertEqual(published["scope"] as? String, "appPath")
        XCTAssertEqual(published["executablePath"] as? String, executable)
        XCTAssertNil(published["route"])
        XCTAssertEqual(published["match"] as? [String: String],
                       ["kind": "pattern", "method": "POST", "scheme": "https", "host": "*.parcel.test", "path": "/orders/a%2Fb/*"])
        XCTAssertEqual(published["action"] as? [String: String], ["mapRemote": destination.url])
        XCTAssertTrue(capture.activeRules.isEmpty)
        engine.answer(command, session: session)
        await eventually { capture.activeRules.first?.id == rule.id }
        let revision = capture.savedRuleSnapshot?.revision
        rule.action = .mapRemote(origin: try XCTUnwrap(MapRemoteOrigin("https://west.api.parcel.test")))
        do {
            try await capture.saveRule(rule)
            XCTFail("A destination covered by the source wildcard was accepted.")
        } catch is ReplayProblem {}
        XCTAssertEqual(capture.savedRuleSnapshot?.revision, revision)
        let fixed = try XCTUnwrap(MapRemotePath("/fixed%2Fpath"))
        rule.action = .mapRemote(origin: destination, destinationPath: fixed)
        try await capture.saveRule(rule)
        let edited = await engine.command()
        let replacement = try XCTUnwrap(edited)
        let row = try XCTUnwrap((replacement["rules"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["action"] as? [String: String], ["mapRemote": destination.url, "destinationPath": fixed.escaped])
        XCTAssertFalse(SavedRuleConfirmation(saved: rule, active: try XCTUnwrap(capture.activeRules.first)).isCurrent)
        engine.answer(replacement, session: session)
        await eventually { capture.activeRules.first.map { SavedRuleConfirmation(saved: rule, active: $0).isCurrent } == true }
        rule.enabled = false
        try await capture.saveRule(rule)
        let disabled = await engine.command()
        let removal = try XCTUnwrap(disabled)
        XCTAssertEqual((removal["rules"] as? [Any])?.count, 0)
        engine.answer(removal, session: session)
        await eventually { capture.activeRules.isEmpty }
    }

    func testRewritePublishesExactWireFieldsAndReopensDisabled() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        let match = SavedRule.Match.pattern(method: "POST", scheme: .https, host: "parcel.test", path: "/orders/*")
        let edit = RewriteEdit(phase: .response, kind: .json, name: "/features/rollout", value: "true", remove: false)
        var rule = SavedRule(executablePath: path, match: match, action: .rewrite(edit))
        rule.enabled = true
        try await capture.saveRule(rule)

        let published = await engine.command()
        let command = try XCTUnwrap(published)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["scope"] as? String, "appPath")
        XCTAssertEqual(rules.first?["executablePath"] as? String, path)
        XCTAssertNil(rules.first?["route"])
        let action = try XCTUnwrap(rules.first?["action"] as? [String: [String: Any]])
        XCTAssertEqual(Set(action.keys), ["rewrite"])
        let payload = try XCTUnwrap(action["rewrite"])
        XCTAssertEqual(Set(payload.keys), ["phase", "kind", "name", "value", "remove"])
        XCTAssertEqual(payload["phase"] as? String, "response")
        XCTAssertEqual(payload["kind"] as? String, "json")
        XCTAssertEqual(payload["name"] as? String, "/features/rollout")
        XCTAssertEqual(payload["value"] as? String, "true")
        XCTAssertEqual(payload["remove"] as? Bool, false)
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [rule.id] }

        let snapshot = try storage.bodies.load()
        let saved = try XCTUnwrap(storage.rules(in: snapshot).first)
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(saved.executablePath, path)
        guard case .rewrite(let loaded) = saved.action else { return XCTFail("Expected a saved rewrite.") }
        XCTAssertEqual(loaded, edit)
        let development = SavedRule(app: "bundle:com.example.Parcel", match: match, action: .rewrite(edit))
        XCTAssertThrowsError(try storage.save([development], basedOn: snapshot)) {
            XCTAssertEqual($0 as? SavedRuleStore.StoreError, .invalidScope)
        }
    }

    func testExecutableMockPublishesWithCurrentVerifiedPath() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        var flow = TrafficFlow(id: "parcel")
        flow.apply(FlowEvent(sessionID: id, type: .request, method: "GET", url: "https://parcel.test/orders",
                             anyAppMockEligible: true, ruleExecutablePath: path), origin: nil)
        flow.status = 204
        flow.response.headers = []
        flow.response.body = .init(kind: .empty)
        XCTAssertEqual(flow.ruleExecutablePath(in: id), path)
        XCTAssertNil(flow.ruleExecutablePath(in: "stale-session"))
        let draft = try await capture.prepareMock(flow: flow, app: nil, appTitle: path,
                                                  executablePath: path)
        try await capture.saveMock(draft)

        let published = await engine.command()
        let command = try XCTUnwrap(published)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["scope"] as? String, "appPath")
        XCTAssertEqual(rules.first?["executablePath"] as? String, path)
        XCTAssertNil(rules.first?["app"])
        XCTAssertNil(rules.first?["localhostPort"])
        engine.answer(command, session: id)
        await eventually { capture.activeRules.map(\.id) == [draft.id] }
        let saved = try XCTUnwrap(storage.rules(in: storage.bodies.load()).first)
        XCTAssertEqual(saved.executablePath, path)
        XCTAssertFalse(saved.enabled)
    }

    func testSavedRulePublicationWaitsForPauseAndSystemInBothOrders() async throws {
        for pauseFirst in [true, false] {
            let storage = temporaryRuleStore()
            let (capture, engine, id, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: storage)
            defer { capture.stop(); _ = socket }
            let rule = parcelRule()
            if !pauseFirst {
                try await capture.saveRule(rule)
                let incoming = await engine.command()
                let first = try XCTUnwrap(incoming)
                XCTAssertEqual(first["type"] as? String, "setRules")
                XCTAssertEqual(first["policyRevision"] as? Int, 1)
                XCTAssertEqual(capture.ruleStatus, .applying)
                engine.answer(first, session: id)
                await eventually(timeout: .seconds(2)) { capture.activeRules.first?.id == rule.id }
            }
            let pause = Task { await capture.setPaused(true) }
            let incomingPause = await engine.command()
            let pauseCommand = try XCTUnwrap(incomingPause)
            let visibility = Task { await capture.setShowSystemProcesses(true) }
            await eventually(timeout: .seconds(2)) { capture.systemVisibilityPending }
            let pendingRule = Task { if pauseFirst { try await capture.saveRule(rule) } }
            engine.answer(pauseCommand, session: id)
            let firstOutcome = await pause.value
            XCTAssertEqual(firstOutcome, .installed(revision: 2))
            XCTAssertEqual(capture.currentPolicy?.paused, true)
            XCTAssertEqual(capture.currentPolicy?.system, false)
            XCTAssertNil(capture.rulePublicationRevision)
            let incomingSystem = await engine.command()
            let system = try XCTUnwrap(incomingSystem)
            XCTAssertEqual(system["type"] as? String, "setPolicy")
            XCTAssertEqual(system["paused"] as? Bool, true)
            XCTAssertEqual(system["system"] as? Bool, true)
            engine.answer(system, session: id)
            let finalOutcome = await visibility.value
            XCTAssertEqual(finalOutcome, .installed(revision: 3))
            try await pendingRule.value
            if pauseFirst {
                let incomingRules = await engine.command()
                let command = try XCTUnwrap(incomingRules)
                XCTAssertEqual(command["type"] as? String, "setRules")
                XCTAssertEqual(command["policyRevision"] as? Int, 3)
                XCTAssertEqual(capture.activeRules.count, 0)
                engine.answer(command, session: id)
                await eventually(timeout: .seconds(2)) { capture.activeRules.first?.id == rule.id }
            }
            XCTAssertEqual(capture.currentPolicy, capture.desiredPolicy)
            XCTAssertEqual(capture.ruleStatus, .confirmed)
            XCTAssertEqual(try storage.rules(in: storage.bodies.load()).map(\.enabled), [false])
        }
    }

    func testRejectedRemovalIdentifiesTheRuleWithOrWithoutOtherSavedRules() async throws {
        for count in [1, 2] {
            let (capture, engine, id, socket) = try await liveAllApps(policy: Self.developmentPolicy(),
                                                                      ruleStore: temporaryRuleStore())
            defer { capture.stop(); _ = socket }
            let rules = (0..<count).map { _ in parcelRule() }
            for rule in rules {
                try await capture.saveRule(rule)
                let incoming = await engine.command()
                engine.answer(try XCTUnwrap(incoming), session: id)
                await eventually(timeout: .seconds(2)) { capture.activeRules.contains { $0.id == rule.id } }
            }

            try capture.removeRule(rules[0])
            let removal = await engine.command()
            engine.answer(try XCTUnwrap(removal), session: id, error: "busy")
            await eventually(timeout: .seconds(2)) { if case .refused = capture.ruleStatus { return true }; return false }
            XCTAssertEqual(capture.savedRules.count, count - 1)
            XCTAssertEqual(capture.pendingRuleRemovals.map(\.id), [rules[0].id])
            capture.retrySavedRules()
            let retry = await engine.command()
            engine.answer(try XCTUnwrap(retry), session: id)
            await eventually(timeout: .seconds(2)) { capture.pendingRuleRemovals.isEmpty }
            XCTAssertEqual(capture.activeRules.count, count - 1)
        }
    }

    func testRevocationAndRuleIdentityComposeInBothOrders() async throws {
        let other = PolicyGrant(app: "bundle:com.example.Control", roots: ["/Applications/Control.app"], binding: "ZZZZZ67890")
        for revokeFirst in [true, false] {
            let (capture, engine, id, socket) = try await liveAllApps(
                policy: Self.developmentPolicy(), ruleStore: temporaryRuleStore())
            defer { capture.stop(); _ = socket }
            let rule = parcelRule()
            try await capture.saveRule(rule)
            let ruleCommand = await engine.command()
            engine.answer(try XCTUnwrap(ruleCommand), session: id)
            await eventually(timeout: .seconds(2)) { capture.activeRules.count == 1 }

            let register: CaptureSession.PolicyIntent = .registerRuleIdentity(other)
            let revoke: CaptureSession.PolicyIntent = .revokeDevelopmentApp(Self.parcel.app)
            let first = Task { await capture.applyPolicy(revokeFirst ? revoke : register) }
            let incoming = await engine.command()
            let firstCommand = try XCTUnwrap(incoming)
            let second = Task { await capture.applyPolicy(revokeFirst ? register : revoke) }
            await eventually(timeout: .seconds(2)) {
                capture.desiredPolicy?.httpsApps.isEmpty == true && capture.desiredPolicy?.apps.contains(other) == true
            }
            engine.answer(firstCommand, session: id)
            let firstOutcome = await first.value
            XCTAssertEqual(firstOutcome, .installed(revision: 2))
            XCTAssertEqual(capture.currentPolicy?.httpsApps, revokeFirst ? [] : [Self.parcel.app])
            XCTAssertEqual(capture.activeRules.count, revokeFirst ? 0 : 1)
            XCTAssertNil(capture.rulePublicationRevision)

            let incomingSecond = await engine.command()
            let secondCommand = try XCTUnwrap(incomingSecond)
            XCTAssertEqual(secondCommand["httpsApps"] as? [String], [])
            engine.answer(secondCommand, session: id)
            let secondOutcome = await second.value
            XCTAssertEqual(secondOutcome, .installed(revision: 3))
            XCTAssertEqual(capture.currentPolicy, capture.desiredPolicy)
            XCTAssertEqual(capture.currentPolicy?.apps, [other])
            XCTAssertEqual(capture.savedRules.map(\.enabled), [false])
            XCTAssertTrue(capture.activeRules.isEmpty)

            let rebind = Task { await capture.applyPolicy(.grantDevelopmentApp(Self.parcel)) }
            let incomingRebind = await engine.command()
            engine.answer(try XCTUnwrap(incomingRebind), session: id)
            let outcome = await rebind.value
            XCTAssertEqual(outcome, .installed(revision: 4))
            XCTAssertEqual(capture.savedRules.map(\.enabled), [false])
            XCTAssertTrue(capture.activeRules.isEmpty)
        }
    }

    func testStopFencesLateSavedRulesAnswerFromNewRun() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(
            policy: Self.developmentPolicy(), ruleStore: temporaryRuleStore())
        defer { capture.stop(); _ = socket }
        try await capture.saveRule(parcelRule())
        let incoming = await engine.command()
        let command = try XCTUnwrap(incoming)
        capture.stop()
        await eventually(timeout: .seconds(2)) { capture.phase == .idle }

        let replacementSocket = try EventSocket()
        let replacementID = capture.startForTesting(.allApps(policy: Self.developmentPolicy()), socket: replacementSocket, bodies: nil)
        let replacement = try FakeEngine(path: replacementSocket.path, receiveTimeout: 12)
        replacement.answer(command, session: id)
        replacement.send(WireLine.ready(replacementID))
        await eventually(timeout: .seconds(2)) { capture.ruleStatus == .confirmed }
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false])
    }

    func testRemovingSavedRuleWhileEnableWaitsDoesNotRecreateIt() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let enabled = parcelRule()
        var disabled = enabled
        disabled.enabled = false
        try await capture.saveRule(disabled)

        let pause = Task { await capture.setPaused(true) }
        let command = await engine.command()
        let enabling = Task { try await capture.saveRule(enabled) }
        await eventually(timeout: .seconds(2)) { capture.queuedPolicyRequestsForTesting == 1 }
        try capture.removeRule(disabled)
        engine.answer(try XCTUnwrap(command), session: id)
        _ = await pause.value
        do {
            try await enabling.value
            XCTFail("An enable must not recreate a removed rule.")
        } catch { }
        XCTAssertTrue(try storage.rules(in: storage.bodies.load()).isEmpty)
        XCTAssertTrue(capture.savedRules.isEmpty)
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.ruleStatus, .confirmed)
    }
}

@MainActor
extension SavedRulePublicationTests {
    private func groupBreakpoint(_ path: String) -> SavedRule {
        SavedRule(anyAppMatch: .exact(method: "GET", url: "https://parcel.test/\(path)"),
                  action: .breakpoint(phases: [.request]))
    }

    /// The next command must be the single, complete replacement in saved-rule order.
    @discardableResult
    private func groupReplacement(_ engine: FakeEngine, _ expected: [UUID]) async throws -> [String: Any] {
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        XCTAssertEqual(command["type"] as? String, "setRules")
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }, expected)
        return command
    }

    private func waitForGroupPublication(_ capture: CaptureSession) async {
        await eventually(timeout: .seconds(2)) { capture.run?.rulePublication == nil }
    }

    func testGroupReplacementPreservesOrderAndKeepsLastConfirmationUntilAck() async throws {
        let storage = temporaryRuleStore()
        let first = groupBreakpoint("orders")
        let second = groupBreakpoint("orders") // Equal priority; saved array order wins.
        let third = groupBreakpoint("shipments")
        let failing = SavedRuleGroup(name: "Failing", memberIDs: [second.id, first.id])
        let overlapping = SavedRuleGroup(name: "Other", memberIDs: [third.id, second.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        let snapshot = try storage.save([first, second, third], basedOn: storage.bodies.load(),
                                        groups: [healthy, failing, overlapping])
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let policy = capture.currentPolicy
        let selection = capture.ruleSelection
        let canceled = try capture.reviewRuleGroup(failing.id)
        XCTAssertEqual(canceled.target.map(\.id), [first.id, second.id])
        XCTAssertEqual(canceled.additions.map(\.id), [first.id, second.id])
        XCTAssertTrue(canceled.blockers.isEmpty)
        capture.cancelRuleGroupReview(canceled.id)
        XCTAssertThrowsError(try capture.applyRuleGroup(canceled.id, approvedForwarding: []))
        XCTAssertEqual(capture.ruleSelection, selection)
        XCTAssertNil(capture.run?.rulePublication)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false, false])

        let review = try capture.reviewRuleGroup(failing.id)
        try capture.applyRuleGroup(review.id, approvedForwarding: [])
        XCTAssertThrowsError(try capture.applyRuleGroup(review.id, approvedForwarding: []))
        XCTAssertEqual(capture.ruleSelection, selection + 1)
        XCTAssertEqual(capture.ruleStatus, .applying)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [true, true, false])
        XCTAssertTrue(capture.activeRules.isEmpty)
        let initial = try await groupReplacement(engine, [first.id, second.id])
        XCTAssertEqual(initial["policyRevision"] as? Int, policy?.revision)
        engine.answer(initial, session: session)
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.activeRules.map(\.id), [first.id, second.id])
        XCTAssertEqual(capture.ruleStatus, .confirmed)
        XCTAssertEqual(try storage.bodies.load().revision, snapshot.revision)

        // Membership edits and removal must preserve selection and prior engine confirmation.
        let metadataSelection = capture.ruleSelection
        let renamed = SavedRuleGroup(id: failing.id, name: "Renamed", memberIDs: failing.memberIDs)
        try capture.saveRuleGroup(renamed, basedOn: XCTUnwrap(capture.savedRuleSnapshot))
        let noOp = try capture.reviewRuleGroup(renamed.id)
        try capture.applyRuleGroup(noOp.id, approvedForwarding: [])
        XCTAssertEqual(capture.ruleSelection, metadataSelection)
        XCTAssertNil(capture.run?.rulePublication)
        XCTAssertEqual(capture.activeRules.map(\.id), [first.id, second.id])

        let switchToOther = try capture.reviewRuleGroup(overlapping.id)
        XCTAssertEqual(switchToOther.additions.map(\.id), [third.id])
        XCTAssertEqual(switchToOther.removals.map(\.id), [first.id])
        XCTAssertEqual(switchToOther.retained.map(\.id), [second.id])
        XCTAssertEqual(switchToOther.activeRemovals.map(\.id), [first.id])
        try capture.applyRuleGroup(switchToOther.id, approvedForwarding: [])
        let replacement = try await groupReplacement(engine, [second.id, third.id])
        XCTAssertEqual(capture.activeRules.map(\.id), [first.id, second.id])
        engine.answer(replacement, session: session)
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.activeRules.map(\.id), [second.id, third.id])
        try capture.removeRuleGroup(overlapping.id, basedOn: XCTUnwrap(capture.savedRuleSnapshot))
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, true, true])
        XCTAssertEqual(capture.activeRules.map(\.id), [second.id, third.id])
        XCTAssertNil(capture.run?.rulePublication)

        let removal = try capture.reviewRuleGroup(healthy.id)
        XCTAssertTrue(removal.target.isEmpty)
        XCTAssertEqual(removal.removals.map(\.id), [second.id, third.id])
        try capture.applyRuleGroup(removal.id, approvedForwarding: [])
        let empty = try await groupReplacement(engine, [])
        XCTAssertEqual(capture.activeRules.map(\.id), [second.id, third.id])
        engine.answer(empty, session: session)
        await waitForGroupPublication(capture)
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false, false])
        XCTAssertEqual(capture.currentPolicy, policy)
        XCTAssertTrue(capture.ruleBindings.isEmpty)
        XCTAssertEqual(try storage.rules(in: storage.bodies.load()).map(\.id), [first.id, second.id, third.id])
    }

    func testGroupForwardingConsentIsExactSingleUseAndRequiredAfterRefusedDisable() async throws {
        let storage = temporaryRuleStore()
        let destination = try XCTUnwrap(MapRemoteOrigin("https://staging.test"))
        let pattern = SavedRule(anyAppMatch: .pattern(method: "POST", scheme: .https, host: "parcel.test", path: "/orders/*"),
                                action: .mapRemote(origin: destination))
        let exact = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://parcel.test/item"),
                              action: .mapRemote(origin: destination))
        let failing = SavedRuleGroup(name: "Forwarding", memberIDs: [pattern.id, exact.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        try storage.save([pattern, exact], basedOn: storage.bodies.load(), groups: [failing, healthy])
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }

        let missing = try capture.reviewRuleGroup(failing.id)
        XCTAssertEqual(missing.forwardingReviews.map(\.id), [pattern.id])
        XCTAssertThrowsError(try capture.applyRuleGroup(missing.id, approvedForwarding: []))
        XCTAssertThrowsError(try capture.applyRuleGroup(missing.id, approvedForwarding: [pattern.id]))
        let extra = try capture.reviewRuleGroup(failing.id)
        XCTAssertThrowsError(try capture.applyRuleGroup(extra.id, approvedForwarding: [pattern.id, exact.id]))
        let stale = try capture.reviewRuleGroup(failing.id)
        let fresh = try capture.reviewRuleGroup(failing.id)
        capture.cancelRuleGroupReview(stale.id)
        XCTAssertThrowsError(try capture.applyRuleGroup(stale.id, approvedForwarding: [pattern.id]))
        XCTAssertThrowsError(try capture.applyRuleGroup(UUID(), approvedForwarding: [pattern.id]))
        XCTAssertTrue(capture.isCurrentRuleGroupReview(fresh.id))
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false])
        XCTAssertNil(capture.run?.rulePublication)
        try capture.applyRuleGroup(fresh.id, approvedForwarding: [pattern.id])
        let first = try await groupReplacement(engine, [pattern.id, exact.id])
        engine.answer(first, session: session)
        await waitForGroupPublication(capture)
        let retained = try capture.reviewRuleGroup(failing.id)
        XCTAssertTrue(retained.forwardingReviews.isEmpty)
        try capture.applyRuleGroup(retained.id, approvedForwarding: [])
        XCTAssertNil(capture.run?.rulePublication)

        // The previous engine map survives a refused disable, but enabling the disabled intent again needs consent.
        let disable = try capture.reviewRuleGroup(healthy.id)
        try capture.applyRuleGroup(disable.id, approvedForwarding: [])
        let empty = try await groupReplacement(engine, [])
        engine.answer(empty, session: session, error: "busy")
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false])
        XCTAssertEqual(capture.activeRules.map(\.id), [pattern.id, exact.id])
        let denied = try capture.reviewRuleGroup(failing.id)
        XCTAssertEqual(denied.forwardingReviews.map(\.id), [pattern.id])
        XCTAssertThrowsError(try capture.applyRuleGroup(denied.id, approvedForwarding: []))
        let approved = try capture.reviewRuleGroup(failing.id)
        try capture.applyRuleGroup(approved.id, approvedForwarding: [pattern.id])
        let retry = try await groupReplacement(engine, [pattern.id, exact.id])
        engine.answer(retry, session: session)
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.ruleStatus, .confirmed)
    }

    func testGroupReviewRejectsEditsAndExternalRevisionChanges() async throws {
        let storage = temporaryRuleStore()
        let rule = groupBreakpoint("orders")
        let group = SavedRuleGroup(name: "Failing", memberIDs: [rule.id])
        try storage.save([rule], basedOn: storage.bodies.load(), groups: [group])
        let (capture, engine, _, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = engine; _ = socket }
        let original = try capture.reviewRuleGroup(group.id)
        let basis = try XCTUnwrap(capture.savedRuleSnapshot)
        let renamed = SavedRuleGroup(id: group.id, name: "Renamed", memberIDs: group.memberIDs)
        try capture.saveRuleGroup(renamed, basedOn: basis)
        XCTAssertThrowsError(try capture.removeRuleGroup(group.id, basedOn: basis))
        XCTAssertThrowsError(try capture.applyRuleGroup(original.id, approvedForwarding: []))
        let inMemory = try capture.reviewRuleGroup(group.id)
        try storage.save([rule], basedOn: storage.bodies.load(), groups: [group])
        XCTAssertThrowsError(try capture.applyRuleGroup(inMemory.id, approvedForwarding: [])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .snapshotChanged)
        }
        XCTAssertNotNil(capture.ruleStorageError)
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false])
        capture.reloadSavedRules()
        XCTAssertEqual(capture.savedRuleGroups, [group])
        XCTAssertNil(capture.ruleStorageError)
        XCTAssertTrue(try capture.reviewRuleGroup(group.id).blockers.isEmpty)
    }

    func testGroupBlocksMissingAndIneligibleMembersWithoutPartialApply() async throws {
        let storage = temporaryRuleStore()
        var app = parcelRule()
        app.enabled = false
        let web = groupBreakpoint("orders")
        let mixed = SavedRuleGroup(name: "Failing", memberIDs: [app.id, web.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        try storage.save([web, app], basedOn: storage.bodies.load(), groups: [mixed, healthy])
        let (capture, engine, _, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = engine; _ = socket }
        let selection = capture.ruleSelection
        let unavailable = try capture.reviewRuleGroup(mixed.id)
        XCTAssertEqual(unavailable.target.map(\.id), [web.id, app.id])
        XCTAssertTrue(unavailable.blockers.contains { $0.contains(app.id.uuidString.prefix(8)) })
        XCTAssertThrowsError(try capture.applyRuleGroup(unavailable.id, approvedForwarding: []))
        XCTAssertEqual(capture.ruleSelection, selection)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false])
        XCTAssertNil(capture.run?.rulePublication)
        try capture.removeRule(app)
        XCTAssertEqual(capture.savedRuleGroups.first?.memberIDs, [web.id, app.id])
        let missing = try capture.reviewRuleGroup(mixed.id)
        XCTAssertTrue(missing.blockers.contains { $0.contains("Missing rule") })
        XCTAssertThrowsError(try capture.applyRuleGroup(missing.id, approvedForwarding: []))
        XCTAssertThrowsError(try capture.saveRuleGroup(mixed, basedOn: XCTUnwrap(capture.savedRuleSnapshot)))
        let empty = try capture.reviewRuleGroup(healthy.id)
        XCTAssertTrue(empty.blockers.isEmpty)
        try capture.applyRuleGroup(empty.id, approvedForwarding: [])
        XCTAssertNil(capture.run?.rulePublication)
    }

    func testGroupUsesConfirmedGrantAndRetiresItDuringDelayedAcknowledgement() async throws {
        let storage = temporaryRuleStore()
        var app = parcelRule()
        app.enabled = false
        let web = groupBreakpoint("orders")
        let mixed = SavedRuleGroup(name: "Failing", memberIDs: [app.id, web.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        try storage.save([web, app], basedOn: storage.bodies.load(), groups: [mixed, healthy])
        let (capture, engine, session, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let policy = capture.currentPolicy
        let oldReview = try capture.reviewRuleGroup(mixed.id)
        capture.developmentAppChanges.insert(Self.parcel.app)
        XCTAssertThrowsError(try capture.applyRuleGroup(oldReview.id, approvedForwarding: []))
        let blocked = try capture.reviewRuleGroup(mixed.id)
        XCTAssertFalse(blocked.blockers.isEmpty)
        capture.developmentAppChanges.remove(Self.parcel.app)
        XCTAssertThrowsError(try capture.applyRuleGroup(blocked.id, approvedForwarding: []))
        let review = try capture.reviewRuleGroup(mixed.id)
        XCTAssertTrue(review.blockers.isEmpty)
        try capture.applyRuleGroup(review.id, approvedForwarding: [])
        XCTAssertEqual(capture.ruleBindings, [app.id: Self.parcel])
        XCTAssertEqual(capture.currentPolicy, policy)
        let pending = try await groupReplacement(engine, [web.id, app.id])
        XCTAssertThrowsError(try capture.reviewRuleGroup(healthy.id))

        let revocation = Task { await capture.applyPolicy(.revokeDevelopmentApp(Self.parcel.app)) }
        let incoming = await engine.command()
        let revoke = try XCTUnwrap(incoming)
        XCTAssertEqual(revoke["type"] as? String, "setPolicy")
        engine.answer(revoke, session: session)
        _ = await revocation.value
        engine.answer(pending, session: session)
        let retirement = try await groupReplacement(engine, [web.id])
        XCTAssertEqual(capture.activeRules.map(\.id), [web.id])
        XCTAssertEqual(capture.savedRules.map(\.enabled), [true, false])
        XCTAssertTrue(capture.ruleBindings.isEmpty)
        engine.answer(retirement, session: session)
        await waitForGroupPublication(capture)
        let empty = try capture.reviewRuleGroup(healthy.id)
        XCTAssertTrue(empty.blockers.isEmpty)
        try capture.applyRuleGroup(empty.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, []), session: session)
        await waitForGroupPublication(capture)
        XCTAssertTrue(capture.activeRules.isEmpty)
    }

    func testGroupRetainsLimitedSeriesAndRequiresAcknowledgedDisableBeforeReset() async throws {
        let storage = temporaryRuleStore()
        let counted = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://parcel.test/orders"),
                                action: .simulation(.init(mode: .offline, attemptLimit: 3)))
        let other = groupBreakpoint("shipments")
        let failing = SavedRuleGroup(name: "Failing", memberIDs: [counted.id])
        let extended = SavedRuleGroup(name: "Extended", memberIDs: [counted.id, other.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        try storage.save([other, counted], basedOn: storage.bodies.load(), groups: [failing, extended, healthy])
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let reviewed = try capture.reviewRuleGroup(failing.id)
        XCTAssertNil(capture.savedRules.last?.attemptSeries)
        try capture.applyRuleGroup(reviewed.id, approvedForwarding: [])
        let series = try XCTUnwrap(capture.savedRules.last?.attemptSeries)
        let first = try await groupReplacement(engine, [counted.id])
        engine.answer(first, session: session)
        await waitForGroupPublication(capture)
        let add = try capture.reviewRuleGroup(extended.id)
        try capture.applyRuleGroup(add.id, approvedForwarding: [])
        XCTAssertEqual(capture.savedRules.last?.attemptSeries, series)
        let replacement = try await groupReplacement(engine, [other.id, counted.id])
        let rows = try XCTUnwrap(replacement["rules"] as? [[String: Any]])
        XCTAssertEqual(rows.last?["attemptSeries"] as? String, series.uuidString)
        engine.answer(replacement, session: session)
        await waitForGroupPublication(capture)

        let disable = try capture.reviewRuleGroup(healthy.id)
        try capture.applyRuleGroup(disable.id, approvedForwarding: [])
        XCTAssertNil(capture.savedRules.last?.attemptSeries)
        let empty = try await groupReplacement(engine, [])
        engine.answer(empty, session: session, error: "busy")
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.activeRules.last?.attemptSeries, series)
        let blocked = try capture.reviewRuleGroup(failing.id)
        XCTAssertTrue(blocked.blockers.contains { $0.contains("confirm its disable") })
        XCTAssertThrowsError(try capture.applyRuleGroup(blocked.id, approvedForwarding: []))
        let retry = try capture.reviewRuleGroup(healthy.id)
        try capture.applyRuleGroup(retry.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, []), session: session)
        await waitForGroupPublication(capture)
        XCTAssertTrue(capture.activeRules.isEmpty)
        let reset = try capture.reviewRuleGroup(failing.id)
        try capture.applyRuleGroup(reset.id, approvedForwarding: [])
        let renewed = try XCTUnwrap(capture.savedRules.last?.attemptSeries)
        XCTAssertNotEqual(renewed, series)
        let restored = try await groupReplacement(engine, [counted.id])
        XCTAssertEqual((restored["rules"] as? [[String: Any]])?.first?["attemptSeries"] as? String, renewed.uuidString)
        engine.answer(restored, session: session)
        await waitForGroupPublication(capture)
        XCTAssertEqual(capture.activeRules.last?.attemptSeries, renewed)
    }

    func testStagedMockSaveCannotReverseAcceptedGroupAndCleansItsDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-group-mock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SavedRuleStore(supportDirectory: directory, keys: ScratchRuleKey())
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://parcel.test/orders"),
                             action: .mock(reply: .init(status: 503, headers: [], body: "")))
        let failing = SavedRuleGroup(name: "Failing", memberIDs: [rule.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        try storage.save([rule], basedOn: storage.bodies.load(), groups: [failing, healthy])
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let applying = try capture.reviewRuleGroup(failing.id)
        try capture.applyRuleGroup(applying.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, [rule.id]), session: session)
        await waitForGroupPublication(capture)
        let snapshot = try XCTUnwrap(capture.savedRuleSnapshot)
        var editor = try SavedMockDraft(rule: XCTUnwrap(capture.savedRules.first), appTitle: "Any App", revision: snapshot.revision)
        editor.body = String(repeating: "new body\n", count: 8000)
        let review = try capture.reviewRuleGroup(healthy.id)
        capture.beforeMockSaveCommitForTesting = {
            try capture.applyRuleGroup(review.id, approvedForwarding: [])
        }
        do {
            try await capture.saveMock(editor)
            XCTFail("A save staged before the group switch must fail.")
        } catch let error as ReplayProblem {
            XCTAssertTrue(error.message.contains("changed while saving"))
        }
        capture.beforeMockSaveCommitForTesting = nil
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false])
        XCTAssertEqual(capture.activeRules.map(\.id), [rule.id])
        XCTAssertEqual(try storage.bodies.load().revision, snapshot.revision)
        let staging = directory.appendingPathComponent("Rules/Staging")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        engine.answer(try await groupReplacement(engine, []), session: session)
        await waitForGroupPublication(capture)
        XCTAssertTrue(capture.activeRules.isEmpty)
    }

    func testRuleSaveAwaitingIdentityCannotOverrideGroupOrResurrectRevokedIdentity() async throws {
        let storage = temporaryRuleStore()
        var disabled = parcelRule()
        disabled.enabled = false
        let enabled = parcelRule()
        let other = groupBreakpoint("shipments")
        let group = SavedRuleGroup(name: "Other", memberIDs: [other.id])
        try storage.save([disabled, other], basedOn: storage.bodies.load(), groups: [group])
        let (capture, engine, session, socket) = try await liveAllApps(policy: Self.developmentPolicy(), ruleStore: storage)
        defer { capture.stop(); _ = socket }
        capture.beforeRuleIdentityCommitForTesting = {
            let review = try capture.reviewRuleGroup(group.id)
            try capture.applyRuleGroup(review.id, approvedForwarding: [])
        }
        do {
            try await capture.saveRule(enabled)
            XCTFail("A pending identity registration must not undo the accepted group.")
        } catch let error as ReplayProblem {
            XCTAssertTrue(error.message.contains("changed while saving"))
        }
        capture.beforeRuleIdentityCommitForTesting = nil
        XCTAssertEqual(capture.savedRules.map(\.id), [disabled.id, other.id])
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, true])
        engine.answer(try await groupReplacement(engine, [other.id]), session: session)
        await waitForGroupPublication(capture)

        let revocation = Task { await capture.applyPolicy(.revokeDevelopmentApp(Self.parcel.app)) }
        let incoming = await engine.command()
        let revoke = try XCTUnwrap(incoming)
        XCTAssertEqual(revoke["type"] as? String, "setPolicy")
        let saving = Task { try await capture.saveRule(enabled) }
        await eventually(timeout: .seconds(2)) { capture.queuedPolicyRequestsForTesting == 1 }
        XCTAssertThrowsError(try capture.reviewRuleGroup(group.id))
        engine.answer(revoke, session: session)
        _ = await revocation.value
        do {
            try await saving.value
            XCTFail("A queued registration must not restore a revoked app identity.")
        } catch { }
        XCTAssertTrue(capture.currentPolicy?.apps.isEmpty == true)
        XCTAssertTrue(capture.desiredPolicy?.apps.isEmpty == true)
        XCTAssertTrue(capture.ruleBindings.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.id), [disabled.id, other.id])
    }

    func testGroupBodyStagingFailureKeepsPreviousConfirmationAndHealthyCanRemoveIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-group-body-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SavedRuleStore(supportDirectory: directory, keys: ScratchRuleKey())
        let base = groupBreakpoint("orders")
        let (capture, engine, session, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let run = try XCTUnwrap(capture.run)
        let publicationRoot = try makeTemporaryDirectory(mode: 0o700).appending(path: "MockBodies")
        run.mockBodies = try MockBodyRun(id: session, key: SymmetricKey(size: .bits256), rootURL: publicationRoot)
        try await capture.saveRule(base)
        let mock = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://parcel.test/mock"),
                             action: .mock(reply: .init(status: 503, headers: [], body: "")))
        var editor = try SavedMockDraft(rule: mock, appTitle: "Any App")
        editor.body = "a saved reply"
        try await capture.saveMock(editor)
        let reference = try XCTUnwrap(capture.savedRules.last?.action.mockReply?.bodyFile)
        let previous = SavedRuleGroup(name: "Previous", memberIDs: [base.id])
        let mixed = SavedRuleGroup(name: "Failing", memberIDs: [base.id, mock.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        for group in [previous, mixed, healthy] {
            try capture.saveRuleGroup(group, basedOn: XCTUnwrap(capture.savedRuleSnapshot))
        }
        let initial = try capture.reviewRuleGroup(previous.id)
        try capture.applyRuleGroup(initial.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, [base.id]), session: session)
        await waitForGroupPublication(capture)
        capture.unavailableRuleBodies[mock.id] = "Saved mock body is damaged."
        let blocked = try capture.reviewRuleGroup(mixed.id)
        XCTAssertFalse(blocked.blockers.isEmpty)
        XCTAssertThrowsError(try capture.applyRuleGroup(blocked.id, approvedForwarding: []))
        capture.unavailableRuleBodies[mock.id] = nil
        let reviewed = try capture.reviewRuleGroup(mixed.id)
        XCTAssertTrue(reviewed.blockers.isEmpty)
        // Corruption discovered by publication, after the metadata-only review.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("Rules/Bodies/\(reference.name)"))
        try capture.applyRuleGroup(reviewed.id, approvedForwarding: [])
        await waitForGroupPublication(capture)
        guard case .refused = capture.ruleStatus else { return XCTFail("Body staging must refuse the whole replacement.") }
        XCTAssertEqual(capture.activeRules.map(\.id), [base.id])
        XCTAssertEqual(capture.savedRules.map(\.enabled), [true, true])
        XCTAssertTrue(run.sentRuleReplacement.isEmpty)
        capture.unavailableRuleBodies[mock.id] = "Saved mock body is damaged."
        let empty = try capture.reviewRuleGroup(healthy.id)
        XCTAssertTrue(empty.blockers.isEmpty)
        XCTAssertEqual(empty.activeRemovals.map(\.id), [base.id])
        try capture.applyRuleGroup(empty.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, []), session: session)
        await waitForGroupPublication(capture)
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false])
    }

    func testStandaloneProxyGroupRequiresAnyAppAndStopInvalidatesReview() async throws {
        let storage = temporaryRuleStore()
        let anyApp = groupBreakpoint("orders")
        let executable = SavedRule(executablePath: "/Applications/Parcel.app/Contents/MacOS/Parcel", match: anyApp.match,
                                   action: anyApp.action)
        let mixed = SavedRuleGroup(name: "Mixed", memberIDs: [anyApp.id, executable.id])
        let allowed = SavedRuleGroup(name: "Any App", memberIDs: [anyApp.id])
        try storage.save([anyApp, executable], basedOn: storage.bodies.load(), groups: [mixed, allowed])
        let capture = CaptureSession(savedRuleStore: storage)
        let socket = try EventSocket()
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: socket)
        let engine = try FakeEngine(path: socket.path)
        defer { capture.stop(); _ = socket }
        engine.send(WireLine.ready(session, #","mode":"proxyListener","listenerPort":9191"#))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        let blocked = try capture.reviewRuleGroup(mixed.id)
        XCTAssertTrue(blocked.blockers.contains { $0.contains("Any App") })
        XCTAssertThrowsError(try capture.applyRuleGroup(blocked.id, approvedForwarding: []))
        XCTAssertTrue(capture.activeRules.isEmpty)
        let valid = try capture.reviewRuleGroup(allowed.id)
        try capture.applyRuleGroup(valid.id, approvedForwarding: [])
        engine.answer(try await groupReplacement(engine, [anyApp.id]), session: session)
        await waitForGroupPublication(capture)
        let stale = try capture.reviewRuleGroup(allowed.id)
        capture.stop()
        await eventually(timeout: .seconds(2)) { capture.phase == .idle }
        let replacementSocket = try EventSocket()
        let replacementSession = capture.startForTesting(.allApps(), socket: replacementSocket)
        let replacementEngine = try FakeEngine(path: replacementSocket.path)
        defer { _ = replacementSocket; _ = replacementEngine }
        replacementEngine.send(WireLine.ready(replacementSession))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        XCTAssertThrowsError(try capture.applyRuleGroup(stale.id, approvedForwarding: []))
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false])
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertTrue(try capture.reviewRuleGroup(mixed.id).blockers.isEmpty)
    }

}
