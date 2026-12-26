import Foundation
import XCTest
@testable import Mitten

@MainActor
final class HARExportTests: HARExportTestCase {
    private func parcel() -> [TrafficFlow] {
        let request = MessageSnapshot(headers: [Header("Authorization", "Bearer DUMMY_AUTH"),
                                               Header("Proxy-Authorization", "DUMMY_PROXY"),
                                               Header("X-Api-Key", "DUMMY_API"),
                                               Header("Cookie", "first=DUMMY_COOKIE; second=DUMMY_SECOND")],
                                      body: .init(kind: .text, text: #"{"items":[{"access_token":"DUMMY_TOKEN","quantity":12}],"Password":{"old":"DUMMY_PASSWORD"}}"#,
                                                  mime: "application/json"))
        let response = MessageSnapshot(headers: [Header("Set-Cookie", "x=DUMMY_SET; Path=/"),
                                                Header("Set-Cookie", "y=DUMMY_OTHER"),
                                                Header("Location", "https://parcel.test/done?sig=DUMMY_SIG")],
                                       body: .init(kind: .text, text: "order=12&api%5Fkey=DUMMY_FORM&order=17",
                                                   mime: "application/x-www-form-urlencoded"))
        return [
            TrafficFlow(id: "order", method: "POST", url: "https://DUMMY_USER:DUMMY_PASS@parcel.test/order?token=DUMMY_QUERY&token=DUMMY_REPEAT#DUMMY_FRAGMENT",
                        started: 1700000000, ended: 1700000000.25, status: 302, statusReason: "DUMMY_REASON",
                        request: request, response: response),
            TrafficFlow(id: "failure", method: "POST", url: "https://parcel.test/failed", error: "DUMMY_ERROR",
                        request: .init(body: .init(kind: .text, text: #"{"partial":"DUMMY_PARTIAL"}"#, truncated: true,
                                                   mime: "application/json", byteCount: 120000))),
            TrafficFlow(id: "excluded", method: "GET", url: "https://parcel.test/hidden")
        ]
    }

