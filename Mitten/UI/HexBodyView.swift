import AppKit
import SwiftUI

/// The Hex view: a virtualized table of 16-byte rows (offset, hex, ASCII) over a pager's wire bytes. It asks the
/// pager for the rows on screen as it scrolls, so only their pages are read. Arrows, Page Up and Down, Home and
/// End move the selection, Shift extends it, and Copy puts the selected bytes on the pasteboard as hex.
struct HexBodyView: NSViewRepresentable {
    let pager: HexPager
    /// The pager's row count and revision, read by the parent so a change updates this view.
    let rows: Int
    let revision: Int
    /// "Response body bytes": the table's accessibility label.
    let label: String
    /// Reports a copy that could not be made, or nil once one succeeds.
    var copyProblem: (String?) -> Void = { _ in }
    /// Where Copy as Hex writes. Tests pass their own.
    var pasteboard = NSPasteboard.general

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let table = HexTableView()
        let column = NSTableColumn(identifier: HexTableView.column)
        column.minWidth = HexRowCell.width(digits: 8)
        column.width = HexRowCell.width(digits: 8)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = HexRowCell.height
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.selectionHighlightStyle = .regular
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.focusRingType = .none
        table.setAccessibilityLabel(label)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.copySelection = { [weak coordinator = context.coordinator] in coordinator?.copy() }
        table.menu = HexTableView.contextMenu(target: table)
        scroll.documentView = table
        context.coordinator.attach(table, scroll: scroll)

        let viewport = NSView()
        let focusIndicator = HexFocusIndicator()
        focusIndicator.table = table
        table.focusChanged = { [weak focusIndicator] in focusIndicator?.needsDisplay = true }
        for view in [scroll, focusIndicator] as [NSView] {
            view.frame = viewport.bounds
            view.autoresizingMask = [.width, .height]
            viewport.addSubview(view)
        }
        return viewport
    }

    func updateNSView(_ viewport: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.copyProblem = copyProblem
        coordinator.pasteboard = pasteboard
        coordinator.table?.setAccessibilityLabel(label)
        coordinator.show(pager, rows: rows, revision: revision)
    }

    static func dismantleNSView(_ viewport: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private(set) weak var table: HexTableView?
        private weak var scroll: NSScrollView?
        private var pager: HexPager?
        private var revision = -1
        private var rows = 0
        /// Offset digits for this body.
        private var digits = 8
        private var copying: Task<Void, Never>?
        private var observer: NSObjectProtocol?
        var copyProblem: (String?) -> Void = { _ in }
        var pasteboard = NSPasteboard.general

        func attach(_ table: HexTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            scroll.contentView.postsBoundsChangedNotifications = true
            observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                                                              queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportVisibleRows() }
            }
        }

        func detach() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            copying?.cancel()
            pager?.pageChanged = nil
        }

        /// Shows the pager's body: a new body, or the same one grown from opening to ready, reloads the table.
        func show(_ pager: HexPager, rows: Int, revision: Int) {
            if self.pager !== pager {
                self.pager?.pageChanged = nil
                self.pager = pager
                self.revision = -1
            }
            pager.pageChanged = { [weak self] page in self?.redraw(page: page) }
            guard revision != self.revision || rows != self.rows else { return }
            let newBody = revision != self.revision
            self.revision = revision
            self.rows = rows
            copying?.cancel()
            digits = HexLayout.offsetWidth(pager.length ?? 0)
            if let column = table?.tableColumns.first {
                column.minWidth = HexRowCell.width(digits: digits)
                column.width = max(column.width, column.minWidth)
                table?.sizeLastColumnToFit()
            }
            table?.reloadData()
            if newBody {
                table?.deselectAll(nil)
                table?.resetCursor()
                table?.scrollRowToVisible(0)
            }
            reportVisibleRows()
        }

        func reportVisibleRows() {
            guard let table, let pager, let scroll else { return }
            let visible = table.rows(in: scroll.contentView.documentVisibleRect)
            pager.want(rows: visible.location..<(visible.location + visible.length))
            #if DEBUG
            table.reportScroll()
            #endif
        }

        private func redraw(page: Int) {
            guard let table, let scroll else { return }
            let visible = table.rows(in: scroll.contentView.documentVisibleRect)
            // Only the page's rows on screen: a page read ahead, or one scrolled away, redraws nothing.
            let first = page * HexLayout.rowsPerPage
            let lower = max(first, visible.location)
            let upper = min(first + HexLayout.rowsPerPage, visible.location + visible.length)
            guard lower < upper else { return }
            table.reloadData(forRowIndexes: IndexSet(integersIn: lower..<upper), columnIndexes: IndexSet(integer: 0))
        }

        func copy() {
            guard let table, let pager, !table.selectedRowIndexes.isEmpty else { return }
            let rows = table.selectedRowIndexes
            copying?.cancel()
            copying = Task { [weak self] in
                do {
                    guard let text = try await pager.copyText(rows: rows), !Task.isCancelled else { return }
                    guard let self else { return }
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                    copyProblem(nil)
                } catch is CancellationError {
                } catch {
                    // A copy for a body no longer showing reports nothing.
                    guard !Task.isCancelled else { return }
                    self?.copyProblem((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = tableView.makeView(withIdentifier: HexRowCell.identifier, owner: nil) as? HexRowCell ?? HexRowCell()
            cell.identifier = HexRowCell.identifier
            cell.show(offset: row * HexLayout.rowBytes, digits: digits, row: pager?.row(row) ?? .pending)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            tableView.makeView(withIdentifier: HexRowView.identifier, owner: nil) as? HexRowView ?? HexRowView()
        }
    }
}

/// Keep the focus border on the viewport while the document view scrolls.
private final class HexFocusIndicator: NSView {
    weak var table: NSTableView?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: window)
            }
        }
        needsDisplay = true
    }

    @objc private func keyWindowChanged(_ notification: Notification) { needsDisplay = true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let table, let window, window.isKeyWindow, window.firstResponder === table else { return }
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
        NSColor.keyboardFocusIndicatorColor.setStroke()
        border.lineWidth = 2
        border.stroke()
    }
}

