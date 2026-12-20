import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Mitten

/// Hosts the real request table offscreen and checks the native column layout. Nothing is ordered on screen.
@MainActor
final class TrafficTableLayoutTests: TrafficTableTestCase {
    /// Table widths: the 760 pt minimum window and the 900 pt compact window with the 224 pt sidebar,
    /// the compact window without it, and two wide window sizes.
    private let widths: [CGFloat] = [536, 676, 900, 1056, 1280]

    func testAppendAndSlidingEvictionKeepPinnedSelectionAndReadingPosition() throws {
        let store = FlowStore(rowLimit: 42)
        store.begin(PreviewFixture.session)
        store.apply((0..<40).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        store.selectedID = "row-0"
        let (window, table) = try render(width: 676, store: store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)

        let readingRow = 12
        scrollToY(table.rect(ofRow: readingRow).minY + 4, in: scroll)
        let readingOffset = table.rect(ofRow: readingRow).minY - scroll.documentVisibleRect.minY
        store.apply((40..<42).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        waitForLayout(in: window, "append while reading") { table.numberOfRows == 42 }
        XCTAssertEqual(table.rect(ofRow: readingRow).minY - scroll.documentVisibleRect.minY, readingOffset, accuracy: 1)

        store.apply((42..<47).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        let shiftedRow = readingRow - 5
        XCTAssertEqual(arrivalRows(in: store)[shiftedRow].id, "row-12")
        waitForLayout(in: window, "keeping the reading row after eviction below the pinned selection") {
            abs(table.rect(ofRow: shiftedRow).minY - scroll.documentVisibleRect.minY - readingOffset) <= 1
        }
        XCTAssertEqual(table.numberOfRows, 42)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertEqual(store.selectedID, "row-0")
        table.selectRowIndexes(IndexSet(integer: shiftedRow), byExtendingSelection: false)
        XCTAssertEqual(store.selectedID, "row-12")
    }

    func testReadingAnchorMovesWithAReopenedTunnel() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        let open: EventFrame = .event(.init(sessionID: PreviewFixture.session, type: .tunnel, flowID: "tunnel",
                                           state: "open", key: "parcel.test"))
        let discard: EventFrame = .event(.init(sessionID: PreviewFixture.session, type: .tunnel, flowID: "tunnel",
                                              state: "discard"))
        store.apply((0..<12).map { fixtureResponse("row-\($0)", status: 200) } + [open]
            + (13..<40).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        let (window, table) = try render(width: 676, store: store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let tunnelIndex = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == "tunnel" })
        scrollToY(table.rect(ofRow: tunnelIndex).minY + 4, in: scroll)
        XCTAssertEqual(table.rows(in: scroll.documentVisibleRect).location, tunnelIndex)

        store.apply([discard, open], from: PreviewFixture.session)
        XCTAssertEqual(arrivalRows(in: store).last?.id, "tunnel")
        waitForLayout(in: window, "reading anchor following the reordered tunnel to the bottom") {
            abs(table.bounds.maxY - scroll.documentVisibleRect.maxY) <= 1
        }
        XCTAssertEqual(table.numberOfRows, 40)
    }

    func testFirstStreamWindowExpandsCompactInspectorAndKeepsSelectedRowVisible() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        store.apply((0..<40).map { fixtureResponse("row-\($0)", status: 200, started: Double($0)) },
                    from: PreviewFixture.session)
        store.apply([.event(.init(sessionID: PreviewFixture.session, type: .request, flowID: "stream",
                                  method: "GET", url: "https://api.parcel.test/events", started: 20.5))],
                    from: PreviewFixture.session)
        store.selectedID = "stream"
        let (window, table, _) = try renderTrafficWindow(store, width: 900)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let index = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == "stream" })
        XCTAssertEqual(table.selectedRow, index)
        let priorHeight = scroll.documentVisibleRect.height
        let selected = table.rect(ofRow: index)
        scrollToY(selected.maxY - priorHeight + 1, in: scroll)
        settle()
        XCTAssertGreaterThanOrEqual(scroll.documentVisibleRect.maxY + 1, selected.maxY)
        let bytes = Data("data: packed\n\n".utf8)
        store.apply([.event(.init(sessionID: PreviewFixture.session, type: .preview, flowID: "stream",
                                  streamWindow: .init(format: .sse, offset: 0, data: bytes)))],
                    from: PreviewFixture.session)
        waitForLayout(in: window, "expanded stream inspector and visible selection") {
            let viewport = scroll.documentVisibleRect
            let selected = table.rect(ofRow: index)
            return viewport.height < priorHeight - 1 && viewport.minY <= selected.minY + 1 &&
                viewport.maxY >= selected.maxY - 1
        }
        XCTAssertEqual(table.selectedRow, index)
        XCTAssertEqual(store.selectedID, "stream")
    }

    func testEveryColumnFitsWithoutScrollingSideways() throws {
        for width in widths {
            let (window, table) = try render(width: width)
            defer { window.close() }
            let visible = try XCTUnwrap(table.enclosingScrollView).contentView.bounds.width
            let used = table.rect(ofColumn: lastVisibleColumn(in: table)).maxX
            XCTAssertLessThanOrEqual(used, visible + 1, "columns overflow a \(width) pt table")
            XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["#", "Method", "URL", "App", "Status", "Duration", "Size"])
            XCTAssertGreaterThanOrEqual(urlColumn(table).width, 132, "URL column at \(width) pt")
        }
    }

    func testURLColumnTakesTheSpareWidth() throws {
        for width in widths {
            let (window, table) = try render(width: width)
            defer { window.close() }
            let visible = try XCTUnwrap(table.enclosingScrollView).contentView.bounds.width
            let used = table.rect(ofColumn: lastVisibleColumn(in: table)).maxX
            // The inset style keeps about 10 pt after the last column.
            XCTAssertGreaterThanOrEqual(used, visible - 16, "spare width left unused in a \(width) pt table")
        }
    }

    func testUserColumnWidthsPersistAndAllowHorizontalScrolling() throws {
        let defaults = scratchDefaults()
        let widths = TrafficColumnLayout(defaults: defaults)
        for (title, width) in [("URL", 360.0), ("App", 190.0), ("TrafficHeader", 170.0)] {
            let column = NSTableColumn(identifier: .init(title))
            column.maxWidth = 1_024
            column.width = width
            widths.save(column)
        }
        let preference = TrafficHeaderColumnPreference(defaults: nil,
            override: TrafficHeaderColumn(side: .response, name: "Content-Type"))
        let (window, table) = try render(width: 676, headerPreference: preference,
                                        columnLayout: TrafficColumnLayout(defaults: defaults), waitForFullLayout: true)
        defer { window.close() }
        XCTAssertTrue(table.allowsColumnResizing)
        XCTAssertTrue(table.tableColumns.allSatisfy { $0.resizingMask.contains(.userResizingMask) })
        XCTAssertFalse(urlColumn(table).resizingMask.contains(.autoresizingMask))
        XCTAssertEqual(urlColumn(table).width, 360)
        XCTAssertEqual(table.tableColumns[3].width, 170)
        XCTAssertEqual(table.tableColumns[4].width, 190)
        let last = lastVisibleColumn(in: table)
        table.scrollColumnToVisible(last)
        settle()
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minX, 0)
        XCTAssertGreaterThanOrEqual(scroll.documentVisibleRect.maxX + 1, table.rect(ofColumn: last).maxX)

        resize(window, width: 1056, waitForFullLayout: true)
        XCTAssertEqual(urlColumn(table).width, 360)
        XCTAssertEqual(table.tableColumns[4].width, 190)
    }

    func testHeaderMenuTogglesColumnsAndResetsTheLayout() throws {
        let defaults = scratchDefaults()
        let layout = TrafficColumnLayout(defaults: defaults)
        let app = NSTableColumn(identifier: .init("App"))
        app.width = 185
        layout.save(app)
        let store = FlowStore()
        PreviewFixture.seed(store)
        let header = TrafficHeaderColumnPreference(defaults: nil,
            override: TrafficHeaderColumn(side: .request, name: "X-Request-ID"))
        let (window, table) = try render(width: 676, store: store, headerPreference: header, columnLayout: layout)
        defer { window.close() }
        let sort = NSSortDescriptor(key: "Size", ascending: false)
        table.sortDescriptors = [sort]
        settle()

        let menu = try columnMenu(in: table)
        XCTAssertEqual(menu.item(withTitle: "Size")?.state, .on)
        XCTAssertEqual(menu.item(withTitle: "Query")?.state, .off)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Size"))
        waitForLayout(in: window, "arrival order after hiding Size") { table.sortDescriptors.first?.key == "#" }
        XCTAssertTrue(table.tableColumn(withIdentifier: .init("Size"))?.isHidden == true)
        XCTAssertEqual(store.selectedID, "order-17")
        let extraMenu = try columnMenu(in: table)
        extraMenu.performActionForItem(at: extraMenu.indexOfItem(withTitle: "Query"))
        XCTAssertFalse(try XCTUnwrap(table.tableColumn(withIdentifier: .init("Query"))).isHidden)
        let reopened = TrafficColumnLayout(defaults: defaults)
        XCTAssertTrue(reopened.isHidden(.size))
        XCTAssertFalse(reopened.isHidden(.query))
        XCTAssertEqual(try columnMenu(in: table).item(withTitle: "Size")?.state, .off)
        let (otherWindow, otherTable) = try render(width: 676, columnLayout: reopened)
        defer { otherWindow.close() }
        XCTAssertTrue(otherTable.tableColumn(withIdentifier: .init("Size"))?.isHidden == true)
        XCTAssertFalse(try XCTUnwrap(otherTable.tableColumn(withIdentifier: .init("Query"))).isHidden)
        let rightmost = lastVisibleColumn(in: otherTable)
        otherTable.scrollColumnToVisible(rightmost)
        settle()
        let otherScroll = try XCTUnwrap(otherTable.enclosingScrollView)
        XCTAssertGreaterThan(otherScroll.documentVisibleRect.minX, 0)
        XCTAssertGreaterThanOrEqual(otherScroll.documentVisibleRect.maxX + 1, otherTable.rect(ofColumn: rightmost).maxX)

        let resetMenu = try columnMenu(in: table)
        XCTAssertNotNil(resetMenu.item(withTitle: "1. Request · X-Request-ID")?.submenu?.item(withTitle: "Remove Column"))
        resetMenu.performActionForItem(at: resetMenu.indexOfItem(withTitle: "Reset Columns"))
        waitForLayout(in: window, "default columns") { table.tableColumn(withIdentifier: .init("TrafficHeader")) == nil }
        XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["#", "Method", "URL", "App", "Status", "Duration", "Size"])
        XCTAssertEqual(table.tableColumn(withIdentifier: .init("App"))?.width, 76)
        XCTAssertEqual(store.selectedID, "order-17")
        XCTAssertNil(header.column)
        XCTAssertFalse(TrafficColumnLayout(defaults: defaults).hasChanges)
        XCTAssertFalse(try XCTUnwrap(table.enclosingScrollView).hasHorizontalScroller)
    }

    func testHeaderMenuKeepsOneColumnVisible() throws {
        let layout = TrafficColumnLayout()
        let (window, table) = try render(width: 676, columnLayout: layout)
        defer { window.close() }
        for kind in TrafficTableSort.Column.standard where kind != .url {
            let menu = try columnMenu(in: table)
            let title = kind == .arrival ? "# (Arrival Order)" : kind.rawValue
            menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        }
        let finalMenu = try columnMenu(in: table)
        XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["URL"])
        XCTAssertEqual(finalMenu.item(withTitle: "URL")?.isEnabled, false)
        XCTAssertEqual(finalMenu.item(withTitle: "Method")?.isEnabled, true)
    }

    func testRowMenuSetsBaselineForTheClickedResponse() throws {
        let store = comparisonFixture()
        let (window, table, _) = try renderTrafficWindow(store)
        defer { window.close() }
        let baseline = PreviewFixture.baselinePreviewID
        let row = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == baseline })
        let selected = try XCTUnwrap(store.selected?.id)
        XCTAssertNotEqual(selected, baseline)

        let menu = try rowMenu(for: row, in: table)
        let mark = ResponseBaselineAction.mark.title
        XCTAssertTrue(try XCTUnwrap(menu.item(withTitle: mark)).isEnabled)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: mark))
        XCTAssertEqual(store.responseBaseline.reference?.flowID, baseline)
        XCTAssertEqual(store.selectedID, selected)
    }

    func testRewriteMenuUsesTheClickedHTTPRowAndOmitsTunnels() throws {
        let store = FlowStore()
        let capture = CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let run = capture.beginRun()
        capture.goLive(run, ready: FlowEvent(sessionID: run.id, type: .ready))
        capture.currentPolicy = .empty()
        PreviewFixture.seedRewriteSample(store, session: run.id)
        store.apply([.event(.init(sessionID: run.id, type: .response, flowID: "local-only", method: "GET",
                                  url: "http://localhost:18080/orders", status: 200,
                                  developmentMockBinding: "local"))], from: run.id)
        PreviewTunnels.seed(store)
        store.selectedID = "request-orders"

        let (window, table, _) = try renderTrafficWindow(store, capture: capture)
        defer { window.close() }
        let rows = arrivalRows(in: store)
        let clickedRow = try XCTUnwrap(rows.firstIndex { $0.id == PreviewFixture.rewriteSampleID })
        let menu = try rowMenu(for: clickedRow, in: table)
        let action = try XCTUnwrap(menu.item(withTitle: "Create Rewrite Rule…"))
        XCTAssertTrue(action.isEnabled)
        XCTAssertEqual(action.representedObject as? ResponseReference,
                       ResponseReference(presentationID: run.id, flowID: PreviewFixture.rewriteSampleID))
        XCTAssertEqual(store.selectedID, "request-orders")

        let tunnelRow = try XCTUnwrap(rows.firstIndex { $0.id == "tunnel-open" })
        XCTAssertNil(try rowMenu(for: tunnelRow, in: table).item(withTitle: "Create Rewrite Rule…"))
        let localRow = try XCTUnwrap(rows.firstIndex { $0.id == "local-only" })
        XCTAssertNil(try rowMenu(for: localRow, in: table).item(withTitle: "Create Rewrite Rule…"))
    }

    private func rowMenu(for row: Int, in table: NSTableView) throws -> NSMenu {
        table.scrollRowToVisible(row)
        settle()
        let visibleRow = table.rect(ofRow: row).intersection(table.visibleRect)
        XCTAssertFalse(visibleRow.isEmpty)
        let point = table.convert(NSPoint(x: visibleRow.midX, y: visibleRow.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                     timestamp: 0, windowNumber: table.window?.windowNumber ?? 0, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        return try XCTUnwrap(table.menu(for: event))
    }

    func testVisibleColumnPreferencesPersistAndReset() throws {
        let defaults = scratchDefaults()
        let layout = TrafficColumnLayout(defaults: defaults)
        XCTAssertFalse(layout.isHidden(.method))
        layout.toggle(.method)
        XCTAssertTrue(layout.isHidden(.method))
        XCTAssertTrue(layout.isHidden(.query))
        XCTAssertFalse(layout.isHidden(.url))
        layout.toggle(.query)
        let reopened = TrafficColumnLayout(defaults: defaults)
        XCTAssertTrue(reopened.isHidden(.method))
        XCTAssertFalse(reopened.isHidden(.query))
        reopened.reset()
        XCTAssertFalse(TrafficColumnLayout(defaults: defaults).isHidden(.method))
        XCTAssertTrue(TrafficColumnLayout(defaults: defaults).isHidden(.query))
    }

    private func columnMenu(in table: NSTableView) throws -> NSMenu {
        let header = try XCTUnwrap(table.headerView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: table.window?.windowNumber ?? 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        return try XCTUnwrap(header.menu(for: event))
    }

    func testStickyHeaderHasAnOpaqueBackdropInBothAppearances() throws {
        let (window, table) = try render(width: 676)
        defer { window.close() }
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            table.scrollRowToVisible(table.numberOfRows - 1)
            settle()
            let backdrop = try XCTUnwrap(table.headerView?.layer?.backgroundColor)
            XCTAssertEqual(backdrop.alpha, 1)
            table.effectiveAppearance.performAsCurrentDrawingAppearance {
                XCTAssertEqual(backdrop, table.backgroundColor.cgColor)
            }
        }
    }

    /// Hiding and showing the sidebar changes the table width by 224 pt. Rows must follow their headers.
    func testCellsStayUnderTheirHeadersWhenTheTableResizes() throws {
        let (window, _) = try render(width: 1056)
        defer { window.close() }
        for width: CGFloat in [1280, 1056, 900, 676, 536, 1056] {
            resize(window, width: width)
            // SwiftUI may replace the native table, so look it up again each time.
            let table = try XCTUnwrap(window.contentView.flatMap(findTable(in:)))
            let visible = table.rows(in: table.visibleRect)
            XCTAssertGreaterThan(visible.length, 0)
            for column in table.tableColumns.indices where !table.tableColumns[column].isHidden {
                let header = table.rect(ofColumn: column)
                var checked = 0
                defer { XCTAssertGreaterThan(checked, 0, "no cells in column \(column) at \(width) pt") }
                for row in visible.location..<min(NSMaxRange(visible), visible.location + 5) {
                    guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) else { continue }
                    checked += 1
                    let frame = cell.convert(cell.bounds, to: table)
                    XCTAssertLessThanOrEqual(abs(frame.minX - header.minX), 12, "column \(column) row \(row) at \(width) pt")
                    XCTAssertLessThanOrEqual(frame.maxX, header.maxX + 12, "column \(column) row \(row) at \(width) pt")
                }
            }
            let used = table.rect(ofColumn: lastVisibleColumn(in: table)).maxX
            let available = table.enclosingScrollView!.contentView.bounds.width
            XCTAssertLessThanOrEqual(used, available + 1, "overflow after resizing to \(width) pt")
            XCTAssertGreaterThanOrEqual(used, available - 16, "spare width after resizing to \(width) pt")
            XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["#", "Method", "URL", "App", "Status", "Duration", "Size"])
        }
    }

    func testNativeSelectionTracksFlowIDWhenRowsEvict() throws {
        let store = FlowStore(rowLimit: 40)
        PreviewFixture.seed(store)
        let (window, table) = try render(width: 1056, store: store)
        defer { window.close() }
        for batch in [40..<50, 50..<90] {
            store.apply(batch.flatMap { PreviewFixture.events(for: $0) }, from: PreviewFixture.session)
            let selectedRow = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == "order-17" })
            waitForLayout(in: window, "selection after eviction") { table.selectedRow == selectedRow }
            XCTAssertEqual(table.selectedRow, selectedRow)
            XCTAssertEqual(store.selectedID, "order-17")
        }
        XCTAssertGreaterThan(store.evicted, 0)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertEqual(store.selectedID, arrivalRows(in: store)[2].id)
    }

    func testBottomFollowsArrivalsUntilTheViewportMovesUp() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        store.apply((0..<40).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        store.setFilter("status:200")
        store.selectedID = "row-15"
        let (window, table) = try render(width: 676, store: store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)

        scrollToY(table.bounds.maxY, in: scroll)
        store.apply([fixtureResponse("row-40", status: 200)], from: PreviewFixture.session)
        waitForLayout(in: window, "following the first new row") {
            table.numberOfRows == 41 && abs(table.bounds.maxY - scroll.documentVisibleRect.maxY) <= 1
        }
        XCTAssertEqual(store.selectedID, "row-15")

        // A small movement from the bottom counts even while the last row is still visible.
        scrollToY(scroll.contentView.bounds.minY - 4, in: scroll)
        let readingY = scroll.documentVisibleRect.minY
        store.apply([fixtureResponse("row-41", status: 200)], from: PreviewFixture.session)
        waitForLayout(in: window, "the table receives another row") { table.numberOfRows == 42 }
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingY, accuracy: 1)
        XCTAssertGreaterThan(table.bounds.maxY, scroll.documentVisibleRect.maxY + table.rowHeight)

        scrollToY(table.bounds.maxY, in: scroll)
        store.apply([fixtureResponse("row-42", status: 200)], from: PreviewFixture.session)
        waitForLayout(in: window, "following resumes at the bottom") {
            table.numberOfRows == 43 && abs(table.bounds.maxY - scroll.documentVisibleRect.maxY) <= 1
        }
        XCTAssertEqual(store.selectedID, "row-15")
    }

    func testReadingPositionStaysWithTheSameRowThroughEviction() throws {
        let store = FlowStore(rowLimit: 40)
        store.begin(PreviewFixture.session)
        store.apply((0..<40).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        let (window, table) = try render(width: 676, store: store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let readingID = "row-12"
        let before = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == readingID })
        scrollToY(table.rect(ofRow: before).minY + 4, in: scroll)
        let offset = table.rect(ofRow: before).minY - scroll.documentVisibleRect.minY

        store.apply((40..<45).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        let after = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == readingID })
        XCTAssertEqual(after, before - 5)
        waitForLayout(in: window, "the reading row keeps its position after eviction") {
            abs(table.rect(ofRow: after).minY - scroll.documentVisibleRect.minY - offset) <= 1
        }
    }

    func testEmptyCaptureFollowsAsTrafficFillsTheViewport() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        let (window, table) = try render(width: 676, store: store, waitForFullLayout: true)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        for batch in [0..<5, 5..<10, 10..<20, 20..<36, 36..<48] {
            store.apply(batch.map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
            waitForLayout(in: window, "following from an empty capture through row \(batch.upperBound)") {
                guard table.numberOfRows == batch.upperBound else { return false }
                let last = table.rect(ofRow: batch.upperBound - 1)
                let visible = scroll.documentVisibleRect
                return last.minY >= visible.minY - 1 && last.maxY <= visible.maxY + 1
            }
        }
    }

    func testFollowingSurvivesAChangeInViewportHeight() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        store.apply((0..<60).map { fixtureResponse("row-\($0)", status: 200) }, from: PreviewFixture.session)
        let (window, table, _) = try renderTrafficWindow(store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        scrollToY(table.bounds.maxY, in: scroll)

        window.setContentSize(NSSize(width: 1280, height: 680))
        settle()
        store.apply([fixtureResponse("row-60", status: 200)], from: PreviewFixture.session)
        waitForLayout(in: window, "following in the shorter viewport") {
            table.numberOfRows == 61 && table.rect(ofRow: 60).maxY <= scroll.documentVisibleRect.maxY + 1
        }
    }

    private func scrollToY(_ y: CGFloat, in scroll: NSScrollView) {
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
        settle()
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    func testNativeSortDescriptorsReorderRowsAndKeepTheSelectedFlow() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        store.apply([
            sortFixture("first", started: 20, ended: 20.02, bytes: 2),
            sortFixture("second", started: 10, ended: 11.5, bytes: 10_012),
            sortFixture("third", started: 30, ended: 30.2, bytes: 900),
            fixtureResponse("unknown", status: 200, started: 40),
        ], from: PreviewFixture.session)
        store.selectedID = "first"
        let layout = TrafficColumnLayout()
        layout.toggle(.responseBody)
        layout.toggle(.started)
        let (window, table) = try render(width: 676, store: store, columnLayout: layout)
        defer { window.close() }
        XCTAssertEqual(table.sortDescriptors.first?.key, "#")
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(table.tableColumns.allSatisfy { $0.sortDescriptorPrototype?.key == $0.identifier.rawValue })

        for (column, ascending, expectedRow, firstID) in [
            ("Size", false, 2, "second"), ("Size", true, 0, "first"),
            ("Duration", false, 2, "second"), ("Response Body Size", false, 2, "second"),
            ("Started", true, 1, "second"), ("#", false, 3, "unknown"), ("#", true, 0, "first"),
        ] {
            table.sortDescriptors = [NSSortDescriptor(key: column, ascending: ascending)]
            waitForLayout(in: window, "selection in \(column) order") { table.selectedRow == expectedRow }
            XCTAssertEqual(store.selectedID, "first")
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            XCTAssertEqual(store.selectedID, firstID)
            store.selectedID = "first"
            waitForLayout(in: window, "restored selection") { table.selectedRow == expectedRow }
        }
    }

    func testArrivalNumbersSurviveUpdatesFiltersAndEviction() {
        let store = FlowStore(rowLimit: 2)
        store.begin(PreviewFixture.session)
        store.apply([fixtureResponse("first", status: 200, started: 10),
                     fixtureResponse("second", status: 200, started: 20)], from: PreviewFixture.session)
        XCTAssertEqual(arrivalRows(in: store).map(\.arrival), [1, 2])

        store.setFilter("status:502")
        store.apply([fixtureResponse("second", status: 502, started: 20),
                     fixtureResponse("third", status: 200, started: 30)], from: PreviewFixture.session)
        XCTAssertEqual(store.evicted, 1)
        XCTAssertEqual(store.visibleRows.map(\.id), ["second"])
        XCTAssertEqual(store.visibleRows.map(\.arrival), [2])

        store.setFilter("")
        XCTAssertEqual(arrivalRows(in: store).map(\.arrival), [2, 3])
    }

    func testOptionalColumnValuesComeFromRetainedTraffic() throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        let response = FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: "example", method: "POST",
                                 url: "https://[::1]:8443/v1/orders%20today?a=one%20two&a=3#example",
                                 started: 10, ended: 12, status: 201, statusReason: "Created",
                                 request: .init(body: .init(kind: .binary, byteCount: 12)),
                                 response: .init(body: .init(kind: .empty)), mocked: true)
        store.apply([.event(response)], from: PreviewFixture.session)
        store.selectedID = "example"
        var update = FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: "example")
        update.destination = "[::1]:8443"
        update.mapRemoteBinding = "fixture"
        store.apply([.event(update)], from: PreviewFixture.session)
        // A binding only says the engine could map this request. The tag is for a request a map sent elsewhere.
        XCTAssertEqual(store.visibleRows.first?.tools, "Mock")
        var mapped = FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: "example")
        mapped.mappedOrigin = "https://localhost:41005"
        store.apply([.event(mapped)], from: PreviewFixture.session)
        XCTAssertEqual(store.visibleRows.first?.tools, "Mock · Map Remote")
        try store.applyNote("Check this order", to: XCTUnwrap(store.noteTarget(for: "example")))
        let row = try XCTUnwrap(store.visibleRows.first)
        XCTAssertEqual(row.arrival, 1)
        XCTAssertEqual(row.hostname, "[::1]")
        XCTAssertEqual(row.urlPath, "/v1/orders%20today")
        XCTAssertEqual(row.urlQuery, "a=one%20two&a=3")
        XCTAssertEqual(row.transport, "HTTPS")
        XCTAssertEqual(row.statusCode, 201)
        XCTAssertEqual(row.statusDescription, "Created")
        XCTAssertEqual(row.started, 10)
        XCTAssertEqual(row.ended, 12)
        XCTAssertEqual(row.requestBytes, 12)
        XCTAssertEqual(row.responseBytes, 0)
        XCTAssertEqual(row.destination, "[::1]:8443")
        XCTAssertEqual(row.tools, "Mock · Map Remote")
        XCTAssertEqual(row.note, "Check this order")

        let tunnel = TrafficRow(.init(id: "tunnel", method: "TLS", url: "https://example.test:443",
                                      tunnel: .init(key: "example.test", sent: 12, received: 24)), target: nil)
        XCTAssertEqual(tunnel.transport, "TLS tunnel")
        XCTAssertEqual(tunnel.bytes, 36)
        XCTAssertNil(tunnel.requestBytes)
        XCTAssertNil(tunnel.responseBytes)
        XCTAssertNil(tunnel.ended)
        XCTAssertNil(tunnel.urlPath)
        XCTAssertNil(tunnel.urlQuery)
    }

    private func sortFixture(_ id: String, started: Double, ended: Double, bytes: Int) -> EventFrame {
        .event(.init(sessionID: PreviewFixture.session, type: .response, flowID: id, method: "GET",
                     url: "https://api.parcel.test/\(id)", started: started, ended: ended, status: 200,
                     request: .init(body: .init(kind: .empty)),
                     response: .init(body: .init(kind: .binary, byteCount: bytes))))
    }

    func testNamedColumnsSortIndependentlyAndSurviveRemovalAndReopening() async throws {
        let store = FlowStore()
        store.begin(PreviewFixture.session)
        PreviewFixture.seedComparison(store, partial: false, requests: true)
        store.selectedID = PreviewFixture.baselinePreviewID
        let preference = TrafficHeaderColumnPreference(defaults: nil)
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "mode", label: "Delivery"))
        let quantity = try XCTUnwrap(TrafficCustomColumn(source: .requestJSON, name: "$.quantity", label: "Qty"))
        let error = try XCTUnwrap(TrafficCustomColumn(source: .responseJSON, name: "$.error", label: "Error"))
        let depot = try XCTUnwrap(TrafficCustomColumn(source: .requestHeader, name: "X-Depot", label: "Depot"))
        preference.setColumns([query, quantity, error, depot])
        let (window, table) = try render(width: 1280, store: store, headerPreference: preference)
        defer { window.close() }
        func tooltip(_ column: TrafficCustomColumn, _ row: Int) -> String? {
            let index = table.column(withIdentifier: column.identifier)
            guard index >= 0 else { return nil }
            return table.view(atColumn: index, row: row, makeIfNecessary: true)?.toolTip
        }
        func waitForValue(_ column: TrafficCustomColumn, _ text: String, at row: Int = 0) async throws {
            for _ in 0..<200 {
                if tooltip(column, row)?.contains(text) == true { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Expected \(text), got \(tooltip(column, row) ?? "nil")")
        }
        try await waitForValue(quantity, "Qty · Request JSON · $.quantity · JSON number: 0")
        try await waitForValue(error, "quantity must be positive")
        XCTAssertEqual(tooltip(query, 0), "Delivery · Query Parameter · mode · standard")
        XCTAssertEqual(tooltip(depot, 0), "Depot · Request · X-Depot · Leeds")
        XCTAssertTrue(tooltip(error, 1)?.contains("not present") == true)
        let jsonColumn = try XCTUnwrap(table.tableColumn(withIdentifier: quantity.identifier))
        table.sortDescriptors = [try XCTUnwrap(table.tableColumn(withIdentifier: query.identifier)?.sortDescriptorPrototype)]
        try await waitForValue(query, "express")
        XCTAssertEqual(table.selectedRow, 1)
        table.sortDescriptors = [try XCTUnwrap(jsonColumn.sortDescriptorPrototype)]
        try await waitForValue(query, "standard")
        XCTAssertEqual(table.selectedRow, 0)
        let menu = try columnMenu(in: table)
        XCTAssertEqual(menu.item(withTitle: "Add Custom Column…")?.isEnabled, true)
        let actions = try XCTUnwrap(menu.item(withTitle: "1. Delivery")?.submenu)
        actions.performActionForItem(at: actions.indexOfItem(withTitle: "Remove Column"))
        waitForLayout(in: window, "removal preserves the adjacent column") { table.column(withIdentifier: query.identifier) == -1 }
        XCTAssertTrue(table.tableColumn(withIdentifier: quantity.identifier) === jsonColumn)
        XCTAssertEqual(table.sortDescriptors.first?.key, quantity.identifier.rawValue)
        preference.setColumns([error, depot])
        waitForLayout(in: window, "sort resets after removing the active column") { table.sortDescriptors.first?.key == "#" }
        let url = try makeTemporaryDirectory().appendingPathComponent("columns.mitten")
        try store.snapshot().write(to: url)
        try store.restore(CaptureFile.read(from: url), name: url.lastPathComponent)
        try await waitForValue(error, "quantity must be positive")
        XCTAssertEqual(store.selectedID, PreviewFixture.baselinePreviewID)
        var second = store.snapshot()
        let index = try XCTUnwrap(second.flows.firstIndex { $0.id == PreviewFixture.baselinePreviewID })
        second.flows[index].response.body?.text = #"{"error":"different"}"#
        try store.restore(second, name: "other.mitten")
        try await waitForValue(error, "different")
        XCTAssertFalse(tooltip(error, 0)?.contains("quantity must be positive") == true)
    }

    func testCustomColumnRefreshesOnLateStoredBodyAndTruncationChange() async throws {
        let root = try makeTemporaryDirectory().appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let store = FlowStore(rowLimit: 2)
        defer { store.discardBodiesNow() }
        store.begin(spool.id, bodies: spool)
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "page"))
        let json = try XCTUnwrap(TrafficCustomColumn(source: .responseJSON, name: "$.id"))
        let preference = TrafficHeaderColumnPreference(defaults: nil)
        preference.setColumns([query, json])
        let url = "https://api.parcel.test/orders?page=7"
        var event = FlowEvent(sessionID: spool.id, type: .response, flowID: "parcel", method: "GET", url: url,
                              status: 200, response: .init(body: .init(kind: .text, text: #"{"id":1}"#, truncated: true)))
        event.urlTruncated = true
        store.apply([.event(event)], from: spool.id)
        let (window, table) = try render(width: 1056, store: store, headerPreference: preference)
        defer { window.close() }
        let queryCell = try XCTUnwrap(table.view(atColumn: 3, row: 0, makeIfNecessary: true))
        let jsonCell = try XCTUnwrap(table.view(atColumn: 4, row: 0, makeIfNecessary: true))
        for _ in 0..<200 where jsonCell.toolTip?.contains("truncated") != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(jsonCell.toolTip?.contains("truncated") == true)
        XCTAssertTrue(queryCell.toolTip?.contains("truncated") == true)
        event.urlTruncated = false
        store.apply([.event(event)], from: spool.id)
        let data = Data(#"{"id":9824}"#.utf8)
        let record = StoredRecord(flowID: "parcel", side: .response, bytes: data.count,
                                  diskBytes: BodyFormat.diskSize(data.count), complete: true, contentType: "application/json")
        XCTAssertEqual(try spool.write(record.name, contents: data), record.diskBytes)
        store.apply([.event(.init(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        for _ in 0..<200 where jsonCell.toolTip?.contains("9824") != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(queryCell.toolTip, "Query Parameter · page · 7")
        XCTAssertEqual(jsonCell.toolTip, "Response JSON · $.id · JSON number: 9824")
    }

    func testJSONColumnReadsHARRepresentationWithoutGrantingReplayEligibility() async throws {
        let folder = try makeTemporaryDirectory()
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser-session.har")
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        try store.restore(HARImport.read(from: url, spoolRoot: folder.appendingPathComponent("private/bodies")),
                          name: url.lastPathComponent)
        let flow = try XCTUnwrap(store.selected)
        let quantity = try XCTUnwrap(TrafficCustomColumn(source: .requestJSON, name: "$.quantity"))
        store.columnValues.configure([quantity])
        func value() -> String { store.columnValues.value(for: quantity, id: flow.id, store: store).text }
        for _ in 0..<200 where value() == "…" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(value(), "12")
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
    }

    func testExplicitHARTextWithBinaryMIMEUsesTheInspectorsRepresentation() async throws {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("binary-mime.har")
        let har = #"""
        {"log":{"version":"1.2","entries":[{
          "startedDateTime":"1970-01-01T00:00:00Z","time":0,
          "request":{"method":"POST","url":"https://example.test/","postData":{"mimeType":"application/octet-stream","text":"{\"id\":17}"}},
          "response":{"status":200,"content":{"mimeType":"application/octet-stream","text":"{\"id\":18}"}}
        }]}}
        """#
        try Data(har.utf8).write(to: url)
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        try store.restore(HARImport.read(from: url, spoolRoot: folder.appendingPathComponent("private/bodies")),
                          name: url.lastPathComponent)
        let flow = try XCTUnwrap(store.selected)
        let columns = try [TrafficCustomColumn.Source.requestJSON, .responseJSON].map {
            try XCTUnwrap(TrafficCustomColumn(source: $0, name: "$.id"))
        }
        store.columnValues.configure(columns)
        func values() -> [String] {
            columns.map { store.columnValues.value(for: $0, id: flow.id, store: store).text }
        }
        for _ in 0..<200 where values().contains("…") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(values(), ["17", "18"])
    }

    func testSortingColumnsDiscardsStaleValuesOnEvictionAndReusedIDs() async throws {
        let store = FlowStore(rowLimit: 2)
        store.begin("columns")
        let query = try XCTUnwrap(TrafficCustomColumn(source: .query, name: "tag"))
        let json = try XCTUnwrap(TrafficCustomColumn(source: .responseJSON, name: "$.id"))
        let values = store.columnValues
        values.configure([query, json], sorting: query)
        func insert(_ id: String, _ tag: String) {
            let body = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                       body: .init(kind: .text, text: "{\"id\":\"\(tag)\"}", truncated: false))
            store.apply([.event(.init(sessionID: "columns", type: .response, flowID: id,
                                     method: "GET", url: "https://parcel.test/?tag=" + tag,
                                     status: 200, response: body))], from: "columns")
        }
        func value(_ column: TrafficCustomColumn) -> String {
            values.value(for: column, id: "repeat", store: store).text
        }
        insert("repeat", "first")
        XCTAssertEqual(value(query), "first")
        XCTAssertEqual(value(json), "…")
        insert("other", "other")
        insert("more", "more")
        XCTAssertNil(store.flows["repeat"])
        XCTAssertEqual(value(query), "—")
        insert("repeat", "second")
        XCTAssertEqual(value(query), "second")
        for _ in 0..<200 where value(json) == "…" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(value(json), "second")
    }

    func testCustomColumnUsesOneNativeSlotAndReachesTheTrailingColumns() throws {
        for style: NSScroller.Style in [.overlay, .legacy] {
            let store = FlowStore()
            PreviewFixture.seed(store, headerFixture: true)
            let setting = TrafficHeaderColumnPreference(defaults: nil)
            let (window, table) = try render(width: 900, store: store, headerPreference: setting, waitForFullLayout: true)
            defer { window.close() }
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            scroll.scrollerStyle = style
            table.scrollRowToVisible(22)
            settle()
            let savedY = scroll.contentView.bounds.minY
            let selectedRow = table.selectedRow

            setting.set(TrafficHeaderColumn(side: .request, name: "X-Request-ID"))
            settle()
            let column = table.tableColumns[3]
            XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["#", "Method", "URL", "Request · X-Request-ID", "App", "Status", "Duration", "Size"])
            XCTAssertEqual(column.width, 144)
            XCTAssertEqual(scroll.contentView.bounds.minY, savedY, accuracy: 1)
            XCTAssertEqual(table.selectedRow, selectedRow)

            setting.set(TrafficHeaderColumn(side: .response, name: "Content-Type"))
            settle()
            XCTAssertTrue(table.tableColumns[3] === column)
            XCTAssertEqual(column.headerToolTip, "Response · Content-Type")

            for width: CGFloat in [676, 536, 760, 536, 1056, 536] {
                resize(window, width: width, waitForFullLayout: true)
                XCTAssertTrue(window.contentView.flatMap(findTable(in:)) === table)
                let nativeStyle = style == .legacy ? "legacy" : "overlay"
                let last = lastVisibleColumn(in: table)
                let used = table.rect(ofColumn: last).maxX
                let available = scroll.contentView.bounds.width
                XCTAssertTrue(scroll.hasHorizontalScroller, nativeStyle)
                XCTAssertGreaterThanOrEqual(used, available - 16, nativeStyle)
                XCTAssertEqual(table.tableColumns.filter { $0.resizingMask.contains(.autoresizingMask) }.map(\.title), ["URL"])
                if used > available + 1 {
                    XCTAssertEqual(urlColumn(table).width, 132)
                    table.scrollColumnToVisible(last)
                    settle()
                    XCTAssertGreaterThan(scroll.contentView.bounds.minX, 0)
                    XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.maxX + 1, used)
                }
                let row = table.rows(in: table.visibleRect).location + 1
                for index in 0..<table.numberOfColumns where table.rect(ofColumn: index).intersects(table.visibleRect) {
                    let cell = try XCTUnwrap(table.view(atColumn: index, row: row, makeIfNecessary: false))
                    let frame = cell.convert(cell.bounds, to: table)
                    XCTAssertEqual(frame.minX, table.rect(ofColumn: index).minX, accuracy: 12)
                }
            }
            let scrolledY = scroll.contentView.bounds.minY
            setting.set(nil)
            settle()
            XCTAssertFalse(scroll.hasHorizontalScroller)
            XCTAssertEqual(scroll.contentView.bounds.minX, 0)
            XCTAssertEqual(scroll.contentView.bounds.minY, scrolledY, accuracy: 1)
            XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.title), ["#", "Method", "URL", "App", "Status", "Duration", "Size"])
            XCTAssertLessThanOrEqual(table.rect(ofColumn: lastVisibleColumn(in: table)).maxX, scroll.contentView.bounds.width + 1)
            XCTAssertEqual(table.selectedRow, selectedRow)
            XCTAssertEqual(store.selectedID, "order-17")
        }
    }

    func testVisibleUnselectedHeaderCellRepaintsAndUsesCurrentValueAfterReentry() throws {
        let store = FlowStore()
        PreviewFixture.seed(store, headerFixture: true)
        let setting = TrafficHeaderColumnPreference(defaults: nil, override: TrafficHeaderColumn(side: .response, name: "X-Request-ID"))
        let (window, table) = try render(width: 760, store: store, headerPreference: setting)
        defer { window.close() }
        let row = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == "parcel-9" })
        let cell = try XCTUnwrap(table.view(atColumn: 3, row: row, makeIfNecessary: false))
        XCTAssertNotEqual(table.selectedRow, row)
        XCTAssertTrue(cell.toolTip?.contains("Response headers pending.") == true)
        store.apply([PreviewFixture.headerFixtureCompletion], from: PreviewFixture.session)
        waitForLayout(in: window, "the completed response tooltip") {
            cell.toolTip?.contains("rsp-slow-initial") == true
        }
        XCTAssertTrue(cell.toolTip?.contains("rsp-slow-initial") == true)
        let rows = store.visibleRows
        let revision = store.headerSnapshotRevision
        let clip = table.enclosingScrollView?.documentVisibleRect
        guard case .event(let replacement) = PreviewFixture.headerFixtureReplacement else {
            return XCTFail("Expected a response event")
        }
        var reader = FrameReader()
        let wire = try JSONEncoder().encode(replacement) + Data([10])
        store.apply(reader.feed(wire), from: PreviewFixture.session)
        waitForLayout(in: window, "the updated response tooltip") {
            cell.toolTip?.contains("rsp-slow-updated") == true
        }
        XCTAssertEqual(store.malformed, 0)
        XCTAssertEqual(store.visibleRows, rows)
        XCTAssertEqual(store.headerSnapshotRevision, revision + 1)
        XCTAssertEqual(table.enclosingScrollView?.documentVisibleRect, clip)
        XCTAssertTrue(table.view(atColumn: 3, row: row, makeIfNecessary: false) === cell)
        XCTAssertTrue(cell.toolTip?.contains("rsp-slow-updated") == true)
        table.scrollRowToVisible(table.numberOfRows - 1)
        waitForLayout(in: window, "the header cell leaving the viewport") {
            !NSLocationInRange(row, table.rows(in: table.visibleRect))
        }
        setting.set(TrafficHeaderColumn(side: .request, name: "x-request-id"))
        table.scrollRowToVisible(row)
        waitForLayout(in: window, "the request tooltip on the returning row") {
            table.view(atColumn: 3, row: row, makeIfNecessary: false)?.toolTip == "Request · x-request-id · req-slow-9"
        }
        let reused = try XCTUnwrap(table.view(atColumn: 3, row: row, makeIfNecessary: false))
        XCTAssertEqual(reused.toolTip, "Request · x-request-id · req-slow-9")
    }

    func testColumnChangesPreserveBaselineAndSnapshots() throws {
        let store = FlowStore(rowLimit: 40)
        PreviewFixture.seed(store, headerFixture: true)
        let baseline = ResponseReference(presentationID: PreviewFixture.session, flowID: "parcel-0")
        store.setResponseBaseline(baseline)
        let scope = try XCTUnwrap(TrafficScope.domain("http://localhost:8787"))
        store.setScope(scope)
        store.setFilter("orders")
        XCTAssertFalse(store.visibleRows.contains { $0.id == baseline.flowID })
        let setting = TrafficHeaderColumnPreference(defaults: nil)
        let (window, _) = try render(width: 676, store: store, headerPreference: setting)
        defer { window.close() }
        let folder = try makeTemporaryDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        func nativeSnapshots() throws -> [Data] {
            try [false, true].map { try encoder.encode(store.captureSnapshot(includingBodies: $0).capture) }
        }
        func harSnapshots() throws -> [Data] {
            try [HARScope.selection, .filtered].flatMap { scope in
                try [true, false].map { redacted in
                    let url = folder.appendingPathComponent("snapshot.har")
                    try HARExport(flows: scope.snapshot(in: store), redacted: redacted).write(to: url)
                    return try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: Data(contentsOf: url)),
                                                      options: .sortedKeys)
                }
            }
        }
        let native = try nativeSnapshots()
        let har = try harSnapshots()
        setting.set(TrafficHeaderColumn(side: .request, name: "X-Request-ID"))
        settle()
        XCTAssertEqual(try nativeSnapshots(), native)
        XCTAssertEqual(try harSnapshots(), har)
        let restored = FlowStore()
        for includingBodies in [false, true] {
            let url = folder.appendingPathComponent("capture.mitten")
            try store.captureSnapshot(includingBodies: includingBodies).capture.write(to: url)
            try restored.restore(CaptureFile.read(from: url), name: url.lastPathComponent)
            XCTAssertEqual(restored.selectedID, "order-17")
            XCTAssertEqual(restored.filter, "orders")
            XCTAssertEqual(restored.scope, scope)
            XCTAssertEqual(TrafficHeaderCellValue(column: try XCTUnwrap(setting.column), flow: restored.selected).repeats, 1)
        }
        let archive = folder.appendingPathComponent("snapshot.har")
        let imported = try HARImport.read(from: archive, spoolRoot: folder.appendingPathComponent("private/har-bodies"))
        let importedOrder = try XCTUnwrap(imported.capture.flows.first)
        XCTAssertEqual(TrafficHeaderCellValue(column: try XCTUnwrap(setting.column), flow: importedOrder).repeats, 1)
        XCTAssertNil(importedOrder.request.headersTruncated)

        XCTAssertEqual(store.responseBaseline.reference, baseline)
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        XCTAssertEqual(store.baselineComparison?.pair.baseline, baseline)
        store.dismissBaselineComparison()
        store.apply((40..<60).flatMap { PreviewFixture.events(for: $0, headerFixture: true) }, from: PreviewFixture.session)
        XCTAssertEqual(store.responseBaseline, .evicted)
        XCTAssertEqual(store.filter, "orders")
        XCTAssertEqual(store.scope, scope)
        XCTAssertEqual(store.selectedID, "order-17")
    }

    /// The selected row in an unfocused table: ink text and a selection mark in the leading inset.
    func testUnfocusedSelectedRowShowsItsSelectionMark() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        let box = WidthBox(1056)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1056, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: Host(store: store, columnLayout: TrafficColumnLayout(),
                                               width: Binding(get: { box.width }, set: { box.width = $0 })))
        window.contentView = host
        settle()
        let table = try XCTUnwrap(findTable(in: host))
        let row = try XCTUnwrap(arrivalRows(in: store).firstIndex { $0.id == "order-17" })
        table.scrollRowToVisible(row)
        settle()
        let rowView = try XCTUnwrap(table.rowView(atRow: row, makeIfNecessary: false))
        XCTAssertFalse(rowView.isEmphasized, "an offscreen window is never key")
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let rowRect = host.convert(rowView.bounds, from: rowView)
        let methodRect = host.convert(table.rect(ofColumn: 1), from: table)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let y = Int((host.isFlipped ? rowRect.midY : host.bounds.height - rowRect.midY) * scale)
        // The cached bitmap is in the display's colour space, so the asset's sRGB values only match on an
        // sRGB-like display. Render the mark colour through the same offscreen path to compare like with like.
        let swatchWindow = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 24, height: 24),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        swatchWindow.isReleasedWhenClosed = false
        defer { swatchWindow.close() }
        swatchWindow.appearance = NSAppearance(named: .aqua)
        let swatch = NSHostingView(rootView: Theme.selectionMark.frame(width: 24, height: 24))
        swatchWindow.contentView = swatch
        settle()
        let swatchRep = try XCTUnwrap(swatch.bitmapImageRepForCachingDisplay(in: swatch.bounds))
        swatch.cacheDisplay(in: swatch.bounds, to: swatchRep)
        let mark = try XCTUnwrap(swatchRep.colorAt(x: swatchRep.pixelsWide / 2, y: swatchRep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(mark.blueComponent - mark.redComponent, 0.3, "the swatch shows the blue mark, not a grey")
        var found = false
        for x in Int((methodRect.minX - 4) * scale)..<Int((methodRect.minX + 8) * scale) {
            guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if abs(pixel.redComponent - mark.redComponent) < 0.08, abs(pixel.greenComponent - mark.greenComponent) < 0.08,
               abs(pixel.blueComponent - mark.blueComponent) < 0.08 { found = true }
        }
        XCTAssertTrue(found, "no selection mark beside the selected row's method")
    }

    func testCellSkipsIdenticalContentAndUpdatesForRowState() {
        let cell = TrafficCell()
        var flow = TrafficFlow(id: "parcel", method: "GET", url: "https://parcel.test/orders")
        func content(selected: Bool = false, paused: PausePhase? = nil, baseline: Bool = false) -> TrafficCellContent {
            .builtIn(BuiltInTrafficCellContent(row: TrafficRow(flow, target: nil), column: .method,
                                               selected: selected, paused: paused, baseline: baseline))
        }

        XCTAssertTrue(cell.setContent(content()))
        XCTAssertFalse(cell.setContent(content()))
        XCTAssertTrue(cell.setContent(content(selected: true)))
        XCTAssertTrue(cell.setContent(content(selected: true, paused: .request)))
        XCTAssertTrue(cell.setContent(content(selected: true, paused: .response)))
        XCTAssertTrue(cell.setContent(content(selected: true, paused: .response, baseline: true)))
        XCTAssertFalse(cell.setContent(content(selected: true, paused: .response, baseline: true)))
        flow.status = 201
        XCTAssertTrue(cell.setContent(content(selected: true, paused: .response, baseline: true)),
                      "The method is unchanged, but its spoken row label includes the status.")
    }

    func testCellKeepsExactCapturedTextWhenReused() throws {
        let cell = TrafficCell()
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        var flow = TrafficFlow(id: "parcel", url: "https://parcel.test/\(composed)")
        func urlContent() -> TrafficCellContent {
            .builtIn(BuiltInTrafficCellContent(row: TrafficRow(flow, target: nil), column: .url,
                                               selected: false, paused: nil, baseline: false))
        }

        let before = urlContent()
        XCTAssertTrue(cell.setContent(before))
        flow.url = "https://parcel.test/\(decomposed)"
        XCTAssertTrue(cell.setContent(urlContent()))
        XCTAssertFalse(cell.setContent(urlContent()))

        let header = try XCTUnwrap(TrafficHeaderColumn(side: .request, name: "X-Label"))
        func headerContent(_ value: String) -> TrafficCellContent {
            flow.request.headers = [Header("X-Label", value)]
            return .header(HeaderTrafficCellContent(title: header.title,
                value: TrafficHeaderCellValue(column: header, flow: flow), selected: false))
        }
        XCTAssertTrue(cell.setContent(headerContent(composed)))
        XCTAssertTrue(cell.setContent(headerContent(decomposed)))
        XCTAssertFalse(cell.setContent(headerContent(decomposed)))
        XCTAssertEqual(Array(try XCTUnwrap(cell.toolTip).utf8), Array("\(header.title) · \(decomposed)".utf8))
        XCTAssertTrue(cell.setContent(before))
        XCTAssertNil(cell.toolTip)
    }
}
