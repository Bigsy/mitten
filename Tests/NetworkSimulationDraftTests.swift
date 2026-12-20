import XCTest
@testable import Mitten

@MainActor
final class NetworkSimulationDraftTests: XCTestCase {
    private let url = "https://api.parcel.test:8443/v1/orders?region=%2f"
    private let executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"

    func testCapturedExactMatchAndHostScopePreserveTheIntendedTarget() throws {
        let event = FlowEvent(sessionID: "capture", type: .request, flowID: "order",
                              method: "POST", url: url, anyAppSimulationEligible: true,
                              ruleExecutablePath: executable)
        var flow = TrafficFlow(id: "order")
        flow.apply(event, origin: nil)
        XCTAssertNil(NetworkSimulationDraft(flow: flow, session: "previous-capture"))
        var draft = try XCTUnwrap(NetworkSimulationDraft(flow: flow, session: "capture"))
        let exact = try draft.savedRule()
        XCTAssertTrue(exact.match.matchesExactly(method: "POST", url: url))
        XCTAssertFalse(exact.enabled)
        XCTAssertEqual(exact.executablePath, executable)

        draft.selectMatch(.host)
        let host = try draft.savedRule()
        XCTAssertEqual(host.id, exact.id)
        XCTAssertTrue(host.match.matches(method: "GET", url: "https://api.parcel.test:8443/labels?from=fixture"))
        XCTAssertFalse(host.match.matches(method: "GET", url: "https://api.parcel.test/labels"))
        XCTAssertFalse(host.match.matches(method: "GET", url: "https://shop.api.parcel.test:8443/labels"))

        draft.patternTarget.host = "*.api.parcel.test"
        XCTAssertThrowsError(try draft.savedRule())
        draft.selectMatch(.pattern)
        XCTAssertTrue(try draft.savedRule().match.matches(method: "POST", url: "https://shop.api.parcel.test:8443/v1/orders"))
        draft.selectMatch(.exact)
        XCTAssertTrue(try draft.savedRule().match.matchesExactly(method: "POST", url: url))
    }

    func testDraftUsesIndependentCapsAndValidatesModeSpecificValues() throws {
        for preset in NetworkSimulationPreset.allCases {
            XCTAssertEqual(try NetworkSimulationSettingsDraft(preset.simulation).simulation(), preset.simulation)
        }
        var settings = NetworkSimulationSettingsDraft(NetworkSimulationPreset.threeG.simulation)
        settings.upload = ""
        settings.download = "65536"
        let downloadOnly = try settings.simulation()
        XCTAssertNil(downloadOnly.uploadBytesPerSecond)
        XCTAssertEqual(downloadOnly.downloadBytesPerSecond, 65_536)
        settings.mode = .timeout
        XCTAssertThrowsError(try settings.simulation())
        settings.timeout = "30001"
        XCTAssertThrowsError(try settings.simulation())
        settings.timeout = "30000"
        XCTAssertEqual(try settings.simulation(), NetworkSimulation(mode: .timeout, timeoutMs: 30_000))
        settings.mode = .drop
        XCTAssertEqual(try settings.simulation(), NetworkSimulation(mode: .drop))
    }

