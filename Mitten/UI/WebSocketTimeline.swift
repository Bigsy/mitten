import AppKit
import SwiftUI

/// The messages of one connection, oldest first, in a native table with rows of one fixed height. A SwiftUI
/// List measures the height of every row it inserts, which a busy socket does many times a second.
struct WebSocketTimeline: NSViewRepresentable {
    /// A message to bring into view. Asking for the same message again takes a new revision.
    struct Reveal: Equatable {
        let id: Int
        let revision: UUID
    }

    let messages: [WebSocketEvent]
    let openedAt: Double
    /// One line in columns, or two lines where there is no room for them.
    let columns: Bool
    let graphQL: GraphQLWebSocketIndex?
    let selection: Int?
    let following: Bool
    let reveal: Reveal?
    let select: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WebSocketTimelineScrollView {
        let scroll = WebSocketTimelineScrollView()
        scroll.verticalScroller = WebSocketTimelineScroller()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.backgroundColor = NSColor(named: "InspectorSurface") ?? .controlBackgroundColor

        let table = NSTableView()
        table.style = .plain
        table.backgroundColor = scroll.backgroundColor
        table.headerView = nil
        table.focusRingType = .none
        table.intercellSpacing = .zero
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: WebSocketTimelineCell.identifier)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.setAccessibilityLabel("WebSocket message timeline")
        table.setAccessibilityIdentifier("websocket-timeline")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        scroll.documentView = table
        scroll.didResize = { [weak coordinator = context.coordinator, weak scroll] in
            if let scroll { coordinator?.viewportChanged(in: scroll) }
        }
        return scroll
    }

    func updateNSView(_ scroll: WebSocketTimelineScrollView, context: Context) {
        context.coordinator.update(self, in: scroll)
    }

    /// The table takes the size it is offered, without SwiftUI measuring it through Auto Layout.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WebSocketTimelineScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    /// Messages arrive at the end and are evicted from the front. Nil when anything else changed.
    static func slide(from old: [WebSocketEvent], to new: [WebSocketEvent]) -> (removed: Range<Int>, added: Range<Int>)? {
        guard let first = new.first, let survivor = old.firstIndex(where: { $0.id >= first.id }) else { return nil }
        let kept = old.count - survivor
        guard kept <= new.count, old[survivor...].lazy.map(\.id).elementsEqual(new[..<kept].lazy.map(\.id)) else { return nil }
        return (0..<survivor, kept..<new.count)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var parent: WebSocketTimeline
        private var messages: [WebSocketEvent] = []
        private var installed = false
        private var updating = false
        /// Waits for the table to have a size: a link can open the timeline.
        private var pendingReveal: Int?

        init(_ parent: WebSocketTimeline) { self.parent = parent }

        func update(_ next: WebSocketTimeline, in scroll: NSScrollView) {
            guard let table = scroll.documentView as? NSTableView else { return }
            let previous = installed ? parent : nil
            let old = messages
            let restyled = previous?.columns != next.columns
            let slide = previous == nil || restyled ? nil : WebSocketTimeline.slide(from: old, to: next.messages)
            let anchor = readingPosition(in: table, scroll: scroll, keeping: next.messages)
            let oldHeight = table.rowHeight
            updating = true
            defer { updating = false }
            parent = next
            messages = next.messages
            installed = true
            if let slide {
                if !slide.removed.isEmpty || !slide.added.isEmpty {
                    table.beginUpdates()
                    table.removeRows(at: IndexSet(integersIn: slide.removed))
                    table.insertRows(at: IndexSet(integersIn: slide.added))
                    table.endUpdates()
                }
                // A message never changes, but what it is linked to can.
                if previous?.graphQL?.revision != next.graphQL?.revision || previous?.openedAt != next.openedAt {
                    table.enumerateAvailableRowViews { view, row in
                        guard messages.indices.contains(row), let cell = view.view(atColumn: 0) as? WebSocketTimelineCell else { return }
                        cell.setContent(content(for: messages[row]), columns: next.columns)
                    }
                }
            } else {
                table.rowHeight = WebSocketTimelineLayout.rowHeight(columns: next.columns)
                table.reloadData()
            }
            syncSelection(in: table)

            if let reveal = next.reveal, reveal != previous?.reveal { pendingReveal = reveal.id }
            if next.reveal == nil { pendingReveal = nil }
            if next.following {
                // Clearing a filter brings rows back above a newest message that hasn't changed.
                if previous?.following != true || slide == nil || old.last?.id != next.messages.last?.id { scrollToNewest(in: scroll) }
            } else if let anchor, let row = messages.firstIndex(where: { $0.id == anchor.id }) {
                // A row cut off at the top stays cut off by the same share if the rows change height.
                let offset = anchor.offset < 0 ? anchor.offset * table.rowHeight / oldHeight : anchor.offset
                scrollTo(table.rect(ofRow: row).minY - offset, in: scroll)
            }
            revealPending(in: scroll)
        }

        func viewportChanged(in scroll: NSScrollView) {
            guard pendingReveal != nil || parent.following else { return }
            // The table tiles its rows after the scroll view has laid out.
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, let scroll else { return }
                if parent.following { scrollToNewest(in: scroll) }
                revealPending(in: scroll)
            }
        }

        private func syncSelection(in table: NSTableView) {
            let row = parent.selection.flatMap { id in messages.firstIndex { $0.id == id } } ?? -1
            guard table.selectedRow != row else { return }
            table.selectRowIndexes(row < 0 ? [] : IndexSet(integer: row), byExtendingSelection: false)
        }

        /// The first visible message that stays, and how far it is below the top. Evicting messages above it, or
        /// filtering out those around it, must not move what is being read. When no visible message stays, the
        /// nearest later one takes the top, or the last one before.
        private func readingPosition(in table: NSTableView, scroll: NSScrollView, keeping next: [WebSocketEvent])
            -> (id: Int, offset: CGFloat)? {
            let visible = scroll.documentVisibleRect
            let range = table.rows(in: visible)
            guard range.length > 0, range.location < messages.count else { return nil }
            let kept = Set(next.lazy.map(\.id))
            guard let row = (range.location..<messages.count).first(where: { kept.contains(messages[$0].id) }) else {
                return messages[..<range.location].last { kept.contains($0.id) }.map { ($0.id, 0) }
            }
            return (messages[row].id, NSLocationInRange(row, range) ? table.rect(ofRow: row).minY - visible.minY : 0)
        }

        private func revealPending(in scroll: NSScrollView) {
            guard let id = pendingReveal, scroll.contentView.bounds.height > 0,
                  let table = scroll.documentView as? NSTableView else { return }
            pendingReveal = nil
            guard let row = messages.firstIndex(where: { $0.id == id }) else { return }
            scrollTo(table.rect(ofRow: row).midY - scroll.contentView.bounds.height / 2, in: scroll)
        }

        private func scrollToNewest(in scroll: NSScrollView) {
            guard let table = scroll.documentView else { return }
            scrollTo(table.frame.maxY, in: scroll)
        }

        private func scrollTo(_ y: CGFloat, in scroll: NSScrollView) {
            let clip = scroll.contentView
            var target = clip.bounds
            target.origin.y = y
            target = clip.constrainBoundsRect(target)
            guard target.minY != clip.bounds.minY else { return }
            // Not scroll(to:), which would stop any scroll that is still moving.
            clip.setBoundsOrigin(target.origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func content(for event: WebSocketEvent) -> WebSocketTimelineContent {
            WebSocketTimelineContent(event, openedAt: parent.openedAt, graphQL: parent.graphQL?.link(for: event.id))
        }

        func numberOfRows(in tableView: NSTableView) -> Int { messages.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard messages.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: WebSocketTimelineCell.identifier, owner: nil) as? WebSocketTimelineCell
                ?? WebSocketTimelineCell()
            cell.identifier = WebSocketTimelineCell.identifier
            cell.setContent(content(for: messages[row]), columns: parent.columns)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            tableView.makeView(withIdentifier: WebSocketTimelineRowView.identifier, owner: nil) as? WebSocketTimelineRowView
                ?? WebSocketTimelineRowView()
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            if messages.indices.contains(table.selectedRow) {
                parent.select(messages[table.selectedRow].id)
            } else {
                // A click below the last message keeps the selection, as the payload beside it stays.
                updating = true
                syncSelection(in: table)
                updating = false
            }
        }
    }
}

