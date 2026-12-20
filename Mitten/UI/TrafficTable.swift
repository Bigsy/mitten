import AppKit
import SwiftUI

/// One application belongs to the window. The table consumes its optional reveal without changing focus.
@MainActor
final class SavedFilterReveal {
    private(set) var applicationID: UUID?
    private var row: ResponseReference?
    private var navigationRevision: UUID?

    // Views create one as a default argument, outside the main actor; it starts empty.
    nonisolated init() {}

    func apply(_ query: String, to store: FlowStore) {
        guard query != store.filter else {
            cancel(for: store.filterApplication.id)
            return
        }
        row = nil
        if store.selectedWasExcluded, let id = store.selectedID, store.flows[id] != nil,
           let presentation = store.presentationID {
            row = ResponseReference(presentationID: presentation, flowID: id)
        }
        navigationRevision = store.explicitNavigationRevision
        store.setFilter(query)
        applicationID = store.filterApplication.id
    }

    func pendingRow(in store: FlowStore) -> String? {
        guard let row, applicationID == store.filterApplication.id,
              row.presentationID == store.presentationID, row.flowID == store.selectedID,
              store.filterApplication.selectionRevision == store.selectionRevision,
              navigationRevision == store.explicitNavigationRevision else { return nil }
        return row.flowID
    }

    func cancel(for applicationID: UUID) {
        if applicationID == self.applicationID { row = nil }
    }
}

struct TrafficTable: View {
    let store: FlowStore
    var paused: [String: PausePhase] = [:]
    var customColumns: [TrafficCustomColumn] = []
    var columnLayout = TrafficColumnLayout()
    var editColumn: ((TrafficCustomColumn?) -> Void)?
    var removeColumns: ((UUID?) -> Void)?
    var viewportHeight: CGFloat? = nil
    var savedFilterReveal: SavedFilterReveal? = nil
    var responseActions: ((ResponseReference) -> Set<ResponseBaselineAction>)?
    var performResponseAction: ((ResponseBaselineAction, ResponseReference) -> Void)?
    var inspectionActions: ((ResponseReference) -> [TrafficScope.Kind])?
    var inspectHTTPS: ((TrafficScope.Kind, ResponseReference) -> Void)?
    var canCreateRewrite: ((ResponseReference) -> Bool)?
    var createRewrite: ((ResponseReference) -> Void)?
    var canCreateSimulation: ((ResponseReference) -> Bool)?
    var createSimulation: ((ResponseReference) -> Void)?
    /// False while the window cannot be seen. The table then keeps the rows it last showed, and catches up when
    /// the window can be seen again instead of inserting and laying out rows nobody sees.
    var live = true
    @State private var sort = TrafficTableSort.arrival
    @State private var shown = ShownRows()

    /// What the table last showed. Not observed: a hidden table reads it instead of the store.
    private final class ShownRows {
        var rows: [TrafficRow]?
        var sort: TrafficTableSort?
        var columns: [TrafficCustomColumn] = []
        var headerRevision: UInt64?
    }

    static func restoreFocus(in window: NSWindow) {
        if let table = window.contentView?.firstDescendant(RequestTableView.self) {
            window.makeFirstResponder(table)
        }
    }

    var body: some View {
        let active = customColumns.first { $0.identifier.rawValue == sort.key }
        let effectiveSort = sort.column == .header && active == nil ? TrafficTableSort.arrival : sort
        let sortedRows = rows(sortedBy: effectiveSort, active: active)
        NativeTrafficTable(store: store, rows: sortedRows, sort: effectiveSort, setSort: { sort = $0 },
                           paused: paused, selection: store.tableSelection?.id, showingWebSocket: store.tableSelection?.hasWebSocket == true,
                           showingResponseStream: store.tableSelection?.hasResponseStream == true, retainedSelection: store.selectedID, selectionRevision: store.selectionRevision,
                           selectedMembership: store.selectedMembership, filterApplication: store.filterApplication,
                           awaitingContentResults: store.awaitingContentResults,
                           explicitNavigationRevision: store.explicitNavigationRevision,
                           viewportHeight: viewportHeight, savedFilterReveal: savedFilterReveal,
                           presentationID: store.presentationID, baselineID: store.responseBaseline.reference?.flowID,
                           customColumns: customColumns, columnLayout: columnLayout,
                           editColumn: editColumn, removeColumns: removeColumns,
                           headerRevision: customColumns.isEmpty ? nil : headerRevision,
                           copySelectedURL: { store.selected?.copyableURL },
                           responseActions: responseActions, performResponseAction: performResponseAction,
                           inspectionActions: inspectionActions, inspectHTTPS: inspectHTTPS,
                           canCreateRewrite: canCreateRewrite, createRewrite: createRewrite,
                           canCreateSimulation: canCreateSimulation, createSimulation: createSimulation) { id in
            if id != store.selected?.id { store.selectedID = id }
        }
        .onChange(of: customColumns) {
            if sort != effectiveSort { sort = effectiveSort }
        }
    }

