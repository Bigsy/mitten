import AppKit
import Observation
import Synchronization
import XCTest
@testable import Mitten

/// Guards for the costs found under sustained capture. Each one counts something, so none of them times the host.
/// The measured comparison is Scripts/bench-traffic.py; see docs/performance.md.
@MainActor
final class TrafficPerformanceTests: XCTestCase {
    private let session = "performance"

    private func store(rowLimit: Int = 20) -> FlowStore {
        let store = FlowStore(rowLimit: rowLimit)
        store.begin(session)
        return store
    }

    private func exchange(_ index: Int, status: Int = 200, host: String = "api.parcel.test") -> [EventFrame] {
        let id = "flow-\(index)"
        return [
            .event(.init(sessionID: session, type: .request, flowID: id, method: "GET",
                         url: "https://\(host)/v1/orders/\(index)", started: Double(index))),
            .event(.init(sessionID: session, type: .response, flowID: id, ended: Double(index) + 0.02, status: status)),
        ]
    }

    /// The window, toolbar and menu commands ask only whether there are rows. At capacity a batch must not
    /// invalidate them, or the whole window is rebuilt for every delivery.
    func testBatchesAtCapacityDoNotInvalidateEmptinessOrTheRetainedCount() {
        let store = store(rowLimit: 20)
        store.apply((0..<20).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(store.retainedCount, 20)
        XCTAssertTrue(store.hasRows)
        XCTAssertTrue(store.hasVisibleRows)

        for batch in 0..<10 {
            let fired = Mutex(0)
            withObservationTracking {
                _ = store.hasRows
                _ = store.hasVisibleRows
                _ = store.retainedCount
                _ = store.visibleCount
            } onChange: { fired.withLock { $0 += 1 } }
            store.apply((0..<5).flatMap { exchange(20 + batch * 5 + $0) }, from: session)
            XCTAssertEqual(fired.withLock { $0 }, 0, "batch \(batch) republished an unchanged count")
        }
        XCTAssertEqual(store.retainedCount, 20)
        XCTAssertEqual(store.evicted, 50)
        XCTAssertEqual(store.visibleRows.map(\.id), (50..<70).map { "flow-\($0)" })
    }

    func testEmptinessStillPublishesWhenTheLastRowGoesAndTheFirstArrives() {
        let store = store()
        let fired = Mutex(0)
        withObservationTracking { _ = store.hasRows } onChange: { fired.withLock { $0 += 1 } }
        store.apply(exchange(0), from: session)
        XCTAssertEqual(fired.withLock { $0 }, 1)
        XCTAssertTrue(store.hasRows)
        XCTAssertTrue(store.hasVisibleRows)
        store.setFilter("status:5xx")
        XCTAssertTrue(store.hasRows)
        XCTAssertFalse(store.hasVisibleRows)
        XCTAssertEqual(store.visibleCount, 0)
        store.reset()
        XCTAssertFalse(store.hasRows)
    }

    /// With a filter or scope hiding rows, a batch that touches none of the shown ones leaves the table's
    /// rows alone. The filtered table then costs nothing per batch.
    func testFilteredRowsArePublishedOnlyWhenAShownRowChanges() {
        let store = store(rowLimit: 40)
        store.apply((0..<10).flatMap { exchange($0, status: $0 == 3 ? 503 : 200) }, from: session)
        store.setFilter("status:5xx")
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-3"])

        let fired = Mutex(0)
        func track() {
            withObservationTracking { _ = store.visibleRows } onChange: { fired.withLock { $0 += 1 } }
        }
        track()
        store.apply((10..<20).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(fired.withLock { $0 }, 0, "hidden rows arrived, and the shown rows were republished")
        XCTAssertEqual(store.retainedCount, 20)

        // A new match, a shown row changing, and a hidden row starting to match each publish.
        store.apply(exchange(20, status: 500), from: session)
        XCTAssertEqual(fired.withLock { $0 }, 1)
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-3", "flow-20"])
        track()
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "flow-3", ended: 3.5, status: 502))], from: session)
        XCTAssertEqual(fired.withLock { $0 }, 2)
        XCTAssertEqual(store.visibleRows.first?.statusCode, 502)
        track()
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "flow-4", ended: 4.5, status: 500))], from: session)
        XCTAssertEqual(fired.withLock { $0 }, 3)
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-3", "flow-4", "flow-20"])

        // A shown row that stops matching leaves, and evicting a shown row publishes too.
        track()
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "flow-4", ended: 4.6, status: 200))], from: session)
        XCTAssertEqual(fired.withLock { $0 }, 4)
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-3", "flow-20"])
        track()
        store.apply((21..<45).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(fired.withLock { $0 }, 5, "evicting flow-3 changes what is shown")
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-20"])

        // Clearing the filter shows every retained row, in order.
        store.setFilter("")
        XCTAssertEqual(store.visibleRows.map(\.id), store.order)
        XCTAssertEqual(store.visibleRows.count, 40)
    }

    func testScopedRowsFollowTheSameRule() throws {
        let store = store(rowLimit: 40)
        store.apply(exchange(0, host: "one.test") + exchange(1, host: "two.test"), from: session)
        store.setScope(try XCTUnwrap(TrafficScope.domain("https://one.test")))
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-0"])
        let fired = Mutex(0)
        withObservationTracking { _ = store.visibleRows } onChange: { fired.withLock { $0 += 1 } }
        store.apply(exchange(2, host: "two.test"), from: session)
        XCTAssertEqual(fired.withLock { $0 }, 0)
        store.apply(exchange(3, host: "one.test"), from: session)
        XCTAssertEqual(fired.withLock { $0 }, 1)
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-0", "flow-3"])
        // A row moving into the scope by a host change is shown without a refilter.
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "flow-1", method: "GET",
                                  url: "https://one.test/v1/orders/1", started: 1))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["flow-0", "flow-1", "flow-3"])
    }

    /// Eviction removes rows by position. The selected row stays wherever it sits, and the order that
    /// remains is exactly the retained rows.
    func testEvictionKeepsASelectedRowInTheMiddleAndTheRestInOrder() {
        let store = store(rowLimit: 10)
        store.apply((0..<10).flatMap { exchange($0) }, from: session)
        store.selectedID = "flow-4"
        store.apply((10..<17).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(store.order, ["flow-4"] + (8..<17).map { "flow-\($0)" })
        XCTAssertEqual(store.visibleRows.map(\.id), store.order)
        XCTAssertEqual(Set(store.flows.keys), Set(store.order))
        XCTAssertEqual(Set(store.rows.keys), Set(store.order))
        XCTAssertEqual(store.evicted, 7)
        XCTAssertEqual(store.selectedID, "flow-4")
        // The selection at the front leaves a clean prefix to remove.
        store.selectedID = store.order.first
        store.apply((17..<20).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(store.order, ["flow-4"] + (11..<20).map { "flow-\($0)" })
        XCTAssertEqual(store.evicted, 10)
    }

    func testDueFilteredTotalsPublishWithTheDelivery() async throws {
        let store = store(rowLimit: 2)
        store.setFilter("status:5xx")
        store.apply(exchange(0) + exchange(1, status: 503), from: session)
        XCTAssertEqual(store.totals.summary, "1 of 2 shown")

        try await Task.sleep(for: FlowStore.totalsInterval)
        let published = Mutex(0)
        withObservationTracking { _ = store.totals } onChange: { published.withLock { $0 += 1 } }
        store.apply(exchange(2, status: 500, host: "other.test"), from: session)

        XCTAssertEqual(published.withLock { $0 }, 1)
        XCTAssertEqual(store.totals.summary, "2 requests")
        XCTAssertEqual(store.totals.evicted, 1)
        assertSidebarPublished(store)
    }

    /// The sidebar and scope bar read totals that are published a few times a second, while the counts they
    /// come from stay exact after every batch.
    func testTotalsArePacedAndTheCountsBehindThemAreImmediate() async throws {
        let store = store(rowLimit: 20)
        store.apply((0..<20).flatMap { exchange($0) }, from: session)
        XCTAssertEqual(store.totals.retained, 20)
        XCTAssertEqual(store.totals.summary, "20 requests")

        let published = Mutex(0)
        func track() {
            withObservationTracking { _ = store.totals } onChange: {
                published.withLock { $0 += 1 }
                Task { @MainActor in track() }
            }
        }
        track()
        for batch in 0..<10 {
            store.apply((0..<5).flatMap { exchange(20 + batch * 5 + $0) }, from: session)
            XCTAssertEqual(store.evicted, (batch + 1) * 5, "the store's own count is never delayed")
            XCTAssertEqual(store.domainEntries.first?.count, 20)
            await Task.yield()
        }
        XCTAssertLessThanOrEqual(published.withLock { $0 }, 1, "ten batches in a row published totals for each")
        try await Task.sleep(for: FlowStore.totalsInterval + .milliseconds(150))
        XCTAssertEqual(store.totals.evicted, 50, "the last change is always published")
        XCTAssertEqual(store.totals.summary, store.countSummary)
        assertSidebarPublished(store)
        XCTAssertLessThanOrEqual(published.withLock { $0 }, 2)
    }

    private func assertSidebarPublished(_ store: FlowStore, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.sidebarScopes.apps, store.appEntries.map(\.scope), file: file, line: line)
        XCTAssertEqual(store.sidebarScopes.domains, store.domainEntries.map(\.scope), file: file, line: line)
        let entries = store.appEntries + store.domainEntries
        XCTAssertEqual(store.scopeTallies, Dictionary(uniqueKeysWithValues: entries.map { ($0.scope, $0.count) }),
                       file: file, line: line)
    }

    /// The sidebar list is rebuilt when a scope comes or goes. A new count only redraws the count labels.
    func testSidebarListIsPublishedOnlyWhenScopesChange() async throws {
        let store = store(rowLimit: 100)
        store.apply((0..<5).flatMap { exchange($0) }, from: session)
        try await Task.sleep(for: FlowStore.totalsInterval + .milliseconds(150))
        assertSidebarPublished(store)
        let domain = try XCTUnwrap(store.domainEntries.first?.scope)
        XCTAssertEqual(store.scopeTallies[domain], 5)

        let listChanges = Mutex(0)
        let tallyChanges = Mutex(0)
        withObservationTracking { _ = store.sidebarScopes } onChange: { listChanges.withLock { $0 += 1 } }
        withObservationTracking { _ = store.scopeTallies } onChange: { tallyChanges.withLock { $0 += 1 } }
        store.apply((5..<10).flatMap { exchange($0) }, from: session)
        try await Task.sleep(for: FlowStore.totalsInterval + .milliseconds(150))
        XCTAssertEqual(listChanges.withLock { $0 }, 0, "a new count rebuilt the sidebar list")
        XCTAssertEqual(tallyChanges.withLock { $0 }, 1)
        XCTAssertEqual(store.scopeTallies[domain], 10)

        // The first observation is still waiting: the counts alone never changed the list.
        store.apply(exchange(10, host: "other.test"), from: session)
        try await Task.sleep(for: FlowStore.totalsInterval + .milliseconds(150))
        XCTAssertEqual(listChanges.withLock { $0 }, 1)
        XCTAssertEqual(store.sidebarScopes.domains.map(\.key), ["api.parcel.test", "other.test"])
        assertSidebarPublished(store)
    }

    /// Nothing is laid out for a window that cannot be seen. Its totals catch up as soon as it can.
    func testHiddenPresentationHoldsTotalsUntilVisible() async throws {
        let store = store(rowLimit: 100)
        store.apply((0..<3).flatMap { exchange($0) }, from: session)
        try await Task.sleep(for: FlowStore.totalsInterval + .milliseconds(150))
        XCTAssertEqual(store.totals.retained, 3)

        store.setPresentationVisible(false)
        let published = Mutex(0)
        withObservationTracking { _ = store.totals } onChange: { published.withLock { $0 += 1 } }
        withObservationTracking { _ = store.scopeTallies } onChange: { published.withLock { $0 += 1 } }
        for batch in 0..<4 {
            store.apply(exchange(3 + batch), from: session)
            try await Task.sleep(for: FlowStore.totalsInterval)
        }
        XCTAssertEqual(published.withLock { $0 }, 0, "a hidden window published totals")
        XCTAssertEqual(store.totals.retained, 3)
        XCTAssertEqual(store.retainedCount, 7, "the store's own count is never delayed")

        store.setPresentationVisible(true)
        XCTAssertEqual(store.totals.retained, 7)
        XCTAssertEqual(store.totals.summary, store.countSummary)
        assertSidebarPublished(store)

        // A window hidden with nothing waiting publishes nothing when it is shown again.
        store.setPresentationVisible(false)
        withObservationTracking { _ = store.totals } onChange: { published.withLock { $0 += 1 } }
        store.setPresentationVisible(true)
        XCTAssertEqual(published.withLock { $0 }, 2)
    }

    /// A cell draws itself. A hosted SwiftUI view per cell is what made each new row cost milliseconds.
    func testCellsDrawWithoutSubviewsAndExposeTheirText() throws {
        let cell = TrafficCell()
        cell.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        var flow = TrafficFlow(id: "order", method: "POST", url: "https://api.parcel.test/v1/orders?limit=20")
        flow.status = 422
        let row = TrafficRow(flow, target: nil, arrival: 7)
        func text(_ column: TrafficTableSort.Column, selected: Bool = false) throws -> [String] {
            cell.setContent(.builtIn(BuiltInTrafficCellContent(row: row, column: column, selected: selected,
                                                               paused: nil, baseline: false)))
            XCTAssertTrue(cell.subviews.isEmpty, "\(column) added a subview")
            return try XCTUnwrap(cell.accessibilityChildren() as? [NSAccessibilityElement])
                .compactMap { $0.accessibilityValue() as? String }
        }
        XCTAssertEqual(try text(.arrival), ["7"])
        XCTAssertEqual(try text(.method), [row.accessibilityName])
        XCTAssertEqual(try text(.url), ["api.parcel.test/v1/orders?limit=20"])
        XCTAssertEqual(try text(.url, selected: true), ["api.parcel.test/v1/orders?limit=20"])
        XCTAssertEqual(try text(.status), ["422"])
        XCTAssertEqual(try text(.host), ["api.parcel.test"])

        // Drawing reaches the bitmap: the method's ink differs from an empty cell.
        cell.setContent(.builtIn(BuiltInTrafficCellContent(row: row, column: .method, selected: false, paused: nil, baseline: false)))
        let rep = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: rep)
        var inked = false
        for x in 0..<rep.pixelsWide where !inked {
            for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { inked = true }
        }
        XCTAssertTrue(inked, "the method cell drew nothing")
    }

    /// Each batch rebuilds the list of rows, so the list holds one shared object per flow and not a copy of its text.
    func testTheShownRowsShareTheRetainedObjects() throws {
        let store = store(rowLimit: 20)
        store.apply((0..<20).flatMap { exchange($0) }, from: session)
        let before = store.visibleRows
        for row in before { XCTAssertTrue(row === store.rows[row.id]) }
        store.apply(exchange(20), from: session)
        XCTAssertEqual(store.visibleRows.count, 20)
        for (old, new) in zip(before.dropFirst(), store.visibleRows) {
            XCTAssertTrue(old === new, "an untouched row was rebuilt")
        }
    }

    /// The store keeps up to 5,000 flows in one dictionary and copies a flow for each event that changes it.
    /// Fields that most flows leave empty are boxed, which keeps a flow under half of its unboxed 2 KB.
    func testAFlowStaysSmallInline() {
        XCTAssertLessThanOrEqual(MemoryLayout<TrafficFlow>.stride, 1024, "box a large field that most flows leave empty")
    }

    /// A row is an object, so Swift does not write its equality. A field missing from it would leave a stale cell.
    func testRowEqualityCoversEveryStoredField() {
        let row = TrafficRow(TrafficFlow(id: "order"), target: nil)
        XCTAssertEqual(Mirror(reflecting: row).children.compactMap(\.label), [
            "id", "arrival", "method", "host", "path", "appName", "appIcon", "appHelp", "status", "statusDescription",
            "started", "ended", "duration", "openTunnelStarted", "size", "bytes", "requestBytes", "responseBytes",
            "sizeHelp", "transport", "destination", "tools", "ruleDecision", "simulationDetail", "note", "pending",
            "statusCode", "errored", "mocked", "milliseconds", "hostKey", "accessibilityName",
        ], "compare the new field in TrafficRow.==, then add it here")

        func changed(_ change: (inout TrafficFlow) -> Void) -> TrafficRow {
            var flow = TrafficFlow(id: "order", method: "GET", url: "https://api.parcel.test/v1/orders", started: 1)
            change(&flow)
            return TrafficRow(flow, target: nil, arrival: 1)
        }
        let base = changed { _ in }
        XCTAssertEqual(base, changed { _ in }, "rows built from the same flow are equal")
        XCTAssertNotEqual(base, changed { $0.method = "POST" })
        XCTAssertNotEqual(base, changed { $0.status = 201 })
        XCTAssertNotEqual(base, changed { $0.ended = 2 })
        XCTAssertNotEqual(base, changed { $0.note = "Check this" })
        XCTAssertNotEqual(base, changed { $0.destination = "192.0.2.1:443" })
        XCTAssertNotEqual(base, changed { $0.mocked = true })
        XCTAssertNotEqual(base, changed { $0.response.body = .init(kind: .text, text: "{}", byteCount: 2) })
    }

    /// An app's identity is still re-read when its Info.plist changes, and still checked on every call.
    func testAppIdentityFollowsABundleReplacedAtTheSamePath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-identity-\(UUID().uuidString)")
        let contents = root.appendingPathComponent("Parcel.app/Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = contents.appendingPathComponent("MacOS/Parcel").path
        func install(_ id: String) throws {
            let info = contents.appendingPathComponent("Info.plist")
            try? FileManager.default.removeItem(at: info)
            _ = try XCTUnwrap(NSDictionary(dictionary: ["CFBundleIdentifier": id, "CFBundleName": "Parcel"]).write(to: info, atomically: false) ? true : nil)
        }
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "path:" + executable, "no Info.plist yet")
        try install("test.parcel.one")
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "bundle:test.parcel.one")
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "bundle:test.parcel.one")
        try install("test.parcel.two")
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "bundle:test.parcel.two")
        try FileManager.default.removeItem(at: contents.appendingPathComponent("Info.plist"))
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "path:" + executable)
    }
}
