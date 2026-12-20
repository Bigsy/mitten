import XCTest
@testable import Mitten

@MainActor
final class RewriteRuleDraftTests: XCTestCase {
    private let url = "https://api.parcel.test/v1/orders?mode=standard"
    private let executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    private let edit = RewriteEdit(phase: .request, kind: .query, name: "mode", value: "express", remove: false)

    func testNewRuleStartsDisabledAndUsesVerifiedExecutable() throws {
        let store = FlowStore()
        store.begin("capture")
        let flow = TrafficFlow(id: "order", method: "POST", url: url,
                               ruleExecutable: .init(session: "capture", path: executable))
        let sample = RewriteRuleDraft.Sample(flow: flow, in: store)
        let match = SavedRule.Match.exact(method: "POST", url: url)
        let draft = RewriteRuleDraft(sample: sample, match: match, edit: edit)
        XCTAssertTrue(draft.isNew)
        XCTAssertFalse(draft.rule.enabled)
        XCTAssertEqual(draft.rule.executablePath, executable)
        XCTAssertTrue(sample.matches(draft.rule))

        let broader = try XCTUnwrap(draft.savedRule(executable: false, match: match, edit: edit, enabled: false))
        XCTAssertTrue(broader.isAnyApp)
        XCTAssertTrue(sample.matches(broader))
        XCTAssertEqual(broader.id, draft.id)
    }

    func testEditingPreservesIdentityAndRejectsAnUnverifiedSampleForTheExecutableScope() throws {
        let store = FlowStore()
        store.begin("current-capture")
        let flow = TrafficFlow(id: "order", method: "POST", url: url,
                               ruleExecutable: .init(session: "previous-capture", path: executable))
        let sample = RewriteRuleDraft.Sample(flow: flow, in: store)
        let match = SavedRule.Match.exact(method: "POST", url: url)
        var original = SavedRule(executablePath: executable, match: match, action: .rewrite(edit))
        original.enabled = true

        let draft = try XCTUnwrap(RewriteRuleDraft(rule: original, sample: sample))
        XCTAssertFalse(draft.isNew)
        XCTAssertTrue(draft.rule.enabled)
        XCTAssertFalse(sample.matches(draft.rule))
        var updatedEdit = edit
        updatedEdit.value = "economy"
        let saved = try XCTUnwrap(draft.savedRule(executable: true, match: match, edit: updatedEdit, enabled: false))
        XCTAssertEqual(saved.id, original.id)
        XCTAssertEqual(saved.executablePath, executable)
        XCTAssertFalse(saved.enabled)
        XCTAssertTrue(SavedRuleConfirmation(saved: saved, active: original).actionChanged)

        let anyApp = RewriteRuleDraft(sample: sample, match: match, edit: edit)
        XCTAssertTrue(anyApp.rule.isAnyApp)
        XCTAssertNil(anyApp.savedRule(executable: true, match: match, edit: edit, enabled: false))
    }

    func testStreamWithoutAnInterimPreviewNeedsPositivePhaseEvidence() throws {
        let store = FlowStore()
        store.begin("active")
        var flow = TrafficFlow(id: "order", method: "POST", url: url, status: 200,
                               request: .init(headers: [], body: .init(kind: .empty)),
                               response: .init(headers: [], body: .init(kind: .unavailable)),
                               anyAppRuleSession: "active")
        let status = RewriteEdit(phase: .response, kind: .status, name: "", value: "403", remove: false)
        let sample = RewriteRuleDraft.Sample(flow: flow, in: store)
        XCTAssertEqual(try sample.preview(edit), .change(before: "=standard", after: "=express"))
        guard case .unavailable = try sample.preview(status) else { return XCTFail("Unproven response") }
        flow.anyAppResponseBreakpointSession = "different"
        guard case .unavailable = try RewriteRuleDraft.Sample(flow: flow, in: store).preview(status) else {
            return XCTFail("Stale capture evidence")
        }
        flow.anyAppResponseBreakpointSession = "active"
        XCTAssertEqual(try RewriteRuleDraft.Sample(flow: flow, in: store).preview(status),
                       .change(before: "200", after: "403"))
    }

    func testPreviewDoesNotUseAnExampleOutsideTheTarget() throws {
        let store = FlowStore()
        let sample = RewriteRuleDraft.Sample(flow: TrafficFlow(id: "order", method: "POST", url: url), in: store)
        let pattern = SavedRule.Match.pattern(method: "POST", scheme: .https, host: "api.parcel.test", path: "/v1/*")
        let draft = RewriteRuleDraft(sample: sample, match: pattern, edit: edit)
        XCTAssertTrue(sample.matches(draft.rule))
        let differentMethod = SavedRule.Match.exact(method: "GET", url: url)
        let saved = try XCTUnwrap(draft.savedRule(executable: false, match: differentMethod, edit: edit, enabled: false))
        XCTAssertFalse(sample.matches(saved))
    }
}
