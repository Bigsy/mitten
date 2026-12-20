import XCTest
@testable import Mitten

@MainActor
final class RuleGroupPresentationTests: XCTestCase {
    private func rule(enabled: Bool) -> SavedRule {
        var rule = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://api.parcel.test/v1/orders"),
                             action: .simulation(NetworkSimulationPreset.offline.simulation))
        rule.enabled = enabled
        return rule
    }

    func testNewMembershipChecklistSeedsEnabledIntentAndPermitsEmptySelection() throws {
        let enabled = rule(enabled: true)
        let disabled = rule(enabled: false)
        var draft = RuleGroupMembershipDraft(group: nil, rules: [enabled, disabled], groups: [])
        XCTAssertTrue(draft.isNew)
        XCTAssertEqual(draft.memberIDs, [enabled.id])
        XCTAssertEqual(draft.rules.map(\.id), [enabled.id, disabled.id])
        XCTAssertThrowsError(try draft.savedGroup())
        draft.name = "  Healthy  "
        draft.memberIDs.removeAll()
        let group = try draft.savedGroup()
        XCTAssertEqual(group.name, "Healthy")
        XCTAssertTrue(group.memberIDs.isEmpty)
        XCTAssertEqual(group.id, draft.groupID)

        var empty = RuleGroupMembershipDraft(group: nil, rules: [], groups: [])
        empty.name = "No rules"
        XCTAssertTrue(try empty.savedGroup().memberIDs.isEmpty)
    }

    func testMembershipEditorKeepsDeletedIDsVisibleUntilDeselectedAndChecksNames() throws {
        let current = rule(enabled: false)
        let missing = UUID()
        let group = SavedRuleGroup(name: "Failing", memberIDs: [current.id, missing])
        let other = SavedRuleGroup(name: "Healthy", memberIDs: [])
        var draft = RuleGroupMembershipDraft(group: group, rules: [current], groups: [group, other])
        XCTAssertFalse(draft.isNew)
        XCTAssertEqual(draft.missingIDs, [missing])
        XCTAssertEqual(draft.memberIDs, group.memberIDs)
        XCTAssertThrowsError(try draft.savedGroup())
        draft.memberIDs.remove(missing)
        XCTAssertEqual(draft.missingIDs, [missing], "Keep the stale checklist row until the editor closes")
        XCTAssertEqual(try draft.savedGroup(), SavedRuleGroup(id: group.id, name: group.name, memberIDs: [current.id]))
        draft.name = "  HEALTHY  "
        XCTAssertThrowsError(try draft.savedGroup())
    }

    func testPatternForwardingReviewDisplaysLongEscapedValuesAndEffectiveDefaultPorts() throws {
        let matchPath = "/v1/" + String(repeating: "import%2F", count: 100) + "*"
        let destinationPath = "/preview/" + String(repeating: "label%3F%23%25%2f", count: 100)
        let origin = try XCTUnwrap(MapRemoteOrigin("http://warehouse.example.test"))
        let path = try XCTUnwrap(MapRemotePath(destinationPath))
        let rule = SavedRule(anyAppMatch: .pattern(host: "*.parcel.test", path: matchPath),
                             action: .mapRemote(origin: origin, destinationPath: path))
        let details = try XCTUnwrap(RuleGroupForwardingDetails(rule: rule, appTitle: "Any App"))
        XCTAssertEqual(details.scope, "Any App")
        XCTAssertEqual(details.method, "Any method (except CONNECT)")
        XCTAssertEqual(details.scheme, "http or https")
        XCTAssertEqual(details.host, "*.parcel.test")
        XCTAssertTrue(details.wildcardHost)
        XCTAssertEqual(details.port, "80 (http), 443 (https) — scheme defaults")
        XCTAssertEqual(details.path, matchPath)
        XCTAssertTrue(details.prefixPath)
        XCTAssertEqual(details.destination, "http://warehouse.example.test:80")
        XCTAssertEqual(details.destinationPath, destinationPath)
        XCTAssertTrue(details.downgradesHTTPS)
        XCTAssertFalse(details.localhost)
    }

    func testForwardingReviewPreservesFullExecutableAndLocalhostGrantScope() throws {
        let origin = try XCTUnwrap(MapRemoteOrigin("https://dev.example.test:8443"))
        let action = SavedRule.Action.mapRemote(origin: origin)
        let executable = "/Applications/Parcel Delivery and Warehouse Management.app/Contents/MacOS/Parcel Development Preview"
        let appRule = SavedRule(executablePath: executable,
                                match: .pattern(method: "POST", scheme: .https, host: "api.parcel.test", path: "/v1/item"),
                                action: action)
        let app = try XCTUnwrap(RuleGroupForwardingDetails(rule: appRule, appTitle: executable))
        XCTAssertEqual(app.scope, "Verified executable\n\(executable)")
        XCTAssertEqual(app.method, "POST")
        XCTAssertEqual(app.port, "443 (scheme default)")
        XCTAssertEqual(app.destination, "https://dev.example.test:8443")
        XCTAssertEqual(app.destinationPath, "Preserve the original escaped path")
        XCTAssertFalse(app.prefixPath)
        XCTAssertFalse(app.downgradesHTTPS)
        XCTAssertFalse(app.localhost)

        let localhost = SavedRule(app: "bundle:com.example.Parcel", localhostPort: 31005,
                                  match: .pattern(scheme: .http, host: "localhost", port: 31005, path: "/*"), action: action)
        let local = try XCTUnwrap(RuleGroupForwardingDetails(rule: localhost, appTitle: "Parcel"))
        XCTAssertEqual(local.scope, "Parcel\nbundle:com.example.Parcel\nApproved localhost port 31005")
        XCTAssertEqual(local.port, "31005")
        XCTAssertTrue(local.localhost)
        XCTAssertFalse(local.downgradesHTTPS)
    }

    func testForwardingReviewEscapesControlCharactersFromCapturedFields() throws {
        let rule = SavedRule(executablePath: "/tmp/Parcel\nHelper",
                             match: .pattern(host: "api.parcel.test", path: "/orders/\u{202E}abc*"),
                             action: .mapRemote(origin: try XCTUnwrap(MapRemoteOrigin("https://staging.test"))))
        let details = try XCTUnwrap(RuleGroupForwardingDetails(rule: rule, appTitle: "Parcel"))
        XCTAssertEqual(details.scope, "Verified executable\n/tmp/Parcel\\u000AHelper")
        XCTAssertEqual(details.path, "/orders/\\u202Eabc*")
        XCTAssertEqual(MapRemoteDraft(app: nil, appTitle: "Any App", port: nil, match: rule.match,
                                     executablePath: rule.executablePath).scopeDescription, "/tmp/Parcel\\u000AHelper")
    }

    func testApprovalEscapesFormatSeparatorsAndLiteralBackslashesDistinctly() throws {
        let value = "a\u{061C}b\u{2028}c\u{2029}d\u{200D}e"
        let expected = #"a\u061Cb\u2028c\u2029d\u200De"#
        XCTAssertEqual(MapRemoteDraft.reviewText(value), expected)
        XCTAssertNotEqual(MapRemoteDraft.reviewText(value), MapRemoteDraft.reviewText(expected))
        XCTAssertEqual(MapRemoteDraft.reviewText(#"\u202E"#), #"\\u202E"#)
        let rule = SavedRule(executablePath: "/tmp/" + value,
                             match: .pattern(host: "api.parcel.test", path: "/" + value),
                             action: .mapRemote(origin: try XCTUnwrap(MapRemoteOrigin("https://staging.test"))))
        let details = try XCTUnwrap(RuleGroupForwardingDetails(rule: rule, appTitle: "Parcel"))
        XCTAssertEqual(details.scope, "Verified executable\n/tmp/" + expected)
        XCTAssertEqual(details.path, "/" + expected)
    }

    func testOnlyPatternMapsHaveForwardingApprovalDetails() {
        let origin = MapRemoteOrigin("https://dev.example.test")!
        let exact = SavedRule(anyAppMatch: .exact(method: "GET", url: "https://api.parcel.test/v1/orders"),
                              action: .mapRemote(origin: origin))
        XCTAssertNil(RuleGroupForwardingDetails(rule: exact, appTitle: "Any App"))
        XCTAssertNil(RuleGroupForwardingDetails(rule: rule(enabled: true), appTitle: "Any App"))
    }
}