/// The table, with the keys a long hex dump needs: Page Up and Down, Home and End move the selection (with
/// Shift, extend it), as the arrows do.
final class HexTableView: NSTableView {
    static let column = NSUserInterfaceItemIdentifier("hex")
    var copySelection: (() -> Void)?
    var focusChanged: (() -> Void)?
    /// The row the keyboard moves from, and the one a Shift selection extends from.
    private(set) var cursor: Int?
    private var anchor: Int?

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        focusChanged?()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focusChanged?()
        return true
    }

    func resetCursor() {
        cursor = nil
        anchor = nil
    }

    static func contextMenu(target: HexTableView) -> NSMenu {
        let menu = NSMenu()
        let item = NSMenuItem(title: "Copy as Hex", action: #selector(copy(_:)), keyEquivalent: "")
        item.target = target
        menu.addItem(item)
        return menu
    }

    @objc func copy(_ sender: Any?) {
        copySelection?()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }

    /// Rows a page key moves: one screen, less one row of context.
    var pageRows: Int {
        let visible = enclosingScrollView?.contentView.bounds.height ?? bounds.height
        return max(1, Int(visible / max(rowHeight, 1)) - 1)
    }

    override func keyDown(with event: NSEvent) {
        let extend = event.modifierFlags.contains(.shift)
        let command = event.modifierFlags.contains(.command)
        switch event.specialKey {
        case .upArrow?: move(to: command ? 0 : current - 1, extending: extend)
        case .downArrow?: move(to: command ? numberOfRows - 1 : current + 1, extending: extend)
        case .pageUp?: move(to: current - pageRows, extending: extend)
        case .pageDown?: move(to: current + pageRows, extending: extend)
        case .home?: move(to: 0, extending: extend)
        case .end?: move(to: numberOfRows - 1, extending: extend)
        default: super.keyDown(with: event)
        }
    }

    /// The row keys move from: the cursor if it is still selected, otherwise the selection's edge.
    private var current: Int {
        if let cursor, selectedRowIndexes.contains(cursor) { return cursor }
        return selectedRowIndexes.last ?? -1
    }

    /// Moves the cursor to `row`, selecting it, or the rows from the anchor to it.
    func move(to row: Int, extending: Bool) {
        guard numberOfRows > 0 else { return }
        let row = min(max(0, row), numberOfRows - 1)
        // Shift extends a selection there is, from its anchor while that is still selected.
        if extending, !selectedRowIndexes.isEmpty {
            let anchor = anchor.flatMap { selectedRowIndexes.contains($0) ? $0 : nil } ?? current
            self.anchor = anchor
            selectRowIndexes(IndexSet(integersIn: min(anchor, row)...max(anchor, row)), byExtendingSelection: false)
        } else {
            anchor = row
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        cursor = row
        scrollRowToVisible(row)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        // A click starts a new keyboard selection from the row clicked; Shift-click keeps the anchor.
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return }
        if !event.modifierFlags.contains(.shift) { anchor = row }
        cursor = row
    }

    #if DEBUG
    /// `--hex-scroll` in a preview: once a long body shows, scrolls it from top to bottom a screen at a time,
    /// and logs the app's memory, so a preview run shows that paging keeps it flat.
    private var scrollRun: Task<Void, Never>?

    func reportScroll() {
        guard scrollRun == nil, PreviewFlags.launch.contains("--hex-scroll"), numberOfRows > 100_000 else { return }
        scrollRun = Task { @MainActor [weak self] in
            // A background preview is otherwise napped, and its timers stretch to a tenth of a second.
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                                reason: "Scrolling the hex preview")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            let rows = numberOfRows
            let step = HexLayout.rowsPerPage / 2
            let started = ContinuousClock.now
            var row = 0
            var steps = 0
            var samples = [HexTableView.footprint()]
            while row < rows - 1, !Task.isCancelled, numberOfRows == rows {
                row = min(rows - 1, row + step)
                scrollRowToVisible(row)
                try? await Task.sleep(for: .milliseconds(4))
                steps += 1
                if steps % 128 == 0 { samples.append(HexTableView.footprint()) }
            }
            samples.append(HexTableView.footprint())
            let elapsed = ContinuousClock.now - started
            let summary = "hex-scroll rows=\(rows) last=\(row) seconds=\(elapsed.components.seconds) footprintMiB=\(samples.map(String.init).joined(separator: ","))\n"
            FileHandle.standardError.write(Data(summary.utf8))
        }
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : -1
    }
    #endif
}

