import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Mitten

/// The inspector header in the narrowest supported pane.
@MainActor
final class InspectorLayoutTests: XCTestCase {
    func testTunnelDurationFormattingWithFixedTicksAndARecordedEnd() {
        var flow = TrafficFlow(id: "connection")
        flow.applyTunnel(.init(sessionID: "s", type: .tunnel, flowID: flow.id,
                               started: 100, state: "open", key: "fixture.test"), origin: nil)
        XCTAssertTrue(flow.isPending)
        let first = TunnelInspector.duration(started: flow.started, ended: 101)
        let next = TunnelInspector.duration(started: flow.started, ended: 102)
        XCTAssertNotEqual(first, "—")
        XCTAssertNotEqual(first, next)

        flow.applyTunnel(.init(sessionID: "s", type: .tunnel, flowID: flow.id, ended: 103, state: "closed"), origin: nil)
        flow.applyTunnel(.init(sessionID: "s", type: .tunnel, flowID: flow.id, ended: 120, state: "update"), origin: nil)
        XCTAssertFalse(flow.isPending)
        XCTAssertEqual(flow.ended, 103)
        XCTAssertEqual(TunnelInspector.duration(started: flow.started, ended: flow.ended),
                       TunnelInspector.duration(started: 100, ended: 103))
    }

