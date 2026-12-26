import Foundation
import XCTest
@testable import Mitten

@MainActor
final class GraphQLHTTPTests: XCTestCase {
    private func message(_ text: String, mime: String = "application/json", truncated: Bool = false) -> MessageSnapshot {
        .init(headers: [Header("Content-Type", mime)], body: .init(kind: .text, text: text, truncated: truncated,
                                                                  mime: mime, byteCount: text.utf8.count))
    }

    private func flow(_ request: String, _ response: String = #"{"data":{}}"#) -> TrafficFlow {
        .init(id: "test-graphql", method: "POST", url: "https://parcel.test/graphql", status: 200,
              request: message(request), response: message(response))
    }

    private func inspect(_ flow: TrafficFlow, spool: BodySpool? = nil) async throws -> GraphQLHTTP.Inspection {
        try await GraphQLHTTP.Job(flow: flow, spool: spool, availability: spool == nil ? .none : .kept).load()
    }

    func testRecognizedEndpointsAndMediaTypesWithoutGuessingJSON() {
        var request = flow(#"{"query":"query Order { order { id } }"}"#)
        XCTAssertTrue(GraphQLHTTP.recognizes(request))
        request.url = "https://parcel.test/api?next=/graphql"
        XCTAssertFalse(GraphQLHTTP.recognizes(request))
        request.response.headers = [Header("Content-Type", "Application/GraphQL-Response+JSON; charset=utf-8")]
        XCTAssertTrue(GraphQLHTTP.recognizes(request))
        request.response.headers?.append(Header("Upgrade", "websocket"))
        XCTAssertFalse(GraphQLHTTP.recognizes(request))
        request.response.headers = []
        request.url = "https://parcel.test/graphql"
        request.urlTruncated = true
        XCTAssertFalse(GraphQLHTTP.recognizes(request))
    }

    func testSelectsOperationFromExecutableDocumentAndPreservesVariablesAndErrors() async throws {
        let query = ##"{"query":"# mutation Fake\nquery Order($id: ID!) { order(id: $id) { ...Details } } fragment Details on Order { state } mutation Ship { ship }","operationName":"Order","variables":{"id":"P17","n":9007199254740993123456789,"é":1,"e\u0301":2}}"##
        let response = #"{"data":{"order":null},"errors":[{"message":"Order not found","path":["order"],"extensions":{"n":9007199254740993123456789}}]}"#
        let request = flow(query, response)
        let result = try await inspect(request)
        XCTAssertEqual(result.operationSummary, "query Order")
        XCTAssertEqual(result.responseSummary, "1 GraphQL error")
        XCTAssertTrue(result.hasErrors)
        XCTAssertEqual(request.status, 200)
        guard case .values(let operations, false) = result.request,
              case .values(let results, false) = result.response else { return XCTFail("Expected both envelopes") }
        XCTAssertNil(operations[0].problem)
        XCTAssertEqual(operations[0].variables, #"{"id":"P17","n":9007199254740993123456789,"é":1,"e\u0301":2}"#)
        XCTAssertEqual(results[0].errors, #"[{"message":"Order not found","path":["order"],"extensions":{"n":9007199254740993123456789}}]"#)

        let second = try await inspect(flow(#"{"query":"mutation Ship { ship }"}"#))
        XCTAssertEqual(second.operationSummary, "mutation Ship")
        XCTAssertEqual(second.responseSummary, "No GraphQL errors")
    }

    func testGetUsesFormDecodingAndDoesNotReadIncompleteOrAmbiguousURL() async throws {
        var request = flow("")
        request.method = "GET"
        request.url = "https://parcel.test/graphql?query=query+Find%28%24term%3AString%21%29%7Bsearch%28term%3A%24term%29%7Bid%7D%7D&operationName=Find&variables=%7B%22term%22%3A%22a%2Bb+c%22%7D"
        let result = try await inspect(request)
        guard case .values(let operations, false) = result.request else { return XCTFail("Expected GET operation") }
        XCTAssertEqual(operations[0].name, "Find")
        XCTAssertEqual(operations[0].query, "query Find($term:String!){search(term:$term){id}}")
        XCTAssertEqual(operations[0].variables, #"{"term":"a+b c"}"#)
        request.url! += "&operationName=Other"
        let duplicate = try await inspect(request)
        XCTAssertEqual(duplicate.request, .unavailable("Duplicate GraphQL query parameter"))
        request.url = "https://parcel.test/graphql?query=%broken"
        let invalid = try await inspect(request)
        XCTAssertEqual(invalid.request, .unavailable("Invalid URL query encoding"))
        request.urlTruncated = true
        let prefix = try await inspect(request)
        XCTAssertEqual(prefix.request, .unavailable("Request URL is incomplete or missing"))
    }

    func testRawGraphQLMediaTypeAndUnnamedOperations() async throws {
        var request = flow("")
        request.url = "https://parcel.test/api"
        request.request = message("{ warehouses { name } }", mime: "application/graphql")
        XCTAssertTrue(GraphQLHTTP.recognizes(request))
        let result = try await inspect(request)
        XCTAssertEqual(result.operationSummary, "query (unnamed)")
        guard case .values(let operations, false) = result.request else { return XCTFail("Expected raw operation") }
        XCTAssertNil(operations[0].name)
        XCTAssertNil(operations[0].problem)
    }

    func testDocumentsWithFragmentsDirectivesAndBlockStrings() throws {
        let query = #"""
        query Complex($id: ID!, $opt: [Int!] = [1,2]) @include(if:true) {
            alias: search(id:$id, terms:[{a: "mutation Fake { }", b: """query False { }"""}]) {
                ... on Order { id }
                ...Info @skip(if:false)
            }
        }
        fragment Info on Order { id }
        """#
        let parsed = try GraphQLOperation.parse(["query": query])
        XCTAssertEqual(parsed.kind, .query)
        XCTAssertEqual(parsed.name, "Complex")
        XCTAssertNil(parsed.problem)
    }

    func testStringEscapesMustRepresentUnicodeScalars() throws {
        func operation(_ escape: String) throws -> GraphQLOperation {
            try GraphQLOperation.parse(["query": #"query Order { item(id: "\#(escape)") }"#])
        }
        for valid in [#"\u0000"#, #"\u00E9"#, #"\uD83D\uDCE6"#, #"\u{1F4E6}"#, #"\u{0010ffff}"#, #"\\uD800"#] {
            XCTAssertEqual(try operation(valid).name, "Order", valid)
        }
        for invalid in [#"\uD800"#, #"\uDC00"#, #"\uD83D\u0041"#, #"\uD800X\uDC00"#,
                        #"\u{}"#, #"\u{d800}"#, #"\u{110000}"#, #"\u{100000000}"#, #"\uD800\u{DC00}"#] {
            let parsed = try operation(invalid)
            XCTAssertNil(parsed.kind, invalid)
            XCTAssertNil(parsed.name, invalid)
            XCTAssertNotNil(parsed.problem, invalid)
        }
        let block = try GraphQLOperation.parse(["query": #"query Order { item(id: """\uD800""") }"#])
        XCTAssertEqual(block.name, "Order")
    }

    func testShortLabelNeverSplitsAScalar() {
        let label = String(repeating: "a", count: 99)
        XCTAssertEqual(GraphQLHTTPInspector.short(label + "📦"), label + "…")
        XCTAssertEqual(GraphQLHTTPInspector.short(label + "b"), label + "b")
    }

    func testInvalidOrAmbiguousDocumentsDoNotEstablishOperation() throws {
        for query in ["query Missing", "query Broken { }", "query A { x } query B { y }", "query A { x } query A { x }",
                      "query A { x } { y }", "query Broken { f(arg:) }", "query Broken { f(3) }", "fragment F on X { x }",
                      "query Broken { field(input: [1,2) }", "query Broken { field(s:\"unterminated) }"] {
            let parsed = try GraphQLOperation.parse(["query": query])
            XCTAssertNil(parsed.kind, query)
            XCTAssertNil(parsed.name, query)
            XCTAssertNotNil(parsed.problem, query)
        }
        let mismatch = try GraphQLOperation.parse(["query": "query Order { order }", "operationName": "Other"])
        XCTAssertNil(mismatch.name)
        XCTAssertEqual(mismatch.requestedName, "Other")
        XCTAssertNotNil(mismatch.problem)
        let persisted = try GraphQLOperation.parse(["operationName": "Order"])
        XCTAssertNil(persisted.name)
        XCTAssertEqual(persisted.problem, "No query document supplied")
    }

    func testBatchesPreserveOrderAndUnknownEntries() async throws {
        let request = flow(#"[{"query":"query First { first }"},{"query":"{ second }"},null]"#,
                           #"[{"data":{"first":true}},{"errors":[{"message":"fail"}]},{}]"#)
        let result = try await inspect(request)
        guard case .values(let operations, true) = result.request, case .values(let results, true) = result.response else {
            return XCTFail("Expected batch envelopes")
        }
        XCTAssertEqual(operations.map(\.title), ["query First", "query (unnamed)", "Operation unavailable"])
        XCTAssertEqual(results.map(\.errorCount), [0, 1, nil])
        XCTAssertEqual(result.operationSummary, "3 operations · batch")
        XCTAssertEqual(result.positionalResults, results)
        var mismatch = request
        mismatch.response = message(#"[{"data":{}}]"#)
        let shorter = try await inspect(mismatch)
        XCTAssertNil(shorter.positionalResults)
        XCTAssertNotNil(shorter.batchMismatch)
        XCTAssertEqual(shorter.responseSummary, "Incomplete batch · errors unknown")
        XCTAssertNil(result.batchMismatch)
        XCTAssertTrue(result.hasErrors)
        XCTAssertEqual(result.responseSummary, "1 reported error · incomplete results")
    }

    func testDifferentEnvelopeShapesDoNotClaimAllOperationsSucceeded() async throws {
        let operation = #"{"query":"{ x }"}"#
        let success = #"{"data":{"x":1}}"#
        let error = #"{"errors":[{"message":"Unable to resolve x"}]}"#
        for candidate in [flow("[\(operation)]", success), flow(operation, "[\(success)]")] {
            let result = try await inspect(candidate)
            XCTAssertNil(result.positionalResults)
            XCTAssertNotNil(result.batchMismatch)
            XCTAssertEqual(result.responseSummary, "Incomplete batch · errors unknown")
        }
        let reported = try await inspect(flow("[\(operation),\(operation)]", "[\(error)]"))
        XCTAssertEqual(reported.responseSummary, "1 reported error · incomplete results")
        XCTAssertTrue(reported.hasErrors)
    }

    func testTruncatedReleasedInvalidAndPendingResponsesNeverReportNoErrors() async throws {
        let request = #"{"query":"query Order { order }"}"#
        var partial = flow(request)
        partial.response.body?.truncated = true
        var released = flow(request)
        released.response.body = .init(kind: .released)
        var pending = flow(request)
        pending.status = nil
        pending.response = .init()
        for candidate in [partial, released, pending, flow(request, ""), flow(request, #"{"data":{},"errors":null}"#),
                          flow(request, #"{"data":{},"data":{}}"#), flow(request, #"{"data":{},"errors":[{"message":123}]}"#)] {
            let result = try await inspect(candidate)
            XCTAssertNotEqual(result.responseSummary, "No GraphQL errors")
            XCTAssertFalse(result.hasErrors)
            XCTAssertEqual(result.operationSummary, "query Order")
        }
        let duplicated = try await inspect(flow(#"{"query":"{ x }","query":"{ y }"}"#))
        XCTAssertEqual(duplicated.operationSummary, "Operation unavailable")
        var missingRequest = flow(request, #"{"errors":[{"message":"fail"}]}"#)
        missingRequest.request.body = .init(kind: .text, text: "{", truncated: true)
        let responseOnly = try await inspect(missingRequest)
        XCTAssertEqual(responseOnly.operationSummary, "Operation unavailable")
        XCTAssertEqual(responseOnly.responseSummary, "1 GraphQL error")
    }

    func testVerifiedCompleteStoredBodiesAndInspectionLimits() async throws {
        let spool = try SpoolFixture(self).spool()
        let query = #"{"query":"query Stored { order }"}"#
        let response = #"{"errors":[{"message":"fail"}]}"#
        var request = flow(query, response)
        request.request.stored = try spool.keep(Data(query.utf8), request.id, side: .request).body
        request.response.stored = try spool.keep(Data(response.utf8), request.id).body
        request.request.body = .init(kind: .text, text: "{", truncated: true)
        request.response.body = .init(kind: .text, text: "{", truncated: true)
        let result = try await inspect(request, spool: spool)
        XCTAssertEqual(result.operationSummary, "query Stored")
        XCTAssertEqual(result.responseSummary, "1 GraphQL error")
        XCTAssertEqual(spool.openCount, 2)

        let oversized = flow(String(repeating: " ", count: GraphQLHTTP.byteLimit + 1))
        let limited = try await inspect(oversized)
        XCTAssertEqual(limited.request, .unavailable(GraphQLHTTP.limitMessage))
    }

    func testHARInspectionUsesBothArchivedRepresentations() async throws {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("parcel.har")
        let archive = #"""
        {"log":{"version":"1.2","entries":[{
          "startedDateTime":"1970-01-01T00:00:00Z","time":0,
          "request":{"method":"POST","url":"https://parcel.test/graphql","postData":{"mimeType":"application/graphql","text":"query Order { order { id } }"}},
          "response":{"status":200,"content":{"mimeType":"application/graphql-response+json","text":"{\"errors\":[{\"message\":\"Unknown order\"}]}"}}
        }]}}
        """#
        try Data(archive.utf8).write(to: url)
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        try store.restore(HARImport.read(from: url, spoolRoot: folder.appendingPathComponent("private/bodies")),
                          name: url.lastPathComponent)
        let row = try XCTUnwrap(store.selected)
        let result = try await inspect(row, spool: store.bodySpool(for: row))
        XCTAssertEqual(result.operationSummary, "query Order")
        XCTAssertEqual(result.responseSummary, "1 GraphQL error")
    }

    func testBodyChangeWithEqualLengthAndEquivalentUnicodeRequiresNewInspection() {
        let a = "{\"query\":\"{ x }\",\"variables\":{\"a\":\"é\",\"b\":\"e\u{301}\"}}"
        let b = "{\"query\":\"{ x }\",\"variables\":{\"a\":\"e\u{301}\",\"b\":\"é\"}}"
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.utf8.count, b.utf8.count)
        XCTAssertNotEqual(GraphQLHTTP.Job(flow: flow(a), spool: nil, availability: .none),
                          GraphQLHTTP.Job(flow: flow(b), spool: nil, availability: .none))
    }

    func testJobChangesForDistinctCapturedURLSpellingAndBodyRelease() {
        var request = flow(#"{"query":"{ x }"}"#)
        request.url = "https://parcel.test/graphql?query=café"
        let old = GraphQLHTTP.Job(flow: request, spool: nil, availability: .none)
        request.url = "https://parcel.test/graphql?query=cafe\u{301}"
        XCTAssertNotEqual(old, .init(flow: request, spool: nil, availability: .none))
        request = old.flow
        request.response.body = .init(kind: .released)
        XCTAssertNotEqual(old, .init(flow: request, spool: nil, availability: .none))
    }
}
