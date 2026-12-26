import Foundation
import XCTest
@testable import Mitten

@MainActor
final class TrafficHeaderColumnTests: XCTestCase {
    func testNameValidationAndExactASCIIMatching() throws {
        let setting = try XCTUnwrap(TrafficHeaderColumn(side: .request, name: "  X-MixED  "))
        XCTAssertEqual(setting.title, "Request · X-MixED")
        for name in ["x-mixed", "X-MIXED", "x-MiXeD"] { XCTAssertTrue(setting.matches(name), name) }
        for name in ["x-mixed-extra", "x-mixe", " x-mixed", "x-miKed", "x-mixed:"] { XCTAssertFalse(setting.matches(name), name) }
        for name in ["", " ", "X Y", "X:", "X\t", "X\n", "X\u{7f}", "X-é", "X\u{00a0}", String(repeating: "x", count: 129)] {
            XCTAssertNil(TrafficHeaderColumn(side: .request, name: name), name.debugDescription)
        }
        for name in ["Content-Length", "Connection", "!#$%&'*+-.^_`|~", String(repeating: "X", count: 128)] {
            XCTAssertNotNil(TrafficHeaderColumn(side: .request, name: name), name)
        }
        let asciiK = try XCTUnwrap(TrafficHeaderColumn(side: .request, name: "X-K"))
        XCTAssertFalse(asciiK.matches("X-K"))
    }

    func testPreferenceRoundTripRemovalAndIsolatedPreview() throws {
        let defaults = scratchDefaults()
        let key = "trafficCustomColumns.v1"
        let setting = try XCTUnwrap(TrafficHeaderColumn(side: .response, name: "X-Request-ID"))
        let preference = TrafficHeaderColumnPreference(defaults: defaults)
        XCTAssertNil(preference.column)
        preference.set(setting)
        XCTAssertEqual(TrafficHeaderColumnPreference(defaults: defaults).column, setting)
        let data = try XCTUnwrap(defaults.data(forKey: key))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        XCTAssertEqual(saved.first?["source"], "responseHeader")
        XCTAssertEqual(saved.first?["name"], "X-Request-ID")
        let preview = TrafficHeaderColumnPreference(defaults: nil, override: setting)
        preview.set(nil)
        XCTAssertNil(preview.column)
        XCTAssertEqual(defaults.data(forKey: key), data)
        preference.set(nil)
        XCTAssertEqual(defaults.data(forKey: key), Data("[]".utf8))
        XCTAssertNil(TrafficHeaderColumnPreference(defaults: defaults).column)

        for invalid in ["{}", #"[{"source":"both","name":"X-ID"}]"#, "corrupt"] {
            defaults.set(Data(invalid.utf8), forKey: key)
            XCTAssertNil(TrafficHeaderColumnPreference(defaults: defaults).column, invalid)
        }
    }

