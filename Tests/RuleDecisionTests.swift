import Foundation
import XCTest
@testable import Mitten

@MainActor
final class RuleDecisionTests: XCTestCase {
    private let session = "active"
    private let uid = UUID(uuidString: "0DEFF370-5525-4FB7-BE29-9F4298DE7678")!
    private let other = UUID(uuidString: "B216FD3C-6900-441A-9D0D-A3C4E9F3AB75")!
    private let url = "https://api.parcel.test/v1/orders"
    private let responseHoldDecisionJSON =
        #"{"id":"0DEFF370-5525-4FB7-BE29-9F4298DE7678","scope":"anyApp","match":"exactURL","action":"breakpoint","phase":"response","outcome":"held"}"#

    func testExplanationDecisionVocabularyMatchesEveryRetainedCombination() throws {
        XCTAssertEqual(Set(CLIExplanation.Outcome.allCases.map(\.rawValue)),
                       Set(RuleDecision.Outcome.allCases.map(\.rawValue)).subtracting(["simulated", "offline", "dropped", "cancelled", "passedThrough"]))
        for phase in CLIExplanation.Phase.allCases {
            for action in CLIExplanation.Action.allCases {
                for outcome in CLIExplanation.Outcome.allCases {
                    let wire = CLIExplanation.Decision(phase: phase, action: action, outcome: outcome)
                    let retained = RuleDecision(id: uid, scope: .anyApp, match: .exactURL,
                        action: try XCTUnwrap(.init(rawValue: action.rawValue)),
                        phase: try XCTUnwrap(.init(rawValue: phase.rawValue)),
                        outcome: try XCTUnwrap(.init(rawValue: outcome.rawValue)))
                    XCTAssertEqual(wire.isValid, retained.isValid, "\(phase)/\(action)/\(outcome)")
                }
            }
        }
    }

