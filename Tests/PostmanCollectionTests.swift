import XCTest
@testable import Mitten

final class PostmanCollectionTests: XCTestCase {
    private static let schema = "https://schema.postman.com/json/collection/v2.1.0/collection.json"
    private typealias Object = [String: Any]

    static var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/parcel.postman_collection.json")
    }

    private func read(_ items: [Any], collection: Object = [:]) throws -> RequestImport {
        var document = collection
        document["info"] = document["info"] ?? ["name": "Test collection", "schema": Self.schema]
        document["item"] = items
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try JSONSerialization.data(withJSONObject: document).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try PostmanCollection.read(from: file)
    }

    private func request(_ fields: Object = [:]) -> Object {
        ["request": ["method": "GET", "url": "http://localhost/"].merging(fields) { _, new in new }]
    }

    private func issue(_ entry: RequestImport.Entry, contains text: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try entry.request.get(), file: file, line: line) {
            XCTAssertTrue($0.localizedDescription.localizedCaseInsensitiveContains(text), $0.localizedDescription,
                          file: file, line: line)
        }
    }

    func testAmbiguousURLAndTrailingCommasDoNotBecomeDrafts() throws {
        let file = try makeTemporaryDirectory().appendingPathComponent("collection.json")
        for request in [#""url":"https://one.test","u\u0072l":"https://two.test""#, #""url":"https://one.test","#] {
            let text = #"{"info":{"name":"Test","schema":"\#(Self.schema)"},"item":[{"request":{"method":"GET",\#(request)}}]}"#
            try Data(text.utf8).write(to: file)
            XCTAssertThrowsError(try PostmanCollection.read(from: file))
        }
    }

    func testCombiningScalarsCannotExpandFolderLabelsWithoutBound() throws {
        let label = "a" + String(repeating: "\u{301}", count: 100_000)
        let entry = try XCTUnwrap(read([["name": label, "item": [request()]]]).entries.first)
        XCTAssertEqual(entry.context?.unicodeScalars.count, 160)
    }

    func testExportShapeKeepsOrderFoldersAndLiteralFields() throws {
        let collection = try PostmanCollection.read(from: Self.fixture)
        XCTAssertEqual(collection.name, "Parcel Development")
        XCTAssertEqual(collection.entries.map(\.name), ["Create order", "Order with a variable", "Create order"])
        XCTAssertEqual(collection.entries.map(\.context), ["Orders", "Orders", "Diagnostics"])
        XCTAssertEqual(Set(collection.entries.map(\.id)).count, 3)
        let draft = try collection.entries[0].request.get()
        XCTAssertNil(draft.originalID)
        XCTAssertNil(draft.source)
        XCTAssertNil(draft.wire)
        XCTAssertEqual(draft.method, "POST")
        XCTAssertEqual(draft.url, "http://127.0.0.1:1/v1/orders?marker=postman-fixture&q=a+b&q=a%2Bb&flag")
        XCTAssertEqual(draft.headers, "Content-Type: application/json\nX-Mitten-Test: postman-fixture")
        XCTAssertEqual(draft.body, "{\"quantity\":12,\"note\":\"café\"}\n")
        let prepared = try draft.prepared()
        XCTAssertEqual(prepared.url?.absoluteString, draft.url)
        XCTAssertEqual(prepared.httpBody, Data(draft.body.utf8))
        XCTAssertEqual(prepared.value(forHTTPHeaderField: "X-Mitten-Test"), "postman-fixture")
        issue(collection.entries[1], contains: "unresolved")
        let shorthand = try collection.entries[2].request.get()
        XCTAssertEqual(shorthand.method, "GET")
        XCTAssertEqual(shorthand.url, "http://127.0.0.1:1/health")
    }

    func testStructuredURLAgreementPreservesEncodedSegmentsAndQueryBoundaries() throws {
        let query: [Object] = [["key": "q", "value": "a+b"], ["key": "q", "value": "a%2Bb"],
                               ["key": "flag", "value": NSNull()], ["key": ""], ["key": "empty", "value": ""]]
        let raw = "https://example.test:8443/a%2Fb//?q=a+b&q=a%2Bb&flag&&empty="
        let coherent: Object = ["raw": raw, "protocol": "https", "host": ["example", "test"],
                                "port": "8443", "path": ["a%2Fb", "", ""], "query": query]
        let conflicts: [Object] = [
            ["protocol": "http"], ["host": "wrong.test"], ["port": "443"], ["path": ["a", "b", "", ""]],
            ["query": [["key": "q", "value": "a%2Bb"]] + Array(query.dropFirst())],
            ["query": Array(query.prefix(2)) + [["key": "flag", "value": ""]] + Array(query.suffix(2))],
            ["query": [["key": "q=a+b&q", "value": "a%2Bb"], ["key": "flag"], ["key": ""], ["key": "empty", "value": ""]]]
        ]
        let entries = try read([request(["url": coherent])] + conflicts.map { override in
            request(["url": coherent.merging(override) { _, new in new }])
        }).entries
        XCTAssertEqual(try entries[0].request.get().prepared().url?.absoluteString, raw)
        for entry in entries.dropFirst() { issue(entry, contains: "disagree") }

        let disabled: Object = ["raw": "https://example.test/", "protocol": "https", "host": "example.test",
                                "query": [["key": "q", "value": "v", "disabled": true]]]
        issue(try read([request(["url": disabled])]).entries[0], contains: "disabled Postman query")
    }

    func testStringAndStructuredURLsRequireHostAndRejectCredentialsAndFragments() throws {
        let credentialURL = "https://alice:secret@example.test/"
        let fragmentURL = "https://example.test/path#fragment"
        let entries = try read([
            request(["url": credentialURL]), ["request": credentialURL],
            request(["url": fragmentURL]), ["request": fragmentURL],
            request(["url": ["raw": fragmentURL]]), ["request": "http:/orders"],
            ["request": "https://example.test/path"]
        ]).entries
        for entry in entries.prefix(5) { issue(entry, contains: "credentials or fragments") }
        issue(entries[5], contains: "absolute HTTP or HTTPS URL")
        XCTAssertEqual(try entries[6].request.get().url, "https://example.test/path")
    }

    func testStructuredHostArraysRequireSeparateLabels() throws {
        let raw = "https://api.example.test/"
        let entries = try read([
            request(["url": ["raw": raw, "protocol": "https", "host": ["api.example", "test"]]]),
            request(["url": ["raw": raw, "protocol": "https", "host": ["api", "example", "test"]]]),
            request(["url": ["raw": "http://[::1]/", "protocol": "http", "host": ["[::1]"]]])
        ]).entries
        issue(entries[0], contains: "disagree")
        XCTAssertEqual(try entries[1].request.get().url, raw)
        XCTAssertEqual(try entries[2].request.get().url, "http://[::1]/")
    }

    func testStructuredPortUsesTheSchemeDefaultAndRequiresCanonicalDecimal() throws {
        func item(_ scheme: String, rawPort: String, field: String?) -> Object {
            var url: Object = ["raw": "\(scheme)://example.test\(rawPort)/", "protocol": scheme, "host": "example.test"]
            url["port"] = field
            return request(["url": url])
        }

        let accepted = [item("http", rawPort: ":80", field: nil),
                        item("https", rawPort: ":443", field: ""),
                        item("https", rawPort: "", field: "443"),
                        item("https", rawPort: ":1", field: "1"),
                        item("https", rawPort: ":65535", field: "65535")]
        let rejected = [item("https", rawPort: "", field: "80"),
                        item("https", rawPort: ":443", field: "0443"),
                        item("https", rawPort: ":443", field: "+443"),
                        item("https", rawPort: ":443", field: "0"),
                        item("https", rawPort: ":443", field: "65536")]
        let entries = try read(accepted + rejected).entries
        XCTAssertEqual(entries.count, accepted.count + rejected.count)
        for entry in entries.prefix(accepted.count) {
            let draft = try entry.request.get()
            XCTAssertEqual(try draft.prepared().url?.absoluteString, draft.url)
        }
        for entry in entries.dropFirst(accepted.count) { issue(entry, contains: "disagree") }
    }

    func testMalformedRawPortsAreUnavailableInEveryURLForm() throws {
        let parsedInvalidPorts = [":", ":0", ":65536", ":9999999999999999999"]
        let invalidPorts = parsedInvalidPorts + [":abc", ":-1"]
        for host in ["example.test", "[::1]"] {
            for suffix in invalidPorts {
                let raw = "https://\(host)\(suffix)/"
                let fields: Object = ["raw": raw, "protocol": "https", "host": host]
                let entries = try read([
                    ["request": raw], request(["url": raw]), request(["url": ["raw": raw]]),
                    request(["url": fields]), request(["url": fields.merging(["port": "443"]) { _, new in new }])
                ]).entries
                XCTAssertEqual(entries.count, 5)
                for entry in entries {
                    if parsedInvalidPorts.contains(suffix) { issue(entry, contains: "URL port is invalid") }
                    else { XCTAssertThrowsError(try entry.request.get(), raw) }
                }
            }
        }
    }

    func testValidRawPortsKeepTheOriginalSpellingInEveryURLForm() throws {
        for host in ["example.test", "[::1]"] {
            for (suffix, port) in [("", "443"), (":1", "1"), (":00443", "443"), (":65535", "65535")] {
                let raw = "HTTPS://\(host)\(suffix)/a:b?to=c:d"
                let fields: Object = ["raw": raw, "protocol": "https", "host": host, "port": port,
                                      "path": ["a:b"], "query": [["key": "to", "value": "c:d"]]]
                let entries = try read([
                    ["request": raw], request(["url": raw]), request(["url": ["raw": raw]]),
                    request(["url": fields])
                ]).entries
                XCTAssertEqual(entries.count, 4)
                for entry in entries { XCTAssertEqual(try entry.request.get().url, raw) }
            }
        }
        let unicodePath = "https://example.test/\u{0301}a:b"
        let entry = try XCTUnwrap(try read([request(["url": unicodePath])]).entries.first)
        XCTAssertEqual(try entry.request.get().url, unicodePath)
    }

    func testMalformedOrUnsupportedRequestsKeepUsableSiblings() throws {
        let entries = try read([
            request(["url": ["host": "example.test"]]),
            request(["url": "http://localhost/items/:order"]),
            request(["method": "{{verb}}"]),
            request(["header": [["key": "X-Value", "value": "{{token}}"]]]),
            request(["body": ["mode": "raw", "raw": "before {{$timestamp}}"]]),
            request(["body": ["mode": "file", "file": ["src": "/dev/zero"]]]),
            request(["body": ["mode": "raw", "raw": 123]]),
            request(["body": ["mode": "raw"]]),
            request(["header": [["key": "Authorization", "value": 42]]]),
            request(["header": [["key": "X-Value", "value": "ok\nAuthorization: injected"]]]),
            request(["header": [["key": "X-Value", "value": "ok", "disabled": 1]]]),
            request(["body": ["mode": "file", "disabled": true], "header": [["disabled": true, "value": 42]]]),
            request(["body": [:] as Object]), request(["body": NSNull()])
        ]).entries
        let reasons = ["literal URL", "path variable", "unresolved", "unresolved", "unresolved", "raw text",
                       "text value", "text value", "name and value string", "line break", "true or false"]
        for (entry, reason) in zip(entries, reasons) { issue(entry, contains: reason) }
        for entry in entries.dropFirst(reasons.count) {
            let draft = try entry.request.get()
            XCTAssertEqual(draft.headers, "")
            XCTAssertEqual(draft.body, "")
        }
    }

    func testInheritedAuthScriptsAndProtocolOptions() throws {
        let collection = try read([
            request(["auth": NSNull()]),
            ["name": "Public", "auth": ["type": "noauth"], "item": [
                request(), request(["auth": 19]), request(["proxy": [:] as Object]),
                ["event": [["disabled": true, "script": ["src": "https://example.test/script.js"]]],
                 "request": "http://localhost/"],
                ["event": [["listen": "prerequest", "script": ["src": "https://example.test/script.js"]]],
                 "item": [request()]],
                ["event": "test", "request": "http://localhost/"],
                ["protocolProfileBehavior": ["disableBodyPruning": false], "request": "http://localhost/"],
                ["protocolProfileBehavior": ["disableCookies": false], "request": "http://localhost/"]
            ]]
        ], collection: ["auth": ["type": "bearer"]])
        let entries = collection.entries
        issue(entries[0], contains: "authentication helpers")
        XCTAssertNoThrow(try entries[1].request.get())
        issue(entries[2], contains: "authentication is malformed")
        issue(entries[3], contains: "custom Postman certificates and proxies")
        XCTAssertNoThrow(try entries[4].request.get())
        issue(entries[5], contains: "uses a Postman script")
        issue(entries[6], contains: "events are malformed")
        XCTAssertNoThrow(try entries[7].request.get())
        issue(entries[8], contains: "protocol options")
    }

    func testComposeEligibilityAppliesAfterImport() throws {
        let entry = try read([request(["method": "POST", "body": ["mode": "raw", "raw": "// comment\n{}",
                                                                  "options": ["raw": ["language": "json"]]]])]).entries[0]
        var draft = try entry.request.get()
        XCTAssertEqual(draft.body, "// comment\n{}")
        XCTAssertThrowsError(try draft.prepared()) { XCTAssertTrue($0.localizedDescription.contains("Content-Type")) }
        draft.headers = "Content-Type: application/json"
        draft.body = "{}"
        XCTAssertEqual(try draft.prepared().httpBody, Data("{}".utf8))
    }

    func testDocumentAndDraftLimits() throws {
        XCTAssertThrowsError(try read([]))
        XCTAssertThrowsError(try read([request()], collection: ["info": ["name": "Old", "schema": Self.schema.replacingOccurrences(of: "2.1.0", with: "2.0.0")]]))
        XCTAssertThrowsError(try read(Array(repeating: request(), count: 2_001)))
        let nested = (0..<25).reduce(request()) { item, _ in ["item": [item]] }
        XCTAssertThrowsError(try read([nested]))
        let largeBody = String(repeating: "x", count: BodyPreview.limit + 1)
        issue(try read([request(["body": ["mode": "raw", "raw": largeBody]])]).entries[0], contains: "size limit")
        XCTAssertThrowsError(try PostmanCollection.read(from: FileManager.default.temporaryDirectory))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0x20, count: RequestImport.maximumBytes + 1).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try PostmanCollection.read(from: file)) { XCTAssertTrue($0.localizedDescription.contains("8 MiB")) }
    }
}