final class WebSocketTimelineScrollView: NSScrollView {
    var didResize: (() -> Void)?
    private var laidOut = NSSize.zero

    override func layout() {
        super.layout()
        guard contentSize != laidOut else { return }
        laidOut = contentSize
        didResize?()
    }

    // A page scroll jumps here. AppKit's would glide to a position worked out at the start, while messages
    // leave the top of the list, and so skip as many as left.
    override func pageDown(_ sender: Any?) { scrollPage(1) }
    override func pageUp(_ sender: Any?) { scrollPage(-1) }

    private func scrollPage(_ direction: CGFloat) {
        var target = contentView.bounds
        target.origin.y += direction * (target.height - verticalPageScroll)
        contentView.scroll(to: contentView.constrainBoundsRect(target).origin)
        reflectScrolledClipView(contentView)
    }
}

/// Sends a click in the track through `pageDown` and `pageUp`. AppKit would glide a page instead.
class WebSocketTimelineScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        guard let scroll = superview as? NSScrollView else { return super.sendAction(action, to: target) }
        switch hitPart {
        case .incrementPage: scroll.pageDown(nil)
        case .decrementPage: scroll.pageUp(nil)
        default: return super.sendAction(action, to: target)
        }
        return true
    }
}

/// The widths the column headings and the rows below them share.
enum WebSocketTimelineLayout {
    static let inset: CGFloat = 10
    static let spacing: CGFloat = 8
    static let order: CGFloat = 37
    static let elapsed: CGFloat = 76
    static let direction: CGFloat = 70
    static let kind: CGFloat = 45
    static let size: CGFloat = 55

