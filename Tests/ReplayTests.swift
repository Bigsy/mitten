import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ReplayTests: XCTestCase {
    private func original() -> TrafficFlow {
        var flow = TrafficFlow(id: "original", method: "POST", url: "http://localhost:8787/v1/orders?escape=%2F")
        flow.status = 422
        flow.request = .init(headers: [Header("Content-Type", "application/json"), Header("Content-Length", "14"),
                                       Header("Host", "old.example"), Header("Connection", "X-Hop"), Header("X-Hop", "remove")],
                             body: .init(kind: .text, text: #"{"quantity":0}"#, replayUTF8: true))
        return flow
    }

    func testEligibilityRejectsMissingOrLossyData() throws {
        let source = original()
        XCTAssertNil(source.replayUnavailable)
        var flow = source
        flow.request.body = .init(kind: .empty)
        XCTAssertNoThrow(try ReplayDraft(flow))
        flow = source; flow.urlTruncated = true
        XCTAssertThrowsError(try ReplayDraft(flow))
        flow = source; flow.request.headersTruncated = true
        XCTAssertThrowsError(try ReplayDraft(flow))
        flow = source; flow.request.headers = nil
        XCTAssertThrowsError(try ReplayDraft(flow))
        for kind in [BodyPreview.Kind.released, .binary, .unavailable] {
            flow = source; flow.request.body = .init(kind: kind)
            XCTAssertThrowsError(try ReplayDraft(flow))
        }
        flow = source; flow.request.body?.truncated = true
        XCTAssertThrowsError(try ReplayDraft(flow))
        flow = source; flow.request.body?.replayUTF8 = nil
        XCTAssertThrowsError(try ReplayDraft(flow))
        flow = source; flow.request.body = nil
        XCTAssertThrowsError(try ReplayDraft(flow))
    }

    func testInconsistentPreviewLengthsCannotSupplyReplayOrCurl() throws {
        var flow = original()
        for invalid in [BodyPreview(kind: .empty, byteCount: 1),
                        BodyPreview(kind: .text, text: "é", byteCount: 1, replayUTF8: true),
                        BodyPreview(kind: .text, text: "é", byteCount: 3, replayUTF8: true),
                        BodyPreview(kind: .text, byteCount: 0, replayUTF8: true)] {
            flow.request.body = invalid
            XCTAssertThrowsError(try ReplayInput(flow, hasSpool: false))
        }
        flow.request.body = .init(kind: .text, text: "é", byteCount: 2, replayUTF8: true)
        XCTAssertEqual(try ReplayInput(flow, hasSpool: false).body, "é")
        flow.request.stored = .init(bytes: 3, complete: true)
        flow.request.body?.byteCount = 3
        XCTAssertNotNil(try ReplayInput(flow, hasSpool: true).wire)
    }

    func testDraftIsIndependentAndTransportHeadersAreRebuilt() throws {
        let source = original()
        var draft = try ReplayDraft(source)
        draft.body = #"{"quantity":12}"#
        draft.url = "http://127.0.0.1:9999/orders?escape=%2F"
        let request = try draft.prepared()
        var validated = try draft.validated()
        XCTAssertNil(validated.httpBody)
        validated.httpBody = Data(draft.body.utf8)
        XCTAssertEqual(validated, request)
        XCTAssertEqual(source.request.body?.text, #"{"quantity":0}"#)
        XCTAssertEqual(source.status, 422)
        XCTAssertEqual(request.httpBody, Data(draft.body.utf8))
        XCTAssertEqual(request.url?.absoluteString, draft.url)
        for name in ["Host", "Content-Length", "Connection", "X-Hop"] {
            XCTAssertNil(request.value(forHTTPHeaderField: name))
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    }

    func testCharsetParametersCannotHideInQuotedValues() throws {
        var draft = try ReplayDraft(original())
        for value in [#"text/plain; profile="charset=utf-8"; charset=latin-1"#,
                      "text/plain; notcharset=utf-8; charset=latin-1",
                      "text/plain; charset=utf-8; charset=latin-1"] {
            draft.headers = "Content-Type: " + value
            XCTAssertThrowsError(try draft.prepared())
        }
        draft.headers = "Content-Type: text/plain; charset=\tutf-8"
        XCTAssertNoThrow(try draft.prepared())
        draft.headers = #"Content-Type: text/plain; profile="quoted; parameter"; charset="UTF-8""#
        XCTAssertNoThrow(try draft.prepared())
        draft.headers = "Content-Type: text/plain; charset=us-ascii"
        draft.body = "é"
        XCTAssertThrowsError(try draft.prepared())
    }

    func testInvalidEditsCannotSend() throws {
        var draft = try ReplayDraft(original())
        for url in ["file:///tmp/test", "https://user:pass@example.com/", "http://localhost/#fragment", "http://localhost:9999999999999999999/", "http://localhost:/", "http://localhost/x%zz", "bad url"] {
            draft.url = url
            XCTAssertThrowsError(try draft.prepared())
        }
        draft.url = "http://localhost/"
        for headers in ["Invalid", "X-Test: a\r\nInjected: yes", "X-Test: a\nX-Test: b", "Content-Encoding: gzip", "Upgrade: websocket", "X-Test: Ω"] {
            draft.headers = "Content-Type: application/json\n" + headers
            XCTAssertThrowsError(try draft.prepared())
        }
        draft.headers = ""
        XCTAssertThrowsError(try draft.prepared())
        draft.headers = "Content-Type: application/json"
        for method in ["CONNECT", "TRACE", "bad method", "GET", "HEAD", "pOsT"] {
            draft.method = method
            XCTAssertThrowsError(try draft.prepared())
        }
    }

    func testReplayPortBoundsAndIPv6Authority() throws {
        var draft = ReplayDraft()
        for host in ["example.test", "[::1]"] {
            for port in ["", ":1", ":65535", ":00443"] {
                draft.url = "https://\(host)\(port)/orders?port=0"
                XCTAssertEqual(try draft.prepared().url?.absoluteString, draft.url)
            }
            for port in ["0", "65536", "", "9999999999999999999"] {
                draft.url = "https://\(host):\(port)/orders"
                XCTAssertThrowsError(try draft.prepared(), draft.url)
            }
        }
    }

    func testGeneratedHeadersFitEditableSnapshotLimits() throws {
        var draft = try ReplayDraft(original())
        draft.method = "GET"
        draft.body = ""
        draft.headers = (0..<128).map { "X-Field-\($0): value" }.joined(separator: "\n")
        XCTAssertThrowsError(try draft.prepared())
        draft.headers = (0..<127).map { "X-Field-\($0): value" }.joined(separator: "\n")
        XCTAssertEqual(try draft.prepared().allHTTPHeaderFields?.count, 128)
    }

    func testExplicitSendsRemainDistinctAfterCaptureStops() async throws {
        let store = FlowStore()
        store.begin("replay-test")
        let source = original()
        store.apply([.event(.init(sessionID: "replay-test", type: .response, flowID: source.id,
                                  method: source.method, url: source.url, started: 0, status: 422, request: source.request))], from: "replay-test")
        store.end()
        let saved = store.flows[source.id]
        var draft = try ReplayDraft(try XCTUnwrap(saved))
        XCTAssertEqual(store.order.count, 1) // Opening or discarding a draft has no effect.
        store.setScope(try XCTUnwrap(TrafficScope.domain(source.url)))
        store.setFilter("status:4xx")
        draft.url = "http://127.0.0.1:1/failed-send"
        try store.sendRequest(draft)
        let first = try XCTUnwrap(store.selectedID)
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, first)
        store.setFilter("pending")
        try store.sendRequest(draft)
        XCTAssertEqual(store.filter, "")
        let second = try XCTUnwrap(store.selectedID)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(store.order.count, 3)
        XCTAssertEqual(store.flows[first]?.replayOf, source.id)
        store.setFilter("replay host:127.0.0.1 method:POST pending")
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), [first, second])
        XCTAssertEqual(store.retainedCount, 3)
        XCTAssertEqual(store.selected?.id, second)
        store.end()
        XCTAssertFalse(store.flows[first]?.interrupted ?? true)
        await eventually("both replays to end", timeout: .seconds(5)) {
            store.flows[first]?.isPending != true && store.flows[second]?.isPending != true
        }
        XCTAssertNotNil(store.flows[first]?.error)
        XCTAssertNotNil(store.flows[second]?.error)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        store.setFilter("replay host:127.0.0.1 method:POST failed")
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), [first, second])
        XCTAssertEqual(store.selected?.id, second)
        store.setFilter("")
        XCTAssertEqual(store.visibleRows.count, 3)
        XCTAssertEqual(store.flows[source.id], saved)
        store.setScope(try XCTUnwrap(TrafficScope.domain(draft.url)))
        store.setFilter("replay")
        store.selectOriginal(source.id)
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, source.id)
    }
}