    func testExportTimingPartitionsElapsedTimeWithoutDoubleCounting() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("timing.har")
        var flow = TrafficFlow(id: "timed", method: "POST", url: "https://parcel.test/",
                               started: 100, ended: 101, status: 200)
        func check(_ timing: RequestTiming?, _ expected: [Double], tcp: Double? = nil, tls: Double? = nil) throws {
            flow.timing = timing
            try HARExport(flows: [flow]).write(to: url)
            let entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
            let timings = try XCTUnwrap(entry["timings"] as? Object)
            let values = try ["send", "wait", "receive"].map { try XCTUnwrap(timings[$0] as? Double) }
            XCTAssertEqual(timings["_mittenTCPConnect"] as? Double, tcp)
            XCTAssertEqual(timings["_mittenTLSHandshake"] as? Double, tls)
            XCTAssertEqual(values, expected)
            XCTAssertEqual(values.reduce(0, +), entry["time"] as? Double)
        }
        try check(.init(requestEnd: 100.125, responseStart: 100.375, responseEnd: 101,
                        connectStart: 100, tcpEstablished: 100.25, tlsEstablished: 100.375),
                  [125, 250, 625], tcp: 250, tls: 125)
        try check(.init(requestEnd: 100.5, responseStart: 100.375, responseEnd: 101), [375, 0, 625])
        try check(.init(responseStart: 100.375, responseEnd: 101), [0, 375, 625])
        try check(.init(requestEnd: 100.5, responseStart: 102, responseEnd: 101), [500, 500, 0])
        try check(.init(requestEnd: 100.125, responseEnd: 101), [125, 875, 0])
        try check(nil, [0, 1000, 0])
    }

    func testReopenedFilteredExportRemovesSecretsAcrossRepresentations() throws {
        let directory = try makeTemporaryDirectory()
        let store = FlowStore()
        var file = store.snapshot()
        file.flows = parcel()
        file.filter = "method:POST"
        file.selectedID = "order"
        let original = directory.appendingPathComponent("parcel.mitten")
        try file.write(to: original)
        try store.restore(CaptureFile.read(from: original), name: original.lastPathComponent)
        let sentinel = "PRIVATE_NOTE_HAR_SENTINEL"
        try store.applyNote(sentinel, to: XCTUnwrap(store.noteTarget(for: "order")))
        let before = store.snapshot().flows
        let snapshot = HARScope.filtered.snapshot(in: store)
        XCTAssertEqual(snapshot.map(\.id), ["order", "failure"])
        XCTAssertEqual(HARScope.selection.snapshot(in: store).map(\.id), ["order"])
        let output = directory.appendingPathComponent("parcel.har")
        try HARExport(flows: snapshot).write(to: output)
        let data = try Data(contentsOf: output)
        let raw = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(raw.contains(sentinel))
        for (scope, redacted) in [(HARScope.selection, true), (.selection, false), (.filtered, false)] {
            try HARExport(flows: scope.snapshot(in: store), redacted: redacted).write(to: output)
            XCTAssertFalse(try String(contentsOf: output, encoding: .utf8).contains(sentinel))
        }
        XCTAssertFalse(raw.contains("DUMMY_"))
        XCTAssertFalse(raw.contains("/hidden"))
        let entries = try entries(data)
        XCTAssertEqual(entries.count, 2)
        let request = try XCTUnwrap(entries[0]["request"] as? Object)
        XCTAssertEqual((request["queryString"] as? [Object])?.count, 2)
        XCTAssertEqual((request["cookies"] as? [Object])?.count, 0)
        let post = try XCTUnwrap(request["postData"] as? Object)
        XCTAssertTrue((post["text"] as? String)?.contains(#""quantity":12"#) == true)
        let response = try XCTUnwrap(entries[0]["response"] as? Object)
        XCTAssertEqual((response["headers"] as? [Object])?.count, 3)
        XCTAssertEqual((response["content"] as? Object)?["text"] as? String, "order=12&api%5Fkey=%5BREDACTED%5D&order=17")
        XCTAssertEqual(entries[0]["time"] as? Double, 250)
        XCTAssertTrue((entries[1]["comment"] as? String)?.contains("failed") == true)
        let partial = try XCTUnwrap(entries[1]["request"] as? Object)
        XCTAssertNil(partial["postData"])
        XCTAssertEqual(partial["bodySize"] as? Int, 120000)
        XCTAssertTrue((partial["comment"] as? String)?.contains("Truncated") == true)
        XCTAssertEqual(store.snapshot().flows, before)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Parcel-redacted.har"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLiveSnapshotSurvivesFilterChangeUpdatesAndEviction() throws {
        let store = FlowStore(rowLimit: 3)
        store.begin(PreviewFixture.session)
        store.apply(PreviewFixture.events(for: 2), from: PreviewFixture.session)
        store.selectedID = "order-17"
        let selection = HARScope.selection.snapshot(in: store)
        XCTAssertEqual(selection.count, 1)
        store.setFilter("status:999")
        XCTAssertTrue(HARScope.selection.snapshot(in: store).isEmpty)
        XCTAssertTrue(HARScope.filtered.snapshot(in: store).isEmpty)
        store.selectedID = nil
        store.apply((20..<26).flatMap { PreviewFixture.events(for: $0) }, from: PreviewFixture.session)
        XCTAssertNil(store.flows["order-17"])
        let url = try makeTemporaryDirectory().appendingPathComponent("selected.har")
        try HARExport(flows: selection).write(to: url)
        let entries = try entries(Data(contentsOf: url))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual((try XCTUnwrap(entries.first)["response"] as? Object)?["status"] as? Int, 422)
    }

    func testUnredactedRetainedTextCookiesAndPartialBody() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("raw.har")
        let flows = parcel()
        try HARExport(flows: flows, redacted: false).write(to: url)
        let entries = try entries(Data(contentsOf: url))
        let request = try XCTUnwrap(entries[0]["request"] as? Object)
        XCTAssertEqual(request["url"] as? String, flows[0].url?.components(separatedBy: "#").first)
        XCTAssertEqual((request["cookies"] as? [[String: String]])?.map { $0["value"] }, ["DUMMY_COOKIE", "DUMMY_SECOND"])
        XCTAssertEqual((request["postData"] as? Object)?["text"] as? String, flows[0].request.body?.text)
        let response = try XCTUnwrap(entries[0]["response"] as? Object)
        XCTAssertEqual((response["cookies"] as? [[String: String]])?.map { $0["value"] }, ["DUMMY_SET", "DUMMY_OTHER"])
        let partial = try XCTUnwrap(entries[1]["request"] as? Object)
        XCTAssertEqual((partial["postData"] as? Object)?["text"] as? String, flows[1].request.body?.text)
        XCTAssertTrue((partial["comment"] as? String)?.contains("truncated") == true)
    }

    func testJSONRedactionPreservesDuplicateKeysAndExactNumbers() throws {
        let text = #"{"n":1234567890123456789012345678901234567890123,"n":1e-40,"p\u0061ssword":{"old":"DUMMY_OLD"},"password":["DUMMY_NEW"],"ok":true}"#
        let body = BodyPreview(kind: .text, text: text, mime: "application/problem+json")
        let flow = TrafficFlow(id: "json", response: .init(body: body))
        let url = try makeTemporaryDirectory().appendingPathComponent("lexemes.har")
        try HARExport(flows: [flow]).write(to: url)
        let entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        let response = try XCTUnwrap(entry["response"] as? Object)
        let content = try XCTUnwrap(response["content"] as? Object)
        XCTAssertEqual(content["text"] as? String, #"{"n":1234567890123456789012345678901234567890123,"n":1e-40,"p\u0061ssword":"[REDACTED]","password":"[REDACTED]","ok":true}"#)
    }

    func testOAuthCredentialsFormDelimitersAndDuplicateDeviceCode() throws {
        let json = #"{"clientAssertion":"DUMMY_A","authorization":{"header":"DUMMY_B"},"userPwd":"DUMMY_C","authCode":"DUMMY_D","user_code":"DUMMY_DEVICE","verification_uri_complete":"https://parcel.test/activate?user_code=DUMMY_DEVICE"}"#
        let form = "note=ordinary&\u{0301}password=DUMMY_DELIMITER&assertion=DUMMY_ASSERTION&code_verifier=DUMMY_PKCE&client_assertion=DUMMY_CLIENT&userPwd=DUMMY_PWD"
        let messages = [MessageSnapshot(body: .init(kind: .text, text: json, mime: "application/json")),
                        MessageSnapshot(body: .init(kind: .text, text: form, mime: "application/x-www-form-urlencoded"))]
        let flows = [TrafficFlow(id: "one", request: messages[0], response: messages[1]),
                     TrafficFlow(id: "two", request: messages[1], response: messages[0])]
        let url = try makeTemporaryDirectory().appendingPathComponent("oauth.har")
        try HARExport(flows: flows).write(to: url)
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(raw.contains("DUMMY_"))
        XCTAssertTrue(raw.contains("note=ordinary"))
    }

    func testPaddedOpaqueQueryAndRelativeRedirects() throws {
        let locations = ["/next?RFVNTVlfVE9LRU4=", "//DUMMY_USER:DUMMY_PASS@parcel.test/next?code=DUMMY_CODE",
                         "///DUMMY_USER:DUMMY_PASS@parcel.test/next", "////DUMMY_USER:DUMMY_PASS@parcel.test/next",
                         "/;session=x//DUMMY_USER:DUMMY_PASS@parcel.test/next"]
        let flows = locations.enumerated().map { index, location in
            TrafficFlow(id: String(index), url: "https://parcel.test/go;jsessionid=DUMMY_PATH?RFVNTVlfVE9LRU4==",
                        status: 302, response: .init(headers: [Header("Location", location)]))
        }
        let url = try makeTemporaryDirectory().appendingPathComponent("redirects.har")
        try HARExport(flows: flows).write(to: url)
        let raw = try Data(contentsOf: url)
        for marker in ["RFVNTVlfVE9LRU4", "DUMMY_"] { XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains(marker)) }
        let exported = try entries(raw)
        XCTAssertEqual(exported.count, locations.count)
        for (entry, prefix) in zip(exported, ["/next?", "//parcel.test/next?", "about:blank", "about:blank", "about:blank"]) {
            let response = try XCTUnwrap(entry["response"] as? Object)
            let target = try XCTUnwrap(response["redirectURL"] as? String)
            XCTAssertTrue(target.hasPrefix(prefix))
            XCTAssertEqual((response["headers"] as? [[String: String]])?.first?["value"], target)
        }
    }

    func testReportedDecodedAndEncodedByteCountsAndRawMIME() throws {
        let headers = [Header("Content-Type", "application/json; charset=utf-8"), Header("Content-Encoding", "gzip")]
        let body = BodyPreview(kind: .text, text: "{}", mime: "application/json", byteCount: 2)
        let flows = [TrafficFlow(id: "capture", response: .init(headers: headers, body: body)),
                     TrafficFlow(id: "replay", response: .init(headers: headers, body: body), isLocallySent: true),
                     TrafficFlow(id: "unknown", response: .init(headers: [], body: .init(kind: .unavailable, byteCount: 12345)))]
        let url = try makeTemporaryDirectory().appendingPathComponent("sizes.har")
        try HARExport(flows: flows, redacted: false).write(to: url)
        let responses = try entries(Data(contentsOf: url)).map { try XCTUnwrap($0["response"] as? Object) }
        XCTAssertEqual(responses.compactMap { $0["bodySize"] as? Int }, [2, -1, -1])
        XCTAssertEqual(responses.compactMap { ($0["content"] as? Object)?["size"] as? Int }, [-1, 2, -1])
        XCTAssertEqual(responses.last?["_mittenReportedBodySize"] as? Int, 12345)
        XCTAssertEqual((responses.first?["content"] as? Object)?["mimeType"] as? String, "application/json; charset=utf-8")
    }

    func testPendingSnapshotsWithBothScopeAndFilterSurviveCompletion() throws {
        let store = FlowStore(rowLimit: 4)
        let session = PreviewFixture.session
        store.begin(session)
        for (id, method, host) in [("one", "POST", "parcel.test"), ("two", "GET", "parcel.test"), ("three", "POST", "other.test")] {
            let event = FlowEvent(sessionID: session, type: .request, flowID: id, method: method,
                                  url: "https://" + host, started: 1000)
            store.apply([.event(event)], from: session)
        }
        store.setScope(try XCTUnwrap(TrafficScope.domain("https://parcel.test")))
        store.setFilter("method:POST")
        store.selectedID = "one"
        let snapshots = [HARScope.selection.snapshot(in: store), HARScope.filtered.snapshot(in: store)]
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "one", status: 201))], from: session)
        XCTAssertEqual(store.selected?.status, 201)
        store.selectedID = nil
        store.apply((20..<25).flatMap { PreviewFixture.events(for: $0) }, from: session)
        XCTAssertNil(store.flows["one"])
        let url = try makeTemporaryDirectory().appendingPathComponent("pending.har")
        for snapshot in snapshots {
            XCTAssertEqual(snapshot.map(\.id), ["one"])
            try HARExport(flows: snapshot).write(to: url)
            let entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
            XCTAssertTrue((entry["comment"] as? String)?.contains("pending") == true)
            XCTAssertEqual((entry["response"] as? Object)?["status"] as? Int, 0)
        }
    }

    func testUnknownBinaryReleasedAndUnsafeBodies() throws {
        let bodies: [BodyPreview?] = [nil, .init(kind: .binary, byteCount: 17), .init(kind: .released),
                                      .init(kind: .unavailable), .init(kind: .empty),
                                      .init(kind: .text, text: "DUMMY_TEXT", mime: "text/plain"),
                                      .init(kind: .text, text: "{DUMMY_INVALID", mime: "application/json"),
                                      .init(kind: .text, text: #"{"quantity":12,}"#, mime: "application/json"),
                                      .init(kind: .text, text: "[12,]", mime: "application/json"),
                                      .init(kind: .text, text: "token%=DUMMY_BAD_FORM", mime: "application/x-www-form-urlencoded")]
        let flows = bodies.enumerated().map { index, body in
            TrafficFlow(id: String(index), url: "https://DUMMY_TRUNCATED", urlTruncated: true, interrupted: true,
                        response: .init(headers: [], body: body))
        }
        let url = try makeTemporaryDirectory().appendingPathComponent("unavailable.har")
        try HARExport(flows: flows).write(to: url)
        let bytes = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("DUMMY_"))
        for entry in try entries(bytes) {
            let response = try XCTUnwrap(entry["response"] as? Object)
            XCTAssertEqual(response["status"] as? Int, 0)
            XCTAssertNil((response["content"] as? Object)?["text"])
            XCTAssertFalse((response["comment"] as? String ?? "").isEmpty)
        }
    }
}