    static func rowHeight(columns: Bool) -> CGFloat { columns ? 24 : 41 }
}

/// What a row shows for one message.
struct WebSocketTimelineContent: Equatable {
    let sequence: Int
    let elapsed: String
    let sent: Bool
    let kind: String
    /// The GraphQL message type where there is one, otherwise the kind.
    let type: String
    let size: String
    let summary: String
    let columnSummary: String
    let flag: String?
    let spoken: String

    init(_ event: WebSocketEvent, openedAt: Double, graphQL: GraphQLWebSocketIndex.Link?) {
        let preview = WebSocketMessageDisplay.preview(event)
        let flags = WebSocketMessageDisplay.flags(event)
        sequence = event.sequence
        elapsed = WebSocketMessageDisplay.elapsed(event.timestamp, since: openedAt)
        sent = event.fromClient == true
        kind = event.kind == .binary ? "Binary" : "Text"
        type = graphQL?.message.type ?? kind
        size = ByteSize.text(Int64(event.byteCount ?? 0), compactBytes: true)
        summary = graphQL.map { "\($0.shortTitle) · ID \($0.message.displayID) · \(preview)" } ?? preview
        columnSummary = graphQL == nil ? summary : "\(type) · \(summary)"
        flag = flags.first
        let spokenSummary = graphQL.map { "\($0.title) · ID \($0.message.displayID) · \(preview)" } ?? preview
        let direction = sent ? "Sent from client to server" : "Received from server by client"
        spoken = (["Message \(event.sequence)", elapsed, direction, type, "\(event.byteCount ?? 0) bytes", spokenSummary] + flags)
            .joined(separator: ", ")
    }
}

