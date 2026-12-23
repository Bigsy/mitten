import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class RequestComparisonIntegrationTests: XCTestCase {
    func testParcelReplaySwitchesSidesWithoutChangingSelection() async throws {
        let capture = CaptureSession()
        try capture.openParcelSample(rememberFirstUse: false)
        let store = capture.store
        store.selectedID = "parcel-order-replay"
        let replay = try XCTUnwrap(store.selected)
        let pair = try XCTUnwrap(ResponseComparison(replay: replay, in: store))
        XCTAssertEqual(pair.initialSection, .responses)
        XCTAssertEqual(pair.original.status, 422)
        XCTAssertEqual(pair.replay.status, 201)
        XCTAssertNotEqual(pair.bodies(for: .requests), pair.bodies(for: .responses))
        var completions: [ResponseComparison.Section] = []
        var sheet = ResponseComparisonView(comparison: pair) { section, bodies in
            XCTAssertEqual(bodies, pair.bodies(for: section))
            completions.append(section)
            return true
        }
        var selection: ResponseComparisonView.SelectionForTesting?
        sheet.observeSelectionForTesting = { selection = $0 }
        let host = NSHostingView(rootView: sheet.resizableSheet(.comparison))
        XCTAssertEqual(host.fittingSize, CGSize(width: 1_000, height: 700))
        let compact = ResponseComparisonView(comparison: pair).resizableSheet(.comparison)
            .environment(\.sheetParent, SheetParent(fallback: CGSize(width: 900, height: 600)))
        XCTAssertEqual(NSHostingView(rootView: compact).fittingSize, CGSize(width: 828, height: 536))
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1_000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard await eventually("response comparison", until: { completions == [.responses] }) else { return }
        let (tab, mode) = try XCTUnwrap(selection.map { ($0.section, $0.bodyMode) })
        XCTAssertEqual(mode.wrappedValue, .text)
        mode.wrappedValue = .json
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(mode.wrappedValue, .json)
        XCTAssertEqual(completions, [.responses], "Small JSON is prepared with the text diff")
        tab.wrappedValue = .requests
        guard await eventually("request JSON comparison", until: { completions == [.responses, .requests] }) else { return }
        tab.wrappedValue = .responses
        guard await eventually("response JSON comparison", until: { completions == [.responses, .requests, .responses] }) else { return }
        XCTAssertEqual(mode.wrappedValue, .json)
        mode.wrappedValue = .text
        await eventually("text comparison restored") { completions == [.responses, .requests, .responses, .responses] }
        XCTAssertEqual(store.selectedID, replay.id)
        XCTAssertEqual(store.order.count, 2)
    }

    /// The inspector is disabled while a request is checked again, and its sheets inherit that.
    func testComparisonCanBeClosedWhileItsRequestIsChecked() throws {
        var closed = 0
        let host = NSHostingView(rootView: ReplayComparisonSheet(comparison: nil, checking: true) { closed += 1 }.disabled(true))
        XCTAssertEqual(host.fittingSize, ResizableSheet.comparison.preferred)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1_000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(window.performKeyEquivalent(with: escape))
        XCTAssertEqual(closed, 1)
    }

    func testSmallJSONIsPreparedWithTextAndLargeBodiesStayOnDemand() async throws {
        let small = BodyPair(original: .retained(#"{"quantity":0}"#), replay: .retained(#"{"quantity":12}"#))
        let prepared = try await small.compareForDisplay()
        let text = try await small.compare()
        let json = try await small.compareJSON()
        XCTAssertEqual(prepared.text, text)
        XCTAssertEqual(prepared.json, json)
        let cached = ResponseComparisonView.BodyResults(section: .responses, pair: small,
                                                        text: prepared.text, json: prepared.json)
        XCTAssertEqual(cached.matching(.responses, pair: small)?.json(excluding: []), json)
        XCTAssertNil(cached.matching(.requests, pair: small))
        XCTAssertNil(cached.matching(.responses, pair: BodyPair(original: small.replay, replay: small.original)))
        XCTAssertNil(cached.json(excluding: ["$.quantity"]))
        let big = BodySource.retained("[" + String(repeating: "0,", count: 3_000) + "1]")
        let large = try await BodyPair(original: big, replay: big).compareForDisplay()
        XCTAssertEqual(large.text, .identical(empty: false))
        XCTAssertNil(large.json)
    }

    func testJSONExclusionsAffectOnlyTheirSectionAndCanBeUndone() async throws {
        let bodies = BodyPair(original: .retained(#"{"timestamp":1}"#), replay: .retained(#"{"timestamp":2}"#))
        var exclusions = ResponseComparisonView.JSONExclusions()
        let before = try await bodies.compareJSON(excluding: exclusions.paths(in: .requests))
        guard case .changes(let changes) = before else { return XCTFail("Expected a JSON change") }
        let path = try XCTUnwrap(changes.first?.path)
        exclusions.exclude(path, in: .requests)
        let requests = try await bodies.compareJSON(excluding: exclusions.paths(in: .requests))
        let responses = try await bodies.compareJSON(excluding: exclusions.paths(in: .responses))
        XCTAssertEqual(requests, .changes([]))
        XCTAssertEqual(responses, before)
        exclusions.restore(path, in: .requests)
        let restored = try await bodies.compareJSON(excluding: exclusions.paths(in: .requests))
        XCTAssertEqual(restored, before)

        let limit = ResponseComparisonView.JSONExclusions.limit
        for index in 0..<limit { exclusions.exclude("$.field\(index)", in: .requests) }
        exclusions.exclude(path, in: .requests)
        XCTAssertEqual(exclusions.paths(in: .requests).count, limit)
        XCTAssertFalse(exclusions.paths(in: .requests).contains(path))
        exclusions.restore("$.field0", in: .requests)
        exclusions.exclude(path, in: .requests)
        XCTAssertTrue(exclusions.paths(in: .requests).contains(path))
    }

    func testFailedAndPendingRequestsCanBeComparedWithoutInventingResponses() throws {
        let store = FlowStore()
        let session = "comparison"
        store.begin(session)
        store.apply([
            .event(.init(sessionID: session, type: .error, flowID: "failed", method: "GET",
                         url: "https://parcel.test/1", reason: "Connection refused")),
            .event(.init(sessionID: session, type: .request, flowID: "pending", method: "POST",
                         url: "https://parcel.test/2"))
        ], from: session)
        let first = ResponseReference(presentationID: session, flowID: "failed")
        let second = ResponseReference(presentationID: session, flowID: "pending")
        XCTAssertTrue(store.canSetResponseBaseline(first))
        store.setResponseBaseline(first)
        XCTAssertTrue(store.canCompareWithBaseline(second))
        store.compareWithBaseline(second)
        let comparison = try XCTUnwrap(store.baselineComparison?.responses)
        XCTAssertEqual(comparison.initialSection, .requests)
        XCTAssertEqual(comparison.requests.method.kind, "Changed")
        XCTAssertEqual(comparison.original.statusLabel, "Failed")
        XCTAssertEqual(comparison.replay.statusLabel, "Pending")
        XCTAssertEqual(comparison.statusChange, "Status unavailable")
    }

    func testHARWithoutResponseIsNotAnInterruptedTransfer() throws {
        let before = TrafficFlow(id: "missing", method: "GET", url: "https://parcel.test/1", interrupted: true,
                                 request: .init(headers: [], harBody: .absent, harWireBytes: 0),
                                 response: .init(harBody: .absent))
        let after = TrafficFlow(id: "completed", method: "GET", url: "https://parcel.test/2", status: 200)
        let comparison = ResponseComparison(.baseline, before: before, after: after, in: FlowStore())
        XCTAssertTrue(before.canCompareExchange)
        XCTAssertEqual(comparison.initialSection, .requests)
        XCTAssertEqual(comparison.original.statusLabel, "No response recorded")
        XCTAssertEqual(comparison.original.body, .unavailable("No response recorded"))
        XCTAssertEqual(comparison.requests.bodies.original, .retained(""))
    }

    func testLateRequestStorageReleaseAndEvictionInvalidateOpenPair() async throws {
        let fixture = try SpoolFixture(self)
        let spool = try fixture.spool()
        let store = FlowStore(rowLimit: 2)
        defer { store.discardBodiesNow() }
        store.begin(spool.id, bodies: spool)
        func request(_ id: String) -> EventFrame {
            .event(.init(sessionID: spool.id, type: .request, flowID: id, method: "POST",
                         url: "https://parcel.test/\(id)",
                         request: .init(headers: [Header("Content-Type", "text/plain")],
                                        body: .init(kind: .text, text: "order", truncated: true, byteCount: 7))))
        }
        store.apply([request("one"), request("two")], from: spool.id)
        store.selectedID = "two"
        store.setResponseBaseline(.init(presentationID: spool.id, flowID: "one"))
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let initial = try XCTUnwrap(store.baselineComparison)
        let records = try ["one", "two"].map { try spool.keep(Data("order 1".utf8), $0, side: .request) }
        store.apply([.event(.init(sessionID: spool.id, type: .stored, bodies: records))], from: spool.id)
        let updated = try XCTUnwrap(store.baselineComparison)
        XCTAssertEqual(updated.pair, initial.pair)
        XCTAssertEqual(updated.responses.bodies, initial.responses.bodies)
        XCTAssertFalse(store.isCurrentBaselineComparison(initial.pair, section: .requests, bodies: initial.responses.requests.bodies))
        let bodies = updated.responses.requests.bodies
        XCTAssertTrue(store.isCurrentBaselineComparison(updated.pair, section: .requests, bodies: bodies))
        let result = try await bodies.compare()
        XCTAssertEqual(result, .identical(empty: false))
        store.apply([.event(.init(sessionID: spool.id, type: .diagnostic, category: "spoolDiscarded"))], from: spool.id)
        XCTAssertFalse(store.isCurrentBaselineComparison(updated.pair, section: .requests, bodies: bodies))
        store.apply([request("third")], from: spool.id)
        XCTAssertEqual(store.responseBaseline, .evicted)
        XCTAssertNil(store.baselineComparison)
    }

    func testLinkedSnapshotsTrackByteChangesInCanonicallyEqualHeaders() throws {
        let store = FlowStore()
        let session = "canonical"
        store.begin(session)
        let initial = "caf\u{e9}"
        let replacement = "cafe\u{301}"
        func headers(_ value: String) -> MessageSnapshot { .init(headers: [Header("X-Name", value)]) }
        func update(_ id: String, _ value: String) {
            store.apply([.event(.init(sessionID: session, type: .request, flowID: id, method: "POST",
                                      url: "https://parcel.test/", request: headers(value)))], from: session)
        }
        update("original", initial)
        _ = store.upsert(.init(sessionID: session, type: .request, flowID: "retry", request: headers(initial)),
                         id: "retry", initial: TrafficFlow(id: "retry", isLocallySent: true, replayOf: "original"))
        store.refreshRows()
        store.selectedID = "retry"
        func linkedHeader() throws -> RequestComparison.Field {
            let selected = try XCTUnwrap(store.mountedInspectorFlow)
            return try XCTUnwrap(ResponseComparison(replay: selected, in: store)?.requests.headers.first)
        }
        XCTAssertFalse(try linkedHeader().differs)
        update("original", replacement)
        XCTAssertTrue(try linkedHeader().differs)
        update("retry", initial)
        update("retry", replacement)
        XCTAssertFalse(try linkedHeader().differs)
    }
}
