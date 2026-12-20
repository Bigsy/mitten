import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Mitten

/// Helpers shared by the hosted table test classes. It holds no tests of its own.
@MainActor
class TrafficTableTestCase: XCTestCase {
    func comparisonFixture(olderRows: Int = 0, spoolRoot: URL = BodySpoolPolicy.root,
                                       bodies: BodySpool? = nil) -> FlowStore {
        let store = FlowStore(rowLimit: max(90, olderRows + 52), replaySpoolRoot: spoolRoot)
        PreviewFixture.seed(store, bodies: bodies)
        store.apply((0..<olderRows).map { fixtureResponse("older-\($0)", status: 422, started: 2_000 + Double($0)) },
                    from: PreviewFixture.session)
        PreviewFixture.seedComparison(store, partial: false)
        if olderRows > 0 {
            store.apply([fixtureResponse(PreviewFixture.comparisonPreviewID, status: 201)], from: PreviewFixture.session)
        }
        store.selectedID = PreviewFixture.comparisonPreviewID
        return store
    }

    func fixtureResponse(_ id: String, status: Int, started: Double? = nil) -> EventFrame {
        .event(.init(sessionID: PreviewFixture.session, type: .response, flowID: id, method: "GET",
                     url: "https://api.parcel.test/test", started: started, status: status,
                     response: .init(headers: [Header("Content-Type", "text/plain")],
                                     body: .init(kind: .text, text: "parcel-match"))))
    }

    func renderTrafficWindow(_ store: FlowStore, width: CGFloat = 1280, appearance: NSAppearance.Name = .aqua,
                                         withHeader: Bool = false, capture: CaptureSession? = nil) throws -> (NSWindow, NSTableView, SavedFilterReveal) {
        var options = WindowOptions()
        options.preview = true
        options.empty = true
        options.appearance = appearance == .aqua ? .light : .dark
        options.size = CGSize(width: width, height: width == 1280 ? 800 : 600)
        if withHeader { options.previewHeaderColumn = TrafficHeaderColumn(side: .response, name: "Location") }
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: options.size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let reveal = SavedFilterReveal()
        let host = NSHostingView(rootView: TrafficWindow(capture: capture ?? CaptureSession(store: store), options: options,
                                                        launch: MittenLaunch(),
                                                        startup: .constant(TrafficStartup()), savedFilters: SavedFilters(preview: true),
                                                        savedFilterReveal: reveal))
        window.contentView = host
        settle()
        return (window, try XCTUnwrap(findTable(in: host)), reveal)
    }