/// Draws the line between messages. The selection covers it.
private final class WebSocketTimelineRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("websocket-timeline-row")
    private static let divider = NSColor(named: "InspectorDivider") ?? .separatorColor

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
    }

    required init?(coder: NSCoder) { nil }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        let line = 1 / (window?.backingScaleFactor ?? 2)
        Self.divider.setFill()
        NSRect(x: WebSocketTimelineLayout.inset, y: bounds.maxY - line,
               width: max(0, bounds.width - WebSocketTimelineLayout.inset), height: line).fill()
    }
}

/// One message, drawn directly.
final class WebSocketTimelineCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("websocket-timeline-cell")

    private(set) var content: WebSocketTimelineContent?
    private var columns = true
    private var helpTag: NSView.ToolTipTag?
    /// Where the direction was last drawn, for its tooltip.
    private var directionFrame = NSRect.zero

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if oldValue != backgroundStyle { needsDisplay = true } } }

    init() {
        super.init(frame: .zero)
        helpTag = addToolTip(NSRect(x: 0, y: 0, width: 100_000, height: 100), owner: self, userData: nil)
    }

    required init?(coder: NSCoder) { nil }

    func setContent(_ content: WebSocketTimelineContent, columns: Bool) {
        guard self.content != content || self.columns != columns else { return }
        self.content = content
        self.columns = columns
        needsDisplay = true
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        guard let content, directionFrame.contains(point) else { return "" }
        return content.sent ? "Client to server" : "Server to client"
    }

    override func accessibilityChildren() -> [Any]? {
        guard let content else { return [] }
        let element = NSAccessibilityElement()
        element.setAccessibilityRole(.staticText)
        element.setAccessibilityParent(self)
        element.setAccessibilityValue(content.spoken)
        element.setAccessibilityLabel(content.spoken)
        element.setAccessibilityIdentifier("websocket-message-\(content.sequence)")
        element.setAccessibilityFrameInParentSpace(bounds)
        return [element]
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let pen = Pen(scale: window?.backingScaleFactor ?? 2, emphasized: backgroundStyle == .emphasized)
        if columns { drawColumns(content, with: pen) } else { drawLines(content, with: pen) }
    }

    private func drawColumns(_ content: WebSocketTimelineContent, with pen: Pen) {
        typealias Layout = WebSocketTimelineLayout
        let line = bounds
        var x = Layout.inset
        func next(_ width: CGFloat) -> NSRect {
            defer { x += width + Layout.spacing }
            return NSRect(x: x, y: line.minY, width: width, height: line.height)
        }
        pen.text(String(content.sequence), font: Theme.Native.meta, in: next(Layout.order), trailing: true)
        pen.text(content.elapsed, font: Theme.Native.meta, in: next(Layout.elapsed), trailing: true)
        directionFrame = next(Layout.direction)
        pen.direction(sent: content.sent, in: directionFrame)
        pen.text(content.kind, font: Theme.Native.control, in: next(Layout.kind))
        pen.text(content.size, font: Theme.Native.meta, in: next(Layout.size), trailing: true)
        pen.payload(content.columnSummary, flag: content.flag, spacing: 4,
                    in: NSRect(x: x, y: line.minY, width: line.maxX - Layout.inset - x, height: line.height))
    }

    private func drawLines(_ content: WebSocketTimelineContent, with pen: Pen) {
        let inset = WebSocketTimelineLayout.inset
        let spacing: CGFloat = 6
        let height = CellArt.lineHeight(Theme.Native.control)
        let top = NSRect(x: inset, y: 4, width: max(0, bounds.width - 2 * inset), height: height)
        let sizeWidth = min(pen.width(content.size, font: Theme.Native.meta), top.width)
        pen.text(content.size, font: Theme.Native.meta,
                 in: NSRect(x: top.maxX - sizeWidth, y: top.minY, width: sizeWidth, height: height))
        let title = "#\(content.sequence) · \(content.elapsed)"
        let room = max(0, top.width - sizeWidth - spacing)
        let titleWidth = min(pen.width(title, font: Theme.Native.meta), room)
        pen.text(title, font: Theme.Native.meta, in: NSRect(x: top.minX, y: top.minY, width: titleWidth, height: height))
        let directionX = top.minX + titleWidth + spacing
        directionFrame = NSRect(x: directionX, y: top.minY,
                                width: max(0, min(WebSocketTimelineLayout.direction, top.minX + room - directionX)), height: height)
        pen.direction(sent: content.sent, in: directionFrame)

        let bottom = top.offsetBy(dx: 0, dy: height + 3)
        let typeWidth = min(pen.width(content.type, font: Theme.Native.control), bottom.width / 2)
        pen.text(content.type, font: Theme.Native.control, color: Theme.Native.secondary,
                 in: NSRect(x: bottom.minX, y: bottom.minY, width: typeWidth, height: height))
        let payloadX = bottom.minX + typeWidth + spacing
        pen.payload(content.summary, flag: content.flag, spacing: spacing,
                    in: NSRect(x: payloadX, y: bottom.minY, width: bottom.maxX - payloadX, height: height))
    }
}

