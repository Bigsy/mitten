import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class WebSocketTimelineTests: XCTestCase {
    private func message(_ sequence: Int, _ text: String? = nil, fromClient: Bool = false, bytes: Int? = nil,
                         edited: Bool? = nil) -> WebSocketEvent {
        let data = Data((text ?? "message \(sequence)").utf8)
        return WebSocketEvent(kind: .text, sequence: sequence, timestamp: 100 + Double(sequence), fromClient: fromClient,
                              byteCount: bytes ?? data.count, payload: data, edited: edited)
    }

    private func messages(_ range: ClosedRange<Int>) -> [WebSocketEvent] { range.map { message($0) } }

    private final class Harness {
        let host: NSHostingView<WebSocketTimeline>
        let window: NSWindow
        var selected: [Int] = []
        private var current: (messages: [WebSocketEvent], columns: Bool, selection: Int?, following: Bool, reveal: WebSocketTimeline.Reveal?)

        @MainActor
        init(_ messages: [WebSocketEvent], columns: Bool = true, selection: Int? = nil, following: Bool = false,
             reveal: WebSocketTimeline.Reveal? = nil) {
            current = (messages, columns, selection, following, reveal)
            host = NSHostingView(rootView: WebSocketTimeline(messages: [], openedAt: 100, columns: true, graphQL: nil, selection: nil,
                                                             following: false, reveal: nil, select: { _ in }))
            window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            show()
        }

        @MainActor
        func show(_ messages: [WebSocketEvent]? = nil, columns: Bool? = nil, selection: Int?? = nil, following: Bool? = nil,
                  reveal: WebSocketTimeline.Reveal?? = nil) {
            current = (messages ?? current.messages, columns ?? current.columns, selection ?? current.selection,
                       following ?? current.following, reveal ?? current.reveal)
            host.rootView = WebSocketTimeline(messages: current.messages, openedAt: 100, columns: current.columns, graphQL: nil,
                                              selection: current.selection, following: current.following, reveal: current.reveal,
                                              select: { [weak self] in self?.selected.append($0) })
            host.layoutSubtreeIfNeeded()
        }

        @MainActor
        var table: NSTableView { host.firstDescendant(NSTableView.self)! }

        /// The sequence numbers of the rows that are at least half visible.
        @MainActor
        var visible: [Int] {
            let table = table
            let shown = table.visibleRect
            return (0..<table.numberOfRows).filter { shown.contains(CGPoint(x: 1, y: table.rect(ofRow: $0).midY)) }.map { current.messages[$0].sequence }
        }

        @MainActor
        func cell(_ sequence: Int) -> WebSocketTimelineCell? {
            guard let row = current.messages.firstIndex(where: { $0.sequence == sequence }) else { return nil }
            return table.view(atColumn: 0, row: row, makeIfNecessary: false) as? WebSocketTimelineCell
        }

        @MainActor
        func scroll(toRow row: Int) {
            let table = table
            let scroll = table.enclosingScrollView!
            scroll.contentView.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: row).minY))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
        }
    }

    func testOnlyAppendsAndFrontEvictionsSlideTheRows() throws {
        func slide(_ old: ClosedRange<Int>, _ new: [WebSocketEvent]) -> [Range<Int>]? {
            WebSocketTimeline.slide(from: messages(old), to: new).map { [$0.removed, $0.added] }
        }
        XCTAssertEqual(slide(1...4, messages(1...4)), [0..<0, 4..<4])
        XCTAssertEqual(slide(1...4, messages(1...6)), [0..<0, 4..<6])
        XCTAssertEqual(slide(1...4, messages(3...4)), [0..<2, 2..<2])
        XCTAssertEqual(slide(1...4, messages(3...9)), [0..<2, 2..<7])
        XCTAssertNil(slide(1...4, messages(5...8)), "nothing survived")
        XCTAssertNil(slide(1...4, []))
        XCTAssertNil(slide(1...4, messages(1...3)), "the newest row went")
        XCTAssertNil(slide(1...4, [message(1), message(3), message(4)]), "a filter hid a row in the middle")
        XCTAssertNil(WebSocketTimeline.slide(from: [message(1), message(3)], to: messages(1...3)), "a filter showed one")
    }

    func testEvictionAndNewMessagesKeepTheReadingPositionAndItsCells() throws {
        let timeline = Harness(messages(1...80))
        defer { timeline.window.close() }
        XCTAssertEqual(timeline.table.rowHeight, 24)
        XCTAssertEqual(timeline.visible.first, 1)
        timeline.scroll(toRow: 40)
        let reading = timeline.visible
        XCTAssertEqual(reading.first, 41)
        let cell = try XCTUnwrap(timeline.cell(43))

        timeline.show(messages(11...95))
        XCTAssertEqual(timeline.table.numberOfRows, 85)
        XCTAssertEqual(timeline.visible, reading, "eviction moved what was being read")
        XCTAssertTrue(timeline.cell(43) === cell, "a row that stayed was rebuilt")

        // Once the rows being read are evicted, the oldest one left takes their place.
        timeline.show(messages(60...120))
        XCTAssertEqual(timeline.visible.first, 60)
    }

    /// Stands in for a click in the track.
    private final class HitScroller: WebSocketTimelineScroller {
        var part = NSScroller.Part.noPart
        override var hitPart: NSScroller.Part { part }
    }

    /// On a busy connection every new message evicts one, so a page scroll that took time would stall or skip.
    func testPagingMovesOnePageWhileMessagesAreEvicted() async throws {
        for (down, track) in [(true, false), (false, false), (true, true), (false, true)] {
            let timeline = Harness(messages(1...256))
            defer { timeline.window.close() }
            let scroll = try XCTUnwrap(timeline.table.enclosingScrollView)
            timeline.scroll(toRow: 100)
            XCTAssertEqual(timeline.visible.first, 101)
            let page = Int(((scroll.contentView.bounds.height - scroll.verticalPageScroll) / timeline.table.rowHeight).rounded())
            XCTAssertGreaterThan(page, 5)
            if track {
                XCTAssertTrue(scroll.verticalScroller is WebSocketTimelineScroller)
                let scroller = HitScroller()
                scroll.verticalScroller = scroller
                scroller.part = down ? .incrementPage : .decrementPage
                XCTAssertNotNil(scroller.action)
                XCTAssertTrue(scroller.sendAction(scroller.action, to: scroller.target))
            } else if down { scroll.pageDown(nil) } else { scroll.pageUp(nil) }
            for step in 1...12 {
                timeline.show(messages(1 + step...256 + step))
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(timeline.visible.first, down ? 101 + page : 101 - page, track ? "a click in the track" : "the keyboard")
        }
    }

    func testPagingUpWhileFollowingReturnsWithTheNextMessage() async throws {
        let timeline = Harness(messages(1...200), following: true)
        defer { timeline.window.close() }
        timeline.table.enclosingScrollView?.pageUp(nil)
        timeline.show(messages(1...201))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(timeline.visible.last, 201, "the page scroll carried on after the new message")
    }

    func testClearingAFilterWhileFollowingReturnsToTheNewestMessage() {
        let all = messages(1...200)
        let timeline = Harness(all, following: true)
        defer { timeline.window.close() }
        XCTAssertEqual(timeline.visible.last, 200)
        timeline.show(all.filter { $0.id % 5 == 0 })
        XCTAssertEqual(timeline.visible.last, 200)
        timeline.show(all)
        XCTAssertEqual(timeline.visible.last, 200, "the newest message is the same, but the rows above it came back")
    }

    func testFilteringKeepsTheReadingPosition() {
        let all = messages(1...120)
        let timeline = Harness(all)
        defer { timeline.window.close() }
        timeline.scroll(toRow: 40)
        XCTAssertEqual(timeline.visible.first, 41)

        // The first visible message goes, and the next one stays where it was: one row from the top.
        timeline.show(all.filter { $0.id % 2 == 0 })
        XCTAssertEqual(timeline.visible.prefix(2), [40, 42])
        timeline.show(all)
        XCTAssertEqual(timeline.visible.first, 40)

        // No visible message stays: the nearest later one takes the top, or the last one before.
        timeline.show(all.filter { $0.id < 20 || $0.id > 80 })
        XCTAssertEqual(timeline.visible.first, 81)
        timeline.show(all.filter { $0.id < 40 })
        XCTAssertEqual(timeline.visible.first, 19, "19 was the last message shown before those that went")
        timeline.show(all)
        timeline.scroll(toRow: 60)
        timeline.show(all.filter { $0.id < 40 })
        XCTAssertEqual(timeline.visible.last, 39)
    }

    func testFollowingShowsEachNewMessageAndStopsWhenTurnedOff() {
        let timeline = Harness(messages(1...50))
        defer { timeline.window.close() }
        timeline.show(following: true)
        XCTAssertEqual(timeline.visible.last, 50)
        timeline.show(messages(5...62))
        XCTAssertEqual(timeline.visible.last, 62)
        timeline.show(following: false)
        let reading = timeline.visible
        timeline.show(messages(9...70))
        XCTAssertEqual(timeline.visible, reading)
    }

    func testAFollowedTimelineOpensAtTheNewestMessage() async {
        let timeline = Harness(messages(1...50), following: true)
        defer { timeline.window.close() }
        await eventually("the newest message") { timeline.visible.last == 50 }
    }

    func testALinkOpensItsMessageOnceAndLeavesLaterScrollingAlone() async {
        let reveal = WebSocketTimeline.Reveal(id: 40, revision: UUID())
        let timeline = Harness(messages(1...80), selection: 40, reveal: reveal)
        defer { timeline.window.close() }
        await eventually("the linked message") { timeline.visible.contains(40) }
        XCTAssertEqual(timeline.table.selectedRow, 39)

        timeline.scroll(toRow: 0)
        timeline.show(messages(1...81))
        XCTAssertEqual(timeline.visible.first, 1, "the same link scrolled again")
        timeline.show(reveal: .some(WebSocketTimeline.Reveal(id: 40, revision: UUID())))
        XCTAssertTrue(timeline.visible.contains(40), "a new request for the same message was ignored")
    }

    func testSelectionFollowsTheUserAndSurvivesUpdates() {
        let timeline = Harness(messages(1...30), selection: 3)
        defer { timeline.window.close() }
        XCTAssertEqual(timeline.table.selectedRow, 2)
        XCTAssertEqual(timeline.selected, [], "showing a selection reported one")

        timeline.table.selectRowIndexes([5], byExtendingSelection: false)
        XCTAssertEqual(timeline.selected, [6])
        timeline.show(selection: .some(6))

        // Rows above the selection go: the same message stays selected, without a new report.
        timeline.show(messages(4...33))
        XCTAssertEqual(timeline.table.selectedRow, 2)
        XCTAssertEqual(timeline.selected, [6])

        // A click below the last message deselects in AppKit. The payload stays, so its row does too.
        timeline.table.deselectAll(nil)
        XCTAssertEqual(timeline.table.selectedRow, 2)
        XCTAssertEqual(timeline.selected, [6])
    }

    func testANarrowTimelineUsesTwoLinesAndKeepsItsPlace() {
        let timeline = Harness(messages(1...60), selection: 21)
        defer { timeline.window.close() }
        timeline.scroll(toRow: 20)
        timeline.show(columns: false)
        XCTAssertEqual(timeline.table.rowHeight, 41)
        XCTAssertEqual(timeline.visible.first, 21)
        XCTAssertEqual(timeline.table.selectedRow, 20)

        // Most of row 21 is above the top. A shorter row must not leave it out of view altogether.
        let table = timeline.table
        let clip = table.enclosingScrollView!.contentView
        clip.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: 20).minY + 35))
        timeline.show(columns: true)
        XCTAssertEqual(table.rowHeight, 24)
        XCTAssertEqual(table.rows(in: clip.documentVisibleRect).location, 20)
    }

    func testRowsDrawAndDescribeTheirMessage() throws {
        let edited = message(7, #"{"order":17}"#, fromClient: true, bytes: 40, edited: true)
        let content = WebSocketTimelineContent(edited, openedAt: 100, graphQL: nil)
        XCTAssertEqual(content.elapsed, "+7.000 s")
        XCTAssertEqual(content.flag, "Edited")
        XCTAssertEqual(content.columnSummary, #"{"order":17}"#)
        XCTAssertEqual(content.spoken, "Message 7, +7.000 s, Sent from client to server, Text, 40 bytes, "
            + #"{"order":17}, Edited, Truncated"#)

        for columns in [true, false] {
            let cell = WebSocketTimelineCell()
            cell.frame = NSRect(x: 0, y: 0, width: 520, height: WebSocketTimelineLayout.rowHeight(columns: columns))
            cell.setContent(content, columns: columns)
            XCTAssertTrue(cell.subviews.isEmpty)
            let element = try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement)
            XCTAssertEqual(element.accessibilityLabel(), content.spoken)
            XCTAssertEqual(element.accessibilityIdentifier(), "websocket-message-7")

            let rep = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
            cell.cacheDisplay(in: cell.bounds, to: rep)
            let inked = (0..<rep.pixelsWide).contains { x in
                (0..<rep.pixelsHigh).contains { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.5 }
            }
            XCTAssertTrue(inked, "the row drew nothing")
        }
    }
}