    func selectedRow(in table: NSTableView, store: FlowStore) throws -> CGRect {
        XCTAssertEqual(store.selected?.id, PreviewFixture.comparisonPreviewID)
        let index = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == store.selectedID })
        XCTAssertEqual(table.selectedRow, index)
        return table.rect(ofRow: index)
    }

    func scrollFromSelection(_ table: NSTableView, store: FlowStore) throws -> CGRect {
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle()
        let viewport = scroll.documentVisibleRect
        XCTAssertGreaterThan(try selectedRow(in: table, store: store).minY, viewport.maxY)
        return viewport
    }

    func pauseComparisonSearch(_ store: FlowStore) -> (XCTestExpectation, AsyncStream<Void>.Continuation) {
        let scanned = expectation(description: "Scanned the selected Parcel response")
        return (scanned, store.pauseContentSearch(at: PreviewFixture.comparisonPreviewID, reached: scanned))
    }

    func waitForSearch(in store: FlowStore) async throws {
        await waitForContentSearch(store)
        settle()
        // The nested AppKit run loop can lay out the table while this test still owns the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    struct Host: View {
        let store: FlowStore
        var headerPreference: TrafficHeaderColumnPreference? = nil
        let columnLayout: TrafficColumnLayout
        @Binding var width: CGFloat
        var body: some View {
            TrafficTable(store: store, customColumns: headerPreference?.columns ?? [], columnLayout: columnLayout,
                         editColumn: { _ in }, removeColumns: headerPreference.map { preference in
                             { id in preference.setColumns(preference.columns.filter { id != nil && $0.id != id }) }
                         })
                .frame(width: width, height: 480)
        }
    }

    final class WidthBox { var width: CGFloat; init(_ width: CGFloat) { self.width = width } }
    fileprivate var boxes: [ObjectIdentifier: WidthBox] = [:]

    func render(width: CGFloat, store fixture: FlowStore? = nil,
                            headerPreference: TrafficHeaderColumnPreference? = nil,
                            columnLayout: TrafficColumnLayout? = nil,
                            waitForFullLayout: Bool = false) throws -> (NSWindow, NSTableView) {
        let store = fixture ?? FlowStore()
        if fixture == nil {
            PreviewFixture.seed(store)
            store.selectedID = nil
        }
        let box = WidthBox(width)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Host(store: store, headerPreference: headerPreference,
                                               columnLayout: columnLayout ?? TrafficColumnLayout(),
                                               width: Binding(get: { box.width }, set: { box.width = $0 })))
        window.contentView = host
        boxes[ObjectIdentifier(window)] = box
        settleHostedTable(in: window, width: width, rows: store.visibleRows.count, waitForFullLayout: waitForFullLayout)
        let table = try XCTUnwrap(findTable(in: host), "no NSTableView at \(width) pt")
        return (window, table)
    }

    func resize(_ window: NSWindow, width: CGFloat, waitForFullLayout: Bool = false) {
        guard let box = boxes[ObjectIdentifier(window)], let host = window.contentView as? NSHostingView<Host> else { return }
        box.width = width
        host.rootView = Host(store: host.rootView.store, headerPreference: host.rootView.headerPreference,
                             columnLayout: host.rootView.columnLayout,
                             width: Binding(get: { box.width }, set: { box.width = $0 }))
        window.setContentSize(NSSize(width: width, height: 480))
        settleHostedTable(in: window, width: width, rows: host.rootView.store.visibleRows.count,
                          waitForFullLayout: waitForFullLayout)
    }

    fileprivate func settleHostedTable(in window: NSWindow, width: CGFloat, rows: Int, waitForFullLayout: Bool) {
        // The horizontal scroller test exercises transitions where AppKit updates the document extent
        // after the requested viewport width and visible cells are already available.
        if waitForFullLayout {
            settle()
            return
        }
        waitForLayout(in: window, "the hosted table at \(width) pt") {
            guard let table = window.contentView.flatMap(findTable(in:)), table.numberOfRows == rows,
                  let scroll = table.enclosingScrollView, abs(scroll.frame.width - width) <= 1 else { return false }
            let visible = table.rows(in: table.visibleRect)
            guard let first = table.tableColumns.firstIndex(where: { !$0.isHidden }) else { return false }
            return visible.length > 0 && table.view(atColumn: first, row: visible.location, makeIfNecessary: false) != nil
        }
    }

    func waitForLayout(in window: NSWindow, _ description: String,
                                   file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            window.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
        } while ContinuousClock.now < deadline
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
    }

    func settle() {
        for _ in 0..<6 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            (NSApp.windows.last?.contentView)?.layoutSubtreeIfNeeded()
        }
    }

    func findTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.numberOfColumns >= 4 { return table }
        for child in view.subviews { if let table = findTable(in: child) { return table } }
        return nil
    }

    func findNoteButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == "flow-note-button" { return button }
        return view.subviews.lazy.compactMap(findNoteButton(in:)).first
    }

    func arrivalRows(in store: FlowStore) -> [TrafficRow] {
        store.visibleRows.sorted { $0.arrival < $1.arrival }
    }

    func urlColumn(_ table: NSTableView) -> NSTableColumn {
        table.tableColumns.first { $0.title == "URL" } ?? table.tableColumns[2]
    }

    func lastVisibleColumn(in table: NSTableView) -> Int {
        table.tableColumns.lastIndex { !$0.isHidden } ?? -1
    }
}

