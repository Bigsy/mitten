import Foundation
import XCTest
@testable import Mitten

@MainActor
final class NetworkSimulationTests: LiveCaptureTestCase {
    private let session = "simulation-session"
    private let target = "https://parcel.test/orders?marker=simulation"
    private let ruleID = UUID()

    func testSettingsRequireKnownFieldsAndModeSpecificBounds() throws {
        let valid = [
            #"{"mode":"shape","latencyMs":1,"uploadBytesPerSecond":1024,"downloadBytesPerSecond":104857600}"#,
            #"{"mode":"shape","downloadBytesPerSecond":2048}"#,
            #"{"mode":"timeout","timeoutMs":30000}"#,
            #"{"mode":"offline"}"#,
            #"{"mode":"drop"}"#,
            #"{"mode":"offline","attemptLimit":1}"#,
            #"{"mode":"timeout","timeoutMs":750,"attemptLimit":1000}"#,
            #"{"mode":"drop","attemptLimit":3}"#,
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for json in valid {
            let settings = try decoder.decode(NetworkSimulation.self, from: Data(json.utf8))
            let wire = try JSONSerialization.jsonObject(with: encoder.encode(settings)) as? NSDictionary
            let original = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
            XCTAssertEqual(wire, original)
        }
        for json in [
            #"{"mode":"shape"}"#,
            #"{"mode":"shape","latencyMs":0}"#,
            #"{"mode":"shape","latencyMs":30001}"#,
            #"{"mode":"shape","latencyMs":true}"#,
            #"{"mode":"shape","latencyMs":"200"}"#,
            #"{"mode":"shape","uploadBytesPerSecond":1023}"#,
            #"{"mode":"shape","downloadBytesPerSecond":104857601}"#,
            #"{"mode":"shape","latencyMs":1,"timeoutMs":1}"#,
            #"{"mode":"shape","latencyMs":1,"downloadBytesPerSecond":null}"#,
            #"{"mode":"timeout"}"#,
            #"{"mode":"timeout","timeoutMs":1,"uploadBytesPerSecond":1024}"#,
            #"{"mode":"offline","timeoutMs":1}"#,
            #"{"mode":"drop","latencyMs":1}"#,
            #"{"mode":"offline","name":"private profile"}"#,
            #"{"mode":"custom"}"#,
            #"{"mode":"shape","latencyMs":1,"attemptLimit":1}"#,
            #"{"mode":"offline","attemptLimit":0}"#,
            #"{"mode":"offline","attemptLimit":-1}"#,
            #"{"mode":"offline","attemptLimit":1001}"#,
            #"{"mode":"timeout","timeoutMs":1,"attemptLimit":true}"#,
            #"{"mode":"drop","attemptLimit":"1"}"#,
            #"{"mode":"drop","attemptLimit":1.5}"#,
            #"{"mode":"drop","attemptLimit":null}"#,
        ] {
            XCTAssertThrowsError(try decoder.decode(NetworkSimulation.self, from: Data(json.utf8)), json)
        }
    }

    func testPublicationAndStoppingKeepOtherRulesAndAwaitConfirmation() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let pattern = SavedRule.Match.pattern(scheme: .https, host: "parcel.test", path: "/*")
        var breakpoint = SavedRule(anyAppMatch: pattern, action: .breakpoint(phases: [.request]))
        breakpoint.enabled = true
        try await capture.saveRule(breakpoint)
        let initial = await engine.command()
        engine.answer(try XCTUnwrap(initial), session: id)
        let breakpointID = breakpoint.id
        await eventually { capture.activeRules.map(\.id) == [breakpointID] }

        let settings = NetworkSimulation(mode: .shape, latencyMs: 250, downloadBytesPerSecond: 131_072)
        let path = "/Applications/Parcel.app/Contents/MacOS/Parcel"
        var simulation = SavedRule(executablePath: path, match: pattern, action: .simulation(settings))
        simulation.enabled = true
        try await capture.saveRule(simulation)
        let sent = await engine.command()
        let command = try XCTUnwrap(sent)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        let rule = try XCTUnwrap(rules.last)
        XCTAssertEqual(rule["scope"] as? String, "appPath")
        XCTAssertEqual(rule["executablePath"] as? String, path)
        XCTAssertNil(rule["route"])
        let match = try XCTUnwrap(rule["match"] as? [String: Any])
        XCTAssertEqual(match["path"] as? String, "/*")
        XCTAssertEqual(match["host"] as? String, "parcel.test")
        let action = try XCTUnwrap(rule["action"] as? [String: [String: Any]])
        XCTAssertEqual(Set(action.keys), ["simulation"])
        let payload = try XCTUnwrap(action["simulation"])
        XCTAssertEqual(Set(payload.keys), ["mode", "latencyMs", "downloadBytesPerSecond"])
        XCTAssertEqual(payload["mode"] as? String, "shape")
        XCTAssertEqual(payload["latencyMs"] as? Int, 250)
        XCTAssertEqual(payload["downloadBytesPerSecond"] as? Int, 131_072)

        let mixed = try storage.bodies.load()
        XCTAssertEqual(try documentVersion(mixed), 3)
        let reopened = try storage.rules(in: mixed)
        XCTAssertEqual(reopened.map(\.enabled), [false, false])
        XCTAssertEqual(reopened.last?.action.simulation, settings)
        let development = SavedRule(app: "bundle:com.example.Parcel", localhostPort: 8443, match: pattern,
                                    action: .simulation(settings))
        XCTAssertThrowsError(try storage.save([development], basedOn: mixed)) {
            XCTAssertEqual($0 as? SavedRuleStore.StoreError, .invalidScope)
        }

        capture.stopSimulation()
        XCTAssertEqual(capture.savedRules.map(\.enabled), [true, false])
        XCTAssertTrue(capture.hasSimulationRulesToStop)
        XCTAssertEqual(capture.activeRules.map(\.id), [breakpointID])
        engine.answer(command, session: id)
        let removing = await engine.command()
        let replacement = try XCTUnwrap(removing)
        let remaining = try XCTUnwrap(replacement["rules"] as? [[String: Any]])
        XCTAssertEqual(remaining.map { $0["id"] as? String }, [breakpointID.uuidString])
        XCTAssertTrue(capture.hasSimulationRulesToStop)
        XCTAssertTrue(capture.activeRules.contains { $0.action.simulation != nil })
        engine.answer(replacement, session: id)
        await eventually { capture.ruleStatus == .confirmed && !capture.hasSimulationRulesToStop }
        XCTAssertEqual(capture.activeRules.map(\.id), [breakpointID])
        try capture.removeRule(simulation)
        XCTAssertEqual(try documentVersion(storage.bodies.load()), 2)
    }

