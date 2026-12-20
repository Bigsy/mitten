import XCTest
@testable import Mitten

@MainActor
final class ConditionalEditorTests: XCTestCase {
    private let url = "https://api.parcel.test/graphql"
    private let executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    private let json = RuleConditions(mode: .all, items: [
        .init(source: .json, name: "$.operationName", comparison: .equals, value: "ShipOrder")
    ])
    private let headers = RuleConditions(mode: .any, items: [
        .init(source: .header, name: "Authorization", comparison: .missing, value: nil),
        .init(source: .query, name: "region", comparison: .equals, value: "EU")
    ])
    private let invalid = RuleConditions(mode: .all, items: [])

    func testMockDraftKeepsConditionsAndDevelopmentScopeDuringEdits() throws {
        let rule = SavedRule(app: "bundle:parcel", localhostPort: 31005,
                             match: .exact(method: "POST", url: url),
                             action: .mock(reply: .init(status: 200, headers: [], body: "OK")), conditions: json)
        var draft = try SavedMockDraft(rule: rule, appTitle: "Parcel")
        XCTAssertEqual(draft.conditions, json)
        draft.status = "201"
        draft.target.url += "?preview=1"
        let updated = try draft.savedRule()
        XCTAssertEqual(updated.conditions, json)
        XCTAssertEqual(updated.id, rule.id)
        XCTAssertEqual(updated.app, rule.app)
        XCTAssertEqual(updated.localhostPort, rule.localhostPort)
        XCTAssertEqual(updated.action.mockReply?.status, 201)
        XCTAssertTrue(updated.match.matchesExactly(method: "POST", url: url + "?preview=1"))

        draft.conditions = invalid
        XCTAssertThrowsError(try draft.savedRule())
        draft.conditions = nil
        XCTAssertNil(try draft.savedRule().conditions)
    }

    func testUnconditionalMockDraftCanAddConditions() throws {
        let rule = SavedRule(anyAppMatch: .exact(method: "POST", url: url),
                             action: .mock(reply: .init(status: 200, headers: [], body: "OK")))
        var draft = try SavedMockDraft(rule: rule, appTitle: "Any App")
        XCTAssertNil(draft.conditions)
        draft.conditions = headers
        XCTAssertEqual(try draft.savedRule().conditions, headers)
    }

    func testBreakpointDraftKeepsConditionsWhenChangingPhaseAndTarget() throws {
        let rule = SavedRule(app: "bundle:parcel", localhostPort: 31005,
                             match: .exact(method: "POST", url: url),
                             action: .breakpoint(phases: [.request]), conditions: json)
        var draft = BreakpointRuleDraft(rule: rule)
        XCTAssertEqual(draft.conditions, json)
        draft.request = false
        draft.response = true
        draft.target.isPattern = true
        let updated = try draft.savedRule()
        XCTAssertEqual(updated.conditions, json)
        XCTAssertEqual(updated.id, rule.id)
        XCTAssertEqual(updated.app, rule.app)
        XCTAssertEqual(updated.localhostPort, rule.localhostPort)
        guard case .breakpoint(let phases) = updated.action else { return XCTFail("Expected breakpoint.") }
        XCTAssertEqual(phases, [.response])
        XCTAssertTrue(updated.match.matches(method: "POST", url: url + "?preview=1"))

        draft.conditions = invalid
        XCTAssertThrowsError(try draft.savedRule())
        draft.conditions = nil
        XCTAssertNil(try draft.savedRule().conditions)
        draft.response = false
        XCTAssertThrowsError(try draft.savedRule())
    }

    func testNewWebBreakpointCanAddConditions() throws {
        let rule = SavedRule(anyAppMatch: .exact(method: "POST", url: url),
                             action: .breakpoint(phases: [.request, .response]))
        var draft = BreakpointRuleDraft(rule: rule)
        XCTAssertNil(draft.conditions)
        draft.conditions = headers
        let updated = try draft.savedRule()
        XCTAssertTrue(updated.isAnyApp)
        XCTAssertEqual(updated.conditions, headers)
    }

