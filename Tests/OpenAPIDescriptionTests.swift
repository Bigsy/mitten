import XCTest
@testable import Mitten

final class OpenAPIDescriptionTests: XCTestCase {
    private typealias Object = [String: Any]

    private func read(_ paths: Object, fields: Object = [:]) throws -> RequestImport {
        let root: Object = ["openapi": "3.1.0", "info": ["title": "Test API"], "paths": paths,
                            "servers": [["url": "http://127.0.0.1:1/v1/"]]]
        return try read(JSONSerialization.data(withJSONObject: root.merging(fields) { _, override in override }))
    }

    private func read(_ data: Data) throws -> RequestImport {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try OpenAPIDescription.read(from: file)
    }

    private func issue(_ entry: RequestImport.Entry, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try entry.request.get(), file: file, line: line) {
            XCTAssertTrue($0.localizedDescription.localizedCaseInsensitiveContains(text), $0.localizedDescription,
                          file: file, line: line)
        }
    }

    private func jsonBody(_ example: Any) -> Object {
        ["required": true, "content": ["application/json": ["example": example]]]
    }

    func testLiteralPathJoiningAndServerPrecedence() throws {
        let catalog = try read([
            "/z": ["get": ["operationId": "rootServer"]],
            "/orders/a%2Fb": ["servers": [["url": "https://example.test/path"]],
                              "get": ["operationId": "pathServer"],
                              "post": ["summary": "Create order", "operationId": "createOrder",
                                       "servers": [["url": "http://127.0.0.1:1/v1/"]],
                                       "requestBody": jsonBody(["quantity": 12, "note": "café"])]]
        ], fields: ["openapi": "3.0.4"])
        XCTAssertEqual(catalog.name, "Test API")
        XCTAssertEqual(catalog.entries.map(\.name), ["pathServer", "Create order", "rootServer"])
        XCTAssertEqual(Set(catalog.entries.map(\.id)).count, 3)
        XCTAssertEqual(try catalog.entries[0].request.get().url, "https://example.test/path/orders/a%2Fb")
        XCTAssertEqual(try catalog.entries[2].request.get().url, "http://127.0.0.1:1/v1//z")
        let draft = try catalog.entries[1].request.get()
        XCTAssertNil(draft.originalID)
        XCTAssertNil(draft.source)
        XCTAssertNil(draft.wire)
        XCTAssertEqual(draft.method, "POST")
        XCTAssertEqual(draft.url, "http://127.0.0.1:1/v1//orders/a%2Fb")
        XCTAssertEqual(draft.headers, "Content-Type: application/json")
        XCTAssertEqual(draft.body, #"{"note":"café","quantity":12}"#)
    }

    func testValidateServerBeforeAppendingPath() throws {
        let paths: Object = ["/orders": ["get": [:] as Object]]
        for server in ["https:/", "https://", "http://127.0.0.1:65536", "ftp://example.test/"] {
            issue(try read(paths, fields: ["servers": [["url": server]]]).entries[0], "server")
        }
        for server in ["https://alice:secret@example.test", "https://example.test#fragment", "/prefix?q=1", "//alice@server"] {
            issue(try read(paths, fields: ["servers": [["url": server]]]).entries[0], "credentials, a query or a fragment")
        }
        let malformed = try read(["/orders": ["get": ["servers": NSNull()]]])
        issue(malformed.entries[0], "must be an array")
    }

    func testManualURLHandoffAndLiteralEscapedBraces() throws {
        let draftDefinitions: Object = [
            "/a-relative": ["get": ["servers": [["url": "/v1"]]]],
            "/b-multiple": ["get": ["servers": [["url": "https://one.test"], ["url": "https://two.test"]]]],
            "/c-server-template": ["get": ["servers": [["url": "https://{host}/"]]]],
            "/d-path/{id}": ["get": ["parameters": [["name": "id", "in": "path", "required": true]]]],
            "/e-no-server": ["get": ["servers": []]],
            "/f-literal/%7Bid%7D": ["get": [:] as Object]
        ]
        let entries = try read(draftDefinitions).entries
        let reasons = ["relative", "multiple servers", "server URL contains variables", "path variables", "no absolute server"]
        for (entry, reason) in zip(entries, reasons) {
            XCTAssertTrue(try XCTUnwrap(entry.manualURL).reason.contains(reason))
            var draft = try entry.request.get()
            XCTAssertEqual(draft.method, "GET")
            XCTAssertEqual(draft.url, "")
            XCTAssertThrowsError(try draft.prepared())
            draft.url = "http://127.0.0.1:1/manual"
            XCTAssertNoThrow(try draft.prepared())
        }
        XCTAssertNil(entries[5].manualURL)
        XCTAssertEqual(try entries[5].request.get().url, "http://127.0.0.1:1/v1//f-literal/%7Bid%7D")
    }

    func testManualHandoffKeepsCompleteLongTargets() throws {
        let prefix = "/" + String(repeating: "a", count: 170)
        let template = prefix + "/{id}"
        let entries = try read([
            template: ["get": ["parameters": [["in": "path", "name": "id", "required": true]]]],
            prefix: ["get": ["servers": []]]
        ]).entries
        XCTAssertEqual(entries.map { $0.manualURL?.target }, ["GET \(prefix)", "GET \(template)"])
        for entry in entries { XCTAssertEqual(try entry.request.get().url, "") }
    }

    func testCancellationEscapesAnOperationDuringNestedTraversal() async throws {
        let parameters: [Object] = (0..<50).map { ["name": "optional\($0)", "in": "query"] }
        let requirements = Dictionary(uniqueKeysWithValues: (0..<50).map { ("scheme\($0)", [String]()) })
        let operations: [Object] = [["parameters": parameters], ["security": [requirements]]]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for operation in operations {
            let document: Object = ["openapi": "3.1.0", "info": ["title": "Cancel import"],
                                    "paths": ["/orders": ["get": operation]]]
            try JSONSerialization.data(withJSONObject: document).write(to: file)
            do {
                _ = try await ReplayInput.offMain {
                    var checks = 0
                    return try OpenAPIDescription.read(from: file) {
                        checks += 1
                        if checks == 10 { withUnsafeCurrentTask { $0?.cancel() } }
                        try Task.checkCancellation()
                    }
                }
                XCTFail("An import cancelled during operation traversal returned a catalog.")
            } catch is CancellationError { }
        }
    }

    func testSecurityOverrideAndMalformedSecurityFailClosed() throws {
        let entries = try read([
            "/a-inherited": ["get": [:] as Object],
            "/b-public": ["get": ["security": []]],
            "/c-anonymous-alternative": ["get": ["security": [["key": []], [:]]]],
            "/d-null": ["get": ["security": NSNull()]],
            "/e-malformed-alternative": ["get": ["security": [[:], ["key": "read"]]]],
            "/f-malformed-scope": ["get": ["security": [["key": [false]]]]]
        ], fields: ["security": [["key": []]]]).entries
        issue(entries[0], "requires authentication")
        XCTAssertNoThrow(try entries[1].request.get())
        XCTAssertNoThrow(try entries[2].request.get())
        for entry in entries.dropFirst(3) { issue(entry, "security requirements are malformed") }
    }

    func testRequiredParameterOverridesAndReservedHeaders() throws {
        let inherited: Object = ["name": "region", "in": "query", "required": true]
        let reserved = ["Accept", "Content-Type", "authorization"].map { ["name": $0, "in": "header", "required": true] as Object }
        let entries = try read([
            "/orders": ["parameters": [inherited],
                        "get": [:] as Object,
                        "post": ["parameters": reserved + [["name": "region", "in": "query", "required": false]],
                                 "requestBody": jsonBody(["quantity": 12])]],
            "/path": ["get": ["parameters": [["name": "id", "in": "path", "required": true]]]],
            "/typed": ["get": ["parameters": [["name": "key", "in": "cookie", "required": 1]]]]
        ]).entries
        issue(entries[0], "requires the query parameter region")
        let draft = try entries[1].request.get()
        XCTAssertFalse(draft.url.contains("region"))
        XCTAssertEqual(draft.headers, "Content-Type: application/json")
        issue(entries[2], "no matching URL variable")
        issue(entries[3], "flag must be true or false")
    }

    func testBodiesAndTransportIneligibility() throws {
        let entries = try read([
            "/a-null": ["post": ["requestBody": jsonBody(NSNull())]],
            "/b-optional": ["post": ["requestBody": ["content": ["multipart/form-data": [:]]]]],
            "/c-unsupported": ["post": ["requestBody": ["required": true, "content": ["text/plain": [:]]]]],
            "/d-malformed": ["post": ["requestBody": ["required": 0, "content": ["application/json": ["example": "text"]]]]],
            "/e-trace": ["trace": [:] as Object],
            "/f-get-with-body": ["get": ["servers": [["url": "/v1"]], "requestBody": jsonBody(true)]],
            "/g-oversized": ["post": ["requestBody": jsonBody(String(repeating: "x", count: BodyPreview.limit))]]
        ]).entries
        XCTAssertEqual(try entries[0].request.get().body, "null")
        XCTAssertEqual(try entries[1].request.get().body, "")
        issue(entries[2], "needs an inline application/json example")
        issue(entries[3], "flag must be true or false")
        issue(entries[4], "TRACE")
        issue(entries[5], "GET and HEAD bodies")
        issue(entries[6], "size limit")
    }

    func testExampleRetainsLongNumbersAndRejectsDuplicateFields() throws {
        func document(_ example: String) -> String {
            #"{"openapi":"3.1.0","info":{"title":"Test API"},"paths":{"/orders":{"post":{"requestBody":{"content":{"application/json":{"example":\#(example)}}}}}}}"#
        }
        let example = #"{"a":[90071992547409935555555555555555555555555,-0.00,1.0000000000000001e+20,true,false,null],"b":"decimal \"1.1\""}"#
        for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .utf32, .utf32LittleEndian, .utf32BigEndian] {
            let data = try XCTUnwrap(document(example).data(using: encoding))
            let draft = try XCTUnwrap(read(data).entries.first).request.get()
            XCTAssertEqual(draft.body, example)
        }
        let hundredsOfDigits = String(repeating: "9", count: 300)
        let number = try XCTUnwrap(read(Data(document(hundredsOfDigits).utf8)).entries.first)
        XCTAssertEqual(try number.request.get().body, hundredsOfDigits)
        let deep = String(repeating: "[", count: JSONLimits.depth) + "0" + String(repeating: "]", count: JSONLimits.depth)
        XCTAssertThrowsError(try read(Data(document(deep).utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("nesting"))
        }
        XCTAssertThrowsError(try read(Data(document(#"{"quantity":1,"qu\u0061ntity":12}"#).utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("duplicate"))
        }
    }

    func testMalformedDocumentsAndEntries() throws {
        for version in ["2.0", "3.2.0", "3.1", "3.1.next"] {
            XCTAssertThrowsError(try read([:], fields: ["openapi": version]))
        }
        XCTAssertThrowsError(try read(Data("openapi: 3.1.0\ninfo:\n  title: YAML".utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("JSON description"))
        }
        XCTAssertThrowsError(try read([:]))
        XCTAssertThrowsError(try read(["/stable": ["get": [:] as Object]], fields: ["paths": ["bad"]]))
        let entries = try read(["/a-malformed": "bad", "/b-operation": ["get": "bad"],
                                "/c-ok": ["get": [:] as Object], "/d-template/{id": ["get": [:] as Object]]).entries
        issue(entries[0], "path item is malformed")
        issue(entries[1], "operation is malformed")
        XCTAssertNoThrow(try entries[2].request.get())
        issue(entries[3], "template is malformed")
        let large = Dictionary(uniqueKeysWithValues: (0..<1_001).map { ("/\($0)", ["get": [:] as Object]) })
        XCTAssertThrowsError(try read(large)) { XCTAssertTrue($0.localizedDescription.contains("2,000")) }
    }
}
