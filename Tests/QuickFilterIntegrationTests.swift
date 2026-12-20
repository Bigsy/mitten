import XCTest
@testable import Mitten

@MainActor
final class QuickFilterIntegrationTests: XCTestCase {
    private let session = "quick-filters"

    private func response(_ id: String, url: String = "https://parcel.test/orders",
                          mime: String = "application/json") -> FlowEvent {
        FlowEvent(sessionID: session, type: .response, flowID: id, method: "GET", url: url,
                  status: 200, response: .init(headers: [Header("Content-Type", mime)]))
    }

    private func systemResponse(_ id: String) -> FlowEvent {
        var event = response(id)
        event.origin = .init(pid: 818, path: "/usr/libexec/nsurlsessiond")
        return event
    }

    func testHidingSystemTrafficFiltersExistingAndIncomingRowsWithoutDiscardingThem() throws {
        let store = FlowStore()
        store.begin(session)
        var app = response("app")
        app.origin = .init(pid: 819, path: "/System/Applications/Mail.app/Contents/MacOS/Mail")
        store.apply([.event(systemResponse("service")), .event(app), .event(response("unknown"))], from: session)
        let domain = try XCTUnwrap(TrafficScope.domain("https://parcel.test"))
        store.setScope(domain)
        store.selectedID = "service"
        store.setHideSystemTraffic(true)
        XCTAssertTrue(store.hasFilter)
        XCTAssertEqual(store.filter, "system:hide")
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), ["app", "unknown"])
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "service")

        store.apply([.event(systemResponse("incoming"))], from: session)
        XCTAssertEqual(store.retainedCount, 4)
        XCTAssertEqual(store.visibleRows.count, 2)
        XCTAssertEqual(store.scope, domain)
        store.setHideSystemTraffic(false)
        XCTAssertFalse(store.hasFilter)
        XCTAssertEqual(store.visibleRows.count, 4)
        XCTAssertEqual(store.selected?.id, "service")
    }

    func testSystemFilterComposesWithQuickFiltersAndLiteralText() throws {
        let store = FlowStore()
        store.begin(session)
        let literal = #""system:hide" system:unknown app:"Parcel Helper" body:"Still typing"#
        store.setFilter(literal)
        XCTAssertFalse(store.query.hidesSystemTraffic)
        store.setHideSystemTraffic(true)
        store.selectProtocolFilter(.https)
        store.toggleContentFilter(.json)
        XCTAssertEqual(store.filter, "protocol:https type:json system:hide " + literal)
        let library = SavedFilters(preview: true)
        try library.save(name: "Apps", query: store.filter)
        store.setFilter("")
        XCTAssertFalse(store.query.hidesSystemTraffic)
        store.setFilter(try XCTUnwrap(library.filter(named: "Apps")?.query))
        XCTAssertTrue(store.query.hidesSystemTraffic)
        store.setHideSystemTraffic(false)
        XCTAssertEqual(store.filter, "protocol:https type:json " + literal)
        store.setFilter("SySTem:Hide method:GET system:hide")
        store.setHideSystemTraffic(false)
        XCTAssertEqual(store.filter, "method:GET")
    }

    func testSystemFilterUsesRecordedLabelsIncludingTunnelsButKeepsLocalRequests() {
        let query = TrafficQuery("system:hide")
        let system = TargetLabel(name: "service", pid: 23, system: true)
        let tunnel = TrafficFlow(id: "tunnel", origin: system, tunnel: FlowTunnel(key: "parcel.test"))
        XCTAssertFalse(query.matches(tunnel, target: nil))
        XCTAssertFalse(query.matches(TrafficFlow(id: "legacy"), target: system))
        XCTAssertTrue(query.matches(TrafficFlow(id: "local", isLocallySent: true), target: system))
        XCTAssertTrue(query.matches(TrafficFlow(id: "repeat", replayOf: "legacy"), target: system))
        XCTAssertTrue(query.matches(TrafficFlow(id: "unknown"), target: nil))
    }

    func testSystemFilterImmediatelyHidesKnownAndLateSourcesDuringSearch() async {
        let store = FlowStore()
        store.begin(session)
        store.apply((0..<150).map { .event(response(String($0))) } + [.event(systemResponse("daemon"))],
                    from: session)
        store.selectedID = "daemon"
        store.toggleContentFilter(.json)
        store.setHideSystemTraffic(true)
        XCTAssertTrue(store.awaitingContentResults)
        XCTAssertNil(store.selected)
        XCTAssertNil(store.mountedInspectorFlow)
        XCTAssertEqual(store.selectedMembership, .excluded)
        XCTAssertEqual(store.visibleRows.count, 150)
        store.apply([.event(systemResponse("42"))], from: session)
        XCTAssertFalse(store.visibleRows.contains { $0.id == "42" })
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.count, 149)
        store.setHideSystemTraffic(false)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.count, 151)
        XCTAssertEqual(store.selected?.id, "daemon")

        store.setFilter("type:css system:hide")
        XCTAssertTrue(store.awaitingContentResults)
        store.selectOriginal("7")
        await waitForContentSearch(store)
        XCTAssertEqual(store.filter, "system:hide")
        XCTAssertEqual(store.selected?.id, "7")
        XCTAssertEqual(store.visibleRows.count, 149)
    }

    func testSendingAndRevealingAnAppRequestKeepSystemTrafficHidden() async throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(systemResponse("daemon")), .event(response("app"))], from: session)
        store.setFilter("status:4xx system:hide")
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/local-send"
        try store.sendRequest(draft)
        let sent = try XCTUnwrap(store.selectedID)
        XCTAssertEqual(store.selected?.id, sent)
        XCTAssertEqual(store.filter, "system:hide")
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), ["app", sent])
        await eventually("local send to finish", timeout: .seconds(5)) { store.flows[sent]?.isPending == false }
        store.setFilter("type:css system:hide")
        store.selectOriginal("app")
        XCTAssertEqual(store.selected?.id, "app")
        XCTAssertEqual(store.filter, "system:hide")
        store.selectOriginal("daemon")
        XCTAssertEqual(store.selected?.id, "daemon")
        XCTAssertFalse(store.hasFilter)
    }

    func testGroupsComposeWithScopeSearchAndSavedFilters() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(response("secure")),
                     .event(response("plain", url: "http://parcel.test/orders")),
                     .event(response("other", url: "https://other.test/orders")),
                     .event(response("image", mime: "image/jpeg")),
                     .event(response("path", url: "https://parcel.test/list"))], from: session)
        let scope = try XCTUnwrap(TrafficScope.domain("https://parcel.test"))
        store.setScope(scope)
        store.setFilter("Orders  status:2xx")
        store.toggleContentFilter(.json)
        store.selectProtocolFilter(.https)
        XCTAssertEqual(store.filter, "protocol:https type:json Orders  status:2xx")
        XCTAssertEqual(store.visibleRows.map(\.id), ["secure"])
        let saved = SavedFilters(preview: true)
        try saved.save(name: "Orders", query: store.filter)

        store.selectProtocolFilter(nil)
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), ["secure", "plain"])
        store.toggleContentFilter(.media)
        XCTAssertEqual(store.visibleRows.map(\.id), ["image"])
        store.toggleContentFilter(.media)
        XCTAssertEqual(store.filter, "Orders  status:2xx")
        store.setFilter(try XCTUnwrap(saved.filter(named: "Orders")?.query))
        XCTAssertEqual(store.query.protocolFilter, .https)
        XCTAssertEqual(store.query.contentFilter, .json)
        XCTAssertEqual(store.visibleRows.map(\.id), ["secure"])
        store.setFilter("")
        XCTAssertNil(store.query.protocolFilter)
        XCTAssertNil(store.query.contentFilter)
        XCTAssertEqual(store.scope, scope)
        XCTAssertEqual(store.visibleRows.count, 4)
    }

    func testEditingQuickFiltersKeepsQuotedTermsAndUnfinishedText() {
        let store = FlowStore()
        let literal = #""type:json" type:unknown header:"protocol:http" body:"TyPe:FoRm  "#
        store.setFilter(literal)
        XCTAssertNil(store.query.protocolFilter)
        XCTAssertNil(store.query.contentFilter)
        store.selectProtocolFilter(.webSocket)
        store.toggleContentFilter(.graphQL)
        XCTAssertEqual(store.filter, "protocol:websocket type:graphql " + literal)
        store.toggleContentFilter(.graphQL)
        store.selectProtocolFilter(nil)
        XCTAssertEqual(store.filter, literal)

        store.setFilter(#"type:json MÉTHOD protocol:HTTP TYPE:"XML" protocol:HTTPS"#)
        XCTAssertEqual(store.query.protocolFilter, .https)
        XCTAssertEqual(store.query.contentFilter, .xml)
        store.selectProtocolFilter(nil)
        XCTAssertEqual(store.filter, "type:xml MÉTHOD")
        XCTAssertTrue(TrafficQuery("protocol: type:").isEmpty)
    }

    func testHeaderOnlyChangesAndWebSocketUpgradeReconcileSelection() {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(response("a"))], from: session)
        store.selectedID = "a"
        store.setFilter("protocol:https type:json header:json")
        XCTAssertEqual(store.selected?.id, "a")
        store.apply([.event(response("a", mime: "application/xml"))], from: session)
        XCTAssertNil(store.selected)
        store.apply([.event(response("a"))], from: session)
        XCTAssertEqual(store.selected?.id, "a")
        var upgraded = response("a")
        upgraded.response?.headers?.append(Header("Upgrade", "websocket"))
        store.apply([.event(upgraded)], from: session)
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.selectProtocolFilter(.webSocket)
        XCTAssertEqual(store.selected?.id, "a")
    }

    func testLateStreamAndStoredTypesChangeMembership() {
        let store = FlowStore()
        store.begin(session)
        store.setFilter("type:json")
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "stream")),
                     .event(.init(sessionID: session, type: .request, flowID: "stored"))], from: session)
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.apply([.event(.init(sessionID: session, type: .preview, flowID: "stream",
                                 response: .init(body: .init(kind: .text, text: "{}", mime: "application/json"))))],
                    from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["stream"])
        _ = store.store(.init(flowID: "stored", side: .request, bytes: 0, diskBytes: 0, complete: false,
                              reason: .unavailable, contentType: "application/json"))
        store.refreshRows()
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), ["stream", "stored"])
    }

    func testPreviewMetadataCountsTowardInlineSearchBudget() {
        let large = String(repeating: "x", count: 64 * 1024)
        var row = TrafficFlow(id: "large", url: "https://parcel.test/")
        row.request.body = .init(kind: .binary, mime: large)
        let query = TrafficQuery("type:media")
        XCTAssertTrue(query.canSearchInline([row]))
        XCTAssertFalse(query.canSearchInline(Array(repeating: row, count: 9)))
        row.request.body = nil
        row.response.streamPreview = .init(kind: .text, contentType: large)
        XCTAssertFalse(query.canSearchInline(Array(repeating: row, count: 9)))
        XCTAssertTrue(TrafficQuery("protocol:https").canSearchInline(Array(repeating: row, count: 9)))
    }

    func testNewFilterSupersedesPendingSearchAndIncludesLiveUpdates() async {
        let store = FlowStore()
        store.begin(session)
        store.apply((0..<150).map { .event(response(String($0))) }, from: session)
        store.toggleContentFilter(.json)
        XCTAssertTrue(store.searchingContent)
        store.toggleContentFilter(.css)
        store.apply([.event(response("44", mime: "text/css"))], from: session)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["44"])
        store.toggleContentFilter(.css)
        XCTAssertEqual(store.visibleRows.count, 150)
    }
}
