import Foundation
import XCTest
@testable import Mitten

@MainActor
final class RuleConditionsTests: LiveCaptureTestCase {
    private let match = SavedRule.Match.pattern(method: "POST", host: "api.parcel.test", path: "/graphql")
    private let operationName = RuleConditions.Item(source: .json, name: "$.operationName", comparison: .equals, value: "ShipOrder")

    private func conditions(_ items: [RuleConditions.Item], mode: RuleConditions.Mode = .all) -> RuleConditions {
        .init(mode: mode, items: items)
    }

    private func document(_ snapshot: SavedMockBodyStore.Snapshot) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any])
    }

    func testConditionLimitsAndGrammar() throws {
        let valid: [RuleConditions.Item] = [
            operationName,
            .init(source: .header, name: "Authorization", comparison: .missing, value: nil),
            .init(source: .header, name: "X-Quantity", comparison: .greaterThan, value: "1.25E-10000"),
            .init(source: .query, name: "café", comparison: .notEquals, value: ""),
            .init(source: .query, name: String(repeating: "é", count: 128), comparison: .contains, value: String(repeating: "é", count: 256)),
            .init(source: .json, name: "$", comparison: .exists, value: nil),
            .init(source: .json, name: "$" + String(repeating: ".x", count: 32), comparison: .lessThan, value: "-0.0e+10000"),
            .init(source: .json, name: "$.arr[999999]._x", comparison: .equals, value: "true"),
        ]
        XCTAssertNoThrow(try conditions(valid).validate())
        XCTAssertNoThrow(try conditions(valid, mode: .any).validate())
        XCTAssertNoThrow(try RuleConditions.Item(source: .header, name: "X-Name", comparison: .equals, value: "café").validate())
        XCTAssertThrowsError(try conditions([]).validate())
        XCTAssertThrowsError(try conditions(valid + [operationName]).validate())

        let invalid: [RuleConditions.Item] = [
            .init(source: .query, name: "", comparison: .exists, value: nil),
            .init(source: .query, name: "some\u{85}name", comparison: .exists, value: nil),
            .init(source: .query, name: String(repeating: "é", count: 129), comparison: .exists, value: nil),
            .init(source: .header, name: "Bad Header", comparison: .exists, value: nil),
            .init(source: .header, name: "X-É", comparison: .exists, value: nil),
            .init(source: .header, name: "X-Name", comparison: .equals, value: "cafe\u{301}"),
            .init(source: .header, name: "X-Name", comparison: .equals, value: "\u{1F680}"),
            .init(source: .header, name: "Authorization", comparison: .missing, value: ""),
            .init(source: .query, name: "order", comparison: .exists, value: "private"),
            .init(source: .query, name: "order", comparison: .equals, value: nil),
            .init(source: .query, name: "order", comparison: .contains, value: "\n"),
            .init(source: .query, name: "order", comparison: .contains, value: String(repeating: "é", count: 257)),
        ]
        for item in invalid {
            XCTAssertThrowsError(try item.validate())
        }
        for name in [".a", "$[*]", "$['a']", "$.0abc", "$[01]", "$[-1]", "$[1000000]", "$..a", "$" + String(repeating: ".x", count: 33)] {
            XCTAssertThrowsError(try RuleConditions.Item(source: .json, name: name, comparison: .exists, value: nil).validate())
        }
        for value in ["", "NaN", "Infinity", " 1", "01", "+1", "1.", ".1", "1e", "1e10001", "1e-10001", "0x1", String(repeating: "9", count: 65)] {
            XCTAssertThrowsError(try RuleConditions.Item(source: .json, name: "$.n", comparison: .lessThan, value: value).validate())
        }
    }

    func testRestrictedActionsAndConditionValidationBeforePublication() throws {
        let body = conditions([operationName], mode: .any)
        let header = conditions([.init(source: .header, name: "Authorization", comparison: .missing, value: nil)])
        let origin = try XCTUnwrap(MapRemoteOrigin("http://localhost:41005"))
        let settings = NetworkSimulation(mode: .shape, uploadBytesPerSecond: 1024)
        var shaped = SavedRule(anyAppMatch: match, action: .simulation(settings), conditions: body)
        shaped.enabled = true
        let mapping = SavedRule(anyAppMatch: match, action: .mapRemote(origin: origin), conditions: header)
        XCTAssertThrowsError(try mapping.validateConditions())
        XCTAssertThrowsError(try shaped.validateConditions())
        let control = EngineControl(session: "conditions") { _, done in done(nil) }
        XCTAssertThrowsError(try control.prepareRules([shaped], policyRevision: 1))
        shaped.conditions = header
        XCTAssertNoThrow(try shaped.validateConditions())
        XCTAssertNoThrow(try control.prepareRules([shaped], policyRevision: 1))
        shaped.conditions = conditions([])
        XCTAssertThrowsError(try control.prepareRules([shaped], policyRevision: 1))

        let local = SavedRule(app: Self.parcel.app, localhostPort: 8080,
                              match: .exact(method: "POST", url: "http://localhost:8080/graphql"),
                              action: .breakpoint(phases: [.request, .response]), conditions: body)
        XCTAssertNoThrow(try local.validateConditions())
        let offline = SavedRule(anyAppMatch: match, action: .simulation(.init(mode: .offline)), conditions: body)
        XCTAssertNoThrow(try offline.validateConditions())
    }

    func testPersistenceVersionsAndDisabledConditionsWithGroups() throws {
        let support = try makeTemporaryDirectory(mode: 0o700).appending(path: "Mitten")
        let keys = ScratchRuleKey()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        var rule = SavedRule(anyAppMatch: match, action: .simulation(.init(mode: .offline, attemptLimit: 2)),
                             conditions: conditions([operationName]))
        rule.enabled = true
        rule.updateAttemptSeries(from: nil)
        let group = SavedRuleGroup(name: "Order failures", memberIDs: [rule.id])
        let saved = try store.save([rule], basedOn: store.bodies.load(), groups: [group])
        XCTAssertEqual(try document(saved)["version"] as? Int, 7)
        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let basis = try reopened.recover()
        XCTAssertEqual(try reopened.groups(in: basis), [group])
        var loaded = try XCTUnwrap(reopened.rules(in: basis).first)
        XCTAssertEqual(loaded.conditions, rule.conditions)
        XCTAssertFalse(loaded.enabled)
        XCTAssertNil(loaded.attemptSeries)
        let disabledSave = try reopened.save([loaded], basedOn: basis, groups: [])
        XCTAssertEqual(try document(disabledSave)["version"] as? Int, 7)

        loaded.conditions = nil
        let cleared = try reopened.save([loaded], basedOn: disabledSave, groups: [group])
        XCTAssertEqual(try document(cleared)["version"] as? Int, 6)
        let ungrouped = try reopened.save([loaded], basedOn: cleared, groups: [])
        XCTAssertEqual(try document(ungrouped)["version"] as? Int, 5)
        XCTAssertNil(try (document(ungrouped)["rules"] as? [[String: Any]])?.first?["conditions"])
    }

    func testMalformedConditionsCannotBecomeAnUnconditionalRule() throws {
        let support = try makeTemporaryDirectory(mode: 0o700).appending(path: "Mitten")
        let store = try SavedRuleStore(supportDirectory: support, keys: ScratchRuleKey())
        var rule = SavedRule(anyAppMatch: match, action: .breakpoint(phases: [.request]), conditions: conditions([operationName]))
        let saved = try store.save([rule], basedOn: store.bodies.load())
        let metadata = support.appending(path: "Rules/rules.v2.json")
        let encoded = try JSONEncoder().encode(rule)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let valid = try XCTUnwrap(record["conditions"] as? [String: Any])
        let items = try XCTUnwrap(valid["items"] as? [[String: Any]])
        let bad: [Any] = [
            NSNull(), [String: Any](), ["mode": "all", "items": [Any]()], ["mode": "unknown", "items": items],
            ["mode": "all", "items": items, "extra": true],
            ["mode": "all", "items": [["source": "header", "name": "Authorization", "comparison": "missing", "value": NSNull()]]],
            ["mode": "all", "items": [["source": "json", "name": "$.operationName", "comparison": "equals"]]],
            ["mode": "all", "items": [["source": "json", "name": "$.operationName", "comparison": "equals", "value": "ShipOrder", "extra": true]]],
        ]
        for conditions in bad {
            var changed = record
            changed["conditions"] = conditions
            XCTAssertThrowsError(try JSONDecoder().decode(SavedRule.self, from: JSONSerialization.data(withJSONObject: changed)))
            var malformed = try document(saved)
            malformed["rules"] = [changed]
            try JSONSerialization.data(withJSONObject: malformed).write(to: metadata)
            XCTAssertThrowsError(try store.bodies.load()) {
                XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
            }
        }
        // A lower version with a conditions field would be silently broadened by an older app.
        for version in 2...6 {
            var lower = try document(saved)
            lower["version"] = version
            try JSONSerialization.data(withJSONObject: lower).write(to: metadata)
            XCTAssertThrowsError(try store.bodies.load())
        }
        var missing = try document(saved)
        var noConditions = record
        noConditions["conditions"] = nil
        missing["rules"] = [noConditions]
        try JSONSerialization.data(withJSONObject: missing).write(to: metadata)
        XCTAssertThrowsError(try store.bodies.load())
        // Foundation collapses duplicate keys. Reject duplicate condition fields and a duplicate
        // root rule list even if the remaining representation passed Codable validation.
        let original = String(decoding: try XCTUnwrap(saved.data), as: UTF8.self)
        for (first, replacement) in [(#""conditions":"#, #""conditions":null,"condit\u0069ons":"#),
                                     (#""comparison":"#, #""comparison":"exists","comparison":"#),
                                     (#""rules":"#, #""rules":[],"rules":"#)] {
            let duplicate = original.replacingOccurrences(of: first, with: replacement)
            XCTAssertNotEqual(duplicate, original)
            try Data(duplicate.utf8).write(to: metadata)
            XCTAssertThrowsError(try store.bodies.load())
        }
        try XCTUnwrap(saved.data).write(to: metadata)
        rule.conditions = conditions([])
        XCTAssertThrowsError(try store.save([rule], basedOn: saved))
        XCTAssertEqual(try store.bodies.load().revision, saved.revision)
    }

    func testConfirmationAndCountedAttemptSeriesUseExactConditionBytes() throws {
        var original = SavedRule(anyAppMatch: match, action: .simulation(.init(mode: .drop, attemptLimit: 2)),
                                 conditions: conditions([.init(source: .query, name: "café", comparison: .equals, value: "café")]))
        original.enabled = true
        original.updateAttemptSeries(from: nil)
        var changed = original
        changed.updateAttemptSeries(from: original)
        XCTAssertEqual(changed.attemptSeries, original.attemptSeries)
        XCTAssertTrue(SavedRuleConfirmation(saved: changed, active: original).isCurrent)
        for item in [RuleConditions.Item(source: .query, name: "cafe\u{301}", comparison: .equals, value: "café"),
                     .init(source: .query, name: "café", comparison: .equals, value: "cafe\u{301}")] {
            changed.conditions = conditions([item])
            changed.updateAttemptSeries(from: original)
            XCTAssertNotEqual(changed.attemptSeries, original.attemptSeries)
            let status = SavedRuleConfirmation(saved: changed, active: original)
            XCTAssertFalse(status.isCurrent)
            XCTAssertTrue(status.conditionsChanged)
            XCTAssertTrue(status.attemptSeriesChanged)
            XCTAssertFalse(status.matchChanged)
            XCTAssertFalse(status.actionChanged)
        }
        changed.conditions = conditions(try XCTUnwrap(original.conditions).items, mode: .any)
        changed.updateAttemptSeries(from: original)
        XCTAssertNotEqual(changed.attemptSeries, original.attemptSeries)
        XCTAssertTrue(SavedRuleConfirmation(saved: changed, active: original).conditionsChanged)
        changed.conditions = nil
        changed.updateAttemptSeries(from: original)
        XCTAssertNotEqual(changed.attemptSeries, original.attemptSeries)
        XCTAssertTrue(SavedRuleConfirmation(saved: changed, active: original).conditionsChanged)

        let lower = RuleConditions.Item(source: .header, name: "authorization", comparison: .missing, value: nil)
        let upper = RuleConditions.Item(source: .header, name: "Authorization", comparison: .missing, value: nil)
        XCTAssertNotEqual(conditions([lower]), conditions([upper]))
        XCTAssertNotEqual(conditions([lower, operationName]), conditions([operationName, lower]))
    }

    func testConditionPublicationAcknowledgementAndGroupReview() async throws {
        let storage = temporaryRuleStore()
        let (capture, engine, id, socket) = try await liveAllApps(ruleStore: storage)
        defer { capture.stop(); _ = socket }
        var rule = SavedRule(anyAppMatch: match, action: .simulation(.init(mode: .drop, attemptLimit: 2)),
                             conditions: conditions([operationName]))
        rule.enabled = true
        try await capture.saveRule(rule)
        let first = await engine.command()
        let command = try XCTUnwrap(first)
        let record = try XCTUnwrap((command["rules"] as? [[String: Any]])?.first)
        let wireConditions = try XCTUnwrap(record["conditions"] as? [String: Any])
        XCTAssertEqual(wireConditions["mode"] as? String, "all")
        let item = try XCTUnwrap((wireConditions["items"] as? [[String: String]])?.first)
        XCTAssertEqual(item, ["source": "json", "name": "$.operationName", "comparison": "equals", "value": "ShipOrder"])
        let series = try XCTUnwrap(record["attemptSeries"] as? String)
        engine.answer(command, session: id)
        await eventually { capture.ruleStatus == .confirmed && capture.activeRules.first?.id == rule.id }
        let group = SavedRuleGroup(name: "Order failures", memberIDs: [rule.id])
        try capture.saveRuleGroup(group, basedOn: XCTUnwrap(capture.savedRuleSnapshot))
        let review = try capture.reviewRuleGroup(group.id)
        XCTAssertTrue(review.activeUpdates.isEmpty)
        XCTAssertTrue(review.blockers.isEmpty)

        rule.conditions = conditions([.init(source: .header, name: "Authorization", comparison: .missing, value: nil)])
        try await capture.saveRule(rule)
        XCTAssertThrowsError(try capture.applyRuleGroup(review.id, approvedForwarding: []))
        let active = try XCTUnwrap(capture.activeRules.first)
        let saved = try XCTUnwrap(capture.savedRules.first)
        XCTAssertTrue(SavedRuleConfirmation(saved: saved, active: active).conditionsChanged)
        XCTAssertFalse(SavedRuleConfirmation(saved: saved, active: active).isCurrent)
        let next = await engine.command()
        let replacement = try XCTUnwrap(next)
        let changed = try XCTUnwrap((replacement["rules"] as? [[String: Any]])?.first)
        XCTAssertNotEqual(changed["attemptSeries"] as? String, series)
        let predicates = try XCTUnwrap(changed["conditions"] as? [String: Any])
        let absence = try XCTUnwrap((predicates["items"] as? [[String: String]])?.first)
        XCTAssertEqual(absence, ["source": "header", "name": "Authorization", "comparison": "missing"])
        engine.answer(replacement, session: id)
        await eventually {
            capture.activeRules.first.map { SavedRuleConfirmation(saved: saved, active: $0).isCurrent } == true
        }
        let fresh = try capture.reviewRuleGroup(group.id)
        XCTAssertTrue(fresh.activeUpdates.isEmpty)
        XCTAssertTrue(fresh.unconfirmed.isEmpty)
        XCTAssertTrue(fresh.blockers.isEmpty)
    }
}
