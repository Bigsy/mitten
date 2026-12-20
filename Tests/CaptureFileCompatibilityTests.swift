import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureFileCompatibilityTests: XCTestCase {
    func testARowWithoutTheLocalSendFlagIsRefusedLikeAnyMissingField() throws {
        // Pre-release builds wrote rows without isLocallySent before request composition. v0.1.0 always wrote it.
        let url = try makeTemporaryDirectory().appendingPathComponent("precompose.mitten")
        let flow = TrafficFlow(id: "precompose", method: "GET", url: "http://localhost/", status: 200)
        let capture = CaptureFile(flows: [flow], filter: "", scope: .all, evicted: 0, released: 0)
        var problems: [String] = []
        for key in ["isLocallySent", "interrupted"] {
            try capture.write(to: url)
            var lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
            XCTAssertNotNil(row.removeValue(forKey: key))
            lines[1] = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            XCTAssertThrowsError(try CaptureFile.read(from: url)) { error in
                guard case DecodingError.keyNotFound(let missing, _) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(missing.stringValue, key)
                problems.append(error.localizedDescription)
            }
        }
        XCTAssertEqual(problems.count, 2)
        XCTAssertEqual(Set(problems).count, 1)
    }

    /// A capture as v0.1.1 wrote it, without bodies. TrafficFlow and its message types encode the same keys
    /// as at v0.1.1; requestStreamed came later and is omitted when nil. v0.1.1 saved a domain selection in
    /// its URL's own host spelling, here the expanded IPv6 address.
    private static let v011Preview = #"""
        {"capture":{"format":"com.hedworth.mitten.capture","version":1,"title":"All Apps","flows":[],"selectedID":"order","filter":"","scope":{"kind":"domain","key":"[2001:db8:0:0:0:0:0:1]","title":"[2001:db8:0:0:0:0:0:1]"},"evicted":3,"released":0},"count":5}
        {"id":"order","method":"POST","methodTruncated":false,"url":"http://[2001:db8:0:0:0:0:0:1]:8080/orders","urlTruncated":false,"started":1765012345.25,"ended":1765012345.5,"status":422,"statusReason":"Unprocessable Entity","interrupted":false,"request":{"headers":[["Content-Type","application/json"],["Content-Length","14"]],"body":{"kind":"text","text":"{\"quantity\":0}","mime":"application/json","byteCount":14,"replayUTF8":true}},"response":{"headers":[["Content-Type","application/json"]],"body":{"kind":"text","text":"{\"error\":\"invalid quantity\"}","mime":"application/json","byteCount":28,"replayUTF8":true}},"origin":{"name":"Parcel","pid":4242,"appIdentity":"bundle:com.example.Parcel","path":"/Applications/Parcel.app/Contents/MacOS/Parcel","system":false},"isLocallySent":false,"appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"[2001:db8::1]","title":"[2001:db8::1]"},"note":"Quantity zero is rejected"}
        {"id":"order-replay","method":"POST","methodTruncated":false,"url":"http://[2001:db8:0:0:0:0:0:1]:8080/orders","urlTruncated":false,"started":1765012400,"ended":1765012400.125,"status":201,"statusReason":"Created","interrupted":false,"request":{"headers":[["Content-Type","application/json"]],"body":{"kind":"text","text":"{\"quantity\":12}","mime":"application/json","byteCount":15,"replayUTF8":true}},"response":{"headers":[["Content-Type","application/json"]],"body":{"kind":"text","text":"{\"id\":\"p-1\"}","mime":"application/json","byteCount":12,"replayUTF8":true}},"isLocallySent":true,"replayOf":"order","appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"[2001:db8::1]","title":"[2001:db8::1]"}}
        {"id":"tunnel","method":"TLS","methodTruncated":false,"url":"https://origin.example:8443","urlTruncated":false,"started":1765012350,"interrupted":true,"request":{},"response":{},"origin":{"name":"curl","pid":4243,"appIdentity":"path:/usr/bin/curl","path":"/usr/bin/curl","system":true},"isLocallySent":false,"appScope":{"kind":"app","key":"path:/usr/bin/curl","title":"curl"},"domainScope":{"kind":"domain","key":"origin.example","title":"origin.example"},"tunnel":{"key":"origin.example","port":8443,"sni":"origin.example","alpn":["h2","http/1.1"],"sent":517,"received":4096,"state":"open","destination":"203.0.113.7:8443","upstreamLocal":"192.0.2.10:50123","upstreamRemote":"203.0.113.7:8443"}}
        {"id":"grpc","method":"POST","methodTruncated":false,"url":"https://api.parcel.test/parcel.v1.Orders/Get","urlTruncated":false,"started":1765012360,"ended":1765012360.25,"status":200,"interrupted":false,"request":{"headers":[["Content-Type","application/grpc"]],"body":{"kind":"binary","mime":"application/grpc","byteCount":5},"replayUnsupported":"Binary request bodies cannot be edited."},"response":{"headers":[["Content-Type","application/grpc"]],"body":{"kind":"binary","mime":"application/grpc","byteCount":7},"trailers":[["grpc-status","0"]],"trailersTruncated":false},"origin":{"name":"Parcel","pid":4242,"appIdentity":"bundle:com.example.Parcel","path":"/Applications/Parcel.app/Contents/MacOS/Parcel","system":false},"isLocallySent":false,"appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"api.parcel.test","title":"api.parcel.test"}}
        {"id":"mocked","method":"GET","methodTruncated":false,"url":"http://localhost:8787/v1/status","urlTruncated":false,"started":1765012370,"ended":1765012370.5,"status":503,"statusReason":"Service Unavailable","interrupted":false,"request":{"headers":[["Accept","*/*"]],"headersTruncated":false},"response":{"headers":[["Retry-After","5"]],"body":{"kind":"empty","byteCount":0}},"origin":{"name":"Parcel","pid":4242,"appIdentity":"bundle:com.example.Parcel","path":"/Applications/Parcel.app/Contents/MacOS/Parcel","system":false},"mocked":true,"isLocallySent":false,"appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"localhost","title":"localhost"}}
        """#

    /// A capture as v0.1.1 wrote it with complete bodies: one stored request body, an empty stored response
    /// and an interrupted stream's preview.
    private static let v011Bodies = #"""
        {"capture":{"format":"com.hedworth.mitten.capture","version":2,"title":"All Apps","flows":[],"selectedID":"upload","filter":"","scope":{"kind":"all","key":"","title":"All Traffic"},"evicted":0,"released":0},"count":2}
        {"id":"upload","method":"PUT","methodTruncated":false,"url":"https://api.parcel.test/v1/labels/7","urlTruncated":false,"started":1765012380,"ended":1765012380.75,"status":204,"interrupted":false,"request":{"headers":[["Content-Type","application/json"]],"body":{"kind":"text","text":"{\"label\":\"fragile\"}","mime":"application/json","byteCount":19,"replayUTF8":true},"stored":{"bytes":19,"complete":true,"contentType":"application/json"}},"response":{"headers":[["Content-Length","0"]],"body":{"kind":"empty","byteCount":0},"stored":{"bytes":0,"complete":true}},"origin":{"name":"Parcel","pid":4242,"appIdentity":"bundle:com.example.Parcel","path":"/Applications/Parcel.app/Contents/MacOS/Parcel","system":false},"isLocallySent":false,"appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"api.parcel.test","title":"api.parcel.test"}}
        {"id":"events","method":"GET","methodTruncated":false,"url":"https://api.parcel.test/v1/events","urlTruncated":false,"started":1765012390,"status":200,"interrupted":true,"request":{"headers":[["Accept","text/event-stream"]]},"response":{"headers":[["Content-Type","text/event-stream"]],"stored":{"bytes":0,"complete":false,"reason":"unavailable"},"streamPreview":{"kind":"text","text":"data: 1\n\n","truncated":true,"mime":"text/event-stream"}},"origin":{"name":"Parcel","pid":4242,"appIdentity":"bundle:com.example.Parcel","path":"/Applications/Parcel.app/Contents/MacOS/Parcel","system":false},"isLocallySent":false,"appScope":{"kind":"app","key":"bundle:com.example.Parcel","title":"Parcel"},"domainScope":{"kind":"domain","key":"api.parcel.test","title":"api.parcel.test"}}
        {"flow":0,"side":"request","index":0,"sha256":"83J0os1Ki7epni1CqM+XSKKcVRUFMtAk/pOpBKawEas=","base64":"eyJsYWJlbCI6ImZyYWdpbGUifQ=="}
        """#

    private func writeFixture(_ text: String, named name: String) throws -> (URL, [Substring]) {
        let url = try makeTemporaryDirectory().appendingPathComponent(name)
        try Data((text + "\n").utf8).write(to: url)
        return (url, text.split(separator: "\n"))
    }

    /// Every decoded record encodes back to the JSON v0.1.1 wrote, so no field was dropped or defaulted.
    private func assertRoundTrip(_ capture: CaptureFile, _ lines: [Substring],
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        func object(_ data: Data) throws -> NSDictionary? { try JSONSerialization.jsonObject(with: data) as? NSDictionary }
        var manifest = capture
        manifest.flows = []
        let written = try XCTUnwrap(object(Data(lines[0].utf8))?["capture"] as? NSDictionary, file: file, line: line)
        XCTAssertEqual(try object(JSONEncoder().encode(manifest)), written, file: file, line: line)
        XCTAssertEqual(capture.flows.count, lines.count - 1, file: file, line: line)
        for (flow, record) in zip(capture.flows, lines.dropFirst()) {
            XCTAssertEqual(try object(JSONEncoder().encode(flow)), try object(Data(record.utf8)), flow.id, file: file, line: line)
        }
    }

    func testCaptureSavedByV011WithoutBodiesStillOpens() async throws {
        let (url, lines) = try writeFixture(Self.v011Preview, named: "v0.1.1.mitten")
        let imported = try CaptureFile.read(from: url)
        XCTAssertEqual(imported.capture.version, CaptureFile.previewVersion)
        XCTAssertEqual(imported.source, .native)
        XCTAssertNil(imported.spool)
        try assertRoundTrip(imported.capture, lines)

        let store = FlowStore()
        try store.restore(imported, name: url.lastPathComponent)
        XCTAssertNil(store.target)
        XCTAssertEqual(store.captureTitle, "All Apps")
        XCTAssertEqual(store.evicted, 3)
        XCTAssertEqual(store.scope.key, "[2001:db8::1]")
        XCTAssertEqual(store.visibleRows.map(\.id), ["order", "order-replay"])
        XCTAssertEqual(store.selected?.id, "order")

        let order = try XCTUnwrap(store.flows["order"])
        XCTAssertEqual(order.statusText, "422")
        XCTAssertEqual(order.request.body?.text, #"{"quantity":0}"#)
        XCTAssertEqual(order.request.headers?.count, 2)
        XCTAssertEqual(order.origin?.path, "/Applications/Parcel.app/Contents/MacOS/Parcel")
        XCTAssertEqual(order.origin?.system, false)
        XCTAssertEqual(order.appScope?.key, "bundle:com.example.Parcel")
        XCTAssertEqual(order.note, "Quantity zero is rejected")
        XCTAssertFalse(order.isLocallySent || order.methodTruncated || order.urlTruncated)
        let replay = try XCTUnwrap(store.flows["order-replay"])
        XCTAssertTrue(replay.isLocallySent)
        XCTAssertEqual(replay.replayOf, "order")
        XCTAssertEqual(replay.statusText, "201")
        let tunnel = try XCTUnwrap(store.flows["tunnel"])
        XCTAssertEqual(tunnel.statusText, "Ended")
        XCTAssertEqual(tunnel.tunnel, FlowTunnel(key: "origin.example", port: 8443, sni: "origin.example", alpn: ["h2", "http/1.1"],
                                                 sent: 517, received: 4096, state: "open", destination: "203.0.113.7:8443",
                                                 upstreamLocal: "192.0.2.10:50123", upstreamRemote: "203.0.113.7:8443"))
        XCTAssertEqual(tunnel.origin?.system, true)
        let grpc = try XCTUnwrap(store.flows["grpc"])
        XCTAssertEqual(grpc.response.trailers, [Header("grpc-status", "0")])
        XCTAssertEqual(grpc.request.replayUnsupported, "Binary request bodies cannot be edited.")
        let mocked = try XCTUnwrap(store.flows["mocked"])
        XCTAssertEqual(mocked.mocked, true)
        XCTAssertEqual(mocked.statusText, "503")
        XCTAssertTrue(store.flows.values.allSatisfy { $0.requestStreamed == nil })

        // Saving again and reopening keeps the selection and its rows.
        try store.snapshot().write(to: url)
        let reopened = FlowStore()
        try reopened.restore(CaptureFile.read(from: url), name: url.lastPathComponent)
        XCTAssertEqual(reopened.scope.key, "[2001:db8::1]")
        XCTAssertEqual(reopened.visibleRows.map(\.id), ["order", "order-replay"])
        XCTAssertEqual(reopened.flows, store.flows)
        let session = CaptureSession(store: reopened, defaults: scratchDefaults(), savedRuleStore: nil)
        XCTAssertNil(session.savedCLIContext)
        try await session.openCapture(from: url)
        XCTAssertNotNil(session.savedCLIContext)
    }

    func testCaptureSavedByV011WithBodiesStillOpens() async throws {
        let (url, lines) = try writeFixture(Self.v011Bodies, named: "v0.1.1 bodies.mitten")
        let root = url.deletingLastPathComponent().appendingPathComponent("private/bodies")
        let imported = try CaptureFile.read(from: url, spoolRoot: root)
        XCTAssertEqual(imported.capture.version, CaptureFile.bodyVersion)
        XCTAssertEqual(imported.source, .native)
        XCTAssertEqual(imported.storedBytes, BodyFormat.diskSize(19))
        try assertRoundTrip(imported.capture, lines.dropLast().map { $0 })
        let reader = try XCTUnwrap(imported.spool).open("upload.request")
        var body = Data()
        for index in 0..<reader.chunkCount { body.append(try reader.chunk(index)) }
        XCTAssertEqual(body, Data(#"{"label":"fragile"}"#.utf8))

        let store = FlowStore()
        try store.restore(imported, name: url.lastPathComponent)
        XCTAssertEqual(store.completeBodies, .kept)
        XCTAssertEqual(store.selected?.id, "upload")
        XCTAssertEqual(store.flows["upload"]?.request.stored, StoredBody(bytes: 19, complete: true, contentType: "application/json"))
        let events = try XCTUnwrap(store.flows["events"])
        XCTAssertEqual(events.statusText, "200")
        XCTAssertEqual(events.response.streamPreview?.text, "data: 1\n\n")
        XCTAssertEqual(events.response.stored?.reason, .unavailable)
        let session = CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
        XCTAssertNil(session.savedCLIContext)
        try await session.openCapture(from: url)
        XCTAssertNotNil(session.savedCLIContext)
    }
}
