import XCTest
@testable import Mitten

/// SavedRule.Match.route: what a mock draft compares to decide whether a remembered destination still applies.
final class SavedRuleRouteTests: XCTestCase {
    func testRoutes() {
        let exact = SavedRule.Match.exact(method: "GET", url: "https://api.parcel.test:8443/v1/orders?x=1")
        XCTAssertTrue(exact.route == ("https", "api.parcel.test", 8443))
        XCTAssertTrue(SavedRule.Match.exact(method: "GET", url: "http://localhost/").route == ("http", "localhost", nil))
        XCTAssertTrue(SavedRule.Match.exact(method: "GET", url: "%").route == ("", "", nil))
        let pattern = SavedRule.Match.pattern(method: nil, scheme: .https, host: "api.parcel.test", port: nil, path: "/v1/*")
        XCTAssertTrue(pattern.route == ("https", "api.parcel.test", nil))
        XCTAssertTrue(SavedRule.Match.pattern(host: "localhost", port: 31005, path: "/").route == (nil, "localhost", 31005))
    }
}
