import Foundation
import Observation

/// The Hex view's layout: rows of 16 wire bytes, read in pages of one 64 KiB spool chunk each.
enum HexLayout {
    static let rowBytes = 16
    /// Characters a full row's hex takes: 16 pairs, the 15 spaces between them and the wider middle gap.
    static let hexColumns = rowBytes * 3
    /// One page is one sealed chunk of the spool's format, so a page read decrypts and verifies exactly one chunk.
    static let pageBytes = BodyFormat.chunkSize
    static let rowsPerPage = pageBytes / rowBytes
    /// Copy as Hex reads at most this many bytes; Save Body… is there for more.
    static let copyLimit = 4 << 20

    static func rows(_ length: Int) -> Int { (max(0, length) + rowBytes - 1) / rowBytes }
    static func page(ofRow row: Int) -> Int { row / rowsPerPage }
    static func pages(_ length: Int) -> Int { (max(0, length) + pageBytes - 1) / pageBytes }

    /// The offset column: zero-padded hex, at least `width` digits.
    static func offset(_ value: Int, width: Int = 8) -> String {
        let digits = String(value, radix: 16, uppercase: true)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    /// Digits the offsets of a body of `length` bytes need: six at least, seven for the 64 MiB a body keeps.
    static func offsetWidth(_ length: Int) -> Int {
        max(6, String(max(0, length - 1), radix: 16).count)
    }

    private static let digits = Array("0123456789ABCDEF".utf8)

    /// "48 65 6C 6C 6F 20 77 6F  72 6C 64": pairs separated by spaces, with a wider gap after the eighth.
    static func hex<Bytes: Collection>(_ bytes: Bytes, gap: Bool = true) -> String where Bytes.Element == UInt8 {
        var text = [UInt8]()
        text.reserveCapacity(bytes.count * 3 + 1)
        for (index, byte) in bytes.enumerated() {
            if index > 0 {
                text.append(32)
                if gap, index == 8 { text.append(32) }
            }
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Printable ASCII as itself, every other byte as a dot.
    static func ascii<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        String(decoding: bytes.map { (0x20...0x7E).contains($0) ? $0 : 0x2E }, as: UTF8.self)
    }

    /// What VoiceOver reads for a row: the offset in decimal and hex, the bytes, and the printable text.
    static func accessibilityLabel<Bytes: Collection>(offset: Int, bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let count = bytes.count == 1 ? "1 byte" : "\(bytes.count) bytes"
        let printable = bytes.filter { (0x21...0x7E).contains($0) }.count
        let text = printable == 0 ? "no printable text" : "text " + ascii(bytes)
        return "Offset \(offset), hex \(String(offset, radix: 16, uppercase: true)), \(count): \(hex(bytes, gap: false)); \(text)"
    }

    /// Copy as Hex: the bytes as hex pairs, one row of 16 per line.
    static func copyText(_ data: Data) -> String {
        var lines: [String] = []
        lines.reserveCapacity(rows(data.count))
        var start = data.startIndex
        while start < data.endIndex {
            let end = data.index(start, offsetBy: min(rowBytes, data.endIndex - start))
            lines.append(hex(data[start..<end], gap: false))
            start = end
        }
        return lines.joined(separator: "\n")
    }
}

/// The Hex view's reads: wire bytes as kept, paged straight from the encrypted spool. Each page is read and
/// verified off the main thread, at most a few pages are kept, and every read is cancelled when the request
/// changes (another selection, tab or presentation) or its page scrolls away. A result for a request no longer
/// showing is dropped.
@MainActor
@Observable
final class HexPager {
    enum Phase: Equatable {
        case idle, opening
        /// The body is open: its length in bytes.
        case ready(Int)
        case failed(String)
    }

    enum Row: Equatable {
        case bytes(Data)
        case pending
        /// Its page failed verification: no bytes are shown for it.
        case damaged
        case unreadable
    }

    enum CopyProblem: LocalizedError, Equatable {
        case tooLarge

        var errorDescription: String? {
            "Copy as Hex is limited to \(BodyText.size(HexLayout.copyLimit)) of bytes. Save Body… saves the whole body."
        }
    }

    /// Pages kept in memory, so a long body costs the same as a short one.
    static let keptPages = 8
    /// Rows past the visible ones that are read ahead.
    static let readAhead = 256

    private(set) var phase = Phase.idle
    /// The first page that failed verification, for the label.
    private(set) var damagedPage: Int?
    private(set) var unreadablePage: Int?
    /// Changes with every request, so a view can tell its rows belong to another body.
    private(set) var revision = 0
    @ObservationIgnored private(set) var request: BodyRequest?
    @ObservationIgnored private var spoolID: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var source: (any WireSource & Sendable)?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var pages: [Int: Data] = [:]
    @ObservationIgnored private var failures: [Int: Row] = [:]
    @ObservationIgnored private var reads: [Int: Task<Void, Never>] = [:]
    /// Pages from least to most recently used.
    @ObservationIgnored private var recent: [Int] = []
    /// The rows on screen, and the pages they and the read-ahead need.
    @ObservationIgnored private var visible: Range<Int>?
    @ObservationIgnored private var wanted: ClosedRange<Int>?
    /// Called on the main thread when a page arrives or fails, so the table redraws its rows.
    @ObservationIgnored var pageChanged: ((Int) -> Void)?
    @ObservationIgnored private let opener: @Sendable (BodyRequest, BodySpool) async throws -> any WireSource & Sendable
    @ObservationIgnored private var isCurrent: () -> Bool = { true }

    init(opener: @escaping @Sendable (BodyRequest, BodySpool) async throws -> any WireSource & Sendable = { try await HexPager.openDetached($0, $1) }) {
        self.opener = opener
    }

    var length: Int? {
        guard isCurrent() else { return nil }
        if case .ready(let length) = phase { return length }
        return nil
    }

    var rowCount: Int { length.map(HexLayout.rows) ?? 0 }
    #if DEBUG
    /// Pages held in memory now. For tests.
    var keptPageCount: Int { pages.count }
    /// Reads under way now. For tests.
    var readCount: Int { reads.count }
    #endif

    /// What a pane pages: the kept body, while its Hex view shows. A kept prefix and an interrupted body
    /// page too: Hex shows whatever is kept.
    static func request(flowID: String, side: StoredRecord.Side, message: MessageSnapshot, showing: Bool) -> BodyRequest? {
        guard showing else { return nil }
        return BodyRequest(flowID: flowID, side: side, message: message)
    }

    /// Opens the body to show, or nothing. The same request again keeps the pages and reads under way.
    func show(_ request: BodyRequest?, in spool: BodySpool?, isCurrent: @escaping () -> Bool = { true }) {
        self.isCurrent = isCurrent
        let request = spool == nil || !isCurrent() ? nil : request
        guard request != self.request || spool?.id != spoolID else { return }
        reset()
        self.request = request
        spoolID = spool?.id
        guard let request, let spool else {
            phase = .idle
            return
        }
        phase = .opening
        let generation = generation
        let opener = opener
        opening = Task { [weak self] in
            let result: Result<any WireSource & Sendable, Error>
            do { result = .success(try await opener(request, spool)) } catch { result = .failure(error) }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            guard self.ensureCurrent() else { return }
            opening = nil
            switch result {
            case .success(let source):
                self.source = source
                phase = .ready(source.length)
                if let visible { want(rows: visible) }
            case .failure(is CancellationError):
                phase = .idle
            case .failure(let error):
                phase = .failed((error as? LocalizedError)?.errorDescription ?? BodyLoader.Problem.unreadable.errorDescription!)
            }
        }
    }

    /// The rows on screen: their pages and the read-ahead around them are read, reads for any other page
    /// are cancelled, and pages beyond the kept few are dropped.
    func want(rows: Range<Int>) {
        guard ensureCurrent() else { return }
        visible = rows
        guard source != nil else { return }
        let total = max(rowCount, 1)
        let first = HexLayout.page(ofRow: min(max(0, rows.lowerBound - Self.readAhead), total - 1))
        let last = HexLayout.page(ofRow: min(max(0, rows.upperBound - 1 + Self.readAhead), total - 1))
        let range = first...max(first, last)
        guard range != wanted else { return }
        wanted = range
        fetch(range)
    }

    /// The bytes of one row, or why there are none yet.
    func row(_ index: Int) -> Row {
        guard ensureCurrent() else { return .pending }
        guard let length, index >= 0, index < HexLayout.rows(length) else { return .pending }
        let page = HexLayout.page(ofRow: index)
        if let failure = failures[page] { return failure }
        guard let data = pages[page] else { return .pending }
        touch(page)
        let start = (index % HexLayout.rowsPerPage) * HexLayout.rowBytes
        guard start < data.count else { return .pending }
        return .bytes(data.subdata(in: start..<min(data.count, start + HexLayout.rowBytes)))
    }

    /// The selected rows' bytes as hex, read off the main thread. Nil when the body changed meanwhile.
    func copyText(rows: IndexSet) async throws -> String? {
        guard ensureCurrent() else { return nil }
        guard let source, let length else { return nil }
        let ranges = rows.rangeView.compactMap { rows -> Range<Int>? in
            let lower = min(length, rows.lowerBound * HexLayout.rowBytes)
            let range = lower..<max(lower, min(length, rows.upperBound * HexLayout.rowBytes))
            return range.isEmpty ? nil : range
        }
        guard ranges.reduce(0, { $0 + $1.count }) <= HexLayout.copyLimit else { throw CopyProblem.tooLarge }
        let generation = generation
        let work = { @Sendable () throws -> String in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var text: [String] = []
            for range in ranges {
                var start = range.lowerBound
                while start < range.upperBound {
                    try Task.checkCancellation()
                    let pageEnd = (start / HexLayout.pageBytes + 1) * HexLayout.pageBytes
                    let end = min(pageEnd, range.upperBound)
                    do { text.append(HexLayout.copyText(try source.read(start..<end))) }
                    catch is BodyReader.Failure { throw BodyLoader.Problem.damaged }
                    start = end
                }
            }
            return text.joined(separator: "\n")
        }
        do {
            let text = try await offMain(work)
            return ensureCurrent() && generation == self.generation ? text : nil
        } catch {
            // A copy of a body no longer showing neither succeeds nor fails.
            if !ensureCurrent() || generation != self.generation { return nil }
            throw error
        }
    }

    /// Opens the body's verifying spool reader, off the main thread.
    nonisolated static func openDetached(_ request: BodyRequest, _ spool: BodySpool) async throws -> any WireSource & Sendable {
        try await offMain { () throws -> any WireSource & Sendable in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try BodyLoader.open(request, in: spool)
        }
    }

    /// One page: one chunk read, decrypted and verified. Never on the main thread.
    nonisolated static func readPage(_ page: Int, of source: any WireSource) throws -> Data {
        dispatchPrecondition(condition: .notOnQueue(.main))
        try Task.checkCancellation()
        let start = page * HexLayout.pageBytes
        do {
            return try source.read(start..<min(source.length, start + HexLayout.pageBytes))
        } catch is BodyReader.Failure {
            throw BodyLoader.Problem.damaged
        }
    }

    #if DEBUG
    /// Waits for the open and the reads under way. For tests.
    func settle() async {
        await opening?.value
        while let read = reads.values.first { await read.value }
    }
    #endif

    private func reset() {
        opening?.cancel()
        opening = nil
        reads.values.forEach { $0.cancel() }
        reads.removeAll()
        pages.removeAll()
        failures.removeAll()
        recent.removeAll()
        damagedPage = nil
        unreadablePage = nil
        source = nil
        visible = nil
        wanted = nil
        generation += 1
        revision += 1
    }

    private func ensureCurrent() -> Bool {
        guard isCurrent() else { show(nil, in: nil); return false }
        return true
    }

    private func fetch(_ range: ClosedRange<Int>) {
        guard let source else { return }
        for (page, read) in reads where !range.contains(page) {
            read.cancel()
            reads[page] = nil
        }
        let generation = generation
        for page in range where pages[page] == nil && failures[page] == nil && reads[page] == nil
            && page < HexLayout.pages(source.length) {
            let work = Task.detached(priority: .userInitiated) { try Self.readPage(page, of: source) }
            reads[page] = Task { [weak self] in
                let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                guard self.ensureCurrent() else { return }
                reads[page] = nil
                switch result {
                case .success(let data):
                    pages[page] = data
                    touch(page)
                    trim()
                case .failure(is CancellationError):
                    return
                case .failure(let problem as BodyLoader.Problem) where problem == .damaged:
                    failures[page] = .damaged
                    damagedPage = min(damagedPage ?? page, page)
                case .failure:
                    failures[page] = .unreadable
                    unreadablePage = min(unreadablePage ?? page, page)
                }
                pageChanged?(page)
            }
        }
    }

    private func touch(_ page: Int) {
        if recent.last == page { return }
        recent.removeAll { $0 == page }
        recent.append(page)
    }

    /// Drops the least recently used pages beyond the kept few, never one that is wanted now.
    private func trim() {
        var index = 0
        while pages.count > Self.keptPages, index < recent.count {
            let page = recent[index]
            if wanted?.contains(page) == true {
                index += 1
                continue
            }
            pages[page] = nil
            recent.remove(at: index)
        }
    }
}
