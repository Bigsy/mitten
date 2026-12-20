import XCTest
@testable import Mitten

/// Mitten/UI/FlowRuleContext.swift: a row offers saved rules only for the app build the engine bound it to.
final class FlowRuleContextTests: XCTestCase {
    private let app = "bundle:com.example.Parcel"
    private let session = "rule-session"
    private let bound = String(repeating: "a", count: 40)

    private func grant(cdHash: String?) -> PolicyGrant {
        PolicyGrant(app: app, roots: ["/Applications/Parcel.app"], binding: "ABCDE12345",
                    developmentCode: cdHash.map { .init(path: "/Applications/Parcel.app/Contents/MacOS/Parcel", cdHash: $0) })
    }

    private func flow(destination: String = "127.0.0.1:8787", method: String = "POST",
                      url: String = "http://localhost:8787/v1/orders?escape=%2F") -> TrafficFlow {
        var flow = TrafficFlow(id: "order", method: method, url: url)
        flow.origin = TargetLabel(name: "Parcel", pid: 42, appIdentity: app)
        flow.destination = destination
        flow.developmentMock = .init(session: session, binding: bound)
        return flow
    }

    private func context(_ flow: TrafficFlow, session: String? = nil,
                         grant: @escaping (String, UInt16?) -> PolicyGrant?) -> FlowRuleContext? {
        FlowRuleContext(flow: flow, evidence: flow.developmentMock, session: session ?? self.session, grant: grant)
    }

    func testOnlyTheGrantTheEngineBoundTheRowToIsGranted() throws {
        let row = flow()
        XCTAssertEqual(try XCTUnwrap(context(row) { _, _ in self.grant(cdHash: self.bound) }).granted, true)
        let rebuilt = try XCTUnwrap(context(row) { _, _ in self.grant(cdHash: String(repeating: "b", count: 40)) })
        XCTAssertFalse(rebuilt.granted, "Another build of the app must be approved again")
        XCTAssertFalse(try XCTUnwrap(context(row) { _, _ in self.grant(cdHash: nil) }).granted)
        XCTAssertFalse(try XCTUnwrap(context(row) { _, _ in nil }).granted)
    }

    func testTheGrantIsLookedUpForTheRowsAppAndLocalhostPort() throws {
        var asked: [(String, UInt16?)] = []
        let local = try XCTUnwrap(context(flow()) { asked.append(($0, $1)); return nil })
        XCTAssertEqual(local.localhostPort, 8787)
        let remote = try XCTUnwrap(context(flow(destination: "192.0.2.10:443")) { asked.append(($0, $1)); return nil })
        XCTAssertNil(remote.localhostPort)
        XCTAssertEqual(asked.map(\.0), [app, app])
        XCTAssertEqual(asked.map(\.1), [8787, nil])
    }

    func testEvidenceFromAnotherCaptureOffersNothing() {
        XCTAssertNil(context(flow(), session: "earlier-session") { _, _ in self.grant(cdHash: self.bound) })
        var bare = flow()
        bare.developmentMock = nil
        XCTAssertNil(context(bare) { _, _ in self.grant(cdHash: self.bound) })
        var unattributed = flow()
        unattributed.origin = TargetLabel(name: "Parcel", pid: 42)
        XCTAssertNil(context(unattributed) { _, _ in self.grant(cdHash: self.bound) })
        var cut = flow()
        cut.urlTruncated = true
        XCTAssertNil(context(cut) { _, _ in self.grant(cdHash: self.bound) })
    }

    /// BUG-9: a breakpoint seeded from a row whose method the engine cut short would save an exact match
    /// that never matches. The context says so, as Map Remote already checked.
    func testACutMethodIsNotCompleteForAnExactMatch() throws {
        var row = flow()
        XCTAssertTrue(try XCTUnwrap(context(row) { _, _ in self.grant(cdHash: self.bound) }).methodComplete)
        row.methodTruncated = true
        let cut = try XCTUnwrap(context(row) { _, _ in self.grant(cdHash: self.bound) })
        XCTAssertFalse(cut.methodComplete)
        XCTAssertTrue(cut.granted)
    }

    func testMatchingRulesShareTheAppPortAndExactBytes() throws {
        let row = try XCTUnwrap(context(flow()) { _, _ in self.grant(cdHash: self.bound) })
        let mock = ResponseMock.Reply(status: 503, headers: [], body: "")
        let same = SavedRule(app: app, localhostPort: 8787, match: row.match, action: .mock(reply: mock))
        let otherPort = SavedRule(app: app, localhostPort: 8788, match: row.match, action: .mock(reply: mock))
        let otherApp = SavedRule(app: "path:/usr/bin/curl", localhostPort: 8787, match: row.match, action: .mock(reply: mock))
        let escapeCase = SavedRule(app: app, localhostPort: 8787,
                                   match: .exact(method: "POST", url: "http://localhost:8787/v1/orders?escape=%2f"),
                                   action: .mock(reply: mock))
        let pattern = SavedRule(app: app, localhostPort: 8787, match: .pattern(host: "localhost", port: 8787, path: "/v1/orders"),
                                action: .mock(reply: mock))
        XCTAssertEqual(row.matching([otherPort, same, otherApp, escapeCase, pattern]).map(\.id), [same.id, pattern.id])
    }

    func testMatchingDevelopmentRulesIncludeWildcardsInTheSameScope() throws {
        let request = flow(destination: "192.0.2.10:443", url: "https://api.example.test/v1/orders")
        let row = try XCTUnwrap(context(request) { _, _ in self.grant(cdHash: self.bound) })
        let action = SavedRule.Action.breakpoint(phases: [.response])
        let wildcard = SavedRule(app: app, match: .pattern(host: "*.example.test", path: "/v1/*"), action: action)
        let literal = SavedRule(app: app, match: .pattern(host: "api.example.test", path: "/*"), action: action)
        let local = SavedRule(app: app, localhostPort: 8787, match: wildcard.match, action: action)
        let web = SavedRule(anyAppMatch: wildcard.match, action: action)
        let matches = row.matching([local, wildcard, web, literal])
        XCTAssertEqual(matches.map(\.id), [wildcard.id, literal.id])
        XCTAssertEqual(matches.max { $0.match.priority < $1.match.priority }?.id, literal.id)
    }
}