    func testCustomDefinitionValidationAndIdentity() throws {
        let old = try XCTUnwrap(TrafficHeaderColumn(side: .response, name: "X-ID"))
        let converted = TrafficCustomColumn(header: old)
        XCTAssertEqual(converted.id, TrafficCustomColumn(header: old).id)
        XCTAssertEqual(converted.header, old)
        XCTAssertEqual(converted.title, old.title)
        let renamed = try XCTUnwrap(TrafficCustomColumn(id: converted.id, source: .responseHeader,
                                                       name: " X-ID ", label: " Request ID "))
        XCTAssertEqual(renamed.name, "X-ID")
        XCTAssertEqual(renamed.label, "Request ID")
        XCTAssertEqual(renamed.title, "Request ID")
        XCTAssertEqual(renamed.detail, old.title)
        XCTAssertNotEqual(renamed, converted)
        XCTAssertNil(TrafficCustomColumn(source: .requestHeader, name: "invalid:header"))
        XCTAssertNil(TrafficCustomColumn(source: .query, name: ""))
        XCTAssertNil(TrafficCustomColumn(source: .query, name: String(repeating: "x", count: 257)))
        XCTAssertNil(TrafficCustomColumn(source: .query, name: "key", label: String(repeating: "x", count: 129)))
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: " key ", label: "Title\u{202E}"))
        XCTAssertEqual(query.name, " key ")
        XCTAssertEqual(query.title, "Title\\u202E")
        XCTAssertEqual(query.detail, "Query Parameter ·  key ")
        let composed = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "caf\u{e9}"))
        let decomposed = try XCTUnwrap(TrafficCustomColumn(id: composed.id, source: .query, name: "cafe\u{301}"))
        XCTAssertNotEqual(composed, decomposed)
        let requestJSON = try XCTUnwrap(TrafficCustomColumn(source: .requestJSON, name: "$.data.order.id"))
        XCTAssertEqual(requestJSON.jsonSide, .request)
        let responseJSON = try XCTUnwrap(TrafficCustomColumn(source: .responseJSON, name: "$.items[0].id"))
        XCTAssertEqual(responseJSON.jsonSide, .response)
        XCTAssertNil(query.jsonSide)
        XCTAssertNil(renamed.jsonSide)
        XCTAssertNil(TrafficCustomColumn(source: .requestJSON, name: "$.items[*].id"))
    }

    func testCustomPreferenceOrderLimitAndIsolation() throws {
        let defaults = scratchDefaults()
        let newKey = "trafficCustomColumns.v1"
        let preference = TrafficHeaderColumnPreference(defaults: defaults)
        XCTAssertTrue(preference.columns.isEmpty)
        let old = try XCTUnwrap(TrafficCustomColumn(source: .requestHeader, name: "X-Trace"))
        preference.setColumns([old])
        XCTAssertEqual(old, TrafficHeaderColumnPreference(defaults: defaults).columns.first)
        XCTAssertEqual(old.source, .requestHeader)
        XCTAssertEqual(old.title, "Request · X-Trace")
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "orderId", label: "Order ID"))
        let json = try XCTUnwrap(TrafficCustomColumn(source: .responseJSON, name: "$.id", label: "Response ID"))
        let newColumns = [query, old, json] + (0..<TrafficHeaderColumnPreference.limit).compactMap {
            TrafficCustomColumn(source: .query, name: "key\($0)")
        }
        preference.setColumns([query, query] + Array(newColumns.dropFirst()))
        let expected = Array(newColumns.prefix(TrafficHeaderColumnPreference.limit))
        XCTAssertEqual(preference.columns, expected)
        XCTAssertEqual(TrafficHeaderColumnPreference(defaults: defaults).columns, expected)
        let preview = TrafficHeaderColumnPreference(defaults: nil)
        preview.setColumns([query])
        XCTAssertEqual(preview.columns, [query])
        XCTAssertEqual(TrafficHeaderColumnPreference(defaults: defaults).columns, expected)

        // Reject bad definitions independently, preserve valid entries, and do not reuse a stale ID.
        let data = try XCTUnwrap(defaults.data(forKey: newKey))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        var badSource = saved[0]
        badSource["source"] = "unknown"
        var badName = saved[1]
        badName["name"] = " X-Trace "
        var badLabel = saved[0]
        badLabel["label"] = " Order ID "
        defaults.set(try JSONSerialization.data(withJSONObject: [badSource, saved[0], badLabel, badName,
                                                                  saved[0], saved[1]]), forKey: newKey)
        XCTAssertEqual(TrafficHeaderColumnPreference(defaults: defaults).columns, [query, old])

        preference.setColumns([])
        XCTAssertEqual(TrafficHeaderColumnPreference(defaults: defaults).columns, [])
    }

    func testQueryColumnsUseDecodedCaseSensitiveNamesAndValues() throws {
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "order id"))
        var flow = TrafficFlow(id: "query", url: "https://parcel.test/orders?order%20id=a%26b+c&order%20id=second&Order%20id=other#order%20id=fragment")
        let value = query.value(flow: flow)
        XCTAssertEqual(value.text, "a&b+c")
        XCTAssertTrue(value.hasMatch)
        XCTAssertEqual(value.repeats, 1)
        XCTAssertFalse(value.partial)
        XCTAssertTrue(value.spokenValue.contains("See the request URL in the inspector."))

        for url in ["https://parcel.test/?order%20id=", "https://parcel.test/?order%20id"] {
            flow.url = url
            let empty = query.value(flow: flow)
            XCTAssertEqual(empty.text, "Empty")
            XCTAssertTrue(empty.hasMatch)
        }
        flow.url = "https://parcel.test/?Order%20id=other#order%20id=fragment"
        XCTAssertEqual(query.value(flow: flow).text, "—")
        XCTAssertFalse(query.value(flow: flow).hasMatch)
        flow.url = "https://parcel.test/?order%20id=%FF"
        XCTAssertEqual(query.value(flow: flow).spokenValue, "Query parameter value could not be decoded.")

        flow.url = "https://parcel.test/?order%20id=%0A" + String(repeating: "x", count: 256)
        let bounded = query.value(flow: flow)
        XCTAssertEqual(bounded.text, "\\u000A" + String(repeating: "x", count: 255) + "…")
        XCTAssertTrue(bounded.spokenValue.hasPrefix("Value preview: "))
        XCTAssertFalse(bounded.partial)
        flow.url = nil
        XCTAssertEqual(query.value(flow: flow).spokenValue, "Request URL unavailable.")
        flow.tunnel = FlowTunnel(key: "parcel.test")
        XCTAssertEqual(query.value(flow: flow).spokenValue, "No HTTP query parameters.")
    }

    func testQueryColumnsDecodeEachCapturedFieldIndependently() throws {
        let column = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "order id"))
        for other in ["broken=%", "x=a b", "q=café", "x=%GG", "☃"] {
            let url = "https://parcel.test/?\(other)&order%20id=a%26b+c=d&order%20id=next#ignored"
            let value = column.value(flow: TrafficFlow(id: "mixed", url: url))
            XCTAssertEqual(value.text, "a&b+c=d", other)
            XCTAssertEqual(value.repeats, 1, other)
        }
        for malformed in ["%", "%2", "%GH", "%FF"] {
            let url = "https://parcel.test/?order%20id=\(malformed)&order%20id=valid"
            let value = column.value(flow: TrafficFlow(id: "broken", url: url))
            XCTAssertFalse(value.hasMatch)
            XCTAssertEqual(value.repeats, 1)
            XCTAssertEqual(value.spokenValue, "Query parameter value could not be decoded.")
        }
    }

    func testQueryColumnsDoNotPresentTruncatedLastFieldAsComplete() throws {
        let column = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "id"))
        var flow = TrafficFlow(id: "query", url: "https://parcel.test/?id=a&id=%", urlTruncated: true)
        let retained = column.value(flow: flow)
        XCTAssertEqual(retained.text, "a")
        XCTAssertEqual(retained.repeats, 0)
        XCTAssertTrue(retained.hasMatch)
        XCTAssertTrue(retained.partial)
        XCTAssertTrue(retained.spokenValue.contains("Request URL was truncated."))
        flow.url = "https://parcel.test/?id=a"
        let cut = column.value(flow: flow)
        XCTAssertEqual(cut.text, "Partial")
        XCTAssertTrue(cut.partial)
        XCTAssertFalse(cut.hasMatch)
        flow.url = "https://parcel.test/?id=a&"
        XCTAssertEqual(column.value(flow: flow).text, "a")
        flow.url = "https://parcel.test/?id=a#frag"
        XCTAssertEqual(column.value(flow: flow).text, "a")
        flow.url = "https://parcel.test"
        XCTAssertEqual(column.value(flow: flow).text, "Partial")
    }

    func testRetainedStatesAndBoundedPresentation() throws {
        let request = try XCTUnwrap(TrafficHeaderColumn(side: .request, name: "X-ID"))
        let response = try XCTUnwrap(TrafficHeaderColumn(side: .response, name: "X-ID"))
        var flow = TrafficFlow(id: "test", request: .init(headers: [Header("x-id", ""), Header("X-ID", " a,b"), Header("X-Id", " a,b")]),
                               response: .init(headers: [Header("x-Id", " response, raw")], headersTruncated: true))
        let empty = TrafficHeaderCellValue(column: request, flow: flow)
        XCTAssertEqual(empty.text, "Empty")
        XCTAssertEqual(empty.repeats, 2)
        XCTAssertTrue(empty.spokenValue.contains("Empty value."))
        XCTAssertTrue(empty.spokenValue.contains("See Headers in the inspector."))
        let partial = TrafficHeaderCellValue(column: response, flow: flow)
        XCTAssertEqual(partial.text, " response, raw")
        XCTAssertTrue(partial.partial)
        XCTAssertTrue(partial.spokenValue.contains("Headers were truncated."))

        flow.response.headers = []
        let partialMissing = TrafficHeaderCellValue(column: response, flow: flow)
        XCTAssertEqual(partialMissing.text, "Partial")
        XCTAssertEqual(partialMissing.spokenValue, "Header not found in retained fields. Headers were truncated.")
        flow.response.headersTruncated = nil
        XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).spokenValue, "Header not present in retained headers.")
        flow.response.headers = [Header("X-ID-Extra", "no match")]
        XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).text, "—")
        flow.response.headers = nil
        XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).spokenValue, "Response headers pending.")
        flow.status = 200
        XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).spokenValue, "Headers unavailable.")

        let prefix = "\t\r\n" + String(repeating: "📦", count: 253)
        flow.response.headers = [Header("X-ID", prefix + "suffix")]
        let bounded = TrafficHeaderCellValue(column: response, flow: flow)
        XCTAssertEqual(bounded.text, FormattedPayload.visibleText(prefix) + "…")
        XCTAssertEqual(bounded.spokenValue, "Value preview: " + bounded.text)
        XCTAssertFalse(bounded.partial)
        flow.response.headers = [Header("X-ID", prefix)]
        XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).text, FormattedPayload.visibleText(prefix))

        for state in ["open", "closed"] {
            var event = FlowEvent(sessionID: "test", type: .tunnel, flowID: flow.id)
            event.state = state
            flow.applyTunnel(event, origin: nil)
            XCTAssertEqual(TrafficHeaderCellValue(column: request, flow: flow).spokenValue, "No HTTP headers.")
            XCTAssertEqual(TrafficHeaderCellValue(column: response, flow: flow).spokenValue, "No HTTP headers.")
        }
    }

    func testRevisionCoalescesAcceptedListsAndOmittedListsPreserveExistingFields() throws {
        let store = FlowStore()
        let session = "header-test"
        store.begin(session)
        let revision = store.headerSnapshotRevision
        store.apply([
            .event(.init(sessionID: session, type: .request, flowID: "a", request: .init(headers: [Header("X-ID", "from request")]))),
            .event(.init(sessionID: session, type: .response, flowID: "a", status: 200,
                         response: .init(headers: [], headersTruncated: true))),
        ], from: session)
        XCTAssertEqual(store.headerSnapshotRevision, revision + 1)
        let rows = store.visibleRows
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "a", response: .init()))], from: session)
        XCTAssertEqual(store.headerSnapshotRevision, revision + 1)
        XCTAssertEqual(store.flows["a"]?.response.headers, [])
        XCTAssertEqual(store.flows["a"]?.response.headersTruncated, true)
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "a", response: .init(headers: [])))], from: session)
        XCTAssertEqual(store.headerSnapshotRevision, revision + 2)
        XCTAssertNil(store.flows["a"]?.response.headersTruncated)
        XCTAssertEqual(store.visibleRows, rows)
    }

    func testMappedFlowKeepsOriginalHeaderColumnAndAppliedPathThroughError() throws {
        let store = FlowStore()
        let session = "mapped-header-test"
        let url = "http://127.0.0.1:31005/v1/a%2Fb?escaped=%23%2f"
        let origin = "https://localhost:41005"
        let path = "/dev/a%2Fb/%3f/"
        let column = try XCTUnwrap(TrafficHeaderColumn(side: .request, name: "Host"))
        store.begin(session)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "map", method: "POST", url: url,
                                  request: .init(headers: [Header("Host", "127.0.0.1:31005")]),
                                  mappedOrigin: origin, mappedPath: path))], from: session)
        let revision = store.headerSnapshotRevision
        store.apply([
            .event(.init(sessionID: session, type: .request, flowID: "map", request: .init())),
            .event(.init(sessionID: session, type: .error, flowID: "map", reason: "Connection refused")),
        ], from: session)
        let flow = try XCTUnwrap(store.flows["map"])
        XCTAssertEqual(store.headerSnapshotRevision, revision)
        XCTAssertEqual(TrafficHeaderCellValue(column: column, flow: flow).text, "127.0.0.1:31005")
        XCTAssertEqual(flow.copyableURL, url)
        XCTAssertEqual(flow.mappedOrigin, origin)
        XCTAssertEqual(flow.mappedPath, path)
        XCTAssertEqual(flow.error, "Connection refused")
    }
}
