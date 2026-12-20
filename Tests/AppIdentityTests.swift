import XCTest
@testable import Mitten

/// AppIdentity: path to identity, system classification, signing bindings and domain keys, with the vectors
/// shared with the extension and the engine (Tests/Vectors).
final class AppIdentityTests: XCTestCase {
    func testSharedSystemVectors() throws {
        for case let vector as [String: Any] in try XCTUnwrap(vectors("identity.json")["system"] as? [Any]) {
            let path = try XCTUnwrap(vector["path"] as? String)
            XCTAssertEqual(AppIdentity.isSystem(path), vector["system"] as? Bool, path)
        }
    }

    func testSharedDomainKeyVectors() throws {
        for case let vector as [String: Any] in try XCTUnwrap(vectors("domain-keys.json")["keys"] as? [Any]) {
            let host = try XCTUnwrap(vector["host"] as? String)
            XCTAssertEqual(AppIdentity.domainKey(host), vector["key"] as? String, host)
        }
    }

    private func resolve(_ path: String, _ bundles: [String: String] = [:], names: [String: String] = [:]) -> AppIdentity.Resolved {
        AppIdentity.compute(path: path, bundleIdentifier: { bundles[$0] }, displayName: { names[$0] })
    }

    func testBundlesNestedHelpersAndBareExecutables() {
        let chrome = ["/Applications/Google Chrome.app": "com.google.Chrome",
                      "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app": "com.google.Chrome.helper"]
        let main = resolve("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", chrome, names: ["/Applications/Google Chrome.app": "Google Chrome"])
        XCTAssertEqual(main.identity, "bundle:com.google.Chrome")
        XCTAssertEqual(main.name, "Google Chrome")
        XCTAssertEqual(main.bundleURL?.path, "/Applications/Google Chrome.app")
        // The outermost bundle names a helper: Chrome's helpers are Google Chrome.
        let helper = resolve("/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper", chrome)
        XCTAssertEqual(helper.identity, "bundle:com.google.Chrome")
        XCTAssertEqual(helper.name, "Google Chrome")
        let curl = resolve("/usr/bin/curl")
        XCTAssertEqual(curl.identity, "path:/usr/bin/curl")
        XCTAssertEqual(curl.name, "curl")
        XCTAssertNil(curl.bundleURL)
        XCTAssertFalse(curl.system)
        XCTAssertTrue(resolve("/usr/libexec/parsecd").system)
        // A sibling name is its own bundle; a bundle without an identifier gives the path.
        XCTAssertEqual(AppIdentity.outermostBundle("/Applications/Example.app.old/Contents/MacOS/Example"), nil)
        XCTAssertEqual(AppIdentity.outermostBundle("/Applications/Example.app/Contents/MacOS/Example"), "/Applications/Example.app")
        XCTAssertEqual(resolve("/Applications/Example.app/Contents/MacOS/Example").identity, "path:/Applications/Example.app/Contents/MacOS/Example")
        // A moved app keeps its identity.
        let moved = resolve("/Users/dev/Apps/Example.app/Contents/MacOS/Example", ["/Users/dev/Apps/Example.app": "com.example.App"])
        XCTAssertEqual(moved.identity, "bundle:com.example.App")
        XCTAssertEqual(moved.name, "Example")
    }

    func testRealBundlesAndBindings() throws {
        let safari = AppIdentity.resolve(path: "/System/Applications/Calculator.app/Contents/MacOS/Calculator")
        XCTAssertEqual(safari.identity, "bundle:com.apple.calculator")
        XCTAssertFalse(safari.system)
        // Teamless platform code cannot inherit an unsigned or ad hoc grant.
        XCTAssertNil(AppIdentity.binding(of: URL(fileURLWithPath: "/usr/bin/true")))
        XCTAssertNil(AppIdentity.binding(of: URL(fileURLWithPath: "/nonexistent/tool")))
        XCTAssertEqual(AppIdentity.canonical("/tmp"), "/private/tmp")
    }

    func testIPv6Compression() {
        func key(_ text: String) -> String? { AppIdentity.domainKey(text) }
        XCTAssertEqual(key("0:0:0:0:0:0:0:0"), "[::]")
        XCTAssertEqual(key("1:0:0:2:0:0:0:3"), "[1:0:0:2::3]")
        XCTAssertEqual(key("1:0:0:2:0:0:3:4"), "[1::2:0:0:3:4]")
        XCTAssertEqual(key("FE80::0001"), "[fe80::1]")
    }
}
