import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ValueTraceTests: XCTestCase {
    private let parcel = "parcel-4821"

    private func scan(_ value: String, _ flows: [TrafficFlow], spools: [String: BodySpool] = [:]) async throws -> ValueTrace.Result {
        try await offMain { try ValueTrace.scan(value, flows: flows, spools: spools) }
    }

    func testTracesValuesAcrossURLHeadersBodiesAndWebSocketInTimeOrder() async throws {
        let spool = try SpoolFixture(self).spool()
        let lateJSON = #"{"id":"\u0070arcel\u002D4821","parcel-4821":"other","similar":"parcel-4821_0"}"#
        let wire = Data((String(repeating: " ", count: BodyPreview.limit) + lateJSON).utf8)
        let record = try spool.keep(wire, "order")
        let order = TrafficFlow(id: record.flowID,
                                url: "https://parcel.test/parcel%2D4821?other=parcel-4821%30&second=parcel-4821",
                                started: 10, ended: 30, status: 200,
                                request: .init(headers: [Header(parcel, "different"), Header("X-Order", "parcel-4821, parcel-4821")],
                                               body: .init(kind: .text, text: "item: parcel-4821", truncated: false)),
                                response: .init(headers: [Header("X-Origin", parcel), Header("Content-Type", "application/json")],
                                                body: .init(kind: .text, text: " ", truncated: true), stored: record.body))
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 2)))
        let text = Data(#"{"order":"parcel-4821"}"#.utf8)
        XCTAssertTrue(history.append(.init(kind: .text, sequence: 1, timestamp: 20, fromClient: false,
                                           byteCount: text.count, payload: text)))
        let socket = TrafficFlow(id: "socket", url: "https://parcel.test/events", started: 1, status: 101,
                                 request: .init(body: .init(kind: .empty)), response: .init(body: .init(kind: .empty)), webSocket: history)
        let result = try await scan(parcel, [socket, order], spools: [record.flowID: spool])
        XCTAssertEqual(result.hits, [
            .init(flowID: "order", location: .url, timestamp: 10, count: 2),
            .init(flowID: "order", location: .requestHeader(2), timestamp: 10, count: 2),
            .init(flowID: "order", location: .requestBody, timestamp: 10, count: 1),
            .init(flowID: "socket", location: .webSocket(sequence: 1, fromClient: false), timestamp: 20, count: 1),
            .init(flowID: "order", location: .responseHeader(1), timestamp: 30, count: 1),
            .init(flowID: "order", location: .responseBody, timestamp: 30, count: 1),
        ])
        XCTAssertEqual(result.partial, 0)
        XCTAssertEqual(result.unavailable, 0)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertFalse(result.limited)
    }

    func testIdentifierBoundariesAreCaseSensitiveAndIncludeUnicode() async throws {
        let text = "parcel-48210 parcel-4821-next parcel-4821_next next_parcel-4821 next-parcel-4821 "
            + "éparcel-4821 parcel-4821𐐀 parcel-4821\u{301} PARCEL-4821 (parcel-4821)"
        let flow = TrafficFlow(id: "boundary", url: "https://parcel.test", status: 200,
                               response: .init(body: .init(kind: .text, text: text, truncated: false)))
        let result = try await scan(parcel, [flow])
        XCTAssertEqual(result.hits, [.init(flowID: "boundary", location: .responseBody, timestamp: nil, count: 1)])

        let overlap = TrafficFlow(id: "overlap", url: "https://parcel.test", status: 200,
                                  response: .init(body: .init(kind: .text, text: "ba a a", truncated: false)))
        let phrase = try await scan("a a", [overlap])
        XCTAssertEqual(phrase.hits.first?.count, 1)
    }

    func testTruncationCannotCreateAnIdentifierBoundary() async throws {
        let first = "parcel-4821. "
        let socketText = first + String(repeating: " ", count: WebSocketEvent.payloadLimit - first.utf8.count - parcel.utf8.count) + parcel
        let payload = Data(socketText.utf8)
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 1)))
        XCTAssertTrue(history.append(.init(kind: .text, sequence: 2, timestamp: 2, fromClient: true,
                                           byteCount: payload.count + 1, payload: payload)))
        XCTAssertTrue(history.append(.init(kind: .binary, sequence: 3, timestamp: 3, fromClient: false,
                                           byteCount: parcel.utf8.count, payload: Data(parcel.utf8))))
        let flow = TrafficFlow(id: "partial", url: "https://parcel.test/parcel-4821/parcel-4821%", urlTruncated: true, status: 101,
                               request: .init(headers: [], body: .init(kind: .unavailable), headersTruncated: true),
                               response: .init(headers: [Header("Content-Type", "application/json")],
                                               body: .init(kind: .text, text: #"["parcel-4821", "parcel-4821"#, truncated: true)),
                               webSocket: history)
        let result = try await scan(parcel, [flow])
        XCTAssertEqual(result.hits, [
            .init(flowID: "partial", location: .webSocket(sequence: 2, fromClient: true), timestamp: 2, count: 1),
            .init(flowID: "partial", location: .url, timestamp: nil, count: 1),
            .init(flowID: "partial", location: .responseBody, timestamp: nil, count: 1),
        ])
        XCTAssertEqual(result.partial, 4)
        XCTAssertEqual(result.unavailable, 2)
        XCTAssertEqual(result.skipped, 1)
    }

    func testDecodesEscapesFromAvailableJSONWithoutInventingACutBoundary() async throws {
        let partialJSON = #"["\u0070arcel-4821, more", "parcel-4821\uD801\uD"#
        let partialSocket = #"{"order":"\u0070arcel-4821, second line\n still arriving"#
        let padding = String(repeating: " ", count: WebSocketEvent.payloadLimit - partialSocket.utf8.count)
        let payload = Data((padding + partialSocket).utf8)
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 2)))
        XCTAssertTrue(history.append(.init(kind: .text, sequence: 1, timestamp: 3, fromClient: true,
                                           byteCount: payload.count + 1, payload: payload)))
        let flow = TrafficFlow(id: "escaped", url: "https://parcel.test", started: 1, status: 101,
                               response: .init(headers: [Header("Content-Type", "application/json")],
                                               body: .init(kind: .text, text: partialJSON, truncated: true)), webSocket: history)
        let result = try await scan(parcel, [flow])
        XCTAssertEqual(result.hits, [
            .init(flowID: "escaped", location: .webSocket(sequence: 1, fromClient: true), timestamp: 3, count: 1),
            .init(flowID: "escaped", location: .responseBody, timestamp: nil, count: 1),
        ])
        XCTAssertEqual(result.partial, 2)
    }

    func testKeepsJSONLookingPlainTextSearchable() async throws {
        let text = #""parcel-4821": still a value in plain text"#
        let payload = Data(text.utf8)
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 2)))
        XCTAssertTrue(history.append(.init(kind: .text, sequence: 1, timestamp: 3, fromClient: false,
                                           byteCount: payload.count, payload: payload)))
        let flow = TrafficFlow(id: "plain", url: "https://parcel.test", started: 1, ended: 2, status: 101,
                               request: .init(headers: [Header("Content-Type", "text/plain")],
                                              body: .init(kind: .text, text: text, truncated: false)), webSocket: history)
        let malformed = TrafficFlow(id: "malformed", url: "https://parcel.test", started: 4, ended: 5, status: 200,
                                    response: .init(headers: [Header("Content-Type", "application/json")],
                                                    body: .init(kind: .text, text: text, truncated: false)))
        let result = try await scan(parcel, [flow, malformed])
        XCTAssertEqual(result.hits, [
            .init(flowID: "plain", location: .requestBody, timestamp: 1, count: 1),
            .init(flowID: "plain", location: .webSocket(sequence: 1, fromClient: false), timestamp: 3, count: 1),
            .init(flowID: "malformed", location: .responseBody, timestamp: 5, count: 1),
        ])
    }

    func testTruncatedJSONKeysDoNotCountAsValues() async throws {
        let previews = [#"{"parcel-4821""#, #"{"parcel-4821, still in a key"#, #"["parcel-4821""#, #"{"val":"parcel-4821""#]
        let flows = previews.enumerated().map { index, text in
            TrafficFlow(id: "json-\(index)", url: "https://parcel.test", status: 200,
                        response: .init(headers: [Header("Content-Type", "application/json")],
                                        body: .init(kind: .text, text: text, truncated: true)))
        }
        let result = try await scan(parcel, flows)
        XCTAssertEqual(result.hits.map(\.flowID), ["json-2", "json-3"])
        XCTAssertEqual(result.partial, 4)
    }

    func testJSONTraceIgnoresKeysAndDecodesValuesWithBOMAndLargeNumbers() async throws {
        let object = #"{"parcel-4822":1e999,"order":"\u0070arcel-4821"}"#
        let cases = [("application/json", object), ("application/json", "\u{FEFF}" + object),
                     ("application/jsonl", "\u{FEFF}" + object + "\r" + object + "\r\n" + object + "\n")]
        for (mime, text) in cases {
            let flow = TrafficFlow(id: "order", status: 200,
                                   response: .init(headers: [Header("Content-Type", mime)],
                                                   body: .init(kind: .text, text: text, truncated: false)))
            let values = try await scan(parcel, [flow])
            XCTAssertEqual(values.hits.map(\.count), [mime == "application/json" ? 1 : 3])
            let keys = try await scan("parcel-4822", [flow])
            XCTAssertTrue(keys.hits.isEmpty)
        }
    }

    func testDeepTraceStillDistinguishesKeysFromEscapedValues() async throws {
        let depth = 1024
        let text = String(repeating: #"{"list":["#, count: depth)
            + #"{"parcel-4822":1e999,"id":"\u0070arcel-4821"}"#
            + String(repeating: "]}", count: depth)
        let flow = TrafficFlow(id: "nested", status: 200,
                               response: .init(body: .init(kind: .text, text: text, truncated: false, mime: "application/json")))
        let found = try await scan(parcel, [flow])
        XCTAssertEqual(found.hits.map(\.count), [1])
        let keys = try await scan("parcel-4822", [flow])
        XCTAssertTrue(keys.hits.isEmpty)
    }

    func testInvalidNDJSONLineDoesNotHideValidNeighbors() async throws {
        let text = [#"{"order":"\u0070arcel-4821"}"#, "invalid line: parcel-4822", #"{"parcel-4823":"some other value"}"#]
            .joined(separator: "\n")
        let flow = TrafficFlow(id: "ndjson", url: "https://parcel.test", status: 200,
                               response: .init(headers: [Header("Content-Type", "application/x-ndjson")],
                                               body: .init(kind: .text, text: text, truncated: false)))
        let result = try await scan(parcel, [flow])
        XCTAssertEqual(result.hits, [.init(flowID: "ndjson", location: .responseBody, timestamp: nil, count: 1)])
        XCTAssertEqual(result.partial, 0)
        let literal = try await scan("parcel-4822", [flow])
        XCTAssertEqual(literal.hits, result.hits)
        let key = try await scan("parcel-4823", [flow])
        XCTAssertTrue(key.hits.isEmpty)
    }

    func testQuotedSelectionDecodesExactlyOnceAcrossLocations() async throws {
        let selection = #""parcel\\u002d4821""#
        let value = try XCTUnwrap(ValueTraceInput.normalized(selection))
        XCTAssertEqual(value, #"parcel\u002d4821"#)
        let text = #"{"value":"parcel\\u002d4821","first":"parcel-4821","second":"parcel-4821"}"#
        let flow = TrafficFlow(id: "backslash", url: "https://parcel.test/parcel%5Cu002d4821", status: 200,
                               request: .init(headers: [Header("X-Order", value)], body: .init(kind: .empty)),
                               response: .init(headers: [Header("Content-Type", "application/json")],
                                               body: .init(kind: .text, text: text, truncated: false)))
        let result = try await scan(value, [flow])
        XCTAssertEqual(result.hits.map(\.location), [.url, .requestHeader(1), .responseBody])
        XCTAssertEqual(result.hits.map(\.count), [1, 1, 1])
    }

    func testKeepsEarliestThousandHitsEvenWhenFlowsArriveOutOfOrder() async throws {
        let flows = (0..<(2 * ValueTrace.hitLimit + 5)).reversed().map { index in
            TrafficFlow(id: "flow-\(index)", url: "https://parcel.test/\(parcel)", started: Double(index), status: 204)
        }
        let result = try await scan(parcel, flows)
        XCTAssertTrue(result.limited)
        XCTAssertEqual(result.hits.count, ValueTrace.hitLimit)
        XCTAssertEqual(result.hits.map(\.flowID), (0..<ValueTrace.hitLimit).map { "flow-\($0)" })
    }

    func testCancellationStopsBeforeOpeningSpool() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data(parcel.utf8), "cancelled-trace")
        let flow = TrafficFlow(id: record.flowID, url: "https://parcel.test", status: 200, response: .init(stored: record.body))
        let value = parcel
        do {
            _ = try await offMain {
                withUnsafeCurrentTask { $0?.cancel() }
                return try ValueTrace.scan(value, flows: [flow], spools: [record.flowID: spool])
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(spool.openCount, 0)
        }
    }
}