extension ReplayTests {
    func testPartialTextPreviewOnlyDropsAValidUnfinishedUTF8Scalar() {
        XCTAssertNil(replayPreviewText(Data([0xff]), prefix: true))
        XCTAssertNil(replayPreviewText(Data([0x61, 0xf0, 0x80]), prefix: true))
        XCTAssertNil(replayPreviewText(Data([0x61, 0xe0, 0xa0]), prefix: false))
        XCTAssertEqual(replayPreviewText(Data([0x61, 0xe0, 0xa0]), prefix: true), "a")
        XCTAssertEqual(replayPreviewText(Data([0x61, 0xf0, 0x9f, 0x99]), prefix: true), "a")
    }

    func testByteDistinctEquivalentBodyInvalidatesOpenReplay() async throws {
        let store = FlowStore()
        store.begin("unicode")
        func update(_ text: String) {
            let message = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                          body: .init(kind: .text, text: text, truncated: false,
                                                      byteCount: text.utf8.count, replayUTF8: true))
            store.apply([.event(.init(sessionID: "unicode", type: .request, flowID: "row", method: "POST",
                                      url: "http://127.0.0.1:1/", request: message))], from: "unicode")
        }
        update("é e\u{301}")
        store.selectedID = "row"
        let draft = try await store.editRequest("row")
        update("e\u{301} é")
        XCTAssertThrowsError(try store.sendRequest(draft)) { XCTAssertTrue($0.localizedDescription.contains("changed")) }
        XCTAssertEqual(store.order, ["row"])
    }

    func testComposedUTF8BOMSurvivesCaptureCopyAndResend() async throws {
        let base = try startReplayOrigin()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        var draft = ReplayDraft()
        draft.url = base + "/upload?marker=bom"
        draft.method = "POST"
        draft.headers = "Content-Type: text/plain"
        draft.body = "\u{FEFF}Parcel"
        let bytes = Data(draft.body.utf8)
        XCTAssertEqual(replayPreviewText(bytes + Data([0xf0, 0x9f]), prefix: true), draft.body)
        try store.sendRequest(draft)
        let id = try XCTUnwrap(store.selectedID)
        let flow = try await finishedReplay(store, id)
        XCTAssertEqual(flow.request.body?.text, draft.body)
        let file = try makeTemporaryDirectory().appendingPathComponent("bom.mitten")
        try store.snapshot().write(to: file)
        try store.restore(CaptureFile.read(from: file), name: "bom.mitten")
        let curl = try await store.curlRequest(id)
        XCTAssertTrue(curl.text.contains(bytes.base64EncodedString()))
        let replay = try await store.editRequest(id)
        try await store.sendEditedRequest(replay)
        _ = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        let uploads = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(uploads.map(\.sha256), [hash(bytes), hash(bytes)])
    }

    func testAReusedRowIDCannotSendAnEarlierEditorDraft() async throws {
        let store = FlowStore()
        func install() throws {
            let spool = try SpoolFixture(self).spool()
            store.begin("reused", bodies: spool)
            try storedRequest(store, spool: spool, id: "same-row", url: "http://127.0.0.1:1/upload",
                              bytes: Data("same text".utf8))
        }
        defer { store.discardBodiesNow() }
        try install()
        let draft = try await store.editRequest("same-row")
        try install()
        do { try await store.sendEditedRequest(draft); XCTFail("A draft from an earlier presentation sent") }
        catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        XCTAssertEqual(store.order, ["same-row"])
    }

    func testLocalOriginResponsesAndSingleSendPolicy() async throws {
        let base = try startReplayOrigin()
        func send(_ path: String, quantity: Int? = nil) async throws -> (MessageSnapshot, Int?, String?) {
            var draft = try ReplayDraft(original())
            draft.url = base + path
            draft.body = quantity.map { "{\"quantity\":\($0)}" } ?? ""
            let request = try draft.prepared()
            return await withCheckedContinuation { continuation in
                ReplayTransport { snapshot, status, error, _ in
                    continuation.resume(returning: (snapshot, status, error))
                }.send(request)
            }
        }
        let invalid = try await send("/v1/orders?escape=%2F", quantity: 0)
        XCTAssertEqual(invalid.1, 422)
        let corrected = try await send("/v1/orders?escape=%2F", quantity: 12)
        XCTAssertEqual(corrected.1, 201)
        XCTAssertEqual(corrected.0.body?.text, #"{"ok":true,"received":{"quantity":12}}"#)
        let redirect = try await send("/redirect")
        XCTAssertEqual(redirect.1, 303)
        XCTAssertEqual(redirect.0.body?.text, "response")
        let auth = try await send("/auth")
        XCTAssertEqual(auth.1, 401)
        XCTAssertEqual(auth.0.body?.kind, .unavailable)
        XCTAssertTrue(auth.2?.contains("Authentication required") == true)
        let largeHeaders = try await send("/headers")
        XCTAssertTrue(largeHeaders.0.headersTruncated == true)
        XCTAssertLessThanOrEqual(largeHeaders.0.headers?.count ?? 0, 128)
        XCTAssertLessThanOrEqual(largeHeaders.0.headers?.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count }) ?? 0, 32 * 1024)
        let retained = try XCTUnwrap(largeHeaders.0.headers).map { $0.name.lowercased() }
        let fixtureNames = (0..<150).map { "x-large-\($0)" }
        let kept = try XCTUnwrap(fixtureNames.first { retained.contains($0) })
        let omitted = try XCTUnwrap(fixtureNames.reversed().first { candidate in
            !retained.contains { $0.contains(candidate) }
        })
        let truncated = TrafficFlow(id: "truncated", response: largeHeaders.0)
        XCTAssertTrue(TrafficQuery("header:\(kept)").matches(truncated, target: nil))
        XCTAssertFalse(TrafficQuery("header:\(omitted)").matches(truncated, target: nil))
        let utf8 = try await send("/utf8")
        XCTAssertEqual(utf8.0.body?.kind, .text)
        XCTAssertEqual(utf8.0.body?.text?.count, 65535)
        XCTAssertTrue(utf8.0.body?.truncated == true)
        let counts = try await send("/counts")
        let data = try XCTUnwrap(counts.0.body?.text?.data(using: .utf8))
        let received = try JSONDecoder().decode([String: Int].self, from: data)
        XCTAssertEqual(received["/auth"], 1)
        XCTAssertEqual(received["/redirect"], 1)
        XCTAssertNil(received["/followed"])
    }

    func testEvictionNeverLeavesDanglingReplayLinks() throws {
        let store = FlowStore(rowLimit: 3)
        store.begin("retention")
        let source = original()
        store.apply([.event(.init(sessionID: "retention", type: .response, flowID: source.id,
                                  method: source.method, url: source.url, started: 0, status: 422, request: source.request))], from: "retention")
        var draft = try ReplayDraft(source)
        draft.url = "http://127.0.0.1:1/"
        try store.sendRequest(draft)
        let replay = store.selectedID
        store.setFilter("no-match")
        store.apply([.event(.init(sessionID: "retention", type: .request, flowID: "new1")),
                     .event(.init(sessionID: "retention", type: .request, flowID: "new2"))], from: "retention")
        XCTAssertNotNil(store.flows[source.id])
        XCTAssertNotNil(replay.flatMap { store.flows[$0] })
        store.selectedID = "new2"
        store.apply([.event(.init(sessionID: "retention", type: .request, flowID: "new3"))], from: "retention")
        XCTAssertNil(store.flows[source.id])
        XCTAssertNil(replay.flatMap { store.flows[$0] })
        XCTAssertLessThanOrEqual(store.order.count, 3)
    }
}
