import Foundation
import XCTest
@testable import Mitten

final class ResponseMockTests: XCTestCase {
    private let target = TargetLabel(name: "Parcel", pid: 123)
    private func original() -> TrafficFlow {
        TrafficFlow(id: "order", method: "POST", url: "http://localhost:8787/order?q=%2F",
                    status: 422, response: .init(headers: [Header("Content-Length", "3"), Header("Connection", "X-Hop"),
                                                           Header("X-Hop", "hop"), Header("Content-Type", "text/plain")],
                                                body: .init(kind: .text, text: "bad", replayUTF8: true)), origin: target)
    }

    private func draft(_ flow: TrafficFlow) throws -> SavedMockDraft {
        try SavedMockDraft(flow: flow, app: "bundle:parcel.fixture", appTitle: target.name)
    }

    private func reply(_ draft: SavedMockDraft) throws -> ResponseMock.Reply {
        guard case .mock(let reply) = try draft.savedRule().action else {
            throw ReplayProblem(message: "Expected a mock response.")
        }
        return reply
    }

    func testSaveDraftUsesOriginalBytesAndStripsTransportHeaders() throws {
        var rule = try draft(original())
        XCTAssertEqual(rule.headers, "Content-Type: text/plain")
        XCTAssertEqual(rule.body, "bad")
        XCTAssertEqual(rule.status, "422")
        rule.status = "500"
        rule.body = "offline"
        let saved = try rule.savedRule()
        XCTAssertEqual(saved.id, rule.id)
        XCTAssertTrue(saved.enabled)
        XCTAssertEqual(try reply(rule).status, 500)
        XCTAssertEqual(try reply(rule).body, "offline")
        guard case .exact(let method, let url) = saved.match else { return XCTFail("Expected an exact rule") }
        XCTAssertEqual(method, "POST")
        XCTAssertEqual(url, "http://localhost:8787/order?q=%2F")
    }

    func testEachAppScopedDraftUsesOnlyTheCapturedDestination() throws {
        var flow = original()
        flow.destination = "127.0.0.1:8787"
        let first = try draft(flow)
        flow.destination = "[::1]:8787"
        let second = try draft(flow)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.rule.app, "bundle:parcel.fixture")
        XCTAssertEqual(second.rule.localhostPort, 8787)
        XCTAssertEqual(first.rule.cachedAddresses, ["127.0.0.1:8787"])
        XCTAssertEqual(second.rule.cachedAddresses, ["[::1]:8787"])
    }

    func testMockMarkerSurvivesCaptureRoundTrip() throws {
        var flow = original()
        flow.apply(FlowEvent(sessionID: "run", type: .response, status: 500, mocked: true), origin: target)
        XCTAssertTrue(TrafficRow(flow, target: target).status.contains("Mock"))
        let restored = try JSONDecoder().decode(TrafficFlow.self, from: JSONEncoder().encode(flow))
        XCTAssertEqual(restored, flow)
        XCTAssertEqual(restored.status, 500)
    }


    func testCharsetHeadAndRepeatedResponseFields() throws {
        var rule = try draft(original())
        rule.body = "café"
        for codec in ["iso-8859-1", "ascii", "utf-16"] {
            rule.headers = "Content-Type: text/plain; charset=" + codec
            XCTAssertThrowsError(try reply(rule))
        }
        rule.headers = "Content-Type: text/plain; charset=utf-8\nSet-Cookie: a=1\nSet-Cookie: b=2"
        XCTAssertEqual(try reply(rule).headers.suffix(2), [Header("Set-Cookie", "a=1"), Header("Set-Cookie", "b=2")])
        var head = original()
        head.method = "head"
        rule = try draft(head)
        XCTAssertThrowsError(try reply(rule))
        rule.body = ""
        XCTAssertNoThrow(try reply(rule))
    }

    func testEmptyPreviewStillRequiresIdentityEncoding() throws {
        var flow = original()
        flow.response.body = .init(kind: .empty)
        for encoding: String? in [nil, "identity"] {
            flow.response.headers = encoding.map { [Header("Content-Encoding", $0)] } ?? []
            XCTAssertEqual(try draft(flow).body, "")
        }
        for encoding in ["gzip", "fixture-unknown"] {
            flow.response.headers = [Header("Content-Encoding", encoding)]
            XCTAssertThrowsError(try draft(flow))
        }
        flow.response.headers = []
        flow.response.stored = .init(bytes: 0, complete: true, encoding: "gzip")
        XCTAssertThrowsError(try ResponseMock.requireIdentityBody(flow))
    }

    func testHeaderLimitsReserveRoomForTheManagedLength() throws {
        let count = MessageLimits.headerCount - 1
        let fields = Array(repeating: "X: v", count: count)
        let latin1 = String(repeating: "é", count: 16 * 1024 - 32 - 9)
        func makeReply(_ headers: String) throws -> ResponseMock.Reply {
            try ResponseMock.reply(status: "200", headers: headers, body: "", method: "GET")
        }
        XCTAssertEqual(try makeReply(fields.joined(separator: "\n")).headers.count, count)
        XCTAssertThrowsError(try makeReply((fields + ["X: v"]).joined(separator: "\n")))
        XCTAssertEqual(try makeReply("X: " + latin1).headers, [Header("X", latin1)])
        XCTAssertThrowsError(try makeReply("X: " + latin1 + "é"))
    }

    func testIncompleteBodiesAndInvalidEdits() throws {
        var flow = original()
        for preview: BodyPreview? in [nil, .init(kind: .unavailable), .init(kind: .binary), .init(kind: .released),
                                      .init(kind: .text, text: "cut", truncated: true),
                                      .init(kind: .text, text: "decoded", replayUTF8: false)] {
            flow.response.body = preview
            XCTAssertThrowsError(try draft(flow))
        }
        var rule = try draft(original())
        for status in ["", "101", "999", "204", "205", "304"] {
            rule.status = status
            XCTAssertThrowsError(try reply(rule))
        }
        rule.status = "500"
        for field in ["Content-Length: 100", "Bad Name: value", "X: ok\rbad", "Content-Encoding: gzip"] {
            rule.headers = field
            XCTAssertThrowsError(try reply(rule))
        }
    }
}
