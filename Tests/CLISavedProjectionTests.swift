import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLISavedProjectionTests: XCTestCase {
    private let host = "api.parcel.test"
    private let secret = "PRIVATE-SAVED-CANARY"

    private func flow(_ id: String, url: String = "https://api.parcel.test/private?secret=hidden",
                      status: Int? = 422) -> TrafficFlow {
        TrafficFlow(id: id, method: "POST", url: url, started: 10, ended: 10.25, status: status)
    }

    private func store(_ flows: [TrafficFlow]) throws -> FlowStore {
        let store = FlowStore()
        try store.restore(CaptureFile(flows: flows, selectedID: nil, filter: "", scope: .all,
                                      evicted: 0, released: 0), name: secret)
        return store
    }

    func testProjectionExcludesOtherSourcesAndHasNoRootOrGlobalIdentity() throws {
        let root = flow(secret, url: "https://other.test/root")
        var replay = flow("replay"); replay.replayOf = root.id
        var local = flow("local"); local.isLocallySent = true
        var har = flow("har"); har.request.harBody = .absent
        let store = try store([root, replay, local, har, flow("first"),
                               flow("http", url: "http://api.parcel.test/"), flow("second")])
        store.setFilter(secret)
        store.scope = .domain("https://other.test/")!
        let rows = try CLISavedProjection.make(in: store, host: host)
        XCTAssertEqual(rows.map(\.sequence), [1, 2])
        XCTAssertEqual(rows.map(\.status), [422, 422])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertTrue(rows.allSatisfy { UUID(uuidString: $0.id) != nil && store.flows[$0.id] == nil })
        let data = try JSONEncoder().encode(rows)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(secret))
        for row in try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]]) {
            XCTAssertEqual(Set(row.keys), ["id", "method", "state", "status", "milliseconds", "sequence"])
        }
    }

    func testStrictURLAuthorityAllPortsAndNoRepair() throws {
        let allowed = ["https://api.parcel.test/", "HTTPS://API.PARCEL.TEST.:8443/path%20value",
                       "https://api.parcel.test:1/?q=ok", "https://api.parcel.test:65535/#fragment"]
        let excluded = ["https://api.parcel.test.evil/", "https://sub.api.parcel.test/",
                        "http://api.parcel.test/", "https://user@api.parcel.test/",
                        "https://api.parcel.test@other.test/", "https://api%2eparcel.test/",
                        "https://api.parcel.test:0/", "https://api.parcel.test:65536/",
                        "https://api.parcel.test:/", "https://api.parcel.test:443:443/",
                        "https://api.parcel.test\\@other.test/", "https://api.parcel.test/path\\suffix",
                        "https://api.parcel.test/path%", "https://api.parcel.test/path%GG",
                        "https://api.parcel.test/path\"quoted", "https://api.parcel.test/{unescaped}",
                        "https://api.parcel.test/?query={unescaped}", "https://api.parcel.test/#fragment{unescaped}",
                        "https://api.parcel.test/line\nsecret", "https://api.parcel.test/with space",
                        "https://api.parcel.test/with\u{00a0}space",
                        "https://" + String(repeating: "a", count: 261) + "/"]
        var flows = (allowed + excluded).enumerated().map { flow("url-\($0.offset)", url: $0.element) }
        var truncated = flow("truncated"); truncated.urlTruncated = true; flows.append(truncated)
        let rows = try CLISavedProjection.make(in: store(flows), host: host)
        XCTAssertEqual(rows.count, allowed.count)
        XCTAssertEqual(rows.map(\.sequence), Array(1...allowed.count))
    }

    func testLiteralHostRequiresExplicitApprovalAndTLSUsesOnlyDNSSNI() throws {
        var matching = flow("tls", url: "https://unrelated.test/")
        matching.method = "TLS"
        matching.tunnel = FlowTunnel(key: secret, sni: "API.PARCEL.TEST.", destination: "203.0.113.4:443")
        let absent = TrafficFlow(id: "absent", method: "TLS", url: "https://api.parcel.test/",
                                 tunnel: FlowTunnel(key: host, destination: "203.0.113.4:443"))
        var mismatch = matching; mismatch.tunnel?.sni = "other.test"
        // IDs are immutable, so use independent copies through a second projection.
        XCTAssertEqual(try CLISavedProjection.make(in: store([matching, absent]), host: host).count, 1)
        XCTAssertTrue(try CLISavedProjection.make(in: store([mismatch]), host: host).isEmpty)
        matching.methodTruncated = true
        XCTAssertTrue(try CLISavedProjection.make(in: store([matching]), host: host).isEmpty)
        let literal = flow("literal", url: "https://203.0.113.4:8443/private")
        let ipv6 = flow("v6", url: "https://[2001:db8:0:0::1]:443/private")
        XCTAssertTrue(try CLISavedProjection.make(in: store([literal, ipv6]), host: host).isEmpty)
        XCTAssertEqual(try CLISavedProjection.make(in: store([literal]), host: "203.0.113.4").count, 1)
        XCTAssertEqual(try CLISavedProjection.make(in: store([ipv6]), host: "[2001:db8::1]").count, 1)
        let numericSNI = TrafficFlow(id: "numeric", method: "TLS", tunnel: FlowTunnel(key: "203.0.113.4", sni: "203.0.113.4"))
        XCTAssertTrue(try CLISavedProjection.make(in: store([numericSNI]), host: "203.0.113.4").isEmpty)
    }

    func testRecordedIncompleteStatesAndValidatedElapsedTimes() throws {
        var incomplete = flow("incomplete"); incomplete.interrupted = true
        var failed = flow("failed"); failed.error = secret
        var pending = flow("pending", status: nil); pending.ended = nil
        var reversed = flow("reversed"); reversed.ended = 9
        var negative = flow("negative"); negative.started = -1
        var overflow = flow("overflow"); overflow.started = 0; overflow.ended = Double.greatestFiniteMagnitude
        var missing = flow("missing"); missing.started = nil
        var custom = flow("custom"); custom.method = secret
        var truncated = flow("truncated"); truncated.methodTruncated = true
        let rows = try CLISavedProjection.make(in: store([flow("complete"), incomplete, failed, pending,
                                                        reversed, negative, overflow, missing, custom, truncated]), host: host)
        XCTAssertEqual(rows.map(\.state), ["decoded", "interrupted", "failed", "interrupted",
                                           "decoded", "decoded", "decoded", "decoded", "decoded", "decoded"])
        XCTAssertEqual(rows.map(\.milliseconds), [250, nil, 250, nil, nil, nil, nil, nil, 250, 250])
        XCTAssertEqual(rows.suffix(2).map(\.method), ["OTHER", "OTHER"])
        XCTAssertEqual(rows[1].status, 422, "Incomplete response headers are still recorded evidence")
        XCTAssertNil(rows[3].status)
        for state in ["open", "closed", "error"] {
            let tunnel = TrafficFlow(id: state, method: "TLS", started: 10, ended: 10.25, status: 200,
                                     tunnel: FlowTunnel(key: host, sni: host, state: state))
            let row = try XCTUnwrap(CLISavedProjection.make(in: store([tunnel]), host: host).first)
            XCTAssertEqual(row.state, state == "open" ? "opaqueEnded" : state == "closed" ? "opaqueClosed" : "opaqueError")
            XCTAssertNil(row.status)
            XCTAssertEqual(row.milliseconds, state == "open" ? nil : 250)
        }
        for status in [100, 599, 600, 999] {
            XCTAssertEqual(try CLISavedProjection.make(in: store([flow("status", status: status)]), host: host).first?.status, status)
        }
    }

    func testHiddenValidValuesCannotChangeProjection() throws {
        var original = flow(secret)
        original.note = secret
        original.origin = TargetLabel(name: secret, pid: 42, path: "/" + secret)
        original.request.headers = [Header("Authorization", secret)]
        original.response.body = BodyPreview(kind: .text, text: secret)
        original.mocked = true
        original.mappedOrigin = secret
        original.requestStreamed = true
        var changed = original
        changed.url = "https://api.parcel.test/different?other=withheld"
        changed.note = "different"
        changed.origin = nil
        changed.request = MessageSnapshot()
        changed.response = MessageSnapshot()
        changed.mocked = false
        changed.mappedOrigin = nil
        changed.requestStreamed = false
        let left = try XCTUnwrap(CLISavedProjection.make(in: store([original]), host: host).first)
        let right = try XCTUnwrap(CLISavedProjection.make(in: store([changed]), host: host).first)
        XCTAssertEqual(left.method, right.method)
        XCTAssertEqual(left.state, right.state)
        XCTAssertEqual(left.status, right.status)
        XCTAssertEqual(left.milliseconds, right.milliseconds)
        XCTAssertEqual(left.sequence, right.sequence)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(left), as: UTF8.self).contains(secret))
    }
}
