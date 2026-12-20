import XCTest
@testable import Mitten

@MainActor
final class MapRemoteDraftTests: XCTestCase {
    private let exactURL = "https://api.parcel.test:8443/v1/orders%2f17?region=%2F&region=%2f"
    private let executable = "/Applications/Parcel.app/Contents/MacOS/Parcel"

    func testExactDraftPreservesRawRequestTargetAndExplicitReplacementPath() throws {
        var draft = MapRemoteDraft(app: nil, appTitle: "Any App", port: nil,
                                   match: .exact(method: "POST", url: exactURL),
                                   destination: "https://dev.parcel.test", enabled: true)
        XCTAssertFalse(draft.target.isPattern)
        XCTAssertEqual(draft.originalPathAndQuery, "/v1/orders%2f17?region=%2F&region=%2f")
        XCTAssertEqual(draft.originalQuerySuffix, "?region=%2F&region=%2f")
        let rule = try draft.savedRule()
        XCTAssertTrue(rule.enabled)
        XCTAssertTrue(rule.isAnyApp)
        XCTAssertTrue(rule.match.matchesExactly(method: "POST", url: exactURL))
        guard case .mapRemote(let origin, let path) = rule.action else { return XCTFail("Expected Map Remote.") }
        XCTAssertEqual(origin.url, "https://dev.parcel.test")
        XCTAssertNil(path)

        draft.destinationPath = "/dev/a%2Fb"
        guard case .mapRemote(_, let replacement) = try draft.savedRule().action else {
            return XCTFail("Expected Map Remote.")
        }
        XCTAssertEqual(replacement?.escaped, "/dev/a%2Fb")
        draft.destinationPath = "/"
        guard case .mapRemote(_, let root) = try draft.savedRule().action else { return XCTFail("Expected Map Remote.") }
        XCTAssertEqual(root?.escaped, "/")
        draft.destinationPath = "/dev?region=hidden"
        XCTAssertThrowsError(try draft.savedRule())
    }

    func testPatternSeedAndConsentAreBoundToCurrentForwardingInputs() throws {
        var draft = MapRemoteDraft(app: nil, appTitle: executable, port: nil,
                                   match: .exact(method: "POST", url: exactURL),
                                   destination: "https://dev.parcel.test", enabled: true, executablePath: executable)
        draft.target.isPattern = true
        XCTAssertEqual(draft.target.method, "POST")
        XCTAssertEqual(draft.target.scheme, "https")
        XCTAssertEqual(draft.target.host, "api.parcel.test")
        XCTAssertEqual(draft.target.port, "8443")
        XCTAssertEqual(draft.target.path, "/v1/orders%2f17")
        draft.target.path = "/v1/*"
        draft.target.host = "*.parcel.test"
        XCTAssertTrue(draft.requiresForwardingReview)
        XCTAssertThrowsError(try draft.savedRule())
        XCTAssertFalse(try draft.configuredRule().enabled)
        draft.enabled = false
        XCTAssertFalse(try draft.savedRule().enabled)
        draft.enabled = true
        draft.forwardingReviewed = true
        let reviewed = try draft.savedRule()
        XCTAssertTrue(reviewed.enabled)
        XCTAssertEqual(reviewed.executablePath, executable)
        XCTAssertTrue(reviewed.match.matches(method: "POST", url: "https://other.parcel.test:8443/v1/shipping?new=value"))
        XCTAssertFalse(reviewed.match.matches(method: "GET", url: "https://other.parcel.test:8443/v1/shipping"))

        draft.target.method = ""
        XCTAssertFalse(draft.forwardingReviewed)
        XCTAssertThrowsError(try draft.savedRule())
        draft.forwardingReviewed = true
        XCTAssertTrue(try draft.savedRule().enabled)
        draft.destination = "http://another.test"
        XCTAssertTrue(draft.mayMatchHTTPS)
        XCTAssertFalse(draft.forwardingReviewed)
        XCTAssertThrowsError(try draft.savedRule())
        draft.forwardingReviewed = true
        draft.destinationPath = "/"
        XCTAssertFalse(draft.forwardingReviewed)
        XCTAssertThrowsError(try draft.savedRule())
        draft.destinationPath = ""
        XCTAssertThrowsError(try draft.savedRule(), "Returning to a previous configuration still needs fresh review.")
        draft.forwardingReviewed = true
        draft.enabled = false
        draft.enabled = true
        XCTAssertThrowsError(try draft.savedRule(), "Re-enabling a pattern requires fresh review.")
    }

    func testPatternEditorRestoresScopeAndNeedsFreshConsentOnOpen() throws {
        let id = UUID()
        let match = SavedRule.Match.pattern(method: nil, scheme: nil, host: "*.parcel.test", path: "/v1/*")
        var draft = MapRemoteDraft(id: id, app: nil, appTitle: "Any App", port: nil, match: match,
                                   destination: "https://parcel.test", destinationPath: "/fixed", enabled: true)
        XCTAssertTrue(draft.target.isPattern)
        XCTAssertTrue(draft.mayMatchHTTPS)
        XCTAssertFalse(draft.forwardingReviewed)
        XCTAssertThrowsError(try draft.savedRule())
        draft.forwardingReviewed = true
        let saved = try draft.savedRule()
        XCTAssertEqual(saved.id, id)
        XCTAssertTrue(saved.isAnyApp)
        XCTAssertTrue(saved.match.matches(method: "PUT", url: "http://api.parcel.test/v1/orders?escape=%2F"))
        XCTAssertFalse(saved.match.matches(method: "PUT", url: "https://parcel.test/v1/orders"))
        guard case .mapRemote(let origin, let path) = saved.action else { return XCTFail("Expected Map Remote.") }
        XCTAssertEqual(origin.url, "https://parcel.test")
        XCTAssertEqual(path?.escaped, "/fixed")
        let reopened = MapRemoteDraft(id: saved.id, app: saved.app, appTitle: "Any App", port: saved.localhostPort,
                                      match: saved.match, destination: origin.url, destinationPath: path?.escaped ?? "", enabled: true)
        XCTAssertFalse(reopened.forwardingReviewed)
        XCTAssertThrowsError(try reopened.savedRule())
    }

    func testLocalhostPatternNeedsTheExplicitApprovedPort() throws {
        var draft = MapRemoteDraft(app: "bundle:parcel", appTitle: "Parcel", port: 80,
                                   match: .exact(method: "GET", url: "http://localhost/orders"),
                                   destination: "https://dev.parcel.test")
        draft.target.isPattern = true
        XCTAssertEqual(draft.target.port, "80")
        let saved = try draft.savedRule()
        XCTAssertEqual(saved.localhostPort, 80)
        XCTAssertEqual(saved.app, "bundle:parcel")
        XCTAssertFalse(saved.enabled)
        draft.target.port = ""
        XCTAssertThrowsError(try draft.savedRule())
        draft.target.port = "8080"
        XCTAssertThrowsError(try draft.savedRule())
        draft.target.port = "80"
        draft.destination = "http://localhost"
        XCTAssertThrowsError(try draft.savedRule())
        draft.destination = "http://localhost:8080"
        XCTAssertNoThrow(try draft.savedRule())
    }
}