    /// The store's rows, sorted. While the table is not live it neither reads them nor sorts them again, so
    /// new traffic does not update it, unless the sort or custom columns changed.
    private func rows(sortedBy sort: TrafficTableSort, active: TrafficCustomColumn?) -> [TrafficRow] {
        store.columnValues.configure(customColumns, sorting: active)
        if !live, let rows = shown.rows, shown.sort == sort, shown.columns == customColumns { return rows }
        let rows = sort.sorted(store.visibleRows) { id in
            active.map { store.columnValues.value(for: $0, id: id, store: store) }
        }
        shown.rows = rows
        shown.sort = sort
        shown.columns = customColumns
        return rows
    }

    private var headerRevision: UInt64 {
        if !live, let revision = shown.headerRevision { return revision }
        let revision = store.headerSnapshotRevision &+ store.columnValues.revision
        shown.headerRevision = revision
        return revision
    }
}

private struct NativeTrafficTable: NSViewRepresentable {
    let store: FlowStore
    let rows: [TrafficRow]
    let sort: TrafficTableSort
    let setSort: (TrafficTableSort) -> Void
    let paused: [String: PausePhase]
    let selection: String?
    let showingWebSocket: Bool
    let showingResponseStream: Bool
    let retainedSelection: String?
    let selectionRevision: UUID
    let selectedMembership: FlowStore.SelectionMembership
    let filterApplication: FlowStore.FilterApplication
    let awaitingContentResults: Bool
    let explicitNavigationRevision: UUID
    let viewportHeight: CGFloat?
    let savedFilterReveal: SavedFilterReveal?
    let presentationID: String?
    let baselineID: String?
    let customColumns: [TrafficCustomColumn]
    let columnLayout: TrafficColumnLayout
    let editColumn: ((TrafficCustomColumn?) -> Void)?
    let removeColumns: ((UUID?) -> Void)?
    let headerRevision: UInt64?
    let copySelectedURL: () -> String?
    let responseActions: ((ResponseReference) -> Set<ResponseBaselineAction>)?
    let performResponseAction: ((ResponseBaselineAction, ResponseReference) -> Void)?
    let inspectionActions: ((ResponseReference) -> [TrafficScope.Kind])?
    let inspectHTTPS: ((TrafficScope.Kind, ResponseReference) -> Void)?
    let canCreateRewrite: ((ResponseReference) -> Bool)?
    let createRewrite: ((ResponseReference) -> Void)?
    let canCreateSimulation: ((ResponseReference) -> Bool)?
    let createSimulation: ((ResponseReference) -> Void)?
    let select: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> TrafficScrollView {
        let scroll = TrafficScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(named: "TrafficCanvas") ?? .controlBackgroundColor

        let table = RequestTableView()
        table.style = .inset
        table.backgroundColor = scroll.backgroundColor
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 3, height: 0)
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = !columnLayout.isHidden(.url)
            && columnLayout.width(for: TrafficTableSort.Column.url.identifier) == nil
            ? .uniformColumnAutoresizingStyle : .noColumnAutoresizing
        table.setAccessibilityLabel("Traffic requests")
        for kind in TrafficTableSort.Column.builtIn {
            let column = NSTableColumn(identifier: kind.identifier)
            column.title = kind.rawValue
            column.isHidden = columnLayout.isHidden(kind)
            if kind == .arrival { column.headerToolTip = "Arrival order" }
            configureWidth(column, for: kind)
            table.addTableColumn(column)
        }
        table.sortDescriptors = [NSSortDescriptor(key: sort.key, ascending: sort.ascending)]
        let header = RequestTableHeaderView(frame: table.headerView?.frame ?? .zero)
        header.didResize = { [weak coordinator = context.coordinator] column in
            coordinator?.parent.columnLayout.save(column)
        }
        header.columnMenu = { [weak coordinator = context.coordinator, weak table] in
            guard let table else { return nil }
            return coordinator?.columnMenu(for: table)
        }
        table.headerView = header
        scroll.hasHorizontalScroller = needsHorizontalScroll(table)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.copySelectedURL = { [weak coordinator = context.coordinator] in
            if let url = coordinator?.parent.copySelectedURL() { copyURL(url) }
        }
        table.responseMenu = { [weak coordinator = context.coordinator] row in coordinator?.responseMenu(for: row) }
        table.userScrolled = { [weak coordinator = context.coordinator] in coordinator?.userScrolled() }
        table.userScrollFinished = { [weak coordinator = context.coordinator, weak scroll] in
            if let scroll { coordinator?.recordScrollPosition(in: scroll) }
        }
        scroll.userScrolled = table.userScrolled
        scroll.didLayout = { [weak coordinator = context.coordinator, weak scroll] in
            if let scroll { coordinator?.scheduleSavedFilterReveal(in: scroll) }
        }
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.userScrolled),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.userDidScroll(_:)),
                                               name: NSScrollView.didLiveScrollNotification, object: scroll)
        scroll.documentView = table
        table.updateHeaderBackground()
        return scroll
    }

    func updateNSView(_ scroll: TrafficScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(self, table: table, scroll: scroll)
    }

    /// The table takes the size it is offered. Without this SwiftUI measures the scroll view through
    /// Auto Layout, visiting every row view, each time the window lays out.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TrafficScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    private func configureWidth(_ column: NSTableColumn, for kind: TrafficTableSort.Column) {
        let preferred = columnLayout.width(for: column.identifier)
        column.minWidth = kind.widths.minimum
        column.maxWidth = kind == .url ? 10_000 : 1_024
        column.width = min(max(preferred ?? kind.widths.initial, column.minWidth), column.maxWidth)
        column.resizingMask = .userResizingMask
        column.sortDescriptorPrototype = NSSortDescriptor(key: column.identifier.rawValue, ascending: true)
        if kind == .url, preferred == nil {
            column.resizingMask.insert(.autoresizingMask)
        }
    }

    private func needsHorizontalScroll(_ table: NSTableView) -> Bool {
        table.tableColumns.contains {
            guard !$0.isHidden, let kind = $0.kind else { return false }
            return !TrafficTableSort.Column.standard.contains(kind) || columnLayout.width(for: $0.identifier) != nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private struct ResponseMenuChoice {
            let action: ResponseBaselineAction
            let row: ResponseReference
        }

        var parent: NativeTrafficTable
        var rows: [TrafficRow] = []
        private var updating = false
        private var installed = false
        private var initialSelection: (selection: UUID, filter: UUID)?
        private var revealScheduled = false
        private var followsNewest = true

        init(_ parent: NativeTrafficTable) { self.parent = parent }

        func update(_ next: NativeTrafficTable, table: NSTableView, scroll: TrafficScrollView) {
            let previous = parent
            let sortChanged = previous.sort != next.sort
            let oldRows = rows
            let sharedCount = min(oldRows.count, next.rows.count)
            let matchingPrefix = (0..<sharedCount).first { oldRows[$0].id != next.rows[$0].id } ?? sharedCount
            let sameOrder = matchingPrefix == oldRows.count && matchingPrefix == next.rows.count
            let headerChanged = previous.customColumns != next.customColumns
            let headerNeedsRefresh = headerChanged || previous.headerRevision != next.headerRevision ||
                previous.presentationID != next.presentationID
            // Measure against the old document before AppKit applies the new rows.
            let visible = scroll.documentVisibleRect
            let wasFollowing = followsNewest || scroll.isAtBottom
            let sameView = previous.presentationID == next.presentationID &&
                previous.filterApplication.id == next.filterApplication.id &&
                !previous.awaitingContentResults && !next.awaitingContentResults
            let arrivalOrder = next.sort == .arrival
            let followNewest = arrivalOrder && wasFollowing && (sameView || !installed) &&
                (oldRows.last?.id != next.rows.last?.id || previous.viewportHeight != next.viewportHeight)
            let sliding = !sameOrder && sameView && arrivalOrder && !sortChanged
                ? slidingRowChanges(from: oldRows, to: next.rows, after: matchingPrefix) : nil
            let newIDSet = sameOrder || sliding != nil ? Set<String>() : Set(next.rows.lazy.map(\.id))
            let readingAnchor = arrivalOrder && sameView && !sortChanged && !wasFollowing && !sameOrder
                ? anchorReadingPosition(in: table, visible: visible, rowCount: oldRows.count) { index in
                    if let sliding { return !sliding.removed.contains(index) }
                    return newIDSet.contains(oldRows[index].id)
                } : nil
            updating = true
            defer { updating = false }
            // An empty table draws no zebra stripes, so its empty state sits on a clean surface.
            let striped = !next.rows.isEmpty
            if table.usesAlternatingRowBackgroundColors != striped { table.usesAlternatingRowBackgroundColors = striped }
            rows = next.rows
            parent = next
            if let sliding {
                updateRows(in: table, removing: IndexSet(integersIn: sliding.removed),
                           inserting: IndexSet(integersIn: sliding.added))
            } else if !sameOrder {
                let oldIDSet = Set(oldRows.lazy.map(\.id))
                let oldSurvivors = oldRows.lazy.map(\.id).filter(newIDSet.contains)
                let newSurvivors = next.rows.lazy.map(\.id).filter(oldIDSet.contains)
                if oldSurvivors.elementsEqual(newSurvivors) {
                    let removed = IndexSet(oldRows.indices.lazy.filter { !newIDSet.contains(oldRows[$0].id) })
                    let added = IndexSet(next.rows.indices.lazy.filter { !oldIDSet.contains(next.rows[$0].id) })
                    updateRows(in: table, removing: removed, inserting: added)
                } else {
                    table.reloadData()
                }
            }
            if headerChanged || (!installed && !next.customColumns.isEmpty) {
                updateCustomColumns(in: table, scroll: scroll)
            }
            if table.sortDescriptors.count != 1 || table.sortDescriptors.first?.key != next.sort.key
                || table.sortDescriptors.first?.ascending != next.sort.ascending {
                table.sortDescriptors = [NSSortDescriptor(key: next.sort.key, ascending: next.sort.ascending)]
            }
            let selectedRow = next.selection.flatMap { id in
                let index = table.selectedRow
                if rows.indices.contains(index), rows[index].id == id { return index }
                return rows.firstIndex { $0.id == id }
            }
            if table.selectedRow != (selectedRow ?? -1) {
                table.selectRowIndexes(selectedRow.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
            }
            // Update the visible cells in place. Reused cells get current data from the delegate.
            table.enumerateAvailableRowViews { _, index in
                guard self.rows.indices.contains(index) else { return }
                let row = self.rows[index]
                let old = sameOrder ? oldRows[index] : nil
                let selected = row.id == next.selection
                let baselineChanged = (row.id == previous.baselineID) != (row.id == next.baselineID)
                let rowChanged = old != row || previous.paused[row.id] != next.paused[row.id] ||
                    (row.id == previous.selection) != selected || baselineChanged
                guard rowChanged || headerNeedsRefresh else { return }
                for (indexOfColumn, column) in table.tableColumns.enumerated() {
                    guard rowChanged || column.kind == .header,
                          let cell = table.view(atColumn: indexOfColumn, row: index, makeIfNecessary: false) as? TrafficCell else { continue }
                    self.configure(cell, column: column, row: row)
                }
            }
            let firstLayout = !installed
            if firstLayout, next.retainedSelection != nil {
                initialSelection = (next.selectionRevision, next.filterApplication.id)
            }
            installed = true
            let newPresentationSelection = initialSelection?.selection == next.selectionRevision &&
                initialSelection?.filter == next.filterApplication.id
            if next.selection != nil || next.selectedMembership != .pending || !newPresentationSelection {
                initialSelection = nil
            }
            let changedSelection = previous.selectionRevision != next.selectionRevision && previous.selection != next.selection
            // Opening a transcript can shrink the table after AppKit scrolls the selected row into view.
            // For a stream, defer the reveal even if the viewport has not yet caught up to the new split.
            let openedSocket = next.showingWebSocket && !previous.showingWebSocket &&
                next.viewportHeight.map { $0 < (previous.viewportHeight ?? $0) } == true
            let openedStream = next.showingResponseStream && (!previous.showingResponseStream || firstLayout)
            if openedSocket || openedStream, let id = next.selection, selectedRow != nil {
                let revision = next.selectionRevision
                DispatchQueue.main.async { [weak self, weak scroll, weak table] in
                    guard let self, let scroll, let table, self.parent.selectionRevision == revision,
                          self.parent.selection == id, self.rows.indices.contains(table.selectedRow),
                          self.rows[table.selectedRow].id == id else { return }
                    scroll.window?.contentView?.layoutSubtreeIfNeeded()
                    table.scrollRowToVisible(table.selectedRow)
                    self.followsNewest = scroll.isAtBottom
                }
            }
            let explicitNavigation = previous.explicitNavigationRevision != next.explicitNavigationRevision
            let filter = next.filterApplication
            let savedApplication = next.savedFilterReveal?.applicationID == filter.id
            let restoredByFilter = !savedApplication && previous.selection != next.selection && filter.membership == .included &&
                filter.selectionRevision == next.selectionRevision &&
                (previous.filterApplication.id != filter.id || previous.filterApplication.membership == .pending)
            if let selectedRow, (newPresentationSelection && !savedApplication) || changedSelection || explicitNavigation
                || restoredByFilter || sortChanged {
                table.scrollRowToVisible(selectedRow)
                followsNewest = scroll.isAtBottom
            } else if sortChanged, !rows.isEmpty {
                table.scrollRowToVisible(0)
                followsNewest = scroll.isAtBottom
            } else if followNewest, !rows.isEmpty {
                scrollVertically(by: scroll.bottomOffset, in: scroll)
                followsNewest = true
            } else if let readingAnchor {
                let index: Int?
                if let sliding {
                    index = readingAnchor.index >= sliding.removed.upperBound
                        ? readingAnchor.index - sliding.removed.count : readingAnchor.index
                } else {
                    index = rows.firstIndex { $0.id == oldRows[readingAnchor.index].id }
                }
                if let index {
                    let target = table.rect(ofRow: index).minY - readingAnchor.offset
                    scrollVertically(by: target - scroll.documentVisibleRect.minY, in: scroll)
                }
            } else if !sameView {
                followsNewest = scroll.isAtBottom
            }
            if filter.membership == .excluded {
                next.savedFilterReveal?.cancel(for: filter.id)
            } else {
                scheduleSavedFilterReveal(in: scroll)
            }
        }

        private func slidingRowChanges(from oldRows: [TrafficRow], to newRows: [TrafficRow], after prefix: Int)
            -> (removed: Range<Int>, added: Range<Int>)? {
            if prefix == oldRows.count || prefix == newRows.count {
                return (prefix..<oldRows.count, prefix..<newRows.count)
            }
            // A retained selection can stay ahead of the evicted block. The rest of the old
            // rows must match the next slice in order, before any newly appended rows.
            guard let survivor = oldRows[prefix...].firstIndex(where: { $0.id == newRows[prefix].id }),
                  oldRows.count - survivor <= newRows.count - prefix else { return nil }
            let addedStart = prefix + (oldRows.count - survivor)
            guard oldRows[survivor...].lazy.map(\.id).elementsEqual(newRows[prefix..<addedStart].lazy.map(\.id)) else {
                return nil
            }
            let removed = prefix..<survivor
            let added = addedStart..<newRows.count
            // A discarded flow can reappear with the same ID. That moves a surviving ID in
            // the general diff, so it cannot be treated as an eviction and append here.
            let removedIDs = Set(oldRows[removed].lazy.map(\.id))
            guard !newRows[added].contains(where: { removedIDs.contains($0.id) }) else { return nil }
            return (removed, added)
        }

        private func updateRows(in table: NSTableView, removing removed: IndexSet, inserting added: IndexSet) {
            table.beginUpdates()
            table.removeRows(at: removed)
            table.insertRows(at: added)
            table.endUpdates()
        }

        private func anchorReadingPosition(in table: NSTableView, visible: CGRect, rowCount: Int,
                                           survives: (Int) -> Bool) -> (index: Int, offset: CGFloat)? {
            let range = table.rows(in: visible)
            guard range.location < rowCount else { return nil }
            let limit = min(NSMaxRange(range), rowCount)
            if let index = (range.location..<limit).first(where: survives) {
                return (index, table.rect(ofRow: index).minY - visible.minY)
            }
            return (limit..<rowCount).first(where: survives).map { ($0, 0) }
        }

        private func scrollVertically(by delta: CGFloat, in scroll: NSScrollView) {
            guard delta != 0 else { return }
            let clip = scroll.contentView
            let proposed = clip.bounds.offsetBy(dx: 0, dy: delta)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            scroll.reflectScrolledClipView(clip)
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = tableView.tableColumn(withIdentifier: .init(key))?.kind else { return }
            parent.setSort(TrafficTableSort(column: column, ascending: descriptor.ascending,
                                            customKey: column == .header ? key : nil))
        }

        @objc func userScrolled() {
            parent.savedFilterReveal?.cancel(for: parent.store.filterApplication.id)
        }

        @objc func userDidScroll(_ notification: Notification) {
            userScrolled()
            if let scroll = notification.object as? TrafficScrollView { recordScrollPosition(in: scroll) }
        }

        func recordScrollPosition(in scroll: TrafficScrollView) {
            if !updating { followsNewest = scroll.isAtBottom }
        }

        func scheduleSavedFilterReveal(in scroll: TrafficScrollView) {
            guard !revealScheduled, parent.filterApplication.membership == .included,
                  parent.selectedMembership == .included,
                  parent.savedFilterReveal?.pendingRow(in: parent.store) != nil else { return }
            revealScheduled = true
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self else { return }
                defer { self.revealScheduled = false }
                guard let scroll, let window = scroll.window else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                self.revealSavedSelection(in: scroll)
            }
        }

        private func revealSavedSelection(in scroll: TrafficScrollView) {
            let store = parent.store
            let application = store.filterApplication
            guard let reveal = parent.savedFilterReveal, let id = reveal.pendingRow(in: store),
                  parent.filterApplication.id == application.id, application.membership == .included,
                  store.selectedMembership == .included, parent.selection == id,
                  let expectedHeight = parent.viewportHeight, abs(scroll.frame.height - expectedHeight) <= 1,
                  let table = scroll.documentView as? NSTableView else { return }
            guard let index = rows.firstIndex(where: { $0.id == id }), table.selectedRow == index else { return }
            reveal.cancel(for: application.id)
            let row = table.rect(ofRow: index)
            let visible = scroll.documentVisibleRect
            let headerBottom = table.headerView.map { table.convert($0.bounds, from: $0).maxY } ?? visible.minY
            let top = max(visible.minY, headerBottom)
            let delta: CGFloat
            if row.minY < top { delta = row.minY - top }
            else if row.maxY > visible.maxY { delta = row.maxY - visible.maxY }
            else { return }
            scrollVertically(by: delta, in: scroll)
            followsNewest = scroll.isAtBottom
        }

        private func updateCustomColumns(in table: NSTableView, scroll: NSScrollView) {
            let origin = scroll.contentView.bounds.origin
            let keep = Set(parent.customColumns.map(\.identifier))
            for column in table.tableColumns where column.kind == .header && !keep.contains(column.identifier) {
                parent.columnLayout.forgetWidth(column.identifier)
                table.removeTableColumn(column)
            }
            for (offset, setting) in parent.customColumns.enumerated() {
                let existing = table.tableColumn(withIdentifier: setting.identifier)
                let column = existing ?? NSTableColumn(identifier: setting.identifier)
                column.title = setting.title
                column.headerToolTip = setting.detail
                if existing == nil {
                    parent.configureWidth(column, for: .header)
                    table.addTableColumn(column)
                }
                let index = table.column(withIdentifier: setting.identifier)
                if index != 3 + offset { table.moveColumn(index, toColumn: 3 + offset) }
            }
            fitColumns(in: table)
            let x = scroll.hasHorizontalScroller ? origin.x : 0
            scroll.contentView.scroll(to: CGPoint(x: x, y: origin.y))
            scroll.reflectScrolledClipView(scroll.contentView)
            table.headerView?.needsDisplay = true
        }

        func columnMenu(for table: NSTableView) -> NSMenu {
            let menu = NSMenu(title: "Columns")
            menu.autoenablesItems = false
            for kind in TrafficTableSort.Column.builtIn {
                guard let column = table.tableColumn(withIdentifier: kind.identifier) else { continue }
                if kind == TrafficTableSort.Column.extra.first { menu.addItem(.separator()) }
                let title = kind == .arrival ? "# (Arrival Order)" : kind.rawValue
                let item = NSMenuItem(title: title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column
                item.state = column.isHidden ? .off : .on
                item.isEnabled = column.isHidden || parent.columnLayout.visibleCount > 1
                menu.addItem(item)
            }
            if parent.editColumn != nil || parent.removeColumns != nil {
                menu.addItem(.separator())
                if parent.editColumn != nil {
                    let add = menu.addItem(withTitle: "Add Custom Column…", action: #selector(editColumn(_:)), keyEquivalent: "")
                    add.target = self
                    add.isEnabled = parent.customColumns.count < TrafficHeaderColumnPreference.limit
                }
                for (index, column) in parent.customColumns.enumerated() {
                    let title = String(column.title.prefix(48)) + (column.title.count > 48 ? "…" : "")
                    let item = menu.addItem(withTitle: "\(index + 1). \(title)", action: nil, keyEquivalent: "")
                    item.toolTip = column.detail
                    let actions = NSMenu(title: title)
                    if parent.editColumn != nil {
                        let edit = actions.addItem(withTitle: "Edit Column…", action: #selector(editColumn(_:)), keyEquivalent: "")
                        edit.target = self
                        edit.representedObject = column
                    }
                    if parent.removeColumns != nil {
                        let remove = actions.addItem(withTitle: "Remove Column", action: #selector(removeColumn(_:)), keyEquivalent: "")
                        remove.target = self
                        remove.representedObject = column
                    }
                    item.submenu = actions
                }
            }
            menu.addItem(.separator())
            let reset = menu.addItem(withTitle: "Reset Columns", action: #selector(resetColumns(_:)), keyEquivalent: "")
            reset.target = self
            reset.representedObject = table
            reset.isEnabled = parent.columnLayout.hasChanges || parent.sort != .arrival
                || (!parent.customColumns.isEmpty && parent.removeColumns != nil)
            return menu
        }

        @objc private func toggleColumn(_ sender: NSMenuItem) {
            guard let column = sender.representedObject as? NSTableColumn, let table = column.tableView,
                  let kind = column.kind else { return }
            parent.columnLayout.toggle(kind)
            column.isHidden = parent.columnLayout.isHidden(kind)
            fitColumns(in: table)
            if column.isHidden, parent.sort.column == kind { parent.setSort(.arrival) }
        }

        @objc private func editColumn(_ item: NSMenuItem) {
            parent.editColumn?(item.representedObject as? TrafficCustomColumn)
        }

        @objc private func removeColumn(_ item: NSMenuItem) {
            guard let setting = item.representedObject as? TrafficCustomColumn else { return }
            parent.removeColumns?(setting.id)
        }

        @objc private func resetColumns(_ sender: NSMenuItem) {
            guard let table = sender.representedObject as? NSTableView else { return }
            parent.columnLayout.reset()
            for column in table.tableColumns {
                guard let kind = column.kind else { continue }
                column.isHidden = kind != .header && parent.columnLayout.isHidden(kind)
                parent.configureWidth(column, for: kind)
            }
            fitColumns(in: table)
            parent.setSort(.arrival)
            if !parent.customColumns.isEmpty { parent.removeColumns?(nil) }
        }

        private func fitColumns(in table: NSTableView) {
            guard let scroll = table.enclosingScrollView else { return }
            let origin = scroll.contentView.bounds.origin
            if !parent.needsHorizontalScroll(table) { scroll.contentView.scroll(to: CGPoint(x: 0, y: origin.y)) }
            scroll.hasHorizontalScroller = parent.needsHorizontalScroll(table)
            let url = table.tableColumn(withIdentifier: TrafficTableSort.Column.url.identifier)
            let stretchURL = url?.isHidden == false && url?.resizingMask.contains(.autoresizingMask) == true
            table.columnAutoresizingStyle = stretchURL ? .uniformColumnAutoresizingStyle : .noColumnAutoresizing
            table.tile()
            scroll.tile()
            if stretchURL { table.sizeToFit() }
        }

        func responseMenu(for row: Int) -> NSMenu? {
            guard rows.indices.contains(row), let presentationID = parent.presentationID else { return nil }
            let reference = ResponseReference(presentationID: presentationID, flowID: rows[row].id)
            let enabled = parent.responseActions?(reference)
            let menu = NSMenu()
            menu.autoenablesItems = false
            for kind in parent.inspectionActions?(reference) ?? [] {
                let title = kind == .app ? "Inspect HTTPS for This App…" : "Inspect HTTPS for This Domain…"
                let item = NSMenuItem(title: title, action: #selector(performInspection(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = InspectionMenuChoice(kind: kind, row: reference)
                menu.addItem(item)
            }
            if parent.canCreateRewrite?(reference) == true {
                let item = NSMenuItem(title: "Create Rewrite Rule…", action: #selector(createRewrite(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = reference
                menu.addItem(item)
            }
            if parent.canCreateSimulation?(reference) == true {
                let item = NSMenuItem(title: "Simulate Network…", action: #selector(createSimulation(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = reference
                menu.addItem(item)
            }
            if let enabled {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                for action in ResponseBaselineAction.allCases {
                    let item = NSMenuItem(title: action.title, action: #selector(performResponseAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = ResponseMenuChoice(action: action, row: reference)
                    item.isEnabled = enabled.contains(action)
                    menu.addItem(item)
                }
            }
            return menu.items.isEmpty ? nil : menu
        }

        private struct InspectionMenuChoice {
            let kind: TrafficScope.Kind
            let row: ResponseReference
        }

        @objc private func performInspection(_ sender: NSMenuItem) {
            guard let choice = sender.representedObject as? InspectionMenuChoice else { return }
            parent.inspectHTTPS?(choice.kind, choice.row)
        }

        @objc private func performResponseAction(_ sender: NSMenuItem) {
            guard let choice = sender.representedObject as? ResponseMenuChoice else { return }
            parent.performResponseAction?(choice.action, choice.row)
        }

        @objc private func createRewrite(_ sender: NSMenuItem) {
            guard let reference = sender.representedObject as? ResponseReference else { return }
            parent.createRewrite?(reference)
        }

        @objc private func createSimulation(_ sender: NSMenuItem) {
            guard let reference = sender.representedObject as? ResponseReference else { return }
            parent.createSimulation?(reference)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            parent.select(rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil)
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? TrafficCell ?? TrafficCell()
            cell.identifier = column.identifier
            configure(cell, column: column, row: rows[row])
            return cell
        }

        private func configure(_ cell: TrafficCell, column: NSTableColumn, row: TrafficRow) {
            let selected = row.id == parent.selection
            guard let kind = column.kind else { return }
            if kind == .header {
                guard let setting = parent.customColumns.first(where: { $0.identifier == column.identifier }) else { return }
                let value = parent.store.columnValues.value(for: setting, id: row.id, store: parent.store)
                let title = setting.label.isEmpty ? setting.detail : setting.title + " · " + setting.detail
                let content = HeaderTrafficCellContent(title: title, value: value, selected: selected)
                cell.setContent(.header(content))
            } else {
                cell.setContent(.builtIn(BuiltInTrafficCellContent(row: row, column: kind, selected: selected,
                                              paused: parent.paused[row.id], baseline: row.id == parent.baselineID)))
            }
        }
    }
}

private final class RequestTableHeaderView: NSTableHeaderView {
    var didResize: ((NSTableColumn) -> Void)?
    var columnMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? { columnMenu?() }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let tableView, let scroll = tableView.enclosingScrollView, tableView.allowsColumnResizing,
              let index = tableView.tableColumns.indices.first(where: {
                  !tableView.tableColumns[$0].isHidden && abs(point.x - headerRect(ofColumn: $0).maxX) <= 5
              }) else {
            super.mouseDown(with: event)
            return
        }
        let column = tableView.tableColumns[index]
        let previousWidth = column.width
        let resizingMask = column.resizingMask
        let autoresizingStyle = tableView.columnAutoresizingStyle
        let hadScroller = scroll.hasHorizontalScroller
        // Hold the width of a manually sized URL column when the viewport changes.
        if resizingMask.contains(.autoresizingMask) {
            column.resizingMask.remove(.autoresizingMask)
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
        }
        scroll.hasHorizontalScroller = true
        super.mouseDown(with: event)
        if column.width != previousWidth {
            didResize?(column)
        } else {
            column.resizingMask = resizingMask
            tableView.columnAutoresizingStyle = autoresizingStyle
            scroll.hasHorizontalScroller = hadScroller
        }
    }
}

private final class TrafficScrollView: NSScrollView {
    var userScrolled: (() -> Void)?
    var didLayout: (() -> Void)?

    var bottomOffset: CGFloat {
        guard let documentView else { return 0 }
        var proposed = contentView.bounds
        proposed.origin.y = documentView.frame.maxY
        return contentView.constrainBoundsRect(proposed).minY - contentView.bounds.minY
    }

    var isAtBottom: Bool { bottomOffset <= 1 }

    override func scrollWheel(with event: NSEvent) {
        userScrolled?()
        super.scrollWheel(with: event)
    }

    override func layout() {
        super.layout()
        didLayout?()
    }
}

private final class RequestTableView: NSTableView {
    var copySelectedURL: (() -> Void)?
    var responseMenu: ((Int) -> NSMenu?)?
    var userScrolled: (() -> Void)?
    var userScrollFinished: (() -> Void)?

    @objc func copy(_ sender: Any?) { copySelectedURL?() }

    override func keyDown(with event: NSEvent) {
        let scrollKeys = [NSPageUpFunctionKey, NSPageDownFunctionKey, NSHomeFunctionKey, NSEndFunctionKey]
        let scrolls = event.charactersIgnoringModifiers?.unicodeScalars.first.map { scrollKeys.contains(Int($0.value)) } ?? false
        if scrolls { userScrolled?() }
        super.keyDown(with: event)
        if scrolls { userScrollFinished?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        switch event.type {
        case .rightMouseDown, .rightMouseUp, .leftMouseDown, .leftMouseUp, .otherMouseDown, .otherMouseUp:
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point),
                  headerView.map({ $0.bounds.contains($0.convert(point, from: self)) }) != true else { return nil }
            return responseMenu?(row(at: point))
        default:
            return responseMenu?(selectedRow)
        }
    }

    override func showContextMenuForSelection(_ sender: Any?) {
        if !showSelectedResponseMenu() { super.showContextMenuForSelection(sender) }
    }

    override func accessibilityPerformShowMenu() -> Bool { showSelectedResponseMenu() }

    private func showSelectedResponseMenu() -> Bool {
        guard selectedRow >= 0, let menu = responseMenu?(selectedRow) else { return false }
        userScrolled?()
        scrollRowToVisible(selectedRow)
        userScrollFinished?()
        let row = rect(ofRow: selectedRow)
        menu.popUp(positioning: nil, at: CGPoint(x: visibleRect.minX + 16, y: row.maxY), in: self)
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHeaderBackground()
    }

    func updateHeaderBackground() {
        guard let headerView else { return }
        // Keep the header opaque while the inset table scrolls underneath it.
        headerView.wantsLayer = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            headerView.layer?.backgroundColor = backgroundColor.cgColor
        }
    }
}
