import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class ValueTraceInspectorTests: XCTestCase {
    func testTraceMenuUsesTheOriginalSelectionAndRejectsAStaleMenu() async throws {
        let source = #"  "parcel-4821"  "#
        let payload = FormattedPayload(string: source).forDisplay(limit: 8)
        XCTAssertFalse(payload.breaks.isEmpty)
        var traced: [String] = []
        let host = NSHostingView(rootView: SelectablePayload(payload: payload, label: "Trace source",
                                                               traceValue: { traced.append($0) }))
        let window = window(for: host)
        defer { window.close() }
        guard await eventually("the selectable trace payload", until: { text("Trace source", in: host)?.string == payload.string })
        else { return }
        let view = try XCTUnwrap(text("Trace source", in: host))
        _ = window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 0, length: (payload.string as NSString).length))
        let menu = try XCTUnwrap(try contextMenu(for: view, in: window))
        let item = try XCTUnwrap(menu.item(withTitle: "Trace This Value"))
        menu.update()
        XCTAssertTrue(item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(traced, [source])

        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertNil(try contextMenu(for: view, in: window)?.item(withTitle: "Trace This Value"))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(traced, [source])
    }

    func testHTTPTraceLinksChangeOnlyTheTargetPaneAndRestoreSavedTabs() async throws {
        let defaults = scratchDefaults()
        defaults.set("body", forKey: TrafficInspector.responseTabKey)
        let json = #"{"tracking":"parcel-4821"}"#
        let request = MessageSnapshot(headers: [Header("X-Order", "parcel-4821")],
                                      body: .init(kind: .text, text: json, mime: "application/json"))
        let response = MessageSnapshot(headers: [Header("X-Result", "parcel-4821")],
                                       body: .init(kind: .text, text: json, mime: "application/json"))
        let flow = TrafficFlow(id: "parcel", status: 200, request: request, response: response)
        func inspector(_ location: ValueTrace.Location?, readOnly: Bool = false) -> some View {
            TrafficInspector(flow: flow, target: nil, readOnly: readOnly, traceValue: { _ in },
                             traceDestination: location.map { ValueTraceDestination(location: $0, revision: UUID()) })
                .defaultAppStorage(defaults)
        }
        let host = NSHostingView(rootView: inspector(.requestBody))
        let window = window(for: host)
        defer { window.close() }
        guard await eventually("the raw request and formatted response", until: {
            text("Request body", in: host)?.string == json && text("Response body", in: host)?.string.contains("\n") == true
        }) else { return }

        host.rootView = inspector(.responseHeader(0))
        guard await eventually("the remembered request headers and linked response headers", until: {
            text("Request headers", in: host) != nil && text("Response headers", in: host) != nil
        }) else { return }

        host.rootView = inspector(.responseHeader(0), readOnly: true)
        guard await eventually("the read-only inspector's remembered Body tab", until: {
            text("Request headers", in: host) != nil && text("Response body", in: host) != nil
        }) else { return }
        let view = try XCTUnwrap(text("Request headers", in: host))
        _ = window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        XCTAssertNil(try contextMenu(for: view, in: window)?.item(withTitle: "Trace This Value"))
        XCTAssertNil(defaults.object(forKey: TrafficInspector.requestTabKey))
        XCTAssertEqual(defaults.string(forKey: TrafficInspector.responseTabKey), "body")
    }

    func testWebSocketTraceLinksOpenTheExactRetainedTextMessage() async throws {
        var history = try XCTUnwrap(WebSocketHistory(opened: WebSocketEvent(kind: .open, sequence: 0, timestamp: 100)))
        let target = 32
        for sequence in 1...40 {
            let value = sequence == target ? "parcel-4821" : "message \(sequence)"
            let data = Data(value.utf8)
            XCTAssertTrue(history.append(WebSocketEvent(kind: .text, sequence: sequence, timestamp: 100 + Double(sequence),
                                                         fromClient: sequence % 2 != 0, byteCount: data.count, payload: data)))
        }
        var flow = TrafficFlow(id: "socket", status: 101, request: MessageSnapshot(headers: [Header("Upgrade", "websocket")]))
        flow.webSocket = history
        var traced: String?
        func inspector(_ location: ValueTrace.Location) -> TrafficInspector {
            TrafficInspector(flow: flow, target: nil, requestTab: .constant(.headers), traceValue: { traced = $0 },
                             traceDestination: ValueTraceDestination(location: location, revision: UUID()))
        }
        let host = NSHostingView(rootView: inspector(.requestHeader(0)))
        let window = window(for: host)
        defer { window.close() }
        guard await eventually("the WebSocket handshake request", until: { text("Request headers", in: host) != nil }) else { return }

        host.rootView = inspector(.webSocket(sequence: target, fromClient: false))
        guard await eventually("the linked WebSocket payload", until: {
            text("WebSocket message payload", in: host)?.string == "parcel-4821"
        }) else { return }
        await eventually("the timeline to scroll to the linked message") {
            host.layoutSubtreeIfNeeded()
            guard let timeline = host.firstDescendant(NSTableView.self, where: { $0.numberOfRows == history.messages.count })
            else { return false }
            return NSLocationInRange(target - 1, timeline.rows(in: timeline.visibleRect))
        }
        let view = try XCTUnwrap(text("WebSocket message payload", in: host))
        _ = window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        let menu = try XCTUnwrap(try contextMenu(for: view, in: window))
        let item = try XCTUnwrap(menu.item(withTitle: "Trace This Value"))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(traced, "parcel-4821")
    }

    private func window(for host: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 940, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    private func text(_ label: String, in host: NSView) -> NSTextView? {
        host.layoutSubtreeIfNeeded()
        return host.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == label }
    }

    private func contextMenu(for view: NSTextView, in window: NSWindow) throws -> NSMenu? {
        let point = view.convert(NSPoint(x: 14, y: 12), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        return view.menu(for: event)
    }
}