/// Draws one line's pieces, each centred vertically in the rectangle it is given.
@MainActor
private struct Pen {
    let scale: CGFloat
    /// On a focused table's selection every colour gives way to the selection's ink.
    let emphasized: Bool

    private static let leading = paragraph(.left)
    private static let trailing = paragraph(.right)

    private static func paragraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        return style
    }

    private func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

    func width(_ string: String, font: NSFont) -> CGFloat {
        ceil(NSAttributedString(string: string, attributes: [.font: font]).size().width)
    }

    func text(_ string: String, font: NSFont, color: NSColor = Theme.Native.ink, in rect: NSRect, trailing: Bool = false) {
        guard rect.width > 0 else { return }
        let height = CellArt.lineHeight(font)
        let line = NSAttributedString(string: string, attributes: [
            .font: font, .foregroundColor: emphasized ? Theme.Native.onSelection : color,
            .paragraphStyle: trailing ? Self.trailing : Self.leading])
        line.draw(with: NSRect(x: snap(rect.minX), y: snap(rect.midY - height / 2), width: rect.width, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    func direction(sent: Bool, in rect: NSRect) {
        guard rect.width > 0 else { return }
        var x = rect.minX
        if let image = CellArt.symbol(sent ? "arrow.up.right" : "arrow.down.left", size: 11, weight: .semibold) {
            CellArt.tinted(image, color: emphasized ? Theme.Native.onSelection : Theme.Native.ink,
                           in: NSRect(x: snap(x), y: snap(rect.midY - image.size.height / 2),
                                      width: image.size.width, height: image.size.height), scale: scale)
            x += image.size.width + 5
        }
        text(sent ? "Sent" : "Received", font: Theme.Native.control,
             in: NSRect(x: x, y: rect.minY, width: rect.maxX - x, height: rect.height))
    }

    /// The payload's start, then the flag beside it. The flag keeps its width and the payload truncates.
    func payload(_ string: String, flag: String?, spacing: CGFloat, in rect: NSRect) {
        guard rect.width > 0 else { return }
        guard let flag else {
            text(string, font: Theme.Native.meta, in: rect)
            return
        }
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let chipWidth = width(flag, font: font) + 8
        let textWidth = min(width(string, font: Theme.Native.meta), max(0, rect.width - chipWidth - spacing))
        text(string, font: Theme.Native.meta, in: NSRect(x: rect.minX, y: rect.minY, width: textWidth, height: rect.height))
        let height = CellArt.lineHeight(font)
        let chip = NSRect(x: snap(rect.minX + textWidth + spacing), y: snap(rect.midY - height / 2), width: chipWidth, height: height)
        (emphasized ? Theme.Native.selectionBadgeFill : Theme.Palette.controlFill.nsColor).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 3, yRadius: 3).fill()
        text(flag, font: font, in: chip.insetBy(dx: 4, dy: 0))
    }
}
