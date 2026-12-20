import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Mitten

/// Wire bytes that run `onRead` with each read's range on the reading thread, which may block, fail or record it.
private final class ObservedSource: WireSource, @unchecked Sendable {
    let inner: any WireSource & Sendable
    let onRead: @Sendable (Range<Int>) throws -> Void
    init(_ inner: any WireSource & Sendable, onRead: @escaping @Sendable (Range<Int>) throws -> Void) {
        self.inner = inner
        self.onRead = onRead
    }
    var length: Int { inner.length }
    func read(_ range: Range<Int>) throws -> Data {
        try onRead(range)
        return try inner.read(range)
    }
}

/// Reads seen by an `ObservedSource`: where, on which thread, and whether their task had been cancelled.
private final class ReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(range: Range<Int>, main: Bool, cancelled: Bool)] = []
    func record(_ range: Range<Int>) {
        let entry = (range, Thread.isMainThread, Task.isCancelled)
        lock.withLock { entries.append(entry) }
    }
    var all: [(range: Range<Int>, main: Bool, cancelled: Bool)] { lock.withLock { entries } }
}

@MainActor
final class HexPagesTests: XCTestCase {
    private var fixture: SpoolFixture!
    private let session = "hex-session"

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    /// Bytes that differ at every offset within a page and between pages.
    private func pattern(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            for index in 0..<count { bytes[index] = UInt8(truncatingIfNeeded: index &* 7 &+ index >> 16 &+ index >> 8) }
        }
        return data
    }

    @discardableResult
    private func keep(_ wire: Data, _ flowID: String, in spool: BodySpool, complete: Bool = true,
                      reason: StoredBody.Reason? = nil, encoding: String? = nil) throws -> BodyRequest {
        BodyRequest(flowID: flowID, side: .response, stored: try spool.keep(wire, flowID, complete: complete, reason: reason, encoding: encoding).body)
    }

    /// Asks for `rows` and waits for their pages.
    private func show(_ rows: Range<Int>, in pager: HexPager) async {
        pager.want(rows: rows)
        await pager.settle()
    }

    private func bytes(_ row: HexPager.Row, file: StaticString = #filePath, line: UInt = #line) -> Data? {
        guard case .bytes(let data) = row else {
            XCTFail("Expected bytes, found \(row)", file: file, line: line)
            return nil
        }
        return data
    }

    private func expected(_ data: Data, row: Int) -> Data {
        data.subdata(in: (row * 16)..<min(data.count, row * 16 + 16))
    }

    // MARK: Layout

    func testRowsPagesAndTheirText() {
        XCTAssertEqual(HexLayout.rowsPerPage, 4096)
        XCTAssertEqual(HexLayout.pageBytes, BodyFormat.chunkSize)
        XCTAssertEqual([0, 1, 16, 17, 65_536, 65_537].map(HexLayout.rows), [0, 1, 1, 2, 4096, 4097])
        XCTAssertEqual([0, 4095, 4096, 8191, 8192].map(HexLayout.page(ofRow:)), [0, 0, 1, 1, 2])
        XCTAssertEqual([0, 1, 65_536, 65_537].map(HexLayout.pages), [0, 1, 1, 2])
        XCTAssertEqual(HexLayout.offset(0), "00000000")
        XCTAssertEqual(HexLayout.offset(65_536), "00010000")
        XCTAssertEqual(HexLayout.offset(0x1_0000_0000), "100000000")
        let hello = Data("Hello, world!\n\u{0}\u{7F}".utf8)
        XCTAssertEqual(HexLayout.hex(hello), "48 65 6C 6C 6F 2C 20 77  6F 72 6C 64 21 0A 00 7F")
        XCTAssertEqual(HexLayout.ascii(hello), "Hello, world!...")
        XCTAssertEqual(HexLayout.accessibilityLabel(offset: 32, bytes: Data("Hi\u{0}".utf8)),
                       "Offset 32, hex 20, 3 bytes: 48 69 00; text Hi.")
        XCTAssertEqual(HexLayout.accessibilityLabel(offset: 0, bytes: Data([0])), "Offset 0, hex 0, 1 byte: 00; no printable text")
    }

    // MARK: Paging

    func testPagesReadEveryByteAcrossPageChunkAndFileBoundaries() async throws {
        let spool = try fixture.spool()
        // Three whole chunks and 17 bytes: the last page is short and its last row holds one byte.
        let wire = pattern(3 * 65_536 + 17)
        let request = try keep(wire, "flow-a", in: spool)
        let log = ReadLog()
        let pager = HexPager { request, spool in
            ObservedSource(try await HexPager.openDetached(request, spool)) { log.record($0) }
        }
        pager.show(request, in: spool)
        await pager.settle()
        XCTAssertEqual(pager.phase, .ready(wire.count))
        XCTAssertEqual(pager.rowCount, 3 * 4096 + 2)
        // Across the first page boundary.
        await show(4094..<4098, in: pager)
        for row in 4094..<4098 { XCTAssertEqual(bytes(pager.row(row)), expected(wire, row: row), "row \(row)") }
        // Every row of every page, a window at a time.
        for page in 0..<4 {
            await show((page * 4096)..<(page * 4096 + 40), in: pager)
            for row in (page * 4096)..<min(pager.rowCount, (page + 1) * 4096) {
                guard bytes(pager.row(row)) == expected(wire, row: row) else { return XCTFail("row \(row) differs") }
            }
        }
        // The file's end: a one-byte last row, nothing past it.
        XCTAssertEqual(bytes(pager.row(pager.rowCount - 1)), Data([wire.last!]))
        XCTAssertEqual(pager.row(pager.rowCount), .pending)
        // Each page is one aligned chunk read, off the main thread.
        let reads = log.all
        XCTAssertTrue(reads.allSatisfy { !$0.main })
        XCTAssertTrue(reads.allSatisfy { $0.range.lowerBound % 65_536 == 0 && $0.range.count <= 65_536 }, "\(reads.map(\.range))")
        XCTAssertEqual(Set(reads.map(\.range.lowerBound)), [0, 65_536, 131_072, 196_608])
    }

    func testAOneByteBodyAndAnEmptyOne() async throws {
        let spool = try fixture.spool()
        let one = try keep(Data([0x42]), "flow-a", in: spool)
        let pager = HexPager()
        pager.show(one, in: spool)
        await show(0..<1, in: pager)
        XCTAssertEqual(pager.rowCount, 1)
        XCTAssertEqual(bytes(pager.row(0)), Data([0x42]))
        XCTAssertEqual(pager.row(1), .pending)

        // An empty body has no file, so no request; a source that is empty opens to no rows and reads nothing.
        let empty = StoredRecord(flowID: "flow-b", side: .response, bytes: 0, complete: true)
        XCTAssertNil(HexPager.request(flowID: "flow-b", side: .response,
                                      message: MessageSnapshot(body: BodyPreview(kind: .empty), stored: empty.body), showing: true))
        let log = ReadLog()
        let nothing = HexPager { _, _ in ObservedSource(WireBytes(Data())) { log.record($0) } }
        nothing.show(BodyRequest(flowID: "flow-b", side: .response, stored: StoredBody(bytes: 1, complete: true)), in: spool)
        await show(0..<40, in: nothing)
        XCTAssertEqual(nothing.phase, .ready(0))
        XCTAssertEqual(nothing.rowCount, 0)
        XCTAssertTrue(log.all.isEmpty)
    }

    func testAKeptPrefixPagesToItsEnd() async throws {
        let spool = try fixture.spool()
        let wire = pattern(100_000)
        let request = try keep(wire, "flow-a", in: spool, complete: false, reason: .bodyLimit)
        let message = MessageSnapshot(body: BodyPreview(kind: .binary), stored: request.stored)
        XCTAssertEqual(HexPager.request(flowID: "flow-a", side: .response, message: message, showing: true), request)
        XCTAssertNil(HexPager.request(flowID: "flow-a", side: .response, message: message, showing: false))
        let pager = HexPager()
        pager.show(request, in: spool)
        await show(6240..<6250, in: pager)
        XCTAssertEqual(pager.length, 100_000)
        XCTAssertEqual(bytes(pager.row(6249)), expected(wire, row: 6249))
        XCTAssertEqual(pager.row(6250), .pending)
    }

    func testATamperedChunkShowsAVerificationFailureNotWrongBytes() async throws {
        let spool = try fixture.spool()
        let wire = pattern(3 * 65_536 + 100)
        let request = try keep(wire, "flow-a", in: spool)
        // Flip one byte inside the second chunk's ciphertext.
        let path = spool.directory.appendingPathComponent(request.name).path
        let handle = try XCTUnwrap(FileHandle(forUpdatingAtPath: path))
        let offset = UInt64(BodyFormat.headerSize + BodyFormat.sealedChunk + 1_000)
        try handle.seek(toOffset: offset)
        let byte = try XCTUnwrap(handle.readData(ofLength: 1).first)
        try handle.seek(toOffset: offset)
        handle.write(Data([byte ^ 0x01]))
        try handle.close()

        let pager = HexPager()
        pager.show(request, in: spool)
        await show(0..<10, in: pager)
        XCTAssertEqual(bytes(pager.row(0)), expected(wire, row: 0))
        await show(4096..<4106, in: pager)
        XCTAssertEqual(pager.row(4096), .damaged)
        XCTAssertEqual(pager.row(8191), .damaged)
        XCTAssertEqual(pager.damagedPage, 1)
        let cell = HexRowCell(frame: .zero)
        cell.show(offset: 65_536, row: pager.row(4096))
        XCTAssertEqual(cell.accessibilityLabel(), "Offset 65536, hex 10000: damaged, not shown")
        await show(8192..<8200, in: pager)
        XCTAssertEqual(bytes(pager.row(8192)), expected(wire, row: 8192))

        // A damaged final chunk fails the open: nothing is shown.
        let last = try keep(wire, "flow-b", in: spool)
        let lastPath = spool.directory.appendingPathComponent(last.name).path
        var file = try Data(contentsOf: URL(fileURLWithPath: lastPath))
        file[file.count - 20] ^= 0x01
        try file.write(to: URL(fileURLWithPath: lastPath))
        pager.show(last, in: spool)
        await pager.settle()
        XCTAssertEqual(pager.phase, .failed(BodyLoader.Problem.damaged.errorDescription!))
        XCTAssertEqual(pager.rowCount, 0)
        XCTAssertNil(pager.damagedPage)
    }

    func testCopyAsHexMatchesTheBytes() async throws {
        let spool = try fixture.spool()
        let wire = pattern(2 * 65_536 + 5)
        let request = try keep(wire, "flow-a", in: spool)
        let pager = HexPager()
        pager.show(request, in: spool)
        await pager.settle()
        func hex(_ rows: Range<Int>) -> String {
            rows.map { row in expected(wire, row: row).map { String(format: "%02X", $0) }.joined(separator: " ") }.joined(separator: "\n")
        }
        // Across the page boundary, a discontiguous selection, and the short last row.
        let copied = try await pager.copyText(rows: IndexSet(integersIn: 4094..<4098))
        XCTAssertEqual(copied, hex(4094..<4098))
        var discontiguous = IndexSet(integersIn: 0..<2)
        discontiguous.insert(8192)
        let both = try await pager.copyText(rows: discontiguous)
        XCTAssertEqual(both, hex(0..<2) + "\n" + hex(8192..<8193))
        // The text parses back to the same bytes.
        let all = try await pager.copyText(rows: IndexSet(integersIn: 0..<pager.rowCount))
        let parsed = try XCTUnwrap(all).split(whereSeparator: { $0 == " " || $0 == "\n" }).map { UInt8($0, radix: 16)! }
        XCTAssertEqual(Data(parsed), wire)

        // More than the copy limit is refused rather than cut.
        let large = pattern(HexLayout.copyLimit + 16)
        let big = try keep(large, "flow-b", in: spool)
        pager.show(big, in: spool)
        await pager.settle()
        do {
            _ = try await pager.copyText(rows: IndexSet(integersIn: 0..<pager.rowCount))
            XCTFail("Expected the copy limit")
        } catch {
            XCTAssertEqual(error as? HexPager.CopyProblem, .tooLarge)
        }
        let limit = try await pager.copyText(rows: IndexSet(integersIn: 0..<(HexLayout.copyLimit / 16)))
        XCTAssertEqual(limit?.count, HexLayout.copyLimit * 3 - 1)
    }

    // MARK: Cancellation

    func testAFailedCopyIsDiscardedAfterTheBodyChanges() async throws {
        let spool = try fixture.spool()
        let first = try keep(Data([1]), "flow-a", in: spool)
        let second = try keep(Data([2]), "flow-b", in: spool)
        let (readStarted, started) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let pager = HexPager { request, spool in
            let source = try await HexPager.openDetached(request, spool)
            guard request == first else { return source }
            return ObservedSource(source) { _ in
                started.yield(())
                _ = release.wait(timeout: .now() + 5)
                throw BodyReader.Failure.corrupt
            }
        }
        pager.show(first, in: spool)
        await pager.settle()
        XCTAssertEqual(pager.phase, .ready(1))

        let copy = Task {
            defer { started.finish() }
            return try await pager.copyText(rows: [0])
        }
        var reads = readStarted.makeAsyncIterator()
        guard await reads.next() != nil else {
            return XCTFail("Copy never read the original body")
        }
        pager.show(second, in: spool)
        await pager.settle()
        release.signal()

        let obsoleteText = try await copy.value
        XCTAssertNil(obsoleteText)
        let currentText = try await pager.copyText(rows: [0])
        XCTAssertEqual(currentText, "02")
    }

    func testAnUnreadablePageIsDistinctFromAVerificationFailure() async throws {
        let spool = try fixture.spool()
        let request = try keep(pattern(65_537), "flow-a", in: spool)
        let pager = HexPager { request, spool in
            ObservedSource(try await HexPager.openDetached(request, spool)) { range in
                if range.lowerBound == 65_536 { throw POSIXError(.EIO) }
            }
        }
        pager.show(request, in: spool)
        await show(4095..<4097, in: pager)
        XCTAssertNotNil(bytes(pager.row(4095)))
        XCTAssertEqual(pager.row(4096), .unreadable)
        XCTAssertEqual(pager.unreadablePage, 1)
        XCTAssertNil(pager.damagedPage)
        let cell = HexRowCell(frame: .zero)
        cell.show(offset: 65_536, row: pager.row(4096))
        XCTAssertEqual(cell.accessibilityLabel(), "Offset 65536, hex 10000: unreadable, not shown")
    }

    func testASelectionTabOrPresentationChangeCancelsAPageReadAndShowsNothingStale() async throws {
        let spool = try fixture.spool()
        let first = pattern(2 * 65_536)
        let second = Data(first.reversed())
        let a = try keep(first, "flow-a", in: spool)
        let b = try keep(second, "flow-b", in: spool)
        let release = DispatchSemaphore(value: 0)
        let log = ReadLog(), waiting = ReadLog()
        // Reads of flow-a's second page record that they reached the gate, then wait until the test releases them.
        let pager = HexPager { request, spool in
            let source = try await HexPager.openDetached(request, spool)
            return ObservedSource(source) { range in
                if request.flowID == "flow-a", range.lowerBound == 65_536 {
                    waiting.record(range)
                    release.wait()
                }
                log.record(range)
            }
        }
        var changed: [Int] = []
        pager.pageChanged = { changed.append($0) }

        for change in ["selection", "tab", "presentation"] {
            changed.removeAll()
            let earlier = log.all.count, arrived = waiting.all.count
            pager.show(a, in: spool)
            await pager.settle()
            pager.want(rows: 4096..<4100)
            // Page 0 lands and page 1's read waits at its gate.
            await eventually("\(change): page 1's read to reach its gate") { waiting.all.count > arrived && pager.readCount == 1 }
            XCTAssertEqual(pager.readCount, 1)
            let other = try fixture.spool()
            if change == "presentation" { try keep(first, "flow-a", in: other) }
            switch change {
            case "selection": pager.show(b, in: spool)
            case "tab": pager.show(nil, in: spool)
            default: pager.show(a, in: other)
            }
            release.signal()
            await pager.settle()
            await eventually("\(change): the released read to finish") {
                log.all.dropFirst(earlier).contains { $0.range.lowerBound == 65_536 }
            }
            XCTAssertEqual(pager.readCount, 0, change)
            XCTAssertFalse(changed.contains(1), "\(change): a stale page arrived")
            let gated = log.all.dropFirst(earlier).first { $0.range.lowerBound == 65_536 }
            XCTAssertEqual(gated?.cancelled, true, "\(change): the read was not cancelled")
            switch change {
            case "selection":
                await show(4096..<4100, in: pager)
                XCTAssertEqual(bytes(pager.row(4096)), expected(second, row: 4096))
            case "tab":
                XCTAssertEqual(pager.phase, .idle)
                XCTAssertEqual(pager.row(4096), .pending)
            default:
                XCTAssertEqual(pager.phase, .ready(first.count))
                XCTAssertEqual(pager.row(4096), .pending)
            }
        }
    }

    func testABodyReleasedWhileItsHexViewIsOpenShowsNothing() async throws {
        let spool = try fixture.spool()
        let store = FlowStore(storedLimit: 100_000)
        store.begin(session, bodies: spool)
        let id = "flow-a"
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/a", started: 1)),
                      .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200,
                                       response: MessageSnapshot(body: BodyPreview(kind: .binary, byteCount: 150_000))))],
                    from: session)
        store.selectedID = id
        let wire = pattern(150_000)
        let record = try spool.keep(wire, id)
        let pager = HexPager()
        // The view opens on the record, pages in, then the store applies it over its limit and releases the body.
        pager.show(BodyRequest(flowID: id, side: .response, stored: record.body), in: spool)
        await show(0..<40, in: pager)
        XCTAssertEqual(bytes(pager.row(0)), expected(wire, row: 0))
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))], from: session)
        let message = try XCTUnwrap(store.selected).response
        XCTAssertEqual(message.stored?.released, true)
        XCTAssertNil(HexPager.request(flowID: id, side: .response, message: message, showing: true))
        pager.show(HexPager.request(flowID: id, side: .response, message: message, showing: true), in: spool)
        XCTAssertEqual(pager.phase, .idle)
        XCTAssertEqual(pager.keptPageCount, 0)
        XCTAssertEqual(pager.row(0), .pending)
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.appendingPathComponent(record.name).path))
        // Opened again after its release, it is gone.
        pager.show(BodyRequest(flowID: id, side: .response, stored: record.body), in: spool)
        await pager.settle()
        XCTAssertEqual(pager.phase, .failed(BodyLoader.Problem.missing.errorDescription!))
    }

    // MARK: A long body

    /// The longest body the spool keeps, scrolled from its first row to its last: every page read once, off the
    /// main thread, with at most the kept few in memory and the footprint flat.
    func testScrollingA64MiBBodyEndToEndReadsOffTheMainThreadAndKeepsMemoryFlat() async throws {
        let spool = try fixture.spool()
        let length = BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit)
        let request = try autoreleasepool { try keep(pattern(length), "flow-a", in: spool, complete: false, reason: .bodyLimit) }
        let log = ReadLog()
        let pager = HexPager { request, spool in
            ObservedSource(try await HexPager.openDetached(request, spool)) { log.record($0) }
        }
        pager.show(request, in: spool)
        await pager.settle()
        XCTAssertEqual(pager.length, length)
        let before = HexTableView.footprint()
        var peak = before
        var maxKept = 0
        let visible = 40
        var row = 0
        while row < pager.rowCount {
            let window = row..<min(pager.rowCount, row + visible)
            await show(window, in: pager)
            let sample = window.upperBound - 1
            let start = sample * 16
            let wanted = (start..<min(length, start + 16)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 16 &+ $0 >> 8) }
            guard bytes(pager.row(sample)) == Data(wanted) else { return XCTFail("row \(sample) differs") }
            maxKept = max(maxKept, pager.keptPageCount)
            if row % (64 * 4096) == 0 { peak = max(peak, HexTableView.footprint()) }
            row += 2048
        }
        peak = max(peak, HexTableView.footprint())
        let reads = log.all
        XCTAssertEqual(reads.count, HexLayout.pages(length), "each page is read once")
        XCTAssertTrue(reads.allSatisfy { !$0.main }, "a page was read on the main thread")
        XCTAssertLessThanOrEqual(maxKept, HexPager.keptPages + 1)
        XCTAssertLessThan(peak - before, 32, "footprint grew from \(before) to \(peak) MiB")
    }

    // MARK: The table

    func testDismantlingTheHexViewportDetachesThePager() {
        func dismantle<View: NSViewRepresentable>(_ type: View.Type, view: View.NSViewType, coordinator: View.Coordinator) {
            View.dismantleNSView(view, coordinator: coordinator)
        }

        let pager = HexPager()
        let coordinator = HexBodyView.Coordinator()
        coordinator.show(pager, rows: pager.rowCount, revision: pager.revision)
        XCTAssertNotNil(pager.pageChanged)
        dismantle(HexBodyView.self, view: NSView(), coordinator: coordinator)
        XCTAssertNil(pager.pageChanged)
    }

    private func hosted(_ pager: HexPager, pasteboard: NSPasteboard) -> (NSWindow, HexTableView) {
        let view = NSHostingView(rootView: HexBodyView(pager: pager, rows: pager.rowCount, revision: pager.revision,
                                                       label: "Response body bytes", pasteboard: pasteboard))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let table = Self.find(HexTableView.self, in: view)!
        addTeardownBlock { window.close() }
        return (window, table)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func key(_ table: NSTableView, _ special: Int, keyCode: UInt16, shift: Bool = false) {
        let characters = String(UnicodeScalar(UInt32(special))!)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                                     windowNumber: table.window?.windowNumber ?? 0, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        table.keyDown(with: event)
    }

    func testTheTableMovesBySelectionKeysLabelsRowsAndCopiesHex() async throws {
        let spool = try fixture.spool()
        let wire = pattern(3 * 65_536 + 9)
        let request = try keep(wire, "flow-a", in: spool)
        let pager = HexPager()
        pager.show(request, in: spool)
        await pager.settle()
        let pasteboard = NSPasteboard(name: .init("mitten-hex-test-\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        let (_, table) = hosted(pager, pasteboard: pasteboard)
        await pager.settle()
        XCTAssertEqual(table.numberOfRows, pager.rowCount)
        XCTAssertEqual(table.accessibilityLabel(), "Response body bytes")

        // VoiceOver reads each row's offset and bytes.
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true))
        XCTAssertEqual(cell.accessibilityLabel(), HexLayout.accessibilityLabel(offset: 16, bytes: expected(wire, row: 1)))

        let page = table.pageRows
        XCTAssertGreaterThan(page, 5)
        key(table, NSDownArrowFunctionKey, keyCode: 125)
        XCTAssertEqual(table.selectedRowIndexes, [0])
        key(table, NSDownArrowFunctionKey, keyCode: 125)
        XCTAssertEqual(table.selectedRowIndexes, [1])
        key(table, NSDownArrowFunctionKey, keyCode: 125, shift: true)
        key(table, NSDownArrowFunctionKey, keyCode: 125, shift: true)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 1...3))
        key(table, NSUpArrowFunctionKey, keyCode: 126, shift: true)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 1...2))
        key(table, NSPageDownFunctionKey, keyCode: 121)
        XCTAssertEqual(table.selectedRowIndexes, [2 + page])
        key(table, NSPageDownFunctionKey, keyCode: 121, shift: true)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: (2 + page)...(2 + 2 * page)))
        key(table, NSPageUpFunctionKey, keyCode: 116)
        XCTAssertEqual(table.selectedRowIndexes, [2 + page])
        key(table, NSEndFunctionKey, keyCode: 119)
        XCTAssertEqual(table.selectedRowIndexes, [table.numberOfRows - 1])
        // The end is on screen and its page is read: the last row holds the body's last nine bytes.
        await pager.settle()
        XCTAssertEqual(bytes(pager.row(table.numberOfRows - 1)), wire.suffix(9))
        key(table, NSHomeFunctionKey, keyCode: 115, shift: true)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 0...(table.numberOfRows - 1)))
        key(table, NSHomeFunctionKey, keyCode: 115)
        XCTAssertEqual(table.selectedRowIndexes, [0])
        key(table, NSUpArrowFunctionKey, keyCode: 126)
        XCTAssertEqual(table.selectedRowIndexes, [0])

        key(table, NSPageDownFunctionKey, keyCode: 121)
        table.deselectAll(nil)
        key(table, NSDownArrowFunctionKey, keyCode: 125, shift: true)
        XCTAssertEqual(table.selectedRowIndexes, [0])

        // Copy writes the selected rows' bytes as hex, read off the main thread.
        table.selectRowIndexes(IndexSet(integersIn: 4095...4097), byExtendingSelection: false)
        table.copy(nil)
        await eventually("the copied hex", timeout: .seconds(2)) { pasteboard.string(forType: .string) != nil }
        let text = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertEqual(text, HexLayout.copyText(wire.subdata(in: (4095 * 16)..<(4098 * 16))))
    }

    func testPagesLandingAwayFromTheVisibleRowsRedrawNothing() async throws {
        let spool = try fixture.spool()
        let wire = pattern(4 * 65_536)
        let request = try keep(wire, "flow-a", in: spool)
        let pager = HexPager()
        pager.show(request, in: spool)
        await pager.settle()
        let pasteboard = NSPasteboard(name: .init("mitten-hex-test-\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        let (_, table) = hosted(pager, pasteboard: pasteboard)
        // Near the end of page 1, so page 2 is read ahead below the screen; then jump to the end and back.
        table.scrollRowToVisible(8_180)
        await pager.settle()
        XCTAssertEqual(bytes(pager.row(8_192 + 10)), expected(wire, row: 8_192 + 10))
        table.scrollRowToVisible(table.numberOfRows - 1)
        await pager.settle()
        table.scrollRowToVisible(0)
        await pager.settle()
        XCTAssertEqual(bytes(pager.row(0)), expected(wire, row: 0))
        XCTAssertEqual(bytes(pager.row(8_192 + 10)), expected(wire, row: 8_192 + 10))
        // A stale selection past the body copies nothing rather than failing.
        let none = try await pager.copyText(rows: IndexSet(integersIn: 100_000..<100_002))
        XCTAssertEqual(none, "")
    }

    func testSwitchingTheBodyEmptiesTheTableAtOnce() async throws {
        let spool = try fixture.spool()
        let a = try keep(pattern(65_536), "flow-a", in: spool)
        let pager = HexPager()
        pager.show(a, in: spool)
        await pager.settle()
        let revision = pager.revision
        pager.show(nil, in: spool)
        XCTAssertNotEqual(pager.revision, revision)
        XCTAssertEqual(pager.rowCount, 0)
        XCTAssertEqual(pager.row(0), .pending)
    }
}