    func testRewriteDraftPreservesConditionsAcrossScopeAndOperationEdits() throws {
        let match = SavedRule.Match.exact(method: "POST", url: url)
        let edit = RewriteEdit(phase: .request, kind: .header, name: "X-Parcel-Mode", value: "test", remove: false)
        let rule = SavedRule(executablePath: executable, match: match, action: .rewrite(edit), conditions: json)
        var draft = try XCTUnwrap(RewriteRuleDraft(rule: rule, sample: nil))
        XCTAssertEqual(draft.conditions, json)

        let response = RewriteEdit(phase: .response, kind: .status, name: "", value: "503", remove: false)
        let updated = try XCTUnwrap(draft.savedRule(executable: false, match: match, edit: response, enabled: false))
        XCTAssertEqual(updated.id, rule.id)
        XCTAssertTrue(updated.isAnyApp)
        XCTAssertEqual(updated.conditions, json)
        XCTAssertNoThrow(try updated.validateConditions())
        guard case .rewrite(let updatedEdit) = updated.action else { return XCTFail("Expected rewrite.") }
        XCTAssertEqual(updatedEdit, response)

        draft.conditions = nil
        let cleared = try XCTUnwrap(draft.savedRule(executable: true, match: match, edit: edit, enabled: false))
        XCTAssertNil(cleared.conditions)
    }

    func testNewRewriteCanAddConditions() throws {
        let store = FlowStore()
        let flow = TrafficFlow(id: "order", method: "POST", url: url)
        let sample = RewriteRuleDraft.Sample(flow: flow, in: store)
        let match = SavedRule.Match.exact(method: "POST", url: url)
        let edit = RewriteEdit(phase: .request, kind: .header, name: "X-Parcel-Mode", value: "test", remove: false)
        var draft = RewriteRuleDraft(sample: sample, match: match, edit: edit)
        XCTAssertNil(draft.conditions)
        draft.conditions = headers
        XCTAssertEqual(draft.savedRule(executable: false, match: match, edit: edit, enabled: false)?.conditions, headers)
    }

    func testSimulationKeepsConditionsWhenModeAndMatchChange() throws {
        let rule = SavedRule(anyAppMatch: .exact(method: "POST", url: url),
                             action: .simulation(.init(mode: .shape, latencyMs: 200)), conditions: json)
        var draft = try XCTUnwrap(NetworkSimulationDraft(rule: rule))
        XCTAssertEqual(draft.conditions, json)
        XCTAssertTrue(draft.allowsJSONConditions)

        draft.selectMatch(.host)
        draft.settings.upload = "4096"
        XCTAssertFalse(draft.allowsJSONConditions)
        XCTAssertTrue(draft.hasUnsupportedJSONConditions)
        XCTAssertThrowsError(try draft.savedRule())
        XCTAssertEqual(draft.conditions, json)

        draft.settings.mode = .offline
        XCTAssertTrue(draft.allowsJSONConditions)
        XCTAssertFalse(draft.hasUnsupportedJSONConditions)
        let updated = try draft.savedRule()
        XCTAssertEqual(updated.conditions, json)
        XCTAssertEqual(updated.id, rule.id)
        XCTAssertTrue(updated.match.matches(method: "GET", url: "https://api.parcel.test/orders"))

        draft.settings.mode = .shape
        draft.conditions = headers
        XCTAssertFalse(draft.hasUnsupportedJSONConditions)
        XCTAssertEqual(try draft.savedRule().conditions, headers)
        draft.conditions = invalid
        XCTAssertThrowsError(try draft.savedRule())
        draft.conditions = nil
        XCTAssertNil(try draft.savedRule().conditions)
    }

    func testNewSimulationCanAddHeaderConditionsWithUploadShaping() throws {
        var draft = NetworkSimulationDraft()
        draft.patternTarget.host = "api.parcel.test"
        XCTAssertNil(draft.conditions)
        XCTAssertFalse(draft.allowsJSONConditions)
        draft.conditions = headers
        XCTAssertEqual(try draft.savedRule().conditions, headers)
    }
}