    func testExplanationBoundsAndQueueShapes() throws {
        let request = CLIExplanation.Decision(phase: .request, action: .breakpoint, outcome: .held)
        let response = CLIExplanation.Decision(phase: .response, action: .breakpoint, outcome: .revoked)
        let unavailable = CLIExplanation.HoldQueue(state: .unavailable, phases: nil)
        for phases in [[], [.request], [.response], [.request, .response]] as [[CLIExplanation.Phase]] {
            let explanation = CLIExplanation(decisions: [request, response],
                holdQueue: .init(state: .observed, phases: phases))
            XCTAssertTrue(explanation.isValid)
            XCTAssertLessThan(try JSONEncoder().encode(explanation).count, 2048)
        }
        XCTAssertTrue(CLIExplanation(decisions: [], holdQueue: unavailable).isValid)
        for phases in [nil, [.response, .request], [.request, .request], [.request, .response, .request]] as [[CLIExplanation.Phase]?] {
            XCTAssertFalse(CLIExplanation(decisions: [], holdQueue: .init(state: .observed, phases: phases)).isValid)
        }
        XCTAssertFalse(CLIExplanation(decisions: [], holdQueue: .init(state: .unavailable, phases: [])).isValid)
        for decisions in [[request, request], [response, request], [request, response, response]] {
            XCTAssertFalse(CLIExplanation(decisions: decisions, holdQueue: unavailable).isValid)
        }
        let ordinary = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CLIReply())) as? [String: Any]
        XCTAssertNil(ordinary?["explanation"])
        let queue = try JSONSerialization.jsonObject(with: JSONEncoder().encode(unavailable)) as? [String: Any]
        XCTAssertEqual(Set(queue?.keys.map { $0 } ?? []), ["state"])
    }

    func testInvalidOptionalFieldKeepsUsableTrafficFrame() throws {
        let valid = #"{"id":"0deff370-5525-4fb7-be29-9f4298de7678","scope":"anyApp","match":"wildcardPrefix","action":"mock","phase":"request","outcome":"prepared"}"#
        let good = try decodeResponse(valid)
        XCTAssertEqual(good.observedRuleDecision,
                       RuleDecision(id: uid, scope: .anyApp, match: .wildcardPrefix, action: .mock,
                                    phase: .request, outcome: .prepared))
        for invalid in [
            "null", "[]", "true", "{}",
            valid.replacingOccurrences(of: uid.uuidString.lowercased(), with: "legacy-rule"),
            valid.replacingOccurrences(of: uid.uuidString.lowercased(), with: "0DEFF37055254FB7BE299F4298DE7678"),
            valid.replacingOccurrences(of: "anyApp", with: "arbitrary"),
            valid.replacingOccurrences(of: "wildcardPrefix", with: "https://private.test"),
            valid.replacingOccurrences(of: "prepared", with: "routed"),
            valid.replacingOccurrences(of: "request", with: "response"),
            String(valid.dropLast()) + #","secret":"private"}"#
        ] {
            let event = try decodeResponse(invalid)
            XCTAssertNil(event.observedRuleDecision, invalid)
            XCTAssertEqual(event.status, 201)
        }
        XCTAssertNil(try decodeResponse(nil).observedRuleDecision)
        let uppercased = valid.replacingOccurrences(of: uid.uuidString.lowercased(), with: uid.uuidString)
        XCTAssertEqual(try decodeResponse(uppercased).observedRuleDecision?.id, uid)
    }

    func testOnlyExpectedEventsAndPhasesCanAttribute() {
        let hold = decision(.breakpoint, .held, phase: .response)
        XCTAssertNil(event(.request, "one", decision(.mock, .prepared)).observedRuleDecision)
        XCTAssertNil(event(.response, "one", hold).observedRuleDecision)
        XCTAssertNil(event(.paused, "one", hold, phase: .request).observedRuleDecision)
        XCTAssertEqual(event(.paused, "one", hold, phase: .response).observedRuleDecision, hold)
        XCTAssertNil(event(.released, "one", hold, phase: .response).observedRuleDecision)
        XCTAssertNil(event(.paused, "one", decision(.breakpoint, .continued), phase: .request).observedRuleDecision)
        XCTAssertNil(event(.diagnostic, "one", decision(.mapRemote, .routed)).observedRuleDecision)
        XCTAssertNil(event(.response, "one", decision(.mapRemote, .failed)).observedRuleDecision)
        XCTAssertEqual(event(.error, "one", decision(.mapRemote, .failed)).observedRuleDecision?.outcome, .failed)
    }

    func testEachPhaseKeepsItsOriginalIdentityAndTerminalOutcome() throws {
        let store = FlowStore()
        store.begin(session)
        apply(store, request("one"))
        store.selectedID = "one"
        let initial = store.rows["one"]
        let requestHold = decision(.breakpoint, .held)
        let continued = decision(.breakpoint, .continued)
        let responseHold = decision(.breakpoint, .held, phase: .response, id: other)
        apply(store, event(.paused, "one", requestHold, phase: .request))
        XCTAssertNotEqual(store.rows["one"], initial)
        XCTAssertEqual(store.selected?.ruleDecisions?.request, requestHold)
        XCTAssertEqual(store.rows["one"]?.ruleDecision?.id, uid)
        XCTAssertTrue(store.rows["one"]?.accessibilityName.contains("Breakpoint hold recorded") == true)

        apply(store, event(.released, "one", decision(.breakpoint, .continued, id: other), phase: .request))
        XCTAssertEqual(store.selected?.ruleDecisions?.request, requestHold)
        apply(store, event(.released, "one", continued, phase: .request), event(.response, "one"),
              event(.paused, "one", responseHold, phase: .response))
        apply(store, event(.paused, "one", requestHold, phase: .request),
              event(.released, "one", decision(.breakpoint, .revoked), phase: .request))
        XCTAssertEqual(store.selected?.ruleDecisions?.request, continued)
        XCTAssertEqual(store.selected?.ruleDecisions?.response, responseHold)
        let selected = try XCTUnwrap(store.rows["one"])
        XCTAssertEqual(selected.ruleDecision, responseHold)
        XCTAssertTrue(selected.tools?.contains(uid.uuidString.prefix(8)) == true)
        XCTAssertTrue(selected.tools?.contains(other.uuidString.prefix(8)) == true)
        apply(store, event(.released, "one", decision(.breakpoint, .stoppedAborted, phase: .response, id: other), phase: .response))
        XCTAssertEqual(store.selected?.ruleDecisions?.response?.outcome, .stoppedAborted)
    }

    func testOverlappingWinnerAndFallbackStayOnTheirOwnRows() {
        let store = FlowStore()
        store.begin(session)
        let winner = RuleDecision(id: uid, scope: .executable, match: .exactURL, action: .mock, phase: .request, outcome: .prepared)
        let fallback = RuleDecision(id: other, scope: .anyApp, match: .wildcardPrefix, action: .mock, phase: .request, outcome: .prepared)
        apply(store, request("winner"), event(.response, "winner", winner, mocked: true),
              request("fallback", started: 2), event(.response, "fallback", fallback, mocked: true))
        // Both exchanges have the same visible URL and status. A late competing observation cannot rewrite the earlier winner.
        apply(store, event(.response, "winner", fallback, mocked: true))
        XCTAssertEqual(store.flows["winner"]?.ruleDecisions?.request, winner)
        XCTAssertEqual(store.rows["fallback"]?.ruleDecision, fallback)
        XCTAssertEqual(store.flows["winner"]?.url, store.flows["fallback"]?.url)
        XCTAssertEqual(store.flows["winner"]?.status, store.flows["fallback"]?.status)
    }

    func testMockUnavailableAndMappedFailureKeepLegacySafetyFlags() throws {
        let store = FlowStore()
        store.begin(session)
        apply(store, request("mock"), event(.response, "mock", decision(.mock, .unavailable), mocked: true),
              request("map", decision(.mapRemote, .routed), started: 2), event(.error, "map", decision(.mapRemote, .failed)),
              request("reject", decision(.mapRemote, .rejected), started: 3),
              event(.error, "reject", decision(.mapRemote, .failed)))
        apply(store, event(.response, "map", decision(.mapRemote, .routed)))
        let mock = try XCTUnwrap(store.flows["mock"])
        XCTAssertTrue(mock.mocked == true)
        XCTAssertFalse(mock.hasPreparedMock)
        XCTAssertTrue(CLIRow(mock, alias: "shared", includesApp: false).mocked)
        XCTAssertEqual(store.rows["mock"]?.ruleDecision?.outcomeTitle, "Mock response unavailable")
        XCTAssertEqual(store.rows["map"]?.ruleDecision?.outcomeTitle, "Mapped exchange failed")
        XCTAssertEqual(store.rows["reject"]?.ruleDecision?.outcomeTitle, "Map Remote rejected")
    }

    func testNoRuleOnlyRowsAcrossEvictionSessionEndAndProjectCapture() {
        let store = FlowStore(rowLimit: 1)
        store.begin(session)
        let held = decision(.breakpoint, .held)
        apply(store, request("old"), event(.paused, "old", held, phase: .request))
        apply(store, request("new", started: 2))
        XCTAssertNil(store.flows["old"])
        apply(store, event(.paused, "old", held, phase: .request),
              event(.released, "old", decision(.breakpoint, .continued), phase: .request),
              event(.request, "old", decision(.mapRemote, .routed)),
              event(.response, "old", decision(.mock, .prepared)),
              event(.error, "old", decision(.mapRemote, .failed)))
        XCTAssertNil(store.flows["old"])
        apply(store, event(.paused, "new", held, phase: .request, sessionID: "stale"))
        XCTAssertNil(store.flows["new"]?.ruleDecisions)
        store.end()
        apply(store, event(.paused, "new", held, phase: .request))
        XCTAssertNil(store.flows["new"]?.ruleDecisions)
        store.begin("next")
        store.apply([.event(request("new", sessionID: "next")),
                     .event(event(.paused, "new", held, phase: .request))], from: "next")
        XCTAssertNil(store.flows["new"]?.ruleDecisions)
        store.begin("project")
        store.apply([.event(request("new", sessionID: "project")),
                     .event(event(.paused, "new", held, phase: .request, sessionID: "project"))],
                    from: "project", allowsRuleDecisions: false)
        XCTAssertNil(store.flows["new"]?.ruleDecisions)
        XCTAssertEqual(store.flows["new"]?.url, url)
    }

    func testAFullTerminalEventCanStartAnAttributedExchange() {
        let store = FlowStore()
        store.begin(session)
        let rejected = decision(.mapRemote, .rejected)
        let failure = FlowEvent(sessionID: session, type: .error, flowID: "one", method: "GET", url: url,
                                ended: 2, reason: "Fixture map rejected", ruleDecision: .init(rejected))
        apply(store, failure)
        XCTAssertEqual(store.flows["one"]?.url, url)
        XCTAssertEqual(store.rows["one"]?.ruleDecision, rejected)
    }

    func testFullAttributedTerminalCannotReadmitAnEvictedFlow() {
        let store = FlowStore(rowLimit: 1)
        store.begin(session)
        apply(store, request("retain"))
        store.selectedID = "retain"
        apply(store, request("evicted", started: 2))
        XCTAssertNil(store.flows["evicted"])
        store.selectedID = nil
        let failed = decision(.mapRemote, .failed)
        let late = FlowEvent(sessionID: session, type: .error, flowID: "evicted", method: "GET", url: url,
                             started: 2, ended: 3, reason: "Fixture error", ruleDecision: .init(failed))
        apply(store, late)
        XCTAssertNil(store.flows["evicted"])
        XCTAssertEqual(store.order, ["retain"])
        XCTAssertEqual(store.evicted, 1)

        // Ordinary full snapshots retain their existing admission policy, without reviving prior attribution.
        apply(store, .init(sessionID: session, type: .response, flowID: "evicted", method: "GET", url: url,
                           started: 2, ended: 3, status: 200))
        XCTAssertNotNil(store.flows["evicted"])
        apply(store, late, event(.paused, "evicted", decision(.breakpoint, .held), phase: .request))
        XCTAssertNil(store.flows["evicted"]?.ruleDecisions)

        // A fresh session can receive a full terminal snapshot with the same flow ID and start.
        store.begin("next")
        let first = FlowEvent(sessionID: "next", type: .error, flowID: "evicted", method: "GET", url: url,
                              started: 2, ended: 3, reason: "Fixture error", ruleDecision: .init(failed))
        store.apply([.event(first)], from: "next")
        XCTAssertEqual(store.rows["evicted"]?.ruleDecision, failed)
    }

    func testEvictionHistoryKeepsOnlyExactRecentIDsAndRefreshesDuplicates() {
        var evicted = RuleEvictions(limit: 2)
        evicted.insert("first")
        evicted.insert("second")
        evicted.insert("first")
        XCTAssertTrue(evicted.contains("first"))
        XCTAssertTrue(evicted.contains("second"))
        evicted.insert("third")
        XCTAssertTrue(evicted.contains("first"))
        XCTAssertFalse(evicted.contains("second"))
        XCTAssertTrue(evicted.contains("third"))
        evicted.insert("fourth")
        XCTAssertFalse(evicted.contains("first"))
        XCTAssertTrue(evicted.contains("third"))
        XCTAssertTrue(evicted.contains("fourth"))

        evicted.removeAll()
        XCTAssertFalse(evicted.contains("fourth"))
        evicted.insert("duplicate")
        evicted.insert("duplicate")
        evicted.insert("later")
        XCTAssertTrue(evicted.contains("duplicate"))
        evicted.insert("newest")
        XCTAssertFalse(evicted.contains("duplicate"))

        evicted.removeAll()
        for index in 0..<128 {
            let id = "evicted-\(index)"
            XCTAssertFalse(evicted.contains(id))
            evicted.insert(id)
            XCTAssertTrue(evicted.contains(id))
        }
        for index in 0..<126 { XCTAssertFalse(evicted.contains("evicted-\(index)")) }
        XCTAssertTrue(evicted.contains("evicted-126"))
        XCTAssertTrue(evicted.contains("evicted-127"))
    }

    func testRepeatedEvictionFencesAnOrdinaryRowThatWasReadmitted() {
        let store = FlowStore(rowLimit: 1, ruleEvictionLimit: 2)
        store.begin(session)
        apply(store, request("keep", started: 100))
        store.selectedID = "keep"
        apply(store, request("first"), request("second", started: 2))
        apply(store, .init(sessionID: session, type: .response, flowID: "first", method: "GET", url: url,
                           started: 1, ended: 2, status: 201))
        apply(store, request("third", started: 3))
        XCTAssertEqual(store.evicted, 4)
        XCTAssertEqual(store.order, ["keep"])
        store.selectedID = nil

        apply(store, .init(sessionID: session, type: .response, flowID: "first", method: "GET", url: url,
                           started: 1, ended: 2, status: 201, ruleDecision: .init(decision(.mock, .prepared))))
        XCTAssertEqual(store.order, ["keep"])
        XCTAssertEqual(store.evicted, 4)
    }

    func testChurnAdmitsFreshFullSnapshotsAndOnlyFullSnapshotsForForgottenIDs() throws {
        let store = FlowStore(rowLimit: 1, ruleEvictionLimit: 2)
        store.begin(session)
        apply(store, request("keep"))
        store.selectedID = "keep"
        for index in 0..<12 { apply(store, request("old-\(index)", started: Double(index + 10))) }
        store.selectedID = nil
        XCTAssertEqual(store.order, ["keep"])
        XCTAssertEqual(store.evicted, 12)

        let routed = decision(.mapRemote, .routed)
        let failed = decision(.mapRemote, .failed)
        let prepared = decision(.mock, .prepared)
        let recent = FlowEvent(sessionID: session, type: .error, flowID: "old-11", method: "GET", url: url,
                               started: 21, ended: 22, reason: "Fixture error", ruleDecision: .init(failed))
        for metadata in ["[]", responseHoldDecisionJSON] {
            let partial = try decodeResponse(metadata, flowID: "old-0")
            XCTAssertNotNil(partial.ruleDecision)
            XCTAssertNil(partial.observedRuleDecision)
            apply(store, partial)
            XCTAssertEqual(store.order, ["keep"])
        }
        apply(store, recent, event(.paused, "old-0", decision(.breakpoint, .held), phase: .request),
              event(.released, "old-0", decision(.breakpoint, .continued), phase: .request),
              event(.response, "old-0", prepared),
              .init(sessionID: session, type: .request, flowID: "old-0", method: "GET", ruleDecision: .init(routed)),
              .init(sessionID: session, type: .request, flowID: "old-0", method: "GET", url: "", urlTruncated: true,
                    ruleDecision: .init(routed)),
              .init(sessionID: session, type: .error, flowID: "old-0", url: url, started: 10,
                    reason: "Fixture error", ruleDecision: .init(failed)),
              .init(sessionID: session, type: .response, flowID: "old-0", started: 10, status: 201,
                    ruleDecision: .init(prepared)))
        XCTAssertEqual(store.order, ["keep"])
        XCTAssertEqual(store.evicted, 12)

        apply(store, request("fresh-map", routed, started: 2))
        XCTAssertEqual(store.order, ["fresh-map"])
        XCTAssertEqual(store.rows["fresh-map"]?.ruleDecision, routed)

        apply(store, .init(sessionID: session, type: .response, flowID: "fresh-terminal", method: "GET", url: url,
                           started: 3, ended: 4, status: 201, ruleDecision: .init(prepared)))
        XCTAssertEqual(store.order, ["fresh-terminal"])
        XCTAssertEqual(store.rows["fresh-terminal"]?.ruleDecision, prepared)

        apply(store, .init(sessionID: session, type: .error, flowID: "old-0", method: "GET", url: url,
                           started: 10, ended: 23, reason: "Fixture error", ruleDecision: .init(failed)))
        XCTAssertEqual(store.order, ["old-0"])
        XCTAssertEqual(store.rows["old-0"]?.ruleDecision, failed)
    }

    func testUnusableDecisionDoesNotInterfereWithFullTrafficOrOrdinaryFrames() throws {
        let store = FlowStore()
        store.begin(session)
        for (index, metadata) in ["[]", responseHoldDecisionJSON].enumerated() {
            let id = "full-\(index)"
            apply(store, try decodeResponse(metadata, flowID: id, complete: true))
            XCTAssertEqual(store.flows[id]?.status, 201)
            XCTAssertNil(store.flows[id]?.ruleDecisions)
        }
        apply(store, try decodeResponse(nil, flowID: "ordinary"))
        XCTAssertEqual(store.flows["ordinary"]?.status, 201)
    }

    func testNativeRoundTripsBothVersionsAndDoesNotRestoreHoldActions() throws {
        let dir = try makeTemporaryDirectory()
        let store = FlowStore()
        store.begin(session)
        let held = decision(.breakpoint, .held, phase: .response, id: other)
        apply(store, request("one"), event(.paused, "one", decision(.breakpoint, .held), phase: .request),
              event(.released, "one", decision(.breakpoint, .continued), phase: .request),
              event(.response, "one"), event(.paused, "one", held, phase: .response))
        store.selectedID = "one"
        for version in [CaptureFile.previewVersion, CaptureFile.bodyVersion] {
            var file = store.snapshot()
            file.version = version
            let path = dir.appendingPathComponent("capture-\(version).mitten")
            try file.write(to: path)
            let restored = FlowStore()
            try restored.restore(CaptureFile.read(from: path, spoolRoot: dir), name: "fixture")
            XCTAssertNil(restored.sessionID)
            XCTAssertEqual(restored.selected?.ruleDecisions, store.selected?.ruleDecisions)
            XCTAssertEqual(restored.rows["one"]?.ruleDecision?.outcomeTitle, "Breakpoint hold recorded")
            apply(restored, event(.released, "one", decision(.breakpoint, .revoked, phase: .response, id: other), phase: .response))
            XCTAssertEqual(restored.selected?.ruleDecisions?.response, held)
        }
    }

    func testNativeRejectsWrongDecisionSlotWhileLegacyHARAndCLIKeepTheirShape() throws {
        let store = FlowStore()
        store.begin(session)
        apply(store, request("one"), event(.response, "one", decision(.mock, .prepared), mocked: true))
        let flow = try XCTUnwrap(store.flows["one"])
        let plain = TrafficFlow(id: flow.id, method: flow.method, mocked: flow.mocked, url: flow.url,
                                started: flow.started, ended: flow.ended, status: flow.status)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let legacy = try encoder.encode(plain)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("ruleDecisions"))
        XCTAssertNil(try decoder.decode(TrafficFlow.self, from: legacy).ruleDecisions)
        let invalid = String(decoding: try encoder.encode(flow), as: UTF8.self)
            .replacingOccurrences(of: #""ruleDecisions":{"request":"#, with: #""ruleDecisions":{"response":"#)
        var file = store.snapshot()
        file.flows = [try decoder.decode(TrafficFlow.self, from: Data(invalid.utf8))]
        XCTAssertThrowsError(try file.validate())

        let dir = try makeTemporaryDirectory()
        let har = dir.appendingPathComponent("capture.har")
        try HARExport(flows: [flow]).write(to: har)
        XCTAssertFalse(try String(contentsOf: har, encoding: .utf8).contains(uid.uuidString))
        XCTAssertNil(try HARImport.read(from: har, spoolRoot: dir).capture.flows.first?.ruleDecisions)
        XCTAssertEqual(CLIRow(flow, alias: "shared", includesApp: false), CLIRow(plain, alias: "shared", includesApp: false))
    }

    func testBoundedNativeOverheadForTwoMaximumSizePhaseRecords() throws {
        var flow = TrafficFlow(id: "one", method: "GET", url: url, status: 201)
        let encoder = JSONEncoder()
        let baseline = try encoder.encode(flow).count
        flow.recordRuleDecision(event(.released, "one",
                                      decision(.breakpoint, .stoppedAborted, scope: .development, match: .wildcardPrefix), phase: .request))
        flow.recordRuleDecision(event(.released, "one",
                                      decision(.breakpoint, .stoppedAborted, phase: .response, scope: .development,
                                               match: .wildcardPrefix), phase: .response))
        let overhead = try encoder.encode(flow).count - baseline
        let decisions = try XCTUnwrap(flow.ruleDecisions)
        XCTAssertEqual(decisions.request?.outcome, .stoppedAborted)
        XCTAssertEqual(decisions.response?.outcome, .stoppedAborted)
        XCTAssertLessThanOrEqual(overhead, decisions.retainedBytes)
        let flowStride = MemoryLayout<RuleDecisions?>.stride
        let rowStride = MemoryLayout<RuleDecision?>.stride
        XCTAssertLessThanOrEqual(flowStride + rowStride, 72)
        print("Rule decisions add up to \(overhead) JSON bytes per row. Inline storage uses \(flowStride) flow bytes and \(rowStride) row bytes.")
    }

    private func request(_ flowID: String, _ rule: RuleDecision? = nil, started: Double = 1,
                         sessionID: String? = nil) -> FlowEvent {
        .init(sessionID: sessionID ?? session, type: .request, flowID: flowID, method: "GET", url: url, started: started,
              ruleDecision: rule.map(RuleDecision.EventField.init))
    }

    private func event(_ kind: FlowEvent.Kind, _ flowID: String, _ rule: RuleDecision? = nil,
                       phase: PausePhase? = nil, sessionID: String? = nil, mocked: Bool? = nil) -> FlowEvent {
        let reason = kind == .error || kind == .released ? "Fixture outcome" : nil
        return .init(sessionID: sessionID ?? session, type: kind, flowID: flowID, ended: kind == .response ? 2 : nil,
                     status: kind == .response ? 201 : nil, reason: reason, mocked: mocked,
                     ruleDecision: rule.map(RuleDecision.EventField.init), phase: phase)
    }

    private func decision(_ action: RuleDecision.Action, _ outcome: RuleDecision.Outcome, phase: PausePhase = .request,
                          id: UUID? = nil, scope: RuleDecision.Scope = .anyApp, match: RuleDecision.Match = .exactURL) -> RuleDecision {
        .init(id: id ?? uid, scope: scope, match: match, action: action, phase: phase, outcome: outcome)
    }

    private func apply(_ store: FlowStore, _ events: FlowEvent...) {
        store.apply(events.map(EventFrame.event), from: session)
    }

    private func decodeResponse(_ decision: String?, flowID: String = "one", complete: Bool = false) throws -> FlowEvent {
        let field = decision.map { ",\"ruleDecision\":\($0)" } ?? ""
        let target = complete ? ",\"method\":\"GET\",\"url\":\"\(url)\"" : ""
        let line = "{\"v\":1,\"type\":\"response\",\"sessionID\":\"\(session)\",\"flowID\":\"\(flowID)\",\"status\":201\(target)\(field)}\n"
        var reader = FrameReader()
        return try XCTUnwrap(reader.feed(Data(line.utf8)).compactMap { frame in
            guard case let .event(event) = frame else { return nil }
            return event
        }.first)
    }
}
