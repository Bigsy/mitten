import XCTest
@testable import Mitten

final class TrafficQuickFilterTests: XCTestCase {
    private func flow(_ url: String = "https://example.test/resource", request: MessageSnapshot = .init(),
                      response: MessageSnapshot = .init()) -> TrafficFlow {
        TrafficFlow(id: "filter", url: url, request: request, response: response)
    }

    private func message(_ type: String) -> MessageSnapshot {
        MessageSnapshot(headers: [Header("cOnTeNt-TyPe", type)])
    }

    func testProtocolSchemesAndWebSocketPrecedence() {
        XCTAssertTrue(TrafficProtocolFilter.http.matches(flow("HTTP://example.test")))
        XCTAssertTrue(TrafficProtocolFilter.https.matches(flow()))
        XCTAssertFalse(TrafficProtocolFilter.http.matches(flow()))
        XCTAssertFalse(TrafficProtocolFilter.https.matches(flow("tcp://example.test")))
        for scheme in ["ws", "wss"] {
            let socket = flow("\(scheme)://example.test/live")
            XCTAssertTrue(TrafficProtocolFilter.webSocket.matches(socket))
            XCTAssertFalse(TrafficProtocolFilter.http.matches(socket))
            XCTAssertFalse(TrafficProtocolFilter.https.matches(socket))
        }
        let requestUpgrade = flow("http://example.test/live", request: .init(headers: [Header("uPgRaDe", "h2c, WebSocket")]))
        XCTAssertTrue(TrafficProtocolFilter.webSocket.matches(requestUpgrade))
        XCTAssertFalse(TrafficProtocolFilter.http.matches(requestUpgrade))
        let responseUpgrade = flow(response: .init(headers: [Header("Upgrade", "websocket")]))
        XCTAssertTrue(TrafficProtocolFilter.webSocket.matches(responseUpgrade))
        XCTAssertFalse(TrafficProtocolFilter.https.matches(responseUpgrade))
        XCTAssertFalse(TrafficProtocolFilter.webSocket.matches(flow(response: .init(headers: [Header("X-Upgrade", "websocket")]))))
        XCTAssertTrue(TrafficProtocolFilter.webSocket.matches(flow(request: .init(headers: [Header("Sec-WebSocket-Key", "abc")]))))
        XCTAssertTrue(TrafficProtocolFilter.webSocket.matches(flow(response: .init(headers: [Header("Sec-WebSocket-Accept", "def")]))))
    }

    func testOpaqueTunnelMatchesNoExplicitFilter() {
        var tunnel = flow("https://example.test/graphql", response: message("application/json"))
        tunnel.tunnel = FlowTunnel(key: "example.test")
        for filter in TrafficProtocolFilter.allCases { XCTAssertFalse(filter.matches(tunnel), "\(filter)") }
        for filter in TrafficContentFilter.allCases { XCTAssertFalse(filter.matches(tunnel), "\(filter)") }
    }

    func testDeclaredMIMEOnEitherSideAndParameters() {
        let cases: [(TrafficContentFilter, String)] = [
            (.json, "Application/Vnd.Parcel+JSON; charset=UTF-8"),
            (.json, "application/json"),
            (.json, "text/vnd.parcel+json"),
            (.form, "application/x-www-form-urlencoded"),
            (.form, "multipart/form-data; boundary=abc"),
            (.xml, "application/soap+xml"),
            (.xml, "text/xml"),
            (.xml, "text/vnd.parcel+xml"),
            (.js, "text/javascript"),
            (.css, "text/css"),
            (.graphQL, "application/graphql-response+json"),
            (.document, "text/html"),
            (.document, "application/pdf"),
            (.media, "image/png"),
            (.media, "audio/ogg"),
            (.media, "video/mp4")
        ]
        for (filter, type) in cases {
            XCTAssertTrue(filter.matches(flow(request: message(type))), "request \(type)")
            XCTAssertTrue(filter.matches(flow(response: message(type))), "response \(type)")
            XCTAssertFalse(TrafficContentFilter.other.matches(flow(request: message(type))), type)
        }
        let both = flow(request: message("application/json"), response: message("text/css"))
        XCTAssertTrue(TrafficContentFilter.json.matches(both))
        XCTAssertTrue(TrafficContentFilter.css.matches(both))
        XCTAssertFalse(TrafficContentFilter.other.matches(both))
    }

    func testPreviewMIMEFallbackAndDeclaredPrecedence() {
        let preview = MessageSnapshot(body: BodyPreview(kind: .unavailable, mime: "application/json"))
        XCTAssertTrue(TrafficContentFilter.json.matches(flow(request: preview)))
        let stream = MessageSnapshot(streamPreview: BodyPreview(kind: .text, mime: "text/css"))
        XCTAssertTrue(TrafficContentFilter.css.matches(flow(response: stream)))
        let declared = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                       body: BodyPreview(kind: .text, mime: "application/json"))
        XCTAssertTrue(TrafficContentFilter.document.matches(flow(response: declared)))
        XCTAssertFalse(TrafficContentFilter.json.matches(flow(response: declared)))
        let truncated = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                        body: BodyPreview(kind: .text, contentType: "application/json"),
                                        headersTruncated: true)
        XCTAssertTrue(TrafficContentFilter.json.matches(flow(request: truncated)))
        let har = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                  body: BodyPreview(kind: .text, mime: "application/json"), harBody: .text)
        XCTAssertTrue(TrafficContentFilter.json.matches(flow(response: har)))
        XCTAssertFalse(TrafficContentFilter.document.matches(flow(response: har)))
    }

    func testGraphQLEndpointAndOther() {
        XCTAssertTrue(TrafficContentFilter.graphQL.matches(flow("https://example.test/graphql?operation=lookup")))
        XCTAssertTrue(TrafficContentFilter.graphQL.matches(flow("https://example.test/api/graphql/")))
        XCTAssertFalse(TrafficContentFilter.other.matches(flow("https://example.test/graphql")))
        XCTAssertFalse(TrafficContentFilter.graphQL.matches(flow("https://example.test/query?next=/graphql")))
        XCTAssertFalse(TrafficContentFilter.graphQL.matches(flow("https://example.test/graphqlish")))
        XCTAssertTrue(TrafficContentFilter.other.matches(flow(response: message("application/octet-stream"))))
        XCTAssertTrue(TrafficContentFilter.other.matches(flow()))
        var truncated = flow("https://example.test/graphql")
        truncated.urlTruncated = true
        XCTAssertFalse(TrafficContentFilter.graphQL.matches(truncated))
        XCTAssertTrue(TrafficContentFilter.other.matches(truncated))
    }
}
