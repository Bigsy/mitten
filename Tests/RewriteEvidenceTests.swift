import XCTest
@testable import Mitten

@MainActor
final class RewriteEvidenceTests: XCTestCase {
    private let session = "rewrites"
    private let secret = "private-before-rewrite"
    private let id = UUID()

    private func frame(_ phase: PausePhase, outcome: RuleDecision.Outcome = .rewritten,
                       before: String? = nil, after: String? = nil, reason: String? = nil) -> FlowEvent {
        let decision = RuleDecision(id: id, scope: .anyApp, match: .exactURL, action: .rewrite,
                                    phase: phase, outcome: outcome)
        let evidence = RewriteEvidence(phase: phase, kind: .header, name: "X-Parcel",
                                       before: before, after: after, reason: reason)
        let message = MessageSnapshot(headers: after.map { [Header("X-Parcel", $0)] } ?? [])
        return FlowEvent(sessionID: session, type: phase == .request ? .request : .response, flowID: "parcel",
                         method: "GET", url: "https://parcel.test/order", status: phase == .response ? 200 : nil,
                         request: phase == .request ? message : nil, response: phase == .response ? message : nil,
                         ruleDecision: .init(decision), rewriteEvidence: .init(evidence))
    }

    func testRewriteWireEvidenceIsLiveOnlyAndFinalFieldsSurviveSaving() throws {
        for phase in [PausePhase.request, .response] {
            let store = FlowStore()
            store.begin(session)
            let event = frame(phase, before: secret, after: "express")
            var reader = FrameReader()
            let frames = reader.feed(try JSONEncoder().encode(event) + Data([10]))
            store.apply(frames, from: session)
            store.selectedID = "parcel"
            let flow = try XCTUnwrap(store.selected)
            let evidence = try XCTUnwrap(flow.rewriteEvidence)
            XCTAssertEqual(evidence.before, secret)
            XCTAssertEqual(evidence.after, "express")
            XCTAssertEqual(store.previewBytes, evidence.size)
            XCTAssertEqual(store.rows[flow.id]?.ruleDecision?.outcome, .rewritten)
            XCTAssertFalse(try String(decoding: JSONEncoder().encode(flow), as: UTF8.self).contains(secret))
            for include in [true, false] {
                let file = try store.captureSnapshot(includingBodies: include).capture
                let retained = try XCTUnwrap(file.flows.first)
                XCTAssertNil(retained.rewriteEvidence)
                XCTAssertEqual(retained.ruleDecisions, flow.ruleDecisions)
                let message = phase == .request ? retained.request : retained.response
                XCTAssertEqual(message.headers, [Header("X-Parcel", "express")])
                try file.validate()
            }
            let dir = try makeTemporaryDirectory()
            let har = dir.appendingPathComponent("parcel.har")
            try HARExport(flows: [flow]).write(to: har)
            XCTAssertFalse(try String(contentsOf: har, encoding: .utf8).contains(secret))
        }
    }

    func testDecisionIsBoundToEventPhaseAndAllowedSession() throws {
        let store = FlowStore()
        store.begin(session)
        var request = frame(.request, before: secret, after: "express")
        request.ruleDecision = frame(.response).ruleDecision
        XCTAssertNil(request.observedRuleDecision)
        store.apply([.event(request)], from: session)
        XCTAssertNil(store.flows["parcel"]?.rewriteEvidence)
        store.apply([.event(frame(.request, before: secret, after: "express"))], from: session, allowsRuleDecisions: false)
        XCTAssertNil(store.flows["parcel"]?.ruleDecisions)
        XCTAssertNil(store.flows["parcel"]?.rewriteEvidence)
        let skip = frame(.response, outcome: .skipped, reason: "ambiguousTarget")
        store.apply([.event(skip)], from: session)
        XCTAssertEqual(store.flows["parcel"]?.rewriteEvidence?.reason, "ambiguousTarget")
        store.apply([.event(frame(.response, before: secret, after: "retry"))], from: session)
        XCTAssertEqual(store.flows["parcel"]?.ruleDecisions?.response?.outcome, .skipped)
        XCTAssertNil(store.flows["parcel"]?.rewriteEvidence?.before)
    }

    func testEvidenceNeverEscapesThePreviewBudgetOrEvictionFence() throws {
        let store = FlowStore(rowLimit: 1, previewLimit: 20)
        store.begin(session)
        let event = frame(.response, before: secret, after: "express")
        store.apply([.event(event)], from: session)
        XCTAssertNil(store.flows["parcel"]?.rewriteEvidence)
        XCTAssertEqual(store.flows["parcel"]?.ruleDecisions?.response?.outcome, .rewritten)
        XCTAssertEqual(store.previewBytes, 0)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "next", method: "GET",
                                  url: "https://parcel.test/next")), .event(event)], from: session)
        XCTAssertNil(store.flows["parcel"])
        store.apply([.event(event)], from: session)
        XCTAssertNil(store.flows["parcel"])
        XCTAssertEqual(store.previewBytes, 0)
    }

    func testMalformedEvidenceDoesNotLoseTheExchangeOrCreateAChange() throws {
        let original = frame(.request, before: secret, after: "express")
        var dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        for field: Any in [42, ["phase": "response", "kind": "json", "name": "/a", "after": "1"],
                           ["phase": "request", "kind": "header", "name": "X-Parcel", "reason": "unsupported"],
                           ["phase": "request", "kind": "header", "name": "X-Parcel",
                            "before": String(repeating: "a", count: BodyPreview.limit + 1)]] {
            dictionary["rewriteEvidence"] = field
            let bytes = try JSONSerialization.data(withJSONObject: dictionary)
            var reader = FrameReader()
            let store = FlowStore()
            store.begin(session)
            store.apply(reader.feed(bytes + Data([10])), from: session)
            XCTAssertEqual(store.flows["parcel"]?.ruleDecisions?.request?.action, .rewrite)
            XCTAssertNil(store.flows["parcel"]?.rewriteEvidence)
        }
    }
}