    func testInspectorRemembersEachSideAndRestoresAnUnavailableTab() async throws {
        let defaults = scratchDefaults()
        let requestKey = TrafficInspector.requestTabKey
        let responseKey = TrafficInspector.responseTabKey
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 940, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let json = #"{"quantity":0}"#
        let text = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                   body: .init(kind: .text, text: json, mime: "application/json"))
        let multipart = MessageSnapshot(headers: [Header("Content-Type", "multipart/form-data; boundary=parcel")])
        func inspect(_ id: String, request: MessageSnapshot, using store: UserDefaults? = nil,
                     clue: Bool = false) -> NSView {
            var flow = TrafficFlow(id: id)
            flow.request = request
            flow.response = text
            let host = NSHostingView(rootView: TrafficInspector(flow: flow, target: nil, showParcelClue: clue)
                .defaultAppStorage(store ?? defaults))
            window.contentView = host
            return host
        }
        func payload(_ label: String, in host: NSView) -> NSTextView? {
            host.layoutSubtreeIfNeeded()
            return host.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == label }
        }
        func formButton(in host: NSView) -> NSButton? {
            host.layoutSubtreeIfNeeded()
            return host.firstDescendant(NSButton.self) { $0.accessibilityLabel() == "Request form data" }
        }

        let first = inspect("first-form", request: multipart)
        guard await eventually("Headers on both sides", until: {
            payload("Request headers", in: first) != nil && payload("Response headers", in: first) != nil && formButton(in: first) != nil
        }) else { return }
        try XCTUnwrap(formButton(in: first)).performClick(nil)
        guard await eventually("Form Data selection saved", until: {
            defaults.string(forKey: requestKey) == "formData" && payload("Request headers", in: first) == nil
        }) else { return }
        XCTAssertNil(defaults.string(forKey: responseKey))
        XCTAssertNotNil(payload("Response headers", in: first))

        defaults.set("raw", forKey: responseKey)
        let fallback = inspect("order", request: text)
        guard await eventually("Request Headers and the Raw response", until: {
            payload("Request headers", in: fallback) != nil && payload("Response body", in: fallback)?.string == json
        }) else { return }
        XCTAssertEqual(defaults.string(forKey: requestKey), "formData")

        let restored = inspect("second-form", request: multipart)
        guard await eventually("Form Data restored beside the Raw response", until: {
            formButton(in: restored) != nil && payload("Request headers", in: restored) == nil
                && payload("Response body", in: restored)?.string == json
        }) else { return }

        let clue = inspect("packing-slip", request: text, clue: true)
        guard await eventually("Packing slip body", until: { payload("Request body", in: clue) != nil }) else { return }
        XCTAssertEqual(defaults.string(forKey: requestKey), "formData")

        defaults.set("headers", forKey: requestKey)
        let previewDefaults = scratchDefaults()
        let preview = inspect("preview-form", request: multipart, using: previewDefaults)
        guard await eventually("Preview form button", until: { formButton(in: preview) != nil }) else { return }
        try XCTUnwrap(formButton(in: preview)).performClick(nil)
        await eventually("Preview selection saved in its own suite", until: {
            previewDefaults.string(forKey: requestKey) == "formData"
        })
        XCTAssertEqual(defaults.string(forKey: requestKey), "headers")
        XCTAssertEqual(defaults.string(forKey: responseKey), "raw")
    }

    func testBodySearchRevealsStoredTextAndLeavesRememberedTabsInPlace() async throws {
        let defaults = scratchDefaults()
        let spool = try SpoolFixture(self).spool()
        let prefix = String(repeating: "Unrelated order from a different delivery route\n", count: 3_000)
        let requestText = String(prefix.prefix(10_000)) + " ID parcel-4821"
        let responseText = prefix + "Tracking ID PaRcEl-4821\n"
        var flow = TrafficFlow(id: "search-match", status: 200)
        flow.request = MessageSnapshot(headers: [Header("Host", "parcel.test")],
                                       body: .init(kind: .text, text: requestText, truncated: true, mime: "text/plain"),
                                       stored: try spool.keep(Data(prefix.prefix(100).utf8), flow.id, side: .request,
                                                              complete: false, reason: .bodyLimit).body)
        flow.response = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                        body: .init(kind: .text, text: String(prefix.prefix(32)), truncated: true, mime: "text/plain"),
                                        stored: try spool.keep(Data(responseText.utf8), flow.id).body)
        func inspector(match: String?) -> some View {
            TrafficInspector(flow: flow, target: nil, readOnly: true, completeBodies: .kept, bodies: spool,
                             requestSearchMatch: match, responseSearchMatch: match)
                .defaultAppStorage(defaults)
        }

        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 940, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: inspector(match: "parcel-4821"))
        window.contentView = host
        func payload(_ label: String) -> NSTextView? {
            host.layoutSubtreeIfNeeded()
            return host.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == label }
        }

        guard await eventually("the scrolled request preview and the scrolled complete response", timeout: .seconds(5), until: {
            guard let request = payload("Request body"), request.string == requestText,
                  let response = payload("Response body"), response.string == responseText else { return false }
            return (request.enclosingScrollView?.contentView.bounds.minY ?? 0) > 0
                && (response.enclosingScrollView?.contentView.bounds.minY ?? 0) > 0
        }) else { return }
        XCTAssertEqual(payload("Response body")?.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertNil(defaults.object(forKey: TrafficInspector.requestTabKey))
        XCTAssertNil(defaults.object(forKey: TrafficInspector.responseTabKey))

        host.rootView = inspector(match: nil)
        await eventually("the remembered Headers tabs to return") {
            payload("Request headers") != nil && payload("Response headers") != nil
        }
    }

    func testManualTabSelectionSurvivesAPendingRescanOfTheSameQuery() async throws {
        let message = MessageSnapshot(body: .init(kind: .text, text: "parcel-4821", mime: "text/plain"))
        let form = MessageSnapshot(headers: [Header("Content-Type", "multipart/form-data; boundary=parcel")])
        var preferred = MessagePane.Tab.headers
        func pane(match: String?, query: String, pending: Bool = false) -> some View {
            MessagePane(title: "Request", flowID: "parcel", side: .request, message: message, pending: false,
                        preferredTab: Binding(get: { preferred }, set: { preferred = $0 }), multipartType: .init(form),
                        searchMatch: match, bodySearchTerms: TrafficQuery(query).fullBodyTerms)
                .disabled(pending)
        }

        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 470, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let query = "fullbody:parcel-4821"
        let host = NSHostingView(rootView: pane(match: "parcel-4821", query: query))
        window.contentView = host
        func formButton() -> NSButton? {
            host.layoutSubtreeIfNeeded()
            return host.firstDescendant(NSButton.self) { $0.accessibilityLabel() == "Request form data" }
        }

        guard await eventually("the Raw pane and enabled Form Data control", until: {
            formButton()?.isEnabled == true && formButton()?.isAccessibilitySelected() == false
        }) else { return }
        try XCTUnwrap(formButton()).performClick(nil)
        guard await eventually("Form Data selected", until: { formButton()?.isAccessibilitySelected() == true }) else { return }
        XCTAssertEqual(preferred, .formData)

        host.rootView = pane(match: nil, query: query, pending: true)
        guard await eventually("the pending rescan", until: { formButton()?.isEnabled == false }) else { return }
        host.rootView = pane(match: "parcel-4821", query: query + " status:2xx")
        guard await eventually("the search result to return", until: { formButton()?.isEnabled == true }) else { return }
        XCTAssertEqual(formButton()?.isAccessibilitySelected(), true)

        host.rootView = pane(match: "parcel", query: "fullbody:parcel")
        await eventually("the changed query to open Raw") { formButton()?.isAccessibilitySelected() == false }
        XCTAssertEqual(preferred, .formData)
    }

    /// "Response · Mocked" and the three tabs used to insist on about 304 pt; a 760 pt window gives each pane 268.
    func testMockedResponseHeaderFitsACompactPane() {
        let response = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                       body: .init(kind: .text, text: #"{"error":"mocked"}"#, mime: "application/json"))
        for title in ["Response · Mocked", "Response", "Request"] {
            let controller = NSHostingController(rootView: MessagePane(title: title, message: response, pending: false,
                                                                       preferredTab: .constant(.headers)))
            let minimum = controller.sizeThatFits(in: CGSize(width: 10, height: 400))
            XCTAssertLessThanOrEqual(minimum.width, 268, "\(title) pane needs \(minimum.width) pt")
            let roomy = controller.sizeThatFits(in: CGSize(width: 600, height: 400))
            XCTAssertLessThanOrEqual(roomy.width, 600)
        }
    }
}