    func testLimitedFailureDraftRestoresAndValidatesOptionalLimit() throws {
        let settings = NetworkSimulation(mode: .offline, attemptLimit: 3)
        let rule = SavedRule(executablePath: executable, match: .exact(method: "GET", url: url), action: .simulation(settings))
        var draft = try XCTUnwrap(NetworkSimulationDraft(rule: rule))
        XCTAssertEqual(draft.settings.attemptLimit, "3")
        XCTAssertEqual(try draft.savedRule().action.simulation, settings)
        XCTAssertEqual(try draft.savedRule().executablePath, executable)
        for invalid in ["0", "-1", "1001", "1.5", " 3", "∞"] {
            draft.settings.attemptLimit = invalid
            XCTAssertThrowsError(try draft.savedRule())
        }
        draft.settings.attemptLimit = "1000"
        draft.settings.mode = .drop
        XCTAssertEqual(try draft.savedRule().action.simulation, .init(mode: .drop, attemptLimit: 1_000))
        draft.settings.mode = .timeout
        draft.settings.timeout = "750"
        XCTAssertEqual(try draft.savedRule().action.simulation, .init(mode: .timeout, timeoutMs: 750, attemptLimit: 1_000))
        draft.settings.mode = .shape
        draft.settings.latency = "250"
        XCTAssertNil(try draft.savedRule().action.simulation?.attemptLimit)
        draft.settings.mode = .offline
        draft.settings.attemptLimit = ""
        XCTAssertEqual(try draft.savedRule().action.simulation, .init(mode: .offline))
        XCTAssertTrue(settings.settingsTitle.contains("Fail first 3 matches"))
        XCTAssertTrue(rule.action.displayTitle.contains("Fail first 3 matches"))
        XCTAssertEqual(settings.attemptTitle(2), "Attempt 2 of 3")
        XCTAssertEqual(settings.attemptTitle(4), "After 3 attempts · simulation skipped")
    }

    func testFirstSwitchToHostOrPatternUsesTheEditedExactTarget() throws {
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: url),
                             action: .simulation(NetworkSimulationPreset.threeG.simulation))
        let updated = "http://labels.parcel.test:8080/v2/items%2F17"
        for kind in [NetworkSimulationDraft.MatchKind.host, .pattern] {
            var draft = try XCTUnwrap(NetworkSimulationDraft(rule: rule))
            draft.exactTarget.url = updated + "?preview=true"
            draft.exactTarget.method = "PATCH"
            draft.selectMatch(kind)
            let match = try draft.savedRule().match
            XCTAssertTrue(match.matches(method: "PATCH", url: updated))
            XCTAssertEqual(match.matches(method: "GET", url: updated), kind == .host)
            XCTAssertFalse(match.matches(method: "PATCH", url: self.url))

            draft.patternTarget.host = "uploads.parcel.test"
            draft.selectMatch(.exact)
            XCTAssertTrue(try draft.savedRule().match.matchesExactly(method: "PATCH", url: updated + "?preview=true"))
            draft.exactTarget.url = "https://other.parcel.test/"
            draft.selectMatch(kind)
            XCTAssertEqual(draft.patternTarget.host, "uploads.parcel.test")
        }
    }

    func testAffectedRowUsesObservedSnapshotAndUnavailableSimulationHasNoMarker() throws {
        var flow = TrafficFlow(id: "order", method: "POST", url: url)
        let original = flow
        let settings = NetworkSimulation(mode: .shape, latencyMs: 350, uploadBytesPerSecond: 4096)
        func event(_ outcome: RuleDecision.Outcome) -> FlowEvent {
            let decision = RuleDecision(id: UUID(), scope: .anyApp, match: .exactURL, action: .simulation,
                                        phase: .request, outcome: outcome)
            return FlowEvent(sessionID: "capture", type: .request, flowID: "order",
                             ruleDecision: .init(decision), simulationEvidence: .init(settings))
        }
        XCTAssertTrue(flow.recordRuleDecision(event(.simulated)))
        XCTAssertTrue(TrafficRow.needsRefresh(from: original, to: flow))
        let row = TrafficRow(flow, target: nil)
        XCTAssertTrue(try XCTUnwrap(row.simulationDetail).contains("350 ms latency"))
        XCTAssertTrue(try XCTUnwrap(row.simulationDetail).contains("B/s up"))
        XCTAssertTrue(row.accessibilityName.contains("Network simulation applied"))
        var unavailable = original
        XCTAssertTrue(unavailable.recordRuleDecision(event(.unavailable)))
        XCTAssertNil(TrafficRow(unavailable, target: nil).simulationDetail)
    }
}
