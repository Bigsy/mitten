import Foundation
import XCTest
@testable import Mitten

final class RewriteEditTests: XCTestCase {
    func testSharedRewriteValidation() throws {
        struct Vectors: Decodable {
            let accepted: [RewriteEdit]
            let rejected: [RewriteEdit]
        }
        let data = try Data(contentsOf: vectorURL("rewrite-rules.json"))
        let shared = try JSONDecoder().decode(Vectors.self, from: data)
        for (edits, valid) in [(shared.accepted, true), (shared.rejected, false)] {
            for edit in edits {
                XCTAssertEqual((try? edit.validate()) != nil, valid,
                               "\(edit.kind.rawValue) \(edit.name.debugDescription) \(edit.value.debugDescription)")
            }
        }
    }

    func testWireEncodingKeepsLeadingUTF8BOMForQueryValueAndJSONRejectsIt() throws {
        var edit = RewriteEdit(phase: .request, kind: .query, name: "flag", value: "\u{feff}true", remove: false)
        let encoded = try JSONEncoder().encode(edit)
        XCTAssertEqual(try JSONDecoder().decode(RewriteEdit.self, from: encoded), edit)
        var flow = exchange()
        flow.url = "https://parcel.test/orders?flag=old"
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "=old", after: "=%EF%BB%BFtrue"))
        edit.kind = .json
        edit.name = "/flag"
        XCTAssertThrowsError(try edit.validate())
    }

    func testValidationBoundsAndByteExactEquality() throws {
        let longest = String(repeating: "a", count: RewriteEdit.bodyLimit - 2)
        var edit = RewriteEdit(phase: .request, kind: .json, name: "/key", value: "\"\(longest)\"", remove: false)
        XCTAssertNoThrow(try edit.validate())
        edit.value += " "
        XCTAssertThrowsError(try edit.validate())
        edit.value = "true"
        edit.name = String(repeating: "/a", count: JSONLimits.depth)
        XCTAssertNoThrow(try edit.validate())
        edit.name += "/a"
        XCTAssertThrowsError(try edit.validate())
        edit.name = "/" + String(repeating: "é", count: 2_047) + "a"
        XCTAssertEqual(edit.name.utf8.count, 4_096)
        XCTAssertNoThrow(try edit.validate())
        edit.name += "a"
        XCTAssertEqual(edit.name.utf8.count, 4_097)
        XCTAssertThrowsError(try edit.validate())

        edit.name = "/café"
        var other = edit
        other.name = "/cafe\u{301}"
        XCTAssertEqual(edit.name, other.name)
        XCTAssertNotEqual(edit, other)
        other = edit
        edit.value = "\"café\""
        other.value = "\"cafe\u{301}\""
        XCTAssertNotEqual(edit, other)
    }

    func testQueryPreviewPreservesOriginalSpellingAndRejectsAmbiguity() throws {
        var flow = exchange()
        flow.url = "https://parcel.test/orders?other=%2f&&f%6cag&x=one+two"
        var edit = RewriteEdit(phase: .request, kind: .query, name: "flag", value: "yes +é", remove: false)
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "", after: "=yes%20%2B%C3%A9"))
        edit.value = ""
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "", after: "="))
        edit.remove = true
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "", after: nil))
        flow.url = "https://parcel.test/orders?f%6cag=%2f&x=keep"
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "=%2f", after: nil))
        flow.url = "https://parcel.test/orders?flag=&f%6cag"
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Aliased duplicate query key") }
        flow.url = "https://parcel.test/orders?flag=yes&x=%3G"
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Malformed unrelated query escape") }
        flow.url = "https://parcel.test/orders?flag=yes;x=other"
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Ambiguous semicolon separator") }
        flow.url = "https://parcel.test/orders?flag=yes%3Bother"
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "=yes%3Bother", after: nil))
    }

    func testHeaderAndStatusPreviewUseBufferedPhase() throws {
        var flow = exchange()
        flow.response.headers = [.init("X-Fixture", "old")]
        let header = RewriteEdit(phase: .response, kind: .header, name: "x-fixture", value: "new", remove: false)
        XCTAssertEqual(try preview(header, of: flow), .change(before: "old", after: "new"))
        flow.response.headers = []
        XCTAssertEqual(try preview(header, of: flow), .change(before: nil, after: "new"))
        let removal = RewriteEdit(phase: .response, kind: .header, name: "x-fixture", value: "", remove: true)
        guard case .unavailable = try preview(removal, of: flow) else { return XCTFail("Missing header") }
        flow.response.headers = (0..<MessageLimits.headerCount).map { .init("X-Sample-\($0)", "sample") }
        guard case .unavailable = try preview(header, of: flow) else { return XCTFail("Header capture count") }
        flow.response.headers = [.init("Connection", "X-Fixture")]
        guard case .unavailable = try preview(header, of: flow) else { return XCTFail("Connection-nominated header") }
        flow.response.headers = [.init("X-Fixture", "one"), .init("x-fixture", "two")]
        guard case .unavailable = try preview(header, of: flow) else { return XCTFail("Duplicate header") }

        let status = RewriteEdit(phase: .response, kind: .status, name: "", value: "503", remove: false)
        XCTAssertEqual(try preview(status, of: flow), .change(before: "200", after: "503"))
        flow.response.streamPreview = .init(kind: .text, text: "partial")
        guard case .unavailable = try preview(status, of: flow) else { return XCTFail("Streamed response") }
        flow.response.streamPreview = nil
        flow.method = "HEAD"
        guard case .unavailable = try preview(status, of: flow) else { return XCTFail("HEAD response") }
        flow.method = "POST"
        flow.status = 205
        guard case .unavailable = try preview(status, of: flow) else { return XCTFail("Bodyless response status") }
        flow.status = 206
        guard case .unavailable = try preview(status, of: flow) else { return XCTFail("Partial response status") }
        flow.status = 416
        flow.response.headers = [.init("Content-Range", "bytes */100")]
        guard case .unavailable = try preview(status, of: flow) else { return XCTFail("Content-Range response status") }
        flow.status = 101
        flow.response.headers = []
        guard case .unavailable = try preview(header, of: flow) else { return XCTFail("Upgrade response status") }
        flow.status = 200
        flow.response.headers = [.init("Upgrade", "websocket")]
        guard case .unavailable = try preview(header, of: flow) else { return XCTFail("Upgrade response header") }
    }

    func testJSONPreviewUsesOriginalTokensAndRejectsIncompleteOrAmbiguousBodies() throws {
        let edit = RewriteEdit(phase: .request, kind: .json, name: "/features/~0a~1b", value: "\r\n true ", remove: false)
        var flow = exchange(requestJSON: #"{ "unrelated": 1e10000000, "features": { "~a/b": 9007199254740993.125 }}"#)
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "9007199254740993.125", after: "true"))
        flow = exchange(requestJSON: #"{"features":{"~a/b":true},"elsewhere":[{"same":0,"\u0073ame":1}]}"#)
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Duplicate sibling key") }
        flow = exchange(requestJSON: #"{"features":[{"~a/b":3}]}"#)
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Array traversal") }
        flow = exchange(requestJSON: #"{"features":{"~a/b":3}}"#)
        flow.request.body?.replayUTF8 = false
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Unproven wire bytes") }
        flow.request.body?.replayUTF8 = true
        flow.request.headers?.append(.init("Content-Digest", "digest"))
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Digest-protected bytes") }
    }

    func testJSONPreviewDistinguishesUnicodeKeySpellingsAndEmptyKeys() throws {
        let flow = exchange(requestJSON: "{\"\":0,\"café\":1,\"cafe\u{301}\":2}")
        var edit = RewriteEdit(phase: .request, kind: .json, name: "/café", value: "", remove: true)
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "1", after: nil))
        edit.name = "/cafe\u{301}"
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "2", after: nil))
        edit.name = "/"
        XCTAssertEqual(try preview(edit, of: flow), .change(before: "0", after: nil))
    }

    func testJSONPreviewChecksMediaTypeFramingAndResponseValidators() throws {
        let text = #"{"key":"café"}"#
        var flow = exchange(requestJSON: text)
        flow.response = flow.request
        let edit = RewriteEdit(phase: .response, kind: .json, name: "/key", value: "true", remove: false)
        let type = Header("Content-Type", "application/json")
        let length = Header("Content-Length", "000\(text.utf8.count)")
        let invalidHeaders: [[Header]] = [
            [.init("Content-Type", "application/+json")],
            [.init("Content-Type", "application/foo bar+json")],
            [.init("Content-Type", "\u{00a0}application/json")],
            [.init("Content-Type", "application/json; charset=utf-8; charset=utf-8")],
            [type, .init("Content-Length", String(text.count))],
            [type, .init("Content-Length", " \(text.utf8.count)")],
            [type, length, length],
            [type, length, .init("Transfer-Encoding", "chunked")],
            [type, .init("Transfer-Encoding", "gzip, chunked")],
            [type, .init("ETag", "\"origin-tag\"")],
            [type, .init("Last-Modified", "Wed, 16 Dec 2026 12:00:00 GMT")]
        ]
        for headers in invalidHeaders {
            flow.response.headers = headers
            guard case .unavailable = try preview(edit, of: flow) else {
                return XCTFail("Expected unavailable preview with \(headers)")
            }
        }
        for framing in [length, .init("Transfer-Encoding", "chunked")] {
            flow.response.headers = [type, framing]
            XCTAssertEqual(try preview(edit, of: flow), .change(before: #""café""#, after: "true"))
        }
        flow.status = 206
        flow.response.headers = [type]
        guard case .unavailable = try preview(edit, of: flow) else { return XCTFail("Partial JSON response") }
    }

    private func exchange(requestJSON: String? = nil) -> TrafficFlow {
        var flow = TrafficFlow(id: "parcel", method: "POST", url: "https://parcel.test/orders", status: 200)
        flow.request = .init(headers: [], body: .init(kind: .empty))
        flow.response = .init(headers: [], body: .init(kind: .empty))
        if let requestJSON {
            flow.request = .init(headers: [.init("Content-Type", "application/vnd.parcel+json; charset=\"UTF-8\"")],
                                 body: .init(kind: .text, text: requestJSON, truncated: false,
                                             byteCount: requestJSON.utf8.count, replayUTF8: true))
        }
        return flow
    }

    private func preview(_ edit: RewriteEdit, of flow: TrafficFlow) throws -> RewriteEdit.Preview {
        try edit.preview(of: flow, spool: nil, availability: .none)
    }
}