    func testLimitedPublicationAndResetRequireConfirmedDisable() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        let settings = NetworkSimulation(mode: .offline, attemptLimit: 3)
        var rule = SavedRule(anyAppMatch: .exact(method: "GET", url: target), action: .simulation(settings))
        rule.enabled = true
        let ruleID = rule.id
        try await capture.saveRule(rule)
        let initial = await engine.command()
        let command = try XCTUnwrap(initial)
        let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
        let action = try XCTUnwrap(rules.first?["action"] as? [String: [String: Any]])
        let payload = try XCTUnwrap(action["simulation"])
        XCTAssertEqual(Set(payload.keys), ["mode", "attemptLimit"])
        XCTAssertEqual(payload["attemptLimit"] as? Int, 3)
        let initialSeries = try XCTUnwrap(rules.first?["attemptSeries"] as? String)
        XCTAssertNotNil(UUID(uuidString: initialSeries))

        // A disable while the enabling publication is in flight still needs an engine acknowledgement.
        var disabled = rule
        disabled.enabled = false
        try await capture.saveRule(disabled)
        XCTAssertTrue(capture.simulationDisablePending(ruleID))
        XCTAssertFalse(capture.canEnableRule(rule))
        do {
            try await capture.saveRule(rule)
            XCTFail("Re-enable must wait for confirmation")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("confirm"))
        }
        engine.answer(command, session: id)
        let removal = await engine.command()
        let removeCommand = try XCTUnwrap(removal)
        XCTAssertEqual((removeCommand["rules"] as? [[String: Any]])?.count, 0)
        XCTAssertTrue(capture.simulationDisablePending(ruleID))
        engine.answer(removeCommand, session: id)
        await eventually { capture.ruleStatus == .confirmed && capture.activeRules.isEmpty }
        XCTAssertFalse(capture.simulationDisablePending(ruleID))
        XCTAssertTrue(capture.canEnableRule(rule))
        try await capture.saveRule(rule)
        let reenable = await engine.command()
        let reenableCommand = try XCTUnwrap(reenable)
        let restored = try XCTUnwrap((reenableCommand["rules"] as? [[String: Any]])?.first)
        XCTAssertEqual(restored["id"] as? String, ruleID.uuidString)
        let restoredAction = try XCTUnwrap(restored["action"] as? [String: [String: Any]])
        XCTAssertEqual(restoredAction["simulation"]?["attemptLimit"] as? Int, 3)
        let resetSeries = try XCTUnwrap(restored["attemptSeries"] as? String)
        XCTAssertNotEqual(resetSeries, initialSeries)
        engine.answer(reenableCommand, session: id)
        await eventually { capture.ruleStatus == .confirmed && capture.activeRules.map(\.id) == [ruleID] }
        let saved = try storage.bodies.load()
        XCTAssertEqual(try documentVersion(saved), 5)
        XCTAssertNil(try storage.rules(in: saved).first?.attemptSeries)
        XCTAssertFalse(String(decoding: try XCTUnwrap(saved.data), as: UTF8.self).contains("attemptSeries"))
    }

    func testCoalescedEditsResetFailureSeriesAndIdenticalSavesPreserveIt() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: temporaryRuleStore())
        defer { capture.stop(); _ = socket }
        let settings = NetworkSimulation(mode: .offline, attemptLimit: 3)
        var original = SavedRule(anyAppMatch: .exact(method: "GET", url: target), action: .simulation(settings))
        original.enabled = true
        let ruleID = original.id
        try await capture.saveRule(original)
        let first = await engine.command()
        let initial = try XCTUnwrap(first)
        let firstRules = try XCTUnwrap(initial["rules"] as? [[String: Any]])
        let initialSeries = try XCTUnwrap(firstRules.first?["attemptSeries"] as? String)
        engine.answer(initial, session: id)
        await eventually { capture.ruleStatus == .confirmed && capture.activeRules.first?.id == ruleID }

        var unrelated = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://other.test/"),
                                  action: .simulation(.init(mode: .offline)))
        unrelated.enabled = true
        try await capture.saveRule(unrelated)
        let pending = await engine.command()
        let pendingCommand = try XCTUnwrap(pending)
        let pendingRules = try XCTUnwrap(pendingCommand["rules"] as? [[String: Any]])
        XCTAssertEqual(pendingRules.first?["attemptSeries"] as? String, initialSeries)
        XCTAssertNil(pendingRules.last?["attemptSeries"])

        // Both edits commit locally while the unrelated publication is still awaiting its acknowledgement.
        var changed = original
        changed.action = .simulation(.init(mode: .offline, attemptLimit: 4))
        try await capture.saveRule(changed)
        let intermediate = try XCTUnwrap(capture.savedRules.first?.attemptSeries)
        XCTAssertNotEqual(intermediate.uuidString, initialSeries)
        try await capture.saveRule(original)
        let final = try XCTUnwrap(capture.savedRules.first)
        let renewed = try XCTUnwrap(final.attemptSeries)
        XCTAssertNotEqual(renewed.uuidString, initialSeries)
        XCTAssertNotEqual(renewed, intermediate)
        let confirmation = SavedRuleConfirmation(saved: final, active: try XCTUnwrap(capture.activeRules.first))
        XCTAssertFalse(confirmation.actionChanged)
        XCTAssertTrue(confirmation.attemptSeriesChanged)
        XCTAssertFalse(confirmation.isCurrent)

        engine.answer(pendingCommand, session: id)
        let replacement = await engine.command()
        let editedCommand = try XCTUnwrap(replacement)
        let editedRules = try XCTUnwrap(editedCommand["rules"] as? [[String: Any]])
        XCTAssertEqual(editedRules.first?["attemptSeries"] as? String, renewed.uuidString)
        let action = try XCTUnwrap(editedRules.first?["action"] as? NSDictionary)
        let originalAction = try XCTUnwrap(firstRules.first?["action"] as? NSDictionary)
        XCTAssertEqual(action, originalAction)
        engine.answer(editedCommand, session: id)
        await eventually { capture.activeRules.first.map { SavedRuleConfirmation(saved: final, active: $0).isCurrent } == true }

        try await capture.saveRule(original)
        let identical = await engine.command()
        let identicalCommand = try XCTUnwrap(identical)
        let identicalRules = try XCTUnwrap(identicalCommand["rules"] as? [[String: Any]])
        XCTAssertEqual(identicalRules.first?["attemptSeries"] as? String, renewed.uuidString)
        engine.answer(identicalCommand, session: id)
        await eventually { capture.ruleStatus == .confirmed }
    }

    func testProfileLibraryReopensAndDeletingProfileKeepsRuleSettings() throws {
        let defaults = scratchDefaults()
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let settings = NetworkSimulation(mode: .timeout, timeoutMs: 750)
        try capture.saveSimulationProfile(name: "  Parcel timeout  ", simulation: settings)
        XCTAssertThrowsError(try capture.saveSimulationProfile(name: "parcel TIMEOUT", simulation: settings))
        XCTAssertThrowsError(try capture.saveSimulationProfile(name: "\n  ", simulation: settings))
        XCTAssertThrowsError(try capture.saveSimulationProfile(name: "Invalid settings", simulation: .init(mode: .shape)))
        let reopened = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let profile = try XCTUnwrap(reopened.simulationProfiles.first)
        XCTAssertEqual(profile.name, "Parcel timeout")
        XCTAssertEqual(profile.simulation, settings)
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: target), action: .simulation(profile.simulation))
        reopened.removeSimulationProfile(profile.id)
        XCTAssertTrue(CaptureSession(defaults: defaults, savedRuleStore: nil).simulationProfiles.isEmpty)
        XCTAssertEqual(rule.action.simulation, settings)
    }

    func testOldAndLimitedProfilesShareTheSameLibrary() throws {
        let defaults = scratchDefaults()
        let legacyID = UUID()
        let legacy = #"[{"id":"\#(legacyID.uuidString)","name":"Offline","simulation":{"mode":"offline"}}]"#
        defaults.set(Data(legacy.utf8), forKey: NetworkSimulationProfile.storageKey)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        XCTAssertEqual(capture.simulationProfiles.first?.id, legacyID)
        XCTAssertNil(capture.simulationProfiles.first?.simulation.attemptLimit)
        let limited = NetworkSimulation(mode: .timeout, timeoutMs: 500, attemptLimit: 7)
        try capture.saveSimulationProfile(name: "Transient timeout", simulation: limited)
        XCTAssertThrowsError(try capture.saveSimulationProfile(name: "Invalid", simulation: .init(mode: .offline, attemptLimit: 0)))
        let reopened = CaptureSession(defaults: defaults, savedRuleStore: nil)
        XCTAssertEqual(reopened.simulationProfiles.map(\.simulation), [.init(mode: .offline), limited])
        let settings = try XCTUnwrap(reopened.simulationProfiles.last?.simulation)
        XCTAssertEqual(try NetworkSimulationSettingsDraft(settings).simulation(), limited)
    }

    func testPendingTimeoutRetainsItsTerminalEffectOnlyInLiveCapture() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(request())], from: session)
        let row = try XCTUnwrap(store.flows["one"])
        XCTAssertTrue(row.isPending)
        XCTAssertTrue(row.canSeedSimulation(in: session))
        XCTAssertFalse(row.canSeedSimulation(in: "different-session"))
        XCTAssertNil(row.ruleDecisions)
        XCTAssertNil(row.simulationEvidence)

        let settings = NetworkSimulation(mode: .timeout, timeoutMs: 750)
        let terminal = event(.error, outcome: .timedOut, settings: settings)
        store.apply([.event(terminal)], from: session)
        let affected = try XCTUnwrap(store.flows["one"])
        XCTAssertTrue(affected.isErrored)
        XCTAssertFalse(affected.isPending)
        XCTAssertEqual(affected.ruleDecisions?.request?.outcome, .timedOut)
        XCTAssertEqual(affected.ruleDecisions?.request?.id, ruleID)
        XCTAssertEqual(affected.simulationEvidence, settings)
        XCTAssertTrue(store.rows["one"]?.simulationDetail?.contains("Simulated timeout") == true)

        let capture = store.snapshot()
        XCTAssertNil(capture.flows.first?.ruleDecisions)
        XCTAssertNil(capture.flows.first?.simulationEvidence)
        XCTAssertFalse(capture.flows.first?.canSeedSimulation(in: session) ?? true)
        try capture.validate()
        let reopened = try JSONDecoder().decode(CaptureFile.self, from: JSONEncoder().encode(capture))
        XCTAssertNil(reopened.flows.first?.simulationEvidence)
        XCTAssertEqual(reopened.flows.first?.error, affected.error)
    }

    func testNativeCaptureIgnoresInjectedSimulationSettingsAndEligibility() throws {
        let store = FlowStore()
        store.begin(session)
        let mock = RuleDecision(id: ruleID, scope: .anyApp, match: .exactURL, action: .mock,
                                phase: .request, outcome: .prepared)
        let response = FlowEvent(sessionID: session, type: .response, flowID: "one", ended: 2, status: 201,
                                 ruleDecision: .init(mock))
        store.apply([.event(request()), .event(response)], from: session)

        let url = try makeTemporaryDirectory().appending(path: "edited.mitten")
        try store.snapshot().write(to: url)
        let lines = try Data(contentsOf: url).split(separator: 10)
        XCTAssertEqual(lines.count, 2)
        let original = Data(try XCTUnwrap(lines.dropFirst().first))
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        record["simulationEvidence"] = ["mode": "shape", "latencyMs": 250]
        record["simulationAttempt"] = 3
        record["anyAppSimulationSession"] = session
        var edited = Data(try XCTUnwrap(lines.first))
        edited.append(10)
        edited.append(try JSONSerialization.data(withJSONObject: record))
        edited.append(10)
        try edited.write(to: url)

        let reopened = try XCTUnwrap(CaptureFile.read(from: url).capture.flows.first)
        XCTAssertEqual(reopened.ruleDecisions?.request, mock)
        XCTAssertNil(reopened.simulationEvidence)
        XCTAssertNil(reopened.simulationAttempt)
        XCTAssertNil(reopened.anyAppSimulationSession)
        XCTAssertFalse(reopened.canSeedSimulation(in: session))
    }

    func testShapingCanBeCancelledWithTheSameSettingsAndWinner() throws {
        let store = FlowStore()
        store.begin(session)
        let shaping = NetworkSimulation(mode: .shape, uploadBytesPerSecond: 65_536)
        let replacement = NetworkSimulation(mode: .shape, uploadBytesPerSecond: 131_072)
        store.apply([.event(request()), .event(event(.request, outcome: .simulated, settings: shaping))], from: session)
        store.apply([.event(event(.request, outcome: .cancelled, settings: replacement))], from: session)
        XCTAssertEqual(store.flows["one"]?.ruleDecisions?.request?.outcome, .simulated)
        store.apply([.event(event(.request, outcome: .cancelled, settings: shaping, id: UUID()))], from: session)
        XCTAssertEqual(store.flows["one"]?.ruleDecisions?.request?.outcome, .simulated)
        store.apply([.event(event(.request, outcome: .cancelled, settings: shaping))], from: session)
        store.apply([.event(event(.response, outcome: .simulated, settings: shaping, status: 201))], from: session)
        XCTAssertEqual(store.flows["one"]?.ruleDecisions?.request?.outcome, .cancelled)
        XCTAssertEqual(store.flows["one"]?.simulationEvidence, shaping)
        XCTAssertEqual(store.flows["one"]?.status, 201)

        store.begin(session)
        store.apply([.event(request()), .event(event(.request, outcome: .simulated, settings: shaping)),
                     .event(event(.error, outcome: .unavailable, settings: shaping))], from: session)
        XCTAssertEqual(store.flows["one"]?.ruleDecisions?.request?.outcome, .unavailable)
        XCTAssertEqual(store.flows["one"]?.simulationEvidence, shaping)
    }

    func testOnlyKnownEventEvidenceAndProvenanceAreAccepted() throws {
        let settings = NetworkSimulation(mode: .offline)
        let good = event(.response, outcome: .offline, settings: settings, status: 503)
        XCTAssertEqual(good.observedRuleDecision?.outcome, .offline)
        XCTAssertNil(event(.response, outcome: .offline, settings: settings, status: 200).observedRuleDecision)
        XCTAssertNil(event(.request, outcome: .offline, settings: settings).observedRuleDecision)
        XCTAssertNil(event(.response, outcome: .dropped, settings: .init(mode: .drop), status: 503).observedRuleDecision)
        XCTAssertNil(event(.error, outcome: .timedOut, settings: settings).observedRuleDecision)
        let decoder = JSONDecoder()
        let encoded = try JSONEncoder().encode(good)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for invalid in [
            ["mode": "offline", "profile": "private name"],
            ["mode": "offline", "timeoutMs": 20],
            ["mode": "shape", "latencyMs": -1],
        ] {
            json["simulationEvidence"] = invalid
            let decoded = try decoder.decode(FlowEvent.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertTrue(decoded.isValid)
            XCTAssertNil(decoded.observedRuleDecision)
            XCTAssertEqual(decoded.status, 503)
        }

        let store = FlowStore()
        store.begin(session)
        var ineligible = request()
        ineligible.anyAppSimulationEligible = nil
        store.apply([.event(ineligible), .event(good)], from: session, allowsRuleDecisions: false)
        XCTAssertFalse(try XCTUnwrap(store.flows["one"]).canSeedSimulation(in: session))
        XCTAssertNil(store.flows["one"]?.simulationEvidence)
        XCTAssertNil(store.flows["one"]?.ruleDecisions)
    }

    func testLimitedEvidenceRequiresAnAttemptThatMatchesTheOutcome() throws {
        let settings = NetworkSimulation(mode: .offline, attemptLimit: 3)
        let good = event(.response, outcome: .offline, settings: settings, status: 503, attempt: 3)
        XCTAssertEqual(good.observedRuleDecision?.outcome, .offline)
        for invalid in [nil, 0, -1, 4, 1001] as [Int?] {
            XCTAssertNil(event(.response, outcome: .offline, settings: settings, status: 503, attempt: invalid).observedRuleDecision)
        }
        for outcome in [RuleDecision.Outcome.cancelled, .unavailable] {
            XCTAssertEqual(event(.error, outcome: outcome, settings: settings, attempt: 1).observedRuleDecision?.outcome, outcome)
            XCTAssertNil(event(.error, outcome: outcome, settings: settings, attempt: 4).observedRuleDecision)
        }
        XCTAssertEqual(event(.response, outcome: .passedThrough, settings: settings, status: 503, attempt: 4).observedRuleDecision?.outcome, .passedThrough)
        XCTAssertEqual(event(.error, outcome: .passedThrough, settings: settings, attempt: 4).observedRuleDecision?.outcome, .passedThrough)
        XCTAssertNil(event(.request, outcome: .passedThrough, settings: settings, attempt: 3).observedRuleDecision)
        XCTAssertNil(event(.request, outcome: .passedThrough, settings: settings, attempt: 5).observedRuleDecision)
        XCTAssertNil(event(.request, outcome: .passedThrough, settings: .init(mode: .offline)).observedRuleDecision)
        XCTAssertNil(event(.response, outcome: .offline, settings: .init(mode: .offline), status: 503, attempt: 1).observedRuleDecision)

        // A malformed optional attempt suppresses attribution alone; the traffic stays usable.
        let data = try JSONEncoder().encode(good)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["simulationAttempt"] as? Int, 3)
        for invalid in [true, "3", NSNull(), ["private": 3], 3.5] as [Any] {
            json["simulationAttempt"] = invalid
            let decoded = try JSONDecoder().decode(FlowEvent.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertTrue(decoded.isValid)
            XCTAssertNil(decoded.observedRuleDecision)
            XCTAssertEqual(decoded.status, 503)
        }

        let unlimited = event(.response, outcome: .offline, settings: .init(mode: .offline), status: 503)
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unlimited)) as? [String: Any])
        XCTAssertNil(json["simulationAttempt"])
        XCTAssertEqual(try JSONDecoder().decode(FlowEvent.self, from: JSONSerialization.data(withJSONObject: json))
            .observedRuleDecision?.outcome, .offline)
        for damaged in [NSNull(), "3", true] as [Any] {
            json["simulationAttempt"] = damaged
            let decoded = try JSONDecoder().decode(FlowEvent.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertTrue(decoded.isValid)
            XCTAssertNil(decoded.observedRuleDecision)
        }
    }

    func testLimitedAttributionAndPassedThroughStatusRemainLiveOnly() throws {
        let store = FlowStore()
        let settings = NetworkSimulation(mode: .offline, attemptLimit: 3)
        store.begin(session)
        store.apply([.event(request()), .event(event(.response, outcome: .offline, settings: settings, status: 503, attempt: 2))], from: session)
        var flow = try XCTUnwrap(store.flows["one"])
        XCTAssertEqual(flow.simulationAttempt, 2)
        XCTAssertEqual(flow.simulationEvidence, settings)
        XCTAssertTrue(try XCTUnwrap(store.rows["one"]?.simulationDetail).contains("Attempt 2 of 3"))
        XCTAssertFalse(flow.recordRuleDecision(event(.error, outcome: .cancelled, settings: settings, attempt: 1)))
        XCTAssertEqual(flow.simulationAttempt, 2)
        XCTAssertEqual(flow.ruleDecisions?.request?.outcome, .offline)

        store.begin(session)
        store.apply([.event(request()), .event(event(.request, outcome: .passedThrough, settings: settings, attempt: 4)),
                     .event(event(.response, outcome: .passedThrough, settings: settings, status: 502, attempt: 4))], from: session)
        flow = try XCTUnwrap(store.flows["one"])
        XCTAssertEqual(flow.status, 502)
        XCTAssertEqual(flow.ruleDecisions?.request?.outcome, .passedThrough)
        XCTAssertEqual(flow.simulationAttempt, 4)
        let row = try XCTUnwrap(store.rows["one"])
        XCTAssertTrue(try XCTUnwrap(row.simulationDetail).contains("simulation skipped"))
        XCTAssertTrue(row.accessibilityName.contains("passed through"))
        XCTAssertFalse(flow.recordRuleDecision(event(.response, outcome: .offline, settings: settings, status: 503, attempt: 3)))

        let capture = store.snapshot()
        let saved = try XCTUnwrap(capture.flows.first)
        XCTAssertNil(saved.ruleDecisions)
        XCTAssertNil(saved.simulationEvidence)
        XCTAssertNil(saved.simulationAttempt)
        XCTAssertEqual(saved.status, 502)
        let data = try JSONEncoder().encode(capture)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("simulationAttempt"))
        XCTAssertFalse(json.contains("attemptLimit"))
        XCTAssertFalse(json.contains("passedThrough"))
    }

    private func documentVersion(_ snapshot: SavedMockBodyStore.Snapshot) throws -> Int {
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any])
        return try XCTUnwrap(document["version"] as? Int)
    }

    private func request() -> FlowEvent {
        .init(sessionID: session, type: .request, flowID: "one", method: "GET", url: target, started: 1,
              anyAppSimulationEligible: true)
    }

    private func event(_ kind: FlowEvent.Kind, outcome: RuleDecision.Outcome, settings: NetworkSimulation,
                       id: UUID? = nil, status: Int? = nil, attempt: Int? = nil) -> FlowEvent {
        let decision = RuleDecision(id: id ?? ruleID, scope: .anyApp, match: .hostPrefix,
                                    action: .simulation, phase: .request, outcome: outcome)
        return .init(sessionID: session, type: kind, flowID: "one", ended: kind == .request ? nil : 2,
                     status: status, reason: kind == .error ? "Network simulation timed out" : nil,
                     ruleDecision: .init(decision), simulationEvidence: .init(settings),
                     simulationAttempt: attempt.map(NetworkSimulation.AttemptField.init))
    }
}
