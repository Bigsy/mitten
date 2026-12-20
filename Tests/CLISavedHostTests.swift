import XCTest
@testable import Mitten

final class CLISavedHostTests: XCTestCase {
    func testCanonicalDNSAndExplicitLiterals() {
        for (input, expected) in ["EXAMPLE.Test.": "example.test", "localhost": "localhost",
                                  "xn--bcher-kva.test": "xn--bcher-kva.test",
                                  "192.0.2.1": "192.0.2.1", "0.0.0.0": "0.0.0.0",
                                  "255.255.255.255": "255.255.255.255",
                                  "[2001:0DB8:0:0::1]": "[2001:db8::1]", "[::1]": "[::1]",
                                  "[::ffff:192.0.2.1]": "[::ffff:c000:201]"] {
            XCTAssertEqual(CLISavedHost.canonical(input), expected, input)
        }
        XCTAssertEqual(CLISavedHost.canonical(String(repeating: "a", count: 63) + ".test")?.count, 68)
        let maximum = Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61)
        XCTAssertEqual(maximum.count, 253)
        XCTAssertEqual(CLISavedHost.canonical(maximum + "."), maximum)
    }

    func testRejectsAmbiguousAliasesAndNonHostSyntax() {
        let invalid = ["", " example.test", "example.test ", "exam\tple.test", "example.test\n", "é.test",
                       "*.test", "a_b.test", "-a.test", "a-.test", ".test", "a..test", "test..",
                       "https://example.test", "example.test:443", "user@example.test", "a%2eb.test",
                       "a/b", "a\\b", "a?b", "a#b", "[example.test]", "::1", "[::1]:443",
                       "[fe80::1%en0]", "[::1", "[:::1]", "[::ffff:192.0.2.01]",
                       "127.1", "127.0.1", "2130706433", "0177.0.0.1", "127.0.0.01", "256.0.0.1",
                       "0x7f000001", "0x7f.0.0.1", "1.0x1", "example.123", "127.0.0.1.",
                       String(repeating: "a", count: 64) + ".test", String(repeating: "a.", count: 128)]
        for input in invalid { XCTAssertNil(CLISavedHost.canonical(input), input) }
    }

    func testDTOEncodingHasOnlySavedMetadata() throws {
        let row = CLISavedRow(id: UUID().uuidString, method: "POST", state: "interrupted",
                              status: 422, milliseconds: nil, sequence: 1)
        let scope = CLISavedScope(host: "example.test", state: "offline", session: UUID().uuidString,
                                  mode: "savedCapture", expiresIn: 300)
        let data = try JSONEncoder().encode(CLISavedReply(scope: scope, rows: [row]))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(root.keys), ["version", "scope", "rows", "truncated"])
        let rows = try XCTUnwrap(root["rows"] as? [[String: Any]])
        XCTAssertEqual(Set(rows[0].keys), ["id", "method", "state", "status", "sequence"])
        XCTAssertEqual(try JSONDecoder().decode(CLISavedReply.self, from: data).rows, [row])
    }
}