/// A flat selection in the table's own selection colour, as the traffic table draws it.
final class HexRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("hex-row")

    convenience init() {
        self.init(frame: .zero)
        identifier = Self.identifier
    }

    override func drawSelection(in dirtyRect: NSRect) {
        (NSColor(named: "TrafficSelection") ?? .selectedContentBackgroundColor).setFill()
        bounds.fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// One row, drawn as one line of monospaced text: the offset, the bytes in hex and as ASCII.
final class HexRowCell: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("hex-cell")
    /// Theme.meta's size: 11 pt monospaced.
    static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
    static let height: CGFloat = 18
    static let inset: CGFloat = 8
    /// Space between the offset and the hex, and between the hex and the ASCII.
    static let gap: CGFloat = 8

    /// The offset, the hex with its spaces and middle gap, and one ASCII character per byte.
    static func width(digits: Int) -> CGFloat {
        ceil(inset + advance * CGFloat(digits + HexLayout.hexColumns + HexLayout.rowBytes) + gap * 2 + 2)
    }

    private var offset = NSAttributedString()
    private var hex = NSAttributedString()
    private var ascii = NSAttributedString()
    private var digits = 8

    override var isFlipped: Bool { true }

    func show(offset value: Int, digits: Int = 8, row: HexPager.Row) {
        let ink = NSColor(named: "InspectorInk") ?? .labelColor
        let secondary = NSColor(named: "InspectorSecondary") ?? .secondaryLabelColor
        let spoken = "Offset \(value), hex \(String(value, radix: 16, uppercase: true))"
        self.digits = digits
        offset = NSAttributedString(string: HexLayout.offset(value, width: digits),
                                    attributes: [.font: Self.font, .foregroundColor: Theme.Palette.tertiary.nsColor])
        switch row {
        case .bytes(let bytes):
            hex = NSAttributedString(string: HexLayout.hex(bytes), attributes: [.font: Self.font, .foregroundColor: ink])
            ascii = NSAttributedString(string: HexLayout.ascii(bytes), attributes: [.font: Self.font, .foregroundColor: secondary])
            setAccessibilityLabel(HexLayout.accessibilityLabel(offset: value, bytes: bytes))
        case .pending:
            hex = NSAttributedString()
            ascii = NSAttributedString()
            setAccessibilityLabel(spoken + ": reading")
        case .damaged, .unreadable:
            let reason = row == .damaged ? "damaged" : "unreadable"
            hex = NSAttributedString(string: "\(reason): not shown",
                                     attributes: [.font: Self.font, .foregroundColor: NSColor(named: "TrafficFailure") ?? .systemRed])
            ascii = NSAttributedString()
            setAccessibilityLabel(spoken + ": \(reason), not shown")
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let y = (bounds.height - Self.font.ascender + Self.font.descender) / 2
        let hexX = Self.inset + Self.advance * CGFloat(digits) + Self.gap
        offset.draw(at: NSPoint(x: Self.inset, y: y))
        hex.draw(at: NSPoint(x: hexX, y: y))
        ascii.draw(at: NSPoint(x: hexX + Self.advance * CGFloat(HexLayout.hexColumns) + Self.gap, y: y))
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { accessibilityLabel() }
}
