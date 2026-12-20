import Foundation
import XCTest
@testable import Mitten

final class RedactedReportTests: XCTestCase {
    typealias Report = RedactedReport

    private func privateFlows(_ marker: String, ruleID: UUID) throws -> [TrafficFlow] {
        let text = #"{"\#(marker)":{"access_token":"\#(marker)"},"number":92837465,"boolean":true}"#
        var flow = TrafficFlow(id: marker, method: "PRIVATE-\(marker)",
                               url: "https://\(marker).example/\(marker)?\(marker)=\(marker)&other=\(marker)",
                               started: 1789234567, ended: 1789234567.825, status: 437,
                               statusReason: marker, error: marker,
                               request: .init(headers: [Header(marker, marker), Header("Authorization", "Bearer \(marker)")],
                                              body: .init(kind: .text, text: text, mime: marker, byteCount: 27539,
                                                          contentType: marker),
                                              headersTruncated: true, trailers: [Header(marker, marker)],
                                              replayUnsupported: marker,
                                              stored: .init(bytes: 27539, complete: false, reason: .bodyLimit,
                                                            encoding: marker, contentType: marker)),
                               response: .init(body: .init(kind: .unavailable, mime: marker),
                                               streamPreview: .init(kind: .text, text: marker, truncated: true, mime: marker,
                                                                    byteCount: 192843, contentType: marker)),
                               origin: .init(name: marker, pid: 92837, appIdentity: marker, path: marker),
                               source: marker, replayOf: marker,
                               appScope: .init(kind: .app, key: marker, title: marker),
                               domainScope: .init(kind: .domain, key: marker, title: marker),
                               mappedOrigin: marker, mappedPath: marker, destination: marker, note: marker,
                               timing: .init(requestEnd: 1789234567.12, responseStart: 1789234567.25))
        // Eligibility tokens, rule IDs and live rewrite evidence are all excluded from the DTO.
        flow.developmentMock = .init(session: marker, binding: marker)
        flow.ruleExecutable = .init(session: marker, path: marker)
        flow.mapRemoteEvidence = .init(session: marker, binding: marker)
        flow.anyAppRuleSession = marker
        flow.anyAppResponseBreakpointSession = marker
        flow.anyAppMapRemoteSession = marker
        flow.replayOf = nil
        let rule = RuleDecision(id: ruleID, scope: .executable, match: .exactURL,
                                action: .rewrite, phase: .request, outcome: .rewritten)
        var event = FlowEvent(sessionID: marker, type: .request)
        event.ruleDecision = .init(rule)
        event.rewriteEvidence = .init(.init(phase: .request, kind: .header, name: marker,
                                          before: marker, after: marker))
        XCTAssertTrue(flow.recordRuleDecision(event))
        flow.replayOf = marker

        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 1789234567)))
        let payload = Data(marker.utf8)
        XCTAssertTrue(history.append(.init(kind: .text, sequence: 37, timestamp: 1789234567.3,
                                            fromClient: true, byteCount: payload.count, payload: payload)))
        XCTAssertTrue(history.append(.init(kind: .binary, sequence: 38, timestamp: 1789234567.4,
                                            fromClient: false, byteCount: payload.count, payload: payload)))
        XCTAssertTrue(history.append(.init(kind: .close, sequence: 39, timestamp: 1789234567.5,
                                            code: 49152, reason: marker)))
        let ws = TrafficFlow(id: marker + "-ws", method: "GET", url: "https://\(marker).example/\(marker)?x=2",
                             status: 101, statusReason: marker, webSocket: history)
        let opaque = TrafficFlow(id: marker + "-opaque", method: "TLS", url: "https://\(marker).example:31249",
                                 error: marker,
                                 tunnel: .init(key: marker, port: 31249, sni: marker, alpn: [marker],
                                               sent: 68543, received: 981723, state: "error", destination: marker,
                                               upstreamLocal: marker, upstreamRemote: marker),
                                 nativeTunnel: .init(session: marker, origin: .init(path: marker, signingID: marker,
                                                                                  team: marker, grant: marker, flowID: marker)),
                                 destination: marker, note: marker)
        let har = TrafficFlow(id: marker + "-har", method: "POST", url: "https://another.example/\(marker)", status: 302,
                              response: .init(body: .init(kind: .released, mime: marker, byteCount: 32781),
                                              stored: .init(bytes: 32781, complete: true, released: true, contentType: marker),
                                              harBody: .text, harWireBytes: 32781))
        return [flow, ws, opaque, har]
    }

    func testEverySourceProjectsToSameTypedEvidenceWhenPrivateValuesChange() throws {
        let marker = "private-sentinel-alpha"
        let firstID = UUID(uuidString: "2479B81B-B2DF-48FA-95B3-7C6FEA08715A")!
        let first = try privateFlows(marker, ruleID: firstID)
        let second = try privateFlows("private-sentinel-bravo", ruleID: UUID())
        let report = try Report.project(first, scope: .filtered)
        XCTAssertEqual(report, try Report.project(second, scope: .filtered))
        let data = try JSONEncoder().encode(report)
        let encoded = String(decoding: data, as: UTF8.self)
        for sentinel in [marker, Data(marker.utf8).base64EncodedString(), firstID.uuidString,
                         "92837465", "1789234567", "92837", "27539", "192843", "31249", "49152", "981723", "32781",
                         "Authorization", "access_token", "another.example"] {
            XCTAssertFalse(encoded.contains(sentinel), sentinel)
        }
        let rows = report.rows
        XCTAssertEqual(rows.map(\.ordinal), [1, 2, 3, 4])
        XCTAssertEqual(rows.map(\.kind), [.http, .webSocket, .opaque, .http])
        XCTAssertEqual(rows.map(\.endpointGroup), [1, 1, nil, 2])
        XCTAssertEqual(rows.map(\.queryCount), [.twoToFive, .one, .unknown, .zero])
        XCTAssertEqual(rows.map(\.outcome), [.error, .response, .error, .response])
        XCTAssertEqual(rows[0].status, 437)
        XCTAssertEqual(rows[0].method, .other)
        XCTAssertEqual(rows[0].elapsed, .under1s)
        XCTAssertTrue(rows[0].notePresent)
        XCTAssertEqual(rows[0].request?.headers.state, .truncated)
        XCTAssertEqual(rows[0].request?.headers.count, .twoToFive)
        XCTAssertEqual(rows[0].request?.trailers.count, .one)
        XCTAssertEqual(rows[0].request?.body.size, .under256KiB)
        XCTAssertEqual(rows[0].request?.body.storage, .partial)
        XCTAssertEqual(rows[0].response?.body.preview, .streamText)
        XCTAssertEqual(rows[0].response?.body.sizeBasis, .reported)
        XCTAssertEqual(rows[1].webSocket?.state, .closed)
        XCTAssertEqual(rows[1].webSocket?.retainedMessages, .twoToFive)
        XCTAssertEqual(rows[1].webSocket?.omittedMessages, .twentyOneToHundred)
        XCTAssertEqual(rows[2].opaque?.sent, .under256KiB)
        XCTAssertEqual(rows[2].opaque?.received, .under1MiB)
        XCTAssertNil(rows[2].status)
        XCTAssertNil(rows[2].request)
        XCTAssertEqual(rows[3].response?.body.harRepresentation, .text)
        XCTAssertEqual(rows[3].response?.body.preview, .released)
        XCTAssertEqual(rows[3].response?.body.storage, .released)
        XCTAssertEqual(try JSONDecoder().decode(Report.self, from: data), report)
    }

    func testConservativeEndpointEquivalenceAndDocumentLocalOrdinals() throws {
        let urls = ["https://parcel.test/orders?first=secret", "https://parcel.test/orders?second=secret&third=secret",
                    "https://parcel.test/Orders", "https://parcel.test:443/orders", "http://parcel.test/orders",
                    "https://parcel.test/orders", "https://parcel.test/orders", "https://parcel.test/\u{006f}rders?",
                    "https://parcel.test/orders?" + Array(repeating: "x=value", count: 105).joined(separator: "&"),
                    "https://private:secret@parcel.test/orders", "https://parcel.test/orders#private",
                    "/orders?private", "ftp://parcel.test/orders", "https://parcel.test/invalid%2", "https://", ""]
        var flows = urls.enumerated().map { TrafficFlow(id: "id-\($0.offset)", method: "GET", url: $0.element) }
        flows[6].urlTruncated = true
        flows.append(TrafficFlow(id: "no-url"))
        let report = try Report.project(flows, scope: .filtered)
        XCTAssertEqual(report.rows.map(\.endpointGroup), [1, 1, 2, 3, 4, 1, nil, 1, 1, nil, nil, nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(report.rows[0].queryCount, .one)
        XCTAssertEqual(report.rows[1].queryCount, .twoToFive)
        XCTAssertEqual(report.rows[5].queryCount, .zero)
        XCTAssertEqual(report.rows[6].endpoint, .truncated)
        XCTAssertEqual(report.rows[6].queryCount, .unknown)
        XCTAssertEqual(report.rows[7].queryCount, .zero)
        XCTAssertEqual(report.rows[8].queryCount, .overHundred)
        for index in 9...14 {
            XCTAssertEqual(report.rows[index].endpoint, .unsupported, "row \(index)")
            XCTAssertEqual(report.rows[index].queryCount, .unknown)
        }
        XCTAssertEqual(report.rows[15].endpoint, .missing)
        XCTAssertEqual(report.rows[16].endpoint, .missing)
        let reordered = try Report.project([flows[2], flows[0], flows[1], flows[4]], scope: .filtered)
        XCTAssertEqual(reordered.rows.map(\.endpointGroup), [1, 2, 2, 3])
        XCTAssertEqual(reordered.rows.map(\.ordinal), [1, 2, 3, 4])
        let selection = try Report.project([flows[4]], scope: .selection)
        XCTAssertEqual(selection.rows.first?.endpointGroup, 1)
    }

    func testEndpointByteEqualityDoesNotNormalizeEncodedUnicodeOrEscapes() throws {
        let urls = ["https://parcel.test/%C3%A9", "https://parcel.test/e%CC%81",
                    "https://parcel.test/%c3%a9", "https://parcel.test/%C3%A9?private=x",
                    "https://parcel.test/%2f", "https://parcel.test/%2F", "https://parcel.test//"]
        let flows = urls.enumerated().map { TrafficFlow(id: "\($0.offset)", url: $0.element) }
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertEqual(rows.map(\.endpointGroup), [1, 2, 3, 1, 4, 5, 6])
    }

    func testLiteralUnicodeNeverConflatesDistinctEndpointBytes() throws {
        let first = "https://parcel.test/café"
        let second = "https://parcel.test/cafe\u{301}"
        XCTAssertEqual(first, second)
        XCTAssertFalse(first.utf8.elementsEqual(second.utf8))
        let flows = [first, second, first].enumerated().map { TrafficFlow(id: String($0.offset), url: $0.element) }
        let rows = try Report.project(flows, scope: .filtered).rows
        if rows.allSatisfy({ $0.endpoint == .grouped }) {
            XCTAssertEqual(rows.map(\.endpointGroup), [1, 2, 1])
        } else {
            // Foundation can reject non-ASCII literals in strict URL mode.
            XCTAssertTrue(rows.allSatisfy { $0.endpoint == .unsupported && $0.endpointGroup == nil })
        }
    }

    func testProjectionIsImmutableAcrossSourceChanges() throws {
        var flows = [TrafficFlow(id: "private-id", method: "GET", url: "https://example.test/private",
                                 request: .init(headers: [Header("private", "value")],
                                                body: .init(kind: .text, text: "private")), note: "private")]
        let original = flows
        let report = try Report.project(flows, scope: .selection)
        flows[0].request.body = .init(kind: .released)
        flows[0].request.headers = []
        flows[0].url = nil
        flows[0].note = nil
        XCTAssertNotEqual(report, try Report.project(flows, scope: .selection))
        flows.removeAll()
        XCTAssertEqual(report, try Report.project(original, scope: .selection))
    }

    func testUnknownPendingAndErrorOutcomesPreserveAvailableStatus() throws {
        let flows = [TrafficFlow(id: "pending", method: "GET", started: 1),
                     TrafficFlow(id: "missing"),
                     TrafficFlow(id: "ended-no-status", started: 1, ended: 2),
                     TrafficFlow(id: "invalid-status", started: 1, status: 999),
                     TrafficFlow(id: "har-no-response", started: 1, request: .init(harBody: .absent)),
                     TrafficFlow(id: "failed", error: "private"),
                     TrafficFlow(id: "interrupted", interrupted: true),
                     TrafficFlow(id: "interrupted-after-status", status: 200, interrupted: true),
                     TrafficFlow(id: "error-after-status", status: 503, error: "private"),
                     TrafficFlow(id: "answered", method: "GET", status: 404)]
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertEqual(rows.map(\.outcome), [.pending, .unknown, .unknown, .unknown, .unknown, .error,
                                             .interrupted, .interrupted, .error, .response])
        XCTAssertEqual(rows.map(\.status), [nil, nil, nil, nil, nil, nil, nil, 200, 503, 404])
        XCTAssertEqual(rows[2].elapsed, .under10s)
        XCTAssertEqual(rows[4].response?.body.preview, .missing)
    }

    func testMethodMatchingIsCaseSensitiveAndTruncationUnknown() throws {
        let methods: [String?] = ["GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH",
                                  "get", "PRIVATE", nil, "bad method", "GET", String(repeating: "A", count: 129)]
        var flows = methods.enumerated().map { TrafficFlow(id: "\($0.offset)", method: $0.element) }
        flows[13].methodTruncated = true
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertEqual(rows.map(\.method), [.get, .head, .post, .put, .delete, .connect, .options, .trace, .patch,
                                            .other, .other, .unknown, .unknown, .unknown, .unknown])
    }

    func testFieldAndBodyEvidenceCoversMissingEmptyTruncatedReleasedAndSpoolOnly() throws {
        let fields = [MessageSnapshot(), .init(headers: [], trailers: []),
                      .init(headers: Array(repeating: Header("private", "value"), count: 127), headersTruncated: true,
                            trailersTruncated: true)]
        let rows = try Report.project(fields.enumerated().map { TrafficFlow(id: "\($0.offset)", request: $0.element) }, scope: .filtered).rows
        XCTAssertEqual(rows.map { $0.request?.headers.state }, [.missing, .complete, .truncated])
        XCTAssertEqual(rows.map { $0.request?.headers.count }, [.unknown, .zero, .overHundred])
        XCTAssertEqual(rows.map { $0.request?.trailers.state }, [.missing, .complete, .truncated])
        XCTAssertEqual(rows.map { $0.request?.trailers.count }, [.unknown, .zero, .unknown])

        let messages: [MessageSnapshot] = [
            .init(), .init(body: .init(kind: .empty)),
            .init(body: .init(kind: .text, text: "private", truncated: true, byteCount: 1024)),
            .init(body: .init(kind: .binary, byteCount: 262144)),
            .init(body: .init(kind: .unavailable)),
            .init(body: .init(kind: .released, truncated: true, byteCount: 101), stored: .init(bytes: 5000, complete: true, released: true)),
            .init(stored: .init(bytes: 1048576, complete: true)),
            .init(stored: .init(bytes: 16384, complete: false, reason: .interrupted)),
            .init(stored: .init(bytes: 0, complete: false, reason: .diskLow)),
            .init(streamPreview: .init(kind: .binary, truncated: true)),
            .init(streamPreview: .init(kind: .unavailable, truncated: true)),
            .init(body: .init(kind: .text, text: "private", truncated: false, byteCount: 7),
                  streamPreview: .init(kind: .text, text: "private", truncated: true)),
            .init(harBody: .absent), .init(body: .init(kind: .empty), harBody: .empty),
            .init(body: .init(kind: .unavailable), harBody: .unsupported),
            .init(body: .init(kind: .text, text: "private", byteCount: 7), stored: .init(bytes: 7, complete: true), harBody: .text),
            .init(body: .init(kind: .binary, byteCount: 42), harBody: .base64, harWireBytes: 32768),
        ]
        let bodies = try Report.project(messages.enumerated().map { TrafficFlow(id: "\($0.offset)", response: $0.element) }, scope: .filtered)
            .rows.compactMap { $0.response?.body }
        XCTAssertEqual(bodies.map(\.preview), [.missing, .empty, .text, .binary, .unavailable, .released,
                                               .missing, .missing, .missing, .streamBinary, .streamUnavailable, .text,
                                               .missing, .empty, .unavailable, .text, .binary])
        XCTAssertEqual(bodies.map(\.previewTruncated), [false, false, true, false, false, true, false, false,
                                                       false, true, true, false, false, false, false, false, false])
        XCTAssertEqual(bodies.map(\.storage), [.notRecorded, .notRecorded, .notRecorded, .notRecorded, .notRecorded,
                                               .released, .complete, .partial, .unavailable, .notRecorded, .notRecorded,
                                               .notRecorded, .notRecorded, .notRecorded, .notRecorded, .complete, .notRecorded])
        XCTAssertEqual(bodies.map(\.size), [.unknown, .zero, .under16KiB, .under1MiB, .unknown, .under1KiB,
                                            .oneMiBOrMore, .under256KiB, .unknown, .unknown, .unknown, .under1KiB,
                                            .unknown, .unknown, .unknown, .unknown, .under256KiB])
        XCTAssertEqual(bodies.map(\.sizeBasis), [.unknown, .reported, .reported, .reported, .unknown, .reported,
                                                 .storedComplete, .storedPrefix, .unknown, .unknown, .unknown, .reported,
                                                 .unknown, .unknown, .unknown, .unknown, .reported])
        XCTAssertEqual(bodies.suffix(5).map(\.harRepresentation), [.absent, .empty, .unsupported, .text, .base64])
    }

    func testWebSocketAndOpaqueEvidenceDoesNotInventMissingCounts() throws {
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 1)))
        let bytes = WebSocketEvent.payloadLimit
        XCTAssertTrue(history.append(.init(kind: .binary, sequence: 2, timestamp: 2, fromClient: true,
                                            byteCount: bytes + 250, payload: Data(repeating: 73, count: bytes))))
        var ended = history
        ended.end()
        let flows = [TrafficFlow(id: "missing", status: 101, response: .init(headers: [Header("Upgrade", "websocket")])),
                     TrafficFlow(id: "active", status: 101, webSocket: history),
                     TrafficFlow(id: "ended", status: 101, webSocket: ended),
                     TrafficFlow(id: "tunnel-active", tunnel: .init(key: "private", sent: 1, received: 0)),
                     TrafficFlow(id: "tunnel-ended", interrupted: true, tunnel: .init(key: "private")),
                     TrafficFlow(id: "tunnel-closed", tunnel: .init(key: "private", state: "closed")),
                     TrafficFlow(id: "tunnel-unknown", tunnel: .init(key: "private", sent: -1, state: "private-state"))]
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertEqual(rows.prefix(3).map { $0.webSocket?.state }, [.unknown, .active, .ended])
        XCTAssertEqual(rows.prefix(3).map { $0.webSocket?.retainedMessages }, [.unknown, .one, .one])
        XCTAssertEqual(rows.prefix(3).map { $0.webSocket?.omittedMessages }, [.unknown, .one, .one])
        XCTAssertEqual(rows.prefix(3).map { $0.webSocket?.payloadTruncated }, [false, true, true])
        XCTAssertEqual(rows.suffix(4).map(\.outcome), [.active, .ended, .closed, .unknown])
        XCTAssertTrue(rows.suffix(4).allSatisfy { $0.endpoint == .notApplicable && $0.method == .notApplicable })
        XCTAssertEqual(rows[3].opaque?.sent, .under1KiB)
        XCTAssertEqual(rows[3].opaque?.received, .zero)
        XCTAssertEqual(rows[6].opaque?.sent, .unknown)
    }

    func testProtocolSwitchRequiresWebSocketEvidenceAndSuccessfulStatus() throws {
        let requestUpgrade = MessageSnapshot(headers: [Header("Upgrade", "websocket"), Header("Sec-WebSocket-Key", "private-key")])
        let responseUpgrade = MessageSnapshot(headers: [Header("Upgrade", "WebSocket"), Header("Sec-WebSocket-Accept", "private-accept")])
        let flows = [TrafficFlow(id: "h2c", status: 101, response: .init(headers: [Header("Upgrade", "h2c")])),
                     TrafficFlow(id: "unknown-switch", status: 101, response: .init(headers: [Header("Upgrade", "private-protocol")])),
                     TrafficFlow(id: "bare-switch", status: 101),
                     TrafficFlow(id: "accepted", status: 101, request: requestUpgrade, response: responseUpgrade),
                     TrafficFlow(id: "accepted-no-response-fields", status: 101, request: requestUpgrade),
                     TrafficFlow(id: "accepted-scheme", url: "wss://private.test/socket", status: 101),
                     TrafficFlow(id: "refused", status: 426, request: requestUpgrade),
                     TrafficFlow(id: "failed", error: "private-error", request: requestUpgrade),
                     TrafficFlow(id: "pending", url: "wss://private.test/socket", started: 1, request: requestUpgrade)]
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertEqual(rows.map(\.kind), [.http, .http, .http, .webSocket, .webSocket, .webSocket, .http, .http, .http])
        XCTAssertEqual(rows.map(\.status), [101, 101, 101, 101, 101, 101, 426, nil, nil])
        XCTAssertEqual(rows.map(\.outcome), [.response, .response, .response, .response, .response, .response,
                                             .response, .error, .pending])
        XCTAssertEqual(rows.map { $0.webSocket?.state }, [nil, nil, nil, .unknown, .unknown, .unknown, nil, nil, nil])
        XCTAssertEqual(rows.map { $0.webSocket?.retainedMessages }, [nil, nil, nil, .unknown, .unknown, .unknown, nil, nil, nil])
        let data = try JSONEncoder().encode(Report.project(flows, scope: .filtered))
        let reopened = try JSONDecoder().decode(Report.self, from: data)
        try reopened.validate()
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-"))
    }

    func testProtocolSwitchPrefersUnambiguousResponseEvidenceOverRequestAndScheme() throws {
        let requestedWebSocket = MessageSnapshot(headers: [Header("Upgrade", "websocket"), Header("Sec-WebSocket-Key", "private-key")])
        let requestedMixed = MessageSnapshot(headers: [Header("Upgrade", "websocket, h2c")])
        let selectedH2C = MessageSnapshot(headers: [Header("Upgrade", "h2c")])
        let selectedWebSocket = MessageSnapshot(headers: [Header("Upgrade", "WebSocket")])
        let conflict = MessageSnapshot(headers: [Header("Upgrade", "websocket"), Header("uPgRaDe", "h2c")])
        let responseMixed = MessageSnapshot(headers: [Header("Upgrade", "websocket, h2c")])
        let acceptAndConflict = MessageSnapshot(headers: [Header("Upgrade", "h2c"), Header("Sec-WebSocket-Accept", "private-accept")])
        let history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 1)))
        let flows = [TrafficFlow(id: "request-vs-response", status: 101, request: requestedWebSocket, response: selectedH2C),
                     TrafficFlow(id: "scheme-vs-response", url: "wss://private.test/socket", status: 101, response: selectedH2C),
                     TrafficFlow(id: "conflicting-headers", status: 101, request: requestedWebSocket, response: conflict),
                     TrafficFlow(id: "mixed-response", status: 101, request: requestedWebSocket, response: responseMixed),
                     TrafficFlow(id: "accept-vs-response", status: 101, request: requestedWebSocket, response: acceptAndConflict),
                     TrafficFlow(id: "truncated-response", status: 101, request: requestedWebSocket,
                                 response: .init(headers: [], headersTruncated: true)),
                     TrafficFlow(id: "truncated-selected-websocket", status: 101, request: requestedWebSocket,
                                 response: .init(headers: [Header("Upgrade", "websocket")], headersTruncated: true)),
                     TrafficFlow(id: "truncated-request", status: 101,
                                 request: .init(headers: requestedWebSocket.headers, headersTruncated: true)),
                     TrafficFlow(id: "mixed-request", status: 101, request: requestedMixed),
                     TrafficFlow(id: "mixed-request-selected-websocket", status: 101, request: requestedMixed, response: selectedWebSocket),
                     TrafficFlow(id: "accept", status: 101, request: requestedMixed,
                                 response: .init(headers: [Header("Sec-WebSocket-Accept", "private-accept")])),
                     TrafficFlow(id: "known-history", status: 101, response: conflict, webSocket: history),
                     TrafficFlow(id: "error-after-switch", status: 101, error: "private-error", response: selectedWebSocket)]
        let rows = try Report.project(flows, scope: .filtered).rows
        XCTAssertTrue(rows.prefix(9).allSatisfy { $0.kind == .http && $0.status == 101 && $0.webSocket == nil })
        XCTAssertEqual(rows.suffix(4).map(\.kind), [.webSocket, .webSocket, .webSocket, .webSocket])
        XCTAssertEqual(rows.suffix(4).map { $0.webSocket?.state }, [.unknown, .unknown, .active, .unknown])
        XCTAssertEqual(rows.last?.outcome, .error)
        XCTAssertEqual(rows[5].response?.headers.state, .truncated)
        XCTAssertEqual(rows[6].response?.headers.state, .truncated)
        XCTAssertEqual(rows[7].request?.headers.state, .truncated)
    }

    func testElapsedBucketsAndUnavailableMeasurements() throws {
        let intervals: [(Double?, Double?)] = [(0, 0), (0, 0.01), (0, 0.1), (0, 1), (0, 10),
                                                (1, 0), (Double.nan, 1), (0, Double.infinity), (nil, 1)]
        let flows = intervals.enumerated().map { TrafficFlow(id: "\($0.offset)", started: $0.element.0, ended: $0.element.1) }
        XCTAssertEqual(try Report.project(flows, scope: .filtered).rows.map(\.elapsed),
                       [.under10ms, .under100ms, .under1s, .under10s, .tenSecondsOrMore, .unknown, .unknown, .unknown, .unknown])
    }

    func testLimitsAndSemanticValidation() throws {
        let flow = TrafficFlow(id: "private", method: "GET", url: "https://example.test/x", status: 200)
        XCTAssertThrowsError(try Report.project([], scope: .filtered)) { XCTAssertEqual($0 as? Report.Error, .empty) }
        XCTAssertThrowsError(try Report.project([flow, flow], scope: .selection)) { XCTAssertEqual($0 as? Report.Error, .invalid) }
        XCTAssertThrowsError(try Report.project(Array(repeating: flow, count: Report.rowLimit + 1), scope: .filtered)) {
            XCTAssertEqual($0 as? Report.Error, .tooManyRows)
        }
        let maximum = try Report.project(Array(repeating: flow, count: Report.rowLimit), scope: .filtered)
        XCTAssertEqual(maximum.rows.last?.ordinal, Report.rowLimit)
        XCTAssertEqual(maximum.rows.last?.endpointGroup, 1)

        let report = try Report.project([flow], scope: .selection)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        let rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        let mutations: [(String, Any)] = [("ordinal", 2), ("endpointGroup", 0), ("endpointGroup", 2),
                                          ("status", 92837465), ("endpoint", "missing"), ("queryCount", "unknown"),
                                          ("method", "notApplicable"), ("kind", "opaque"), ("outcome", "pending")]
        for (field, value) in mutations {
            var tampered = object
            var row = rows[0]
            row[field] = value
            tampered["rows"] = [row]
            let changed = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: tampered))
            XCTAssertThrowsError(try changed.validate(), field) { XCTAssertEqual($0 as? Report.Error, .invalid) }
        }
        var badVersion = object
        badVersion["version"] = Int.max
        let changed = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: badVersion))
        XCTAssertThrowsError(try changed.validate())
    }

    func testRejectsContradictoryNestedBodyAndWebSocketEvidence() throws {
        let empty = TrafficFlow(id: "private", request: .init(body: .init(kind: .empty)))
        let report = try Report.project([empty], scope: .selection)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        var rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        var request = try XCTUnwrap(rows[0]["request"] as? [String: Any])
        var body = try XCTUnwrap(request["body"] as? [String: Any])
        body["size"] = "oneMiBOrMore"
        request["body"] = body
        rows[0]["request"] = request
        object["rows"] = rows
        let forged = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try forged.validate()) { XCTAssertEqual($0 as? Report.Error, .invalid) }

        // An empty HAR representation can independently report a larger wire size.
        let har = TrafficFlow(id: "private", response: .init(body: .init(kind: .empty), harBody: .empty, harWireBytes: 1048576))
        let imported = try Report.project([har], scope: .selection)
        XCTAssertEqual(imported.rows[0].response?.body.size, .oneMiBOrMore)
        try imported.validate()

        let ws = try Report.project([TrafficFlow(id: "private", status: 101,
                                                response: .init(headers: [Header("Upgrade", "websocket")]))], scope: .selection)
        object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ws)) as? [String: Any])
        rows = try XCTUnwrap(object["rows"] as? [[String: Any]])
        rows[0]["status"] = 200
        object["rows"] = rows
        let forgedSocket = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try forgedSocket.validate()) { XCTAssertEqual($0 as? Report.Error, .invalid) }
        rows[0].removeValue(forKey: "status")
        rows[0]["outcome"] = "unknown"
        object["rows"] = rows
        let missingStatus = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try missingStatus.validate()) { XCTAssertEqual($0 as? Report.Error, .invalid) }
    }

    func testProjectionHonorsCancellation() async throws {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Report.project([TrafficFlow(id: "private")], scope: .selection)
        }
        do {
            _ = try await task.value
            XCTFail("Canceled projection succeeded")
        } catch is CancellationError {
            // Expected even when the source contains just one row.
        }
    }
}
