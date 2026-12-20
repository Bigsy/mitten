import Foundation
import Observation

@MainActor
@Observable
final class FlowStore {
    @ObservationIgnored weak var connectionTest: ClientConnectionTest?
    @ObservationIgnored weak var cliObserver: CLIInspector?
    #if DEBUG
    @ObservationIgnored var busyDiagnosticProbe: BusyPreview.ApplyProbe?
    #endif
    private(set) var cliContentRevision = UUID()
    private(set) var openedFileName: String?
    private(set) var sessionID: String?
    var presentationID: String? {
        didSet {
            if presentationID != oldValue {
                dismissValueTrace()
                if sessionID == nil { stoppedContentChangedForCLI() }
                connectionTest?.cancel()
                cliObserver?.revoke()
                selectedWasExcluded = false
                resetResponseBaseline()
            }
        }
    }
    private(set) var target: TargetLabel? {
        didSet {
            if target != oldValue {
                metadataFilterMembership.removeAll(keepingCapacity: true)
                rowChanges.all = true
            }
        }
    }
    /// A capture of every app has no target: "All Apps".
    private(set) var captureTitle: String?
    @ObservationIgnored private(set) var order: [String] = []
    @ObservationIgnored private var canSearchOrderByStart = true
    @ObservationIgnored private(set) var flows: [String: TrafficFlow] = [:]
    /// Exact retained replay count; ordinary captures need no replay-link scan during eviction.
    @ObservationIgnored private var replayCount = 0
    @ObservationIgnored var rows: [String: TrafficRow] = [:]
    @ObservationIgnored private var nextArrival = 1
    @ObservationIgnored let columnValues = TrafficColumnValues()
    var headerSnapshotRevision: UInt64 = 0
    var retainedCount = 0 {
        didSet {
            if hasRows != (retainedCount > 0) { hasRows = retainedCount > 0 }
            totalsChanged()
        }
    }
    var visibleRows: [TrafficRow] = [] {
        didSet {
            if visibleCount != visibleRows.count {
                visibleCount = visibleRows.count
                totalsChanged()
            }
            if hasVisibleRows != !visibleRows.isEmpty { hasVisibleRows = !visibleRows.isEmpty }
        }
    }
    /// What changed in the retained rows since `visibleRows` was built. While a filter or scope hides rows,
    /// a batch that touches none of the shown ones leaves the array alone, so the table has nothing to update.
    struct RowChanges {
        var touched: [String] = []
        var removed: [String] = []
        /// Rows, order or membership changed wholesale: rebuild.
        var all = true
    }
    @ObservationIgnored var rowChanges = RowChanges()
    /// The IDs in `visibleRows` while filtering by metadata, scope or full body.
    @ObservationIgnored var shownIDs = Set<String>()

    /// Running totals for chrome that only reports them: the sidebar footer and the scope bar. They are published
    /// a few times a second while they keep changing, because each new count makes SwiftUI measure and lay
    /// out the window again. The properties they come from are always exact.
    struct Totals: Equatable {
        var retained = 0
        var summary = ""
        var evicted = 0
        var released = 0
    }
    private(set) var totals = Totals()
    /// The sidebar's apps and domains in display order, published with the totals. They change only when a
    /// scope is added or removed, so the sidebar list is rebuilt then and not for every new count.
    struct SidebarScopes: Equatable {
        var apps: [TrafficScope] = []
        var domains: [TrafficScope] = []

        // Scopes compare by identity. A scope removed and added again within one publication can change its title.
        static func == (lhs: Self, rhs: Self) -> Bool {
            same(lhs.apps, rhs.apps) && same(lhs.domains, rhs.domains)
        }

        private static func same(_ lhs: [TrafficScope], _ rhs: [TrafficScope]) -> Bool {
            lhs.elementsEqual(rhs) { $0 == $1 && $0.title == $1.title }
        }
    }
    private(set) var sidebarScopes = SidebarScopes()
    /// Each scope's request count, published with the totals. Only the sidebar's count labels read it, so a new
    /// count redraws those labels rather than the sidebar list.
    private(set) var scopeTallies: [TrafficScope: Int] = [:]
    static let totalsInterval: Duration = .milliseconds(250)
    // The event socket usually delivers every 50 ms. Give an active stream time to deliver again.
    private static let totalsQuietInterval: Duration = .milliseconds(100)
    @ObservationIgnored private var totalsPublished = ContinuousClock.now - totalsInterval
    @ObservationIgnored private var totalsQuietUntil = ContinuousClock.now
    @ObservationIgnored private var totalsFlush: Task<Void, Never>?
    /// False while no part of the window can be seen. Totals then wait, and are published once it can be.
    @ObservationIgnored private(set) var presentationVisible = true
    @ObservationIgnored private var totalsWaiting = false
    private var totalsDue: ContinuousClock.Instant { totalsPublished + Self.totalsInterval }
    private var totalsFlushDeadline: ContinuousClock.Instant { max(totalsDue, totalsQuietUntil) }

    /// A single pending flush handles direct changes and the last change before traffic goes quiet.
    private func totalsChanged() {
        guard presentationVisible else {
            totalsWaiting = true
            return
        }
        guard totalsFlush == nil else { return }
        totalsFlush = Task { @MainActor [weak self] in
            while !Task.isCancelled, let deadline = self?.totalsFlushDeadline {
                if ContinuousClock.now >= deadline {
                    self?.publishTotals()
                    return
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
            }
        }
    }

    private func publishTotals() {
        totalsFlush?.cancel()
        totalsFlush = nil
        totalsWaiting = false
        totalsPublished = .now
        let next = Totals(retained: retainedCount, summary: countSummary, evicted: evicted, released: released)
        if next != totals { totals = next }
        let scopes = SidebarScopes(apps: appEntries.map(\.scope), domains: domainEntries.map(\.scope))
        if scopes != sidebarScopes { sidebarScopes = scopes }
        var tallies: [TrafficScope: Int] = [:]
        tallies.reserveCapacity(appEntries.count + domainEntries.count)
        for entry in appEntries { tallies[entry.scope] = entry.count }
        for entry in domainEntries { tallies[entry.scope] = entry.count }
        if tallies != scopeTallies { scopeTallies = tallies }
    }

    /// The window reports whether any of it can be seen. While it cannot, totals wait instead of laying out
    /// chrome nobody sees; they are published as soon as it can be seen again.
    func setPresentationVisible(_ visible: Bool) {
        guard presentationVisible != visible else { return }
        presentationVisible = visible
        if !visible {
            if totalsFlush != nil { totalsWaiting = true }
            totalsFlush?.cancel()
            totalsFlush = nil
        } else if totalsWaiting {
            publishTotals()
        }
    }

    // Emptiness and the shown count are observed on their own. The window, toolbar and menus only ask
    // whether there are rows, so they are rebuilt when that answer changes and not for every batch.
    private(set) var hasRows = false
    private(set) var hasVisibleRows = false
    private(set) var visibleCount = 0
    // The traffic table only needs the highlighted row and the inspector layout.
    // Publishing a new transcript must not trigger a sort and diff of up to 5,000 rows.
    struct TableSelection: Equatable {
        let id: String
        let hasWebSocket: Bool
        let hasResponseStream: Bool
        let canCompareExchange: Bool
    }

    private(set) var tableSelection: TableSelection?
    private(set) var selected: TrafficFlow? {
        didSet { refreshTableSelection() }
    }
    private(set) var selectedOriginal: TrafficFlow?
    private(set) var mountedInspectorFlow: TrafficFlow? {
        didSet {
            // A pending content search hides the row but keeps its inspector mounted.
            let socket = mountedInspectorFlow?.webSocket != nil
            if mountedWebSocket != socket { mountedWebSocket = socket }
            refreshStreamLayout()
        }
    }
    private(set) var mountedWebSocket = false
    private(set) var mountedResponseStream = false
    var responseBaseline: ResponseBaseline = .none
    var valueTrace: ValueTraceSession?
    var baselineComparison: BaselineComparison?
    private(set) var malformed = 0
    private(set) var evicted = 0 { didSet { totalsChanged() } }
    private(set) var released = 0 { didSet { totalsChanged() } }
    private(set) var diagnostics: [String: Int] = [:]
    private(set) var latestTLSHost: String?
    private(set) var latestTLSFailure: String?
    @ObservationIgnored private(set) var previewBytes = 0
    /// Retained rows with nonempty regular previews; spent rows need no flow reload during release.
    @ObservationIgnored private var previewIDs = Set<String>()
    /// Bytes of stream previews, counted apart from `previewBytes` (see `applyPreview`).
    @ObservationIgnored private(set) var streamPreviewBytes = 0
    @ObservationIgnored private var streamHistories: [String: StreamHistory] = [:]
    @ObservationIgnored private(set) var streamWindowBytes = 0
    struct StreamSelection: Equatable {
        let flowID: String
        let history: StreamHistory
    }
    private(set) var mountedStream: StreamSelection?
    @ObservationIgnored private var webSocketBytes = 0
    @ObservationIgnored private var webSocketMessages = 0
    @ObservationIgnored private(set) var urlBytes = 0
    @ObservationIgnored private var ruleEvictions: RuleEvictions
    /// The presentation's spool directory, when the engine keeps complete bodies.
    @ObservationIgnored private(set) var bodies: BodySpool?
    @ObservationIgnored var replayBodies: BodySpool?
    private final class SettledCaptureSpool {
        let spool: BodySpool
        var count = 0

        init(_ spool: BodySpool) { self.spool = spool }
    }
    /// Across policy recovery, retained bodies stay with the spool that received them.
    @ObservationIgnored private var settledCaptureSpools: [String: SettledCaptureSpool] = [:]
    @ObservationIgnored private var settledBodyAvailability: [String: CompleteBodies] = [:]
    @ObservationIgnored var replayGeneration = UUID()
    #if DEBUG
    @ObservationIgnored var bodyReplacementPreparedForTesting: (() -> Void)?
    #endif
    enum BodyRetirement {
        case removing
        case failed(POSIXError, DispatchTime)
        case retrying(POSIXError)
        case unlinked(Set<BodyInode>)
    }

    struct RetiringBody {
        let spool: BodySpool
        var bytes: Int
        let evicted: Bool
        var exportBytes = 0
        var state = BodyRetirement.removing
    }

    @ObservationIgnored var retiringBodies: [BodyFileName: RetiringBody] = [:]
    @ObservationIgnored private var retiringBytes = 0
    @ObservationIgnored private var retiringExportBytes = 0
    @ObservationIgnored var overlap: BodyFileName?
    @ObservationIgnored private var detachedCaptureSpools: [String: BodySpool] = [:]
    #if DEBUG
    @ObservationIgnored private var busyPreviewWriters: Set<String> = []
    #endif
    private struct SpoolInventory {
        enum Kind {
            case unreferenced(keeping: Set<String>)
            case discard
        }

        let id = UUID()
        let spool: BodySpool
        let kind: Kind
        let capture: Bool
        var failure: (error: POSIXError, failedAt: DispatchTime)?
    }

    @ObservationIgnored private var inventories: [UUID: SpoolInventory] = [:]
    var checkingCaptureFiles: Bool { !detachedCaptureSpools.isEmpty || inventories.values.contains(where: \.capture) }
    @ObservationIgnored private var failedDirectories: [String: (spool: BodySpool, error: POSIXError, failedAt: DispatchTime)] = [:]
    @ObservationIgnored private var retryScheduled = false
    @ObservationIgnored private var outgoingRecheckScheduled = false
    @ObservationIgnored var deadlineTimer: DispatchSourceTimer?

    struct OutgoingReplayBody {
        let bytes: Int
        let body: Data?
        let reader: BodyReader?
        let coding: String?
        let deadline: DispatchTime
    }

    struct ReplayJob {
        var task: URLSessionTask?
        var writer: Task<Void, Never>?
        var requestBudget = 0
        var responseBudget: Int
        var outgoing: OutgoingReplayBody?
        var cancelled = false

        var budget: Int { requestBudget + responseBudget }
    }

    @ObservationIgnored var replayJobs: [String: ReplayJob] = [:]
    var reservedReplayBytes: Int { replayJobs.values.reduce(retiringBytes - replacementOverlapBytes) { $0 + $1.budget } }
    var replacementOverlapBytes: Int { overlap.flatMap { retiringBodies[$0]?.bytes } ?? 0 }
    private(set) var completeBodies = CompleteBodies.none
    /// Bytes on disk for retained, unreleased complete bodies.
    @ObservationIgnored private(set) var storedBytes = 0
    @ObservationIgnored private(set) var releasedBodies = 0
    /// Flows with a complete body on disk, so releasing over the limit skips the rest cheaply.
    @ObservationIgnored private(set) var storedIDs = Set<String>()
    var query = TrafficQuery("")
    // Metadata and scope predicates only need to run again for changed flows or a changed filter.
    @ObservationIgnored var metadataFilterMembership: [String: Bool] = [:]
    @ObservationIgnored var contentMatches = Set<String>()
    @ObservationIgnored var bodySearchResults: [String: FullBodySearch.Result] = [:]
    @ObservationIgnored var pendingCoverage = BodySearchCoverage()
    var bodySearchCoverage = BodySearchCoverage()
    private(set) var selectedBodyMatch: FullBodySearch.Result?
    @ObservationIgnored var contentChanges = Set<String>()
    @ObservationIgnored var pendingContentIDs = Set<String>()
    @ObservationIgnored var contentSearch: Task<Void, Never>?
    @ObservationIgnored var revealAfterContentSearch: String?
    #if DEBUG
    @ObservationIgnored var contentSearchCheckpointForTesting: (@Sendable (String) async -> Void)?
    var contentSearchTaskForTesting: Task<Void, Never>? { contentSearch }
    #endif
    var searchingContent = false { didSet { totalsChanged() } }
    var awaitingContentResults = false { didSet { totalsChanged() } }
    var filter = ""
    var scope = TrafficScope.all {
        didSet {
            if scope != oldValue {
                selectedWasExcluded = false
                metadataFilterMembership.removeAll(keepingCapacity: true)
                rowChanges.all = true
            }
        }
    }
    var filterApplication = FilterApplication(selectionRevision: nil, membership: .excluded)
    var explicitNavigationRevision = UUID()
    private(set) var appEntries: [TrafficScopeEntry] = [] { didSet { totalsChanged() } }
    private(set) var domainEntries: [TrafficScopeEntry] = [] { didSet { totalsChanged() } }
    @ObservationIgnored private var scopeCounts: [TrafficScope: Int] = [:]
    @ObservationIgnored private var orderedScopes: [TrafficScope] = []
    @ObservationIgnored private var scopesChanged = false
    var selectedID: String? {
        didSet {
            if oldValue != selectedID {
                valueTrace?.clearDestination()
                selectionRevision = UUID()
                selectedWasExcluded = false
            }
            refreshSelection()
        }
    }
    private(set) var selectionRevision = UUID()
    // A pending search keeps the last verified membership for this selection and scope.
    @ObservationIgnored private(set) var selectedWasExcluded = false

    enum SelectionMembership { case pending, included, excluded }

    struct FilterApplication {
        let id = UUID()
        let selectionRevision: UUID?
        fileprivate(set) var membership: SelectionMembership
    }

    var selectedMembership: SelectionMembership {
        guard let selectedID, let flow = flows[selectedID], matchesScopeAndSource(flow) else { return .excluded }
        if query.hasContent && contentMembershipPending(selectedID) { return .pending }
        return tableSelection == nil ? .excluded : .included
    }

    struct NoteTarget: Equatable {
        fileprivate let presentationID: String
        let flowID: String
        fileprivate let selectionRevision: UUID
    }

    private var editingNote: NoteTarget?

    var savedCLIWorkIsIdle: Bool { editingNote == nil && replayJobs.isEmpty }

    enum NoteError: LocalizedError {
        case expired, tooLong

        var errorDescription: String? {
            switch self {
            case .expired: "The capture or selected row changed. Your draft was discarded."
            case .tooLong: "Use up to 2 KiB of UTF-8 text (\(TrafficFlow.noteByteLimit) bytes)."
            }
        }
    }

    func noteTarget(for id: String) -> NoteTarget? {
        guard let presentationID, let selected, selected.id == id, !selected.importedFromHAR else { return nil }
        return NoteTarget(presentationID: presentationID, flowID: id, selectionRevision: selectionRevision)
    }

    /// The result stays valid when a filter only hides the selection.
    func canApplyNote(to target: NoteTarget) -> Bool {
        target.presentationID == presentationID && target.selectionRevision == selectionRevision &&
            target.flowID == selectedID && flows[target.flowID]?.importedFromHAR == false
    }

    func beginNoteEditing(_ target: NoteTarget) -> Bool {
        guard editingNote == nil, canApplyNote(to: target) else { return false }
        editingNote = target
        if sessionID == nil { stoppedContentChangedForCLI() }
        return true
    }

    func endNoteEditing(_ target: NoteTarget) {
        if editingNote == target { editingNote = nil }
    }

    func applyNote(_ text: String, to target: NoteTarget) throws {
        guard canApplyNote(to: target), var flow = flows[target.flowID] else { throw NoteError.expired }
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard (note?.utf8.count ?? 0) <= TrafficFlow.noteByteLimit else { throw NoteError.tooLong }
        flow.note = note
        flows[flow.id] = flow
        updateRow(for: flow)
        refreshRows()
        refreshSelection()
        if sessionID == nil { stoppedContentChangedForCLI() }
    }

    var canReplaceForCLI: Bool {
        guard openedFileName == nil, sessionID == nil, target == nil, editingNote == nil, replayJobs.isEmpty else { return false }
        if presentationID == nil { return captureTitle == nil && order.isEmpty }
        guard captureTitle == Self.allAppsTitle else { return false }
        return !order.contains { id in
            guard let flow = flows[id] else { return true }
            return flow.isLocallySent || flow.note != nil
        }
    }

    private func stoppedContentChangedForCLI() {
        cliContentRevision = UUID()
        cliObserver?.stoppedContentChanged()
    }

    /// "40 requests", or "12 of 40 shown" while a scope or filter hides some.
    var countSummary: String {
        let retained = retainedCount.formatted()
        if awaitingContentResults { return "Searching \(retained) requests…" }
        let count = visibleCount == retainedCount ? "\(retained) requests" : "\(visibleCount.formatted()) of \(retained) shown"
        return searchingContent ? "\(count) · Searching…" : count
    }

    var canExportFilteredRows: Bool { !awaitingContentResults && hasVisibleRows }

    let rowLimit: Int
    let previewLimit: Int
    let urlLimit: Int
    let storedLimit: Int
    let streamPreviewLimit: Int
    let streamWindowLimit: Int
    let replacementOverlapLimit: Int
    let outgoingWait: DispatchTimeInterval
    let localBodySpoolRoot: URL
    nonisolated static let defaultStreamPreviewLimit = 4 * 1024 * 1024
    nonisolated static let defaultStreamWindowLimit = 4 * 1024 * 1024

    deinit {
        contentSearch?.cancel()
        totalsFlush?.cancel()
    }

    // Allow space for rendered text and syntax runs in the two selected panes.
    init(rowLimit: Int = CaptureFile.rowLimit, ruleEvictionLimit: Int = CaptureFile.rowLimit,
         previewLimit: Int = CaptureFile.previewLimit,
         urlLimit: Int = CaptureFile.urlLimit, storedLimit: Int = BodySpoolPolicy.current.sessionLimit,
         streamPreviewLimit: Int = FlowStore.defaultStreamPreviewLimit,
         streamWindowLimit: Int = FlowStore.defaultStreamWindowLimit,
         replacementOverlapLimit: Int = BodySpoolPolicy.current.replacementOverlapLimit,
         outgoingWait: DispatchTimeInterval = .seconds(2), replaySpoolRoot: URL = BodySpoolPolicy.root) {
        self.rowLimit = rowLimit
        ruleEvictions = RuleEvictions(limit: ruleEvictionLimit)
        self.previewLimit = previewLimit
        self.urlLimit = urlLimit
        self.storedLimit = storedLimit
        self.streamPreviewLimit = streamPreviewLimit
        self.streamWindowLimit = max(0, streamWindowLimit)
        self.replacementOverlapLimit = min(replacementOverlapLimit, BodySpoolPolicy.current.replacementOverlapLimit)
        self.outgoingWait = outgoingWait
        localBodySpoolRoot = replaySpoolRoot
    }

    func refreshSelection() {
        cliObserver?.offers.contentChanged()
        refreshResponseBaseline()
        let retained = selectedID.flatMap { flows[$0] }
        let snapshot = retained.flatMap { flow in
            let visible = query.hasContent ? contentMatches.contains(flow.id) : matches(flow)
            return visible ? flow : nil
        }
        if selectionChanged(from: selected, to: snapshot) { selected = snapshot }
        let bodyMatch = snapshot.flatMap { bodySearchResults[$0.id] }
        if bodyMatch != selectedBodyMatch { selectedBodyMatch = bodyMatch }
        let membership = selectedMembership
        if membership != .pending {
            selectedWasExcluded = membership == .excluded
            // A verified miss ends this application's navigation even if live traffic matches later.
            if filterApplication.selectionRevision == selectionRevision,
               filterApplication.membership != .excluded, filterApplication.membership != membership {
                filterApplication.membership = membership
            }
        }
        // The linked response can finish or lose its body while the selected replay stays unchanged.
        let original = snapshot?.replayOf.flatMap { flows[$0] }
        if selectionChanged(from: selectedOriginal, to: original) { selectedOriginal = original }

        // The table hides unverified rows. Keep the same inspector mounted until this row has an answer.
        if let snapshot {
            if selectionChanged(from: mountedInspectorFlow, to: snapshot) { mountedInspectorFlow = snapshot }
        } else if let mounted = mountedInspectorFlow,
                  retained.map({ $0.id == mounted.id && matchesScopeAndSource($0) && contentMembershipPending($0.id) }) != true {
            mountedInspectorFlow = nil
        }
        refreshStreamSelection()
    }

    private func selectionChanged(from previous: TrafficFlow?, to current: TrafficFlow?) -> Bool {
        if var before = previous, var after = current, before.webSocket != nil || after.webSocket != nil {
            // Selection is reset between presentations. Within one row the revision
            // accounts for every mutation of its append-only transcript.
            guard before.id == after.id, before.webSocket?.revision == after.webSocket?.revision else { return true }
            before.webSocket = nil
            after.webSocket = nil
            if before != after { return true }
        } else if previous != current { return true }
        // The linked replay comparison needs the captured spelling even when Swift considers
        // the strings canonically equal. Avoid scanning shared headers for unrelated deliveries.
        if let previous, let current,
           !RequestComparison.sameText(previous.method, current.method) ||
           !RequestComparison.sameText(previous.url, current.url) ||
           !RequestComparison.sameHeaders(previous.request.headers, current.request.headers) { return true }
        guard let before = previous?.note, let after = current?.note else { return false }
        return !before.utf8.elementsEqual(after.utf8)
    }

    private func updateRow(for flow: TrafficFlow) {
        let arrival: Int
        if let existing = rows[flow.id] {
            arrival = existing.arrival
        } else {
            arrival = nextArrival
            nextArrival += 1
        }
        rows[flow.id] = TrafficRow(flow, target: target, arrival: arrival)
        rowChanges.touched.append(flow.id)
    }

    /// Starts a presentation for a live capture. `bodies` is its spool when the engine keeps complete
    /// bodies; `completeBodies` says whether that was expected and unavailable.
    func begin(_ id: String, bodies: BodySpool? = nil,
               completeBodies: CompleteBodies? = nil, rowsBeforeSetup: Set<String>? = nil, continuingCapture: Bool = false,
               preserveView: Bool = false) {
        let previousFilter = filter
        let previousScope = scope
        let previousSelection = selectedID
        if sessionID != id { ruleEvictions.removeAll() }
        if !continuingCapture || presentationID != id { resetResponseBaseline() }
        if continuingCapture {
            endWebSockets()
            refreshWebSocketSelection()
            retainSettledCaptureBodies()
        } else if let rowsBeforeSetup { replaceWithSetupRequests(rowsBeforeSetup: rowsBeforeSetup) }
        else { reset() }
        sessionID = id
        presentationID = id
        target = nil
        captureTitle = Self.allAppsTitle
        self.bodies = bodies
        self.completeBodies = completeBodies ?? (bodies == nil ? .none : .kept)
        if preserveView {
            scope = previousScope
            setFilter(previousFilter)
            selectedID = previousSelection.flatMap { flows[$0] == nil ? nil : $0 }
        } else if query.hasContent {
            refilter()
        }
    }

    static let allAppsTitle = "All Apps"

    private func replaceWithSetupRequests(rowsBeforeSetup: Set<String>) {
        // A composition-only window already belongs to this startup. Over an older capture or
        // file, only compositions added after Start belong to the incoming run.
        let composeOnly = openedFileName == nil && sessionID == nil && captureTitle == nil && target == nil
        let sentDuringSetup = Set(order.filter { id in
            flows[id]?.isLocallySent == true && (composeOnly || !rowsBeforeSetup.contains(id))
        })
        guard !sentDuringSetup.isEmpty else { reset(); return }

        // Adopt the new rows in place so pending sends and the local spool survive the transition.
        // A replay also needs its original from the previous capture.
        let keptIDs = sentDuringSetup.union(sentDuringSetup.compactMap { flows[$0]?.replayOf })
        detachBodies(waitingForEngine: false)
        for id in order where !keptIDs.contains(id) { removeFlow(id) }
        order.removeAll { !keptIDs.contains($0) }
        rowChanges.all = true
        endWebSockets()
        openedFileName = nil
        if !composeOnly { resetCounters() }
        if selectedID.map(keptIDs.contains) != true { selectedID = order.last }
        refreshScopes()
        setFilter(composeOnly ? filter : "")
    }

    func reset() {
        dismissValueTrace()
        if sessionID == nil { stoppedContentChangedForCLI() }
        resetResponseBaseline()
        editingNote = nil
        replayGeneration = UUID()
        cancelReplays()
        deadlineTimer?.cancel()
        deadlineTimer = nil
        if let replayBodies {
            retireRetainedBodies(in: replayBodies)
            discardSpool(replayBodies)
        }
        detachBodies(waitingForEngine: false)
        replayBodies = nil
        openedFileName = nil
        sessionID = nil
        ruleEvictions.removeAll()
        presentationID = nil
        target = nil
        captureTitle = nil
        order.removeAll(keepingCapacity: true)
        rowChanges.all = true
        canSearchOrderByStart = true
        columnValues.clear()
        headerSnapshotRevision &+= 1
        flows.removeAll(keepingCapacity: true)
        replayCount = 0
        settledBodyAvailability.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        nextArrival = 1
        selectedID = nil
        appEntries = []
        domainEntries = []
        scopeCounts.removeAll(keepingCapacity: true)
        orderedScopes.removeAll(keepingCapacity: true)
        scopesChanged = false
        setFilter("")
        resetCounters()
        previewBytes = 0
        previewIDs.removeAll()
        streamPreviewBytes = 0
        streamHistories.removeAll()
        streamWindowBytes = 0
        mountedStream = nil
        webSocketBytes = 0
        webSocketMessages = 0
        urlBytes = 0
        completeBodies = .none
        storedBytes = 0
        storedIDs.removeAll()
    }

    /// The counts and diagnostics a fresh capture starts without.
    private func resetCounters() {
        malformed = 0
        evicted = 0
        released = 0
        diagnostics = [:]
        latestTLSHost = nil
        latestTLSFailure = nil
        releasedBodies = 0
    }

    /// Quit: delete the presentation's complete bodies before the process exits.
    func discardBodiesNow() {
        dismissValueTrace()
        if sessionID == nil { stoppedContentChangedForCLI() }
        replayGeneration = UUID()
        cancelReplays()
        let spools = [replayBodies, bodies].compactMap { $0 } + detachedCaptureSpools.values
            + settledCaptureSpools.values.map(\.spool)
            + inventories.values.map(\.spool) + failedDirectories.values.map(\.spool) + retiringBodies.values.map(\.spool)
        replayBodies = nil
        bodies = nil
        settledCaptureSpools.removeAll()
        BodySpool.discardAll(Dictionary(grouping: spools, by: \.id).values.compactMap(\.first), by: .now() + .seconds(2))
        refreshResponseBaseline()
    }

    /// A closing window can clear rows while its engine still owns the capture spool.
    func detachBodies(waitingForEngine: Bool) {
        defer { refreshResponseBaseline() }
        for id in Array(settledCaptureSpools.keys) { releaseStored(id) }
        guard let bodies else { return }
        clearCaptureBodies(in: bodies)
        self.bodies = nil
        var writerOwnsSpool = waitingForEngine
        #if DEBUG
        if let presentationID, busyPreviewWriters.contains(presentationID) { writerOwnsSpool = true }
        #endif
        if writerOwnsSpool, let presentationID {
            detachedCaptureSpools[presentationID] = bodies
        } else {
            discardSpool(bodies, capture: true)
        }
    }

    func discardDetachedBodies(_ session: String) {
        if let spool = detachedCaptureSpools.removeValue(forKey: session) { discardSpool(spool, capture: true) }
    }

    #if DEBUG
    func beginBusyPreviewWrites(_ id: String) {
        busyPreviewWriters.insert(id)
    }

    func finishBusyPreviewWrites(_ id: String) {
        busyPreviewWriters.remove(id)
        discardDetachedBodies(id)
    }
    #endif

    /// After the engine has exited: delete files that no `stored` record describes, such as bodies
    /// still being written at Stop. Rows keep the bodies they have.
    func settleBodies(_ session: String) {
        guard presentationID == session, sessionID == nil, let bodies else { return }
        var kept = Set<String>()
        for id in storedIDs {
            guard let flow = flows[id], bodySpool(for: flow) === bodies else { continue }
            for (side, message) in [("request", flow.request), ("response", flow.response)] where message.stored?.onDisk == true {
                kept.insert("\(flow.id).\(side)")
            }
        }
        inventorySpool(SpoolInventory(spool: bodies, kind: .unreferenced(keeping: kept), capture: true))
    }

    func restore(_ file: CaptureFile, name: String) throws {
        guard file.version == CaptureFile.previewVersion else { throw CaptureFileError.version(file.version) }
        try restore(CaptureFile.Imported(capture: file), name: name)
    }

    func restore(_ imported: CaptureFile.Imported, name: String) throws {
        let file = imported.capture
        try file.validate(rowLimit: rowLimit, previewLimit: previewLimit, urlLimit: urlLimit,
                          streamPreviewLimit: streamPreviewLimit)
        try prepareBodyReplacement(stagedBytes: imported.storedBytes)
        reset()
        presentationID = imported.spool?.id ?? UUID().uuidString
        openedFileName = name
        target = file.target
        captureTitle = file.target == nil ? file.title : nil
        evicted = file.evicted
        released = file.released
        completeBodies = file.version == CaptureFile.bodyVersion ? .kept : .none
        // Capture files can retain an order other than chronological order.
        canSearchOrderByStart = false
        let settled = imported.spool.map(SettledCaptureSpool.init)
        for var flow in file.flows {
            if flow.isPending { flow.interrupted = true }
            flow.webSocket?.end()
            if file.version == CaptureFile.previewVersion { flow.dropBodyEvidence() }
            for (_, path) in Self.sides where flow[keyPath: path].stored?.released == true {
                releasedBodies += 1
            }
            if let settled, storedSize(flow) > 0 {
                settledCaptureSpools[flow.id] = settled
                settledBodyAvailability[flow.id] = .kept
                settled.count += 1
                storedIDs.insert(flow.id)
            }
            flow.domainScope = TrafficScope.domain(flow.url)
            flow.appScope = (flow.appScope ?? target.map(TrafficScope.app))?.withIconPath(from: target ?? flow.origin)
            order.append(flow.id)
            rowChanges.all = true
            flows[flow.id] = flow
            if flow.replayOf != nil { replayCount += 1 }
            updateRow(for: flow)
            previewBytes += size(flow)
            if size(flow) > 0 { previewIDs.insert(flow.id) }
            streamPreviewBytes += flow.streamPreviewSize
            webSocketBytes += flow.webSocket?.payloadBytes ?? 0
            webSocketMessages += flow.webSocket?.messages.count ?? 0
            urlBytes += flow.url?.utf8.count ?? 0
            adjustScope(flow.appScope, by: 1)
            adjustScope(flow.domainScope, by: 1)
        }
        storedBytes = imported.storedBytes
        scope = file.scope.restored
        refreshScopes()
        setFilter(file.filter)
        selectedID = file.selectedID
    }

    func waitForCaptureInventories() async throws {
        let pending = inventories.values.filter { $0.capture && $0.failure == nil }
        let spools = Dictionary(grouping: pending, by: { $0.spool.id }).values.compactMap { $0.first?.spool }
        for spool in spools {
            try Task.checkCancellation()
            try await spool.waitForPendingCleanup()
        }
    }

    private func prepareBodyReplacement(stagedBytes: Int) throws {
        guard stagedBytes > 0 else { return }
        // The old presentation and the independently bounded staging spool already coexist.
        // Reset schedules retirement of the old bodies. Existing unrelated charges and
        // pins that survive unlink must fit alongside the incoming bodies.
        var available = storedLimit - reservedReplayBytes - replacementOverlapBytes
        guard !checkingCaptureFiles, stagedBytes <= available else { throw CaptureFileError.bodyBudget }
        let current = [bodies, replayBodies].compactMap { $0 } + settledCaptureSpools.values.map(\.spool)
        let spools = Dictionary(grouping: current, by: \.id).values.compactMap(\.first)
        for spool in spools {
            for (name, bytes) in spool.prepareForReplacement() {
                let tracked = retiringBodies[BodyFileName(spoolID: spool.id, name: name)]?.bytes ?? 0
                available -= max(0, bytes - tracked)
            }
        }
        let admitted = stagedBytes <= available
        defer {
            for spool in spools { spool.finishReplacement(committing: admitted) }
        }
        #if DEBUG
        bodyReplacementPreparedForTesting?()
        #endif
        guard admitted else { throw CaptureFileError.bodyBudget }
    }

    func apply(_ frames: [EventFrame], from id: String, allowsRuleDecisions: Bool = true) {
        guard sessionID == id else {
            if let spool = detachedCaptureSpools[id] {
                for case .event(let event) in frames where event.sessionID == id && event.type == .stored {
                    for record in event.bodies ?? [] where record.bytes > 0 {
                        trackRetirement(record.name, bytes: record.diskBytes, in: spool)
                    }
                }
            }
            return
        }
        #if DEBUG
        let diagnosticStart = busyDiagnosticProbe?.clock()
        let diagnosticCounts = (evicted, released, releasedBodies)
        busyDiagnosticProbe?.phases.applications += 1
        #endif
        var rowsChanged = false
        var headersChanged = false
        var webSocketsChanged = false
        var streamsChanged = false
        var onlyTranscripts = !frames.isEmpty
        for frame in frames {
            switch frame {
            case .invalid:
                onlyTranscripts = false
                malformed += 1
                connectionTest?.observation?.lostInput()
                cliObserver?.noteInputLoss()
            case .event(var event):
                if event.type == .websocketControl { continue }
                if event.type == .websocket {
                    if event.sessionID == id, let flowID = event.flowID, let message = event.webSocket,
                       applyWebSocket(message, to: flowID) {
                        webSocketsChanged = true
                        // Truncated headers can omit the Upgrade field. Once the engine confirms
                        // the protocol, re-evaluate this row once, never for subsequent messages.
                        if message.kind == .open && query.protocolFilter != nil {
                            invalidateContentMatch(flowID)
                            onlyTranscripts = false
                        }
                    }
                    continue
                }
                guard event.sessionID == id else { continue }
                if let window = event.streamWindow {
                    guard event.type == .preview else { continue }
                    if let flowID = event.flowID, applyStreamWindow(window, to: flowID) { streamsChanged = true }
                    // The separate byte window never enters ordinary preview or CLI processing.
                    event.streamWindow = nil
                    if event.request?.body == nil, event.response?.body == nil { continue }
                }
                if let terminal = event.streamEnd {
                    guard event.type == .response || event.type == .error else { continue }
                    if let flowID = event.flowID, finishStream(terminal, to: flowID) { streamsChanged = true }
                    event.streamEnd = nil
                }
                onlyTranscripts = false
                if !allowsRuleDecisions {
                    event.ruleDecision = nil
                    event.anyAppSimulationEligible = nil
                }
                event.request?.dropBodyEvidence()
                event.response?.dropBodyEvidence()
                if event.type == .diagnostic {
                    let category = event.category ?? "unknown"
                    diagnostics[category, default: 0] += 1
                    if category == "clientTLS" || category == "serverTLS" {
                        latestTLSHost = event.host
                        latestTLSFailure = category
                        cliObserver?.noteTLSFailure(category, host: event.host)
                    }
                    if category == "spoolDiscarded" { forgetStoredBodies() }
                    if category == "oversizedSnapshot" {
                        connectionTest?.observation?.lostInput()
                        cliObserver?.noteInputLoss()
                    }
                } else if event.type == .stored {
                    if let bodies {
                        for record in event.bodies ?? [] {
                            if completeBodies == .kept {
                                if storeCapture(record, in: bodies) { rowsChanged = true }
                            }
                            else if record.bytes > 0 { retireFile(record.name, bytes: record.diskBytes, in: bodies) }
                        }
                    } else {
                        malformed += 1
                    }
                } else if event.type == .preview, let flowID = event.flowID {
                    applyPreview(event, id: flowID)
                } else if event.type == .paused || event.type == .released {
                    if let flowID = event.flowID, var flow = flows[flowID],
                       event.observedRuleDecision != nil, !ruleEvictions.contains(flowID), flow.recordRuleDecision(event) {
                        flows[flowID] = flow
                        updateRow(for: flow)
                        rowsChanged = true
                    }
                } else if let flowID = event.flowID, [.request, .response, .error].contains(event.type) {
                    // A body-only upload completion or a decision alone cannot admit an exchange.
                    let uploadCompletion = event.type == .request && event.request?.body != nil
                    let carriesDecision = event.ruleDecision != nil
                    if event.observedRuleDecision != nil, ruleEvictions.contains(flowID) {
                        guard flows[flowID] != nil else { continue }
                        // An ordinary full snapshot may have recreated the row under the existing policy.
                        event.ruleDecision = nil
                    }
                    if flows[flowID] == nil {
                        if carriesDecision {
                            guard event.method?.isEmpty == false, event.url?.isEmpty == false else { continue }
                        }
                        if uploadCompletion, event.method == nil, event.url == nil,
                           event.started == nil, event.origin == nil, event.request?.headers == nil { continue }
                    }
                    let change = upsert(event, id: flowID)
                    if change.row { rowsChanged = true }
                    if change.headers { headersChanged = true }
                } else if let flowID = event.flowID, event.type == .tunnel {
                    // Only `open` creates a tunnel row. Later events apply only to a row still retained,
                    // so one evicted long ago, or opened while paused, never reappears.
                    if event.state == "discard" {
                        if flows[flowID]?.tunnel != nil {
                            order.removeAll { $0 == flowID }
                            removeFlow(flowID)
                            if selectedID == flowID { selectedID = nil }
                            rowsChanged = true
                        }
                    } else if event.state == "open" || flows[flowID]?.tunnel != nil {
                        if upsert(event, id: flowID).row { rowsChanged = true }
                    }
                }
            }
        }
        #if DEBUG
        busyDiagnosticProbe?.finish(\.ingestion, from: diagnosticStart)
        #endif
        let previousCount = order.count
        if !onlyTranscripts { enforceLimits() }
        if webSocketsChanged { enforceWebSocketLimits() }
        if streamsChanged { enforceStreamWindowLimit() }
        #if DEBUG
        let refreshStart = busyDiagnosticProbe?.clock()
        #endif
        if !onlyTranscripts {
            if rowsChanged || previousCount != order.count { refreshScopes() }
            if rowsChanged || previousCount != order.count || !contentChanges.isEmpty { refreshRows() }
            refreshSelection()
            if headersChanged { headerSnapshotRevision &+= 1 }
            startOutgoingWriters()
        }
        if webSocketsChanged { refreshWebSocketSelection() }
        if streamsChanged { refreshStreamSelection() }
        #if DEBUG
        busyDiagnosticProbe?.finish(\.refresh, from: refreshStart)
        busyDiagnosticProbe?.phases.evictedRows += evicted - diagnosticCounts.0
        busyDiagnosticProbe?.phases.previewReleases += released - diagnosticCounts.1
        busyDiagnosticProbe?.phases.bodyReleases += releasedBodies - diagnosticCounts.2
        #endif
        // Publish with the delivery when due. Only let the pending task publish after deliveries stop.
        let now = ContinuousClock.now
        totalsQuietUntil = now + Self.totalsQuietInterval
        if totalsFlush != nil, now >= totalsDue { publishTotals() }
    }

    func end() {
        cliObserver?.presentationEnded()
        sessionID = nil
        ruleEvictions.removeAll()
        endWebSockets()
        for id in order where flows[id]?.isPending == true && flows[id]?.isLocallySent != true && flows[id]?.replayOf == nil {
            guard var flow = flows[id] else { continue }
            flow.interrupted = true
            flows[id] = flow
            columnValues.invalidate(id)
            updateRow(for: flow)
        }
        refilter()
        refreshWebSocketSelection()
    }

    func streamHistory(for flowID: String) -> StreamHistory? { streamHistories[flowID] }

    func streamReadIsCurrent(_ request: BodyRequest, presentation: String?, selection: UUID, spoolID: String?) -> Bool {
        guard request.side == .response, presentationID == presentation, selectionRevision == selection,
              mountedInspectorFlow?.id == request.flowID, let flow = flows[request.flowID],
              bodySpool(for: flow)?.id == spoolID else { return false }
        return BodyRequest(flow: flow, side: .response) == request
    }

    private func canAttachStream(to id: String) -> Bool {
        guard let flow = flows[id] else { return false }
        return flow.isPending && flow.tunnel == nil && flow.webSocket == nil && !flow.isLocallySent &&
            flow.replayOf == nil && !flow.importedFromHAR && settledBodyAvailability[id] == nil && !ruleEvictions.contains(id)
    }

    private func finishStream(_ terminal: StreamEnd, to id: String) -> Bool {
        guard terminal.isValid, canAttachStream(to: id) else { return false }
        if var history = streamHistories[id] {
            guard history.finish(terminal) else { return false }
            streamHistories[id] = history
        } else {
            streamHistories[id] = StreamHistory(terminal)
        }
        return true
    }

    private func applyStreamWindow(_ window: StreamWindow, to id: String) -> Bool {
        guard window.isValid, canAttachStream(to: id) else { return false }
        let before = streamHistories[id]?.data.count ?? 0
        if var history = streamHistories[id] {
            guard history.append(window) else { return false }
            streamHistories[id] = history
        } else {
            streamHistories[id] = StreamHistory(window)
        }
        streamWindowBytes += (streamHistories[id]?.data.count ?? 0) - before
        return true
    }

    private func enforceStreamWindowLimit() {
        guard streamWindowBytes > streamWindowLimit else { return }
        releaseOldestFirst(where: { streamHistories[$0]?.data.isEmpty == false },
                           until: { streamWindowBytes <= streamWindowLimit }) { id in
            guard var history = streamHistories[id], !history.data.isEmpty else { return }
            streamWindowBytes -= history.data.count
            history.release()
            streamHistories[id] = history
        }
    }

    private func canInspectResponseStream(_ flow: TrafficFlow) -> Bool {
        flow.tunnel == nil && flow.webSocket == nil &&
            (streamHistories[flow.id] != nil || StreamFormat.of(flow.response) != nil)
    }

    private func refreshTableSelection() {
        let row = selected.map {
            TableSelection(id: $0.id, hasWebSocket: $0.webSocket != nil,
                           hasResponseStream: canInspectResponseStream($0), canCompareExchange: $0.canCompareExchange)
        }
        if tableSelection != row { tableSelection = row }
    }

    /// Only an eligibility transition changes the window split and the table's viewport.
    private func refreshStreamLayout() {
        let stream = mountedInspectorFlow.map(canInspectResponseStream) ?? false
        if mountedResponseStream != stream { mountedResponseStream = stream }
    }

    private func refreshStreamSelection() {
        refreshStreamLayout()
        refreshTableSelection()
        let next = mountedInspectorFlow.flatMap { flow in
            streamHistories[flow.id].map { StreamSelection(flowID: flow.id, history: $0) }
        }
        if mountedStream != next { mountedStream = next }
    }

    private func applyWebSocket(_ event: WebSocketEvent, to id: String) -> Bool {
        guard flows[id]?.canAttachWebSocketHistory == true, settledBodyAvailability[id] == nil,
              !ruleEvictions.contains(id) else { return false }
        // The HTTP upgrade must already be retained in this run. Even the open event cannot admit a row.
        if event.kind == .open {
            guard flows[id]?.webSocket == nil, let history = WebSocketHistory(opened: event) else { return false }
            flows[id]?.webSocket = history
            return true
        }
        let before = webSocketRetention(for: id)
        let first = valueTrace == nil ? nil : flows[id]?.webSocket?.messages.first?.sequence
        guard flows[id]?.webSocket?.append(event) == true else { return false }
        if let first, let retained = flows[id]?.webSocket?.messages.first?.sequence, first != retained {
            valueTrace?.discardMessages(id, before: retained)
        }
        updateWebSocketRetention(for: id, since: before)
        return true
    }

    private func webSocketRetention(for id: String) -> (bytes: Int, messages: Int) {
        guard let history = flows[id]?.webSocket else { return (0, 0) }
        return (history.payloadBytes, history.messages.count)
    }

    private func updateWebSocketRetention(for id: String, since previous: (bytes: Int, messages: Int)) {
        let retained = webSocketRetention(for: id)
        webSocketBytes += retained.bytes - previous.bytes
        webSocketMessages += retained.messages - previous.messages
    }

    private func enforceWebSocketLimits() {
        func fits() -> Bool {
            webSocketBytes <= WebSocketHistory.sessionByteLimit && webSocketMessages <= WebSocketHistory.sessionMessageLimit
        }
        guard !fits() else { return }
        releaseOldestFirst(where: { flows[$0]?.webSocket?.messages.isEmpty == false }, until: fits) { id in
            let before = webSocketRetention(for: id)
            flows[id]?.webSocket?.discardOldest(bytesOver: webSocketBytes - WebSocketHistory.sessionByteLimit,
                                               messagesOver: webSocketMessages - WebSocketHistory.sessionMessageLimit)
            valueTrace?.discardMessages(id, before: flows[id]?.webSocket?.messages.first?.sequence ?? Int.max)
            updateWebSocketRetention(for: id, since: before)
        }
    }

    private func endWebSockets() {
        for id in order where flows[id]?.webSocket?.ended == false { flows[id]?.webSocket?.end() }
    }

    private func refreshWebSocketSelection() {
        // A WebSocket event updates the existing inspector without reapplying its HTTP filters.
        if let id = selected?.id, let history = flows[id]?.webSocket, history.revision != selected?.webSocket?.revision {
            selected?.webSocket = history
        }
        if let id = mountedInspectorFlow?.id, let history = flows[id]?.webSocket,
           history.revision != mountedInspectorFlow?.webSocket?.revision {
            mountedInspectorFlow?.webSocket = history
        }
    }

    func bodySpool(for flow: TrafficFlow) -> BodySpool? {
        if settledBodyAvailability[flow.id] != nil { return settledCaptureSpools[flow.id]?.spool }
        if flow.isLocallySent { return replayBodies }
        return bodies
    }

    func completeBodies(for flow: TrafficFlow) -> CompleteBodies {
        if flow.isLocallySent { return .none }
        return settledBodyAvailability[flow.id] ?? completeBodies
    }

    private func retainSettledCaptureBodies() {
        let settled = bodies.map(SettledCaptureSpool.init)
        for (id, flow) in flows where !flow.isLocallySent && settledBodyAvailability[id] == nil {
            settledBodyAvailability[id] = completeBodies
            if let settled, storedIDs.contains(id) {
                settledCaptureSpools[id] = settled
                settled.count += 1
            }
        }
        if let settled, settled.count == 0 { discardSpool(settled.spool, capture: true) }
    }

    private func releaseSettledSpool(for id: String) {
        guard let settled = settledCaptureSpools.removeValue(forKey: id) else { return }
        settled.count -= 1
        if settled.count == 0 { discardSpool(settled.spool, capture: true) }
    }

    func selectOriginal(_ id: String) {
        reveal(id)
        selectedID = id
        explicitNavigationRevision = UUID()
    }

    // Explicit navigation must reveal the destination even across host edits or scopes.
    func reveal(_ id: String) {
        guard let flow = flows[id] else { return }
        let outsideScope = !scope.matches(flow)
        if outsideScope { scope = .all }
        if query.hasContent {
            if outsideScope { refilter() }
            if contentMembershipPending(id) {
                revealAfterContentSearch = id
            } else if !contentMatches.contains(id) {
                clearFilterForReveal(of: id)
            }
        } else if !query.matches(flow, target: target) {
            clearFilterForReveal(of: id)
        } else {
            refreshRows()
            refreshSelection()
        }
    }

    func refreshScopes() {
        guard scopesChanged else { return }
        scopesChanged = false
        let entries = orderedScopes.map { TrafficScopeEntry(scope: $0, count: scopeCounts[$0] ?? 0) }
        appEntries = entries.filter { $0.scope.kind == .app }
        domainEntries = entries.filter { $0.scope.kind == .domain }
    }

    // Update membership at ingestion/eviction, not for each response or query edit.
    // Binary insertion avoids re-sorting thousands of hostnames on every live batch.
    private func adjustScope(_ scope: TrafficScope?, by delta: Int) {
        guard let scope else { return }
        let previous = scopeCounts[scope] ?? 0
        let count = previous + delta
        scopesChanged = true
        if count == 0 {
            scopeCounts.removeValue(forKey: scope)
            orderedScopes.removeAll { $0 == scope }
        } else {
            scopeCounts[scope] = count
            if previous == 0 {
                var low = 0
                var high = orderedScopes.count
                while low < high {
                    let middle = (low + high) / 2
                    let candidate = orderedScopes[middle]
                    let comparison = candidate.title.localizedStandardCompare(scope.title)
                    let precedes = comparison == .orderedSame ? candidate.id < scope.id : comparison == .orderedAscending
                    if precedes { low = middle + 1 } else { high = middle }
                }
                orderedScopes.insert(scope, at: low)
            }
        }
    }

    func upsert(_ event: FlowEvent, id: String, initial: TrafficFlow? = nil) -> (row: Bool, headers: Bool) {
        let previous = flows[id]
        var flow = previous ?? initial ?? TrafficFlow(id: id)
        let origin = target == nil ? event.origin.flatMap(Self.label) : nil
        let headersAccepted: Bool
        if event.type == .tunnel {
            headersAccepted = false
            flow.applyTunnel(event, origin: origin)
            if event.state == "open" && previous == nil && target == nil {
                flow.nativeTunnel = .init(session: event.sessionID, origin: event.origin)
            }
        } else {
            flow.apply(event, origin: origin)
            // A final URL can complete the last query field without changing any displayed row text.
            let queryChanged = event.url != nil && previous != nil && (previous?.urlTruncated != flow.urlTruncated ||
                !(previous?.url ?? "").utf8.elementsEqual((flow.url ?? "").utf8))
            headersAccepted = event.request?.headers != nil || event.response?.headers != nil || queryChanged
        }
        if flow.appScope == nil && !flow.isLocallySent {
            flow.appScope = target.map(TrafficScope.app) ?? flow.origin.map(TrafficScope.app)
        }
        if previous?.url != flow.url { flow.domainScope = TrafficScope.domain(flow.url) }
        if previous?.appScope != flow.appScope {
            adjustScope(previous?.appScope, by: -1)
            adjustScope(flow.appScope, by: 1)
        }
        if previous?.domainScope != flow.domainScope {
            adjustScope(previous?.domainScope, by: -1)
            adjustScope(flow.domainScope, by: 1)
        }
        previewBytes += size(flow) - (previous.map(size) ?? 0)
        if size(flow) > 0 { previewIDs.insert(id) }
        else { previewIDs.remove(id) }
        urlBytes += (flow.url?.utf8.count ?? 0) - (previous?.url?.utf8.count ?? 0)
        let orderChanged = previous == nil || previous?.started != flow.started
        if orderChanged {
            if previous != nil, let index = order.firstIndex(of: id) { order.remove(at: index) }
            if flow.started?.isNaN == true { canSearchOrderByStart = false }
            if let start = flow.started, let last = order.last, startsAfter(last, start) {
                order.insert(id, at: startInsertionIndex(for: start))
            } else {
                order.append(id)
            }
        }
        flows[id] = flow
        if previous != nil {
            valueTrace?.invalidate(id)
            columnValues.invalidate(id)
        }
        metadataFilterMembership.removeValue(forKey: id)
        // Membership can change without the row changing, so every upsert counts as a touch.
        rowChanges.touched.append(id)
        if previous == nil, flow.replayOf != nil { replayCount += 1 }
        if sessionID == nil { stoppedContentChangedForCLI() }
        connectionTest?.observation?.observe(flow, event: event, inserted: previous == nil)
        cliObserver?.observe(flow, event: event, inserted: previous == nil)
        if query.hasContent { invalidateContentMatch(id) }
        if orderChanged || TrafficRow.needsRefresh(from: previous, to: flow) {
            updateRow(for: flow)
            return (true, headersAccepted)
        }
        return (false, headersAccepted)
    }

    private func startsAfter(_ id: String, _ start: Double) -> Bool {
        (flows[id]?.started ?? .infinity) > start
    }

    private func startInsertionIndex(for start: Double) -> Int {
        guard canSearchOrderByStart else {
            return order.firstIndex { startsAfter($0, start) } ?? order.count
        }
        // Equal starts stay in insertion order, and rows without a start sort last.
        var low = 0
        var high = order.count
        while low < high {
            let middle = low + (high - low) / 2
            if startsAfter(order[middle], start) { high = middle }
            else { low = middle + 1 }
        }
        return low
    }

    /// The row label of a connection's origin in a capture of every app: the app identity of the verified
    /// executable path (bundle or path), its name, PID and whether it is an Apple system process.
    static func label(_ origin: FlowEvent.Origin) -> TargetLabel? {
        guard let pid = origin.pid else { return nil }
        guard let path = origin.path, path.hasPrefix("/") else { return TargetLabel(name: "PID \(pid)", pid: pid) }
        let resolved = AppIdentity.resolve(path: path)
        return TargetLabel(name: resolved.name, pid: pid, appIdentity: resolved.identity, path: path,
                           system: resolved.system ? true : nil)
    }

    /// The first chunks of a streamed body, kept as the side's `streamPreview`. A side takes one only
    /// until its own body arrives: the response until the flow answers or fails, the request until its
    /// request event, so an upload still going after an early response keeps growing. It never changes
    /// the flow's status or its `body`, so a pending response stays pending and HAR, replay and mocks are
    /// unaffected. An update that cannot be decoded never replaces a usable preview.
    private func applyPreview(_ event: FlowEvent, id: String) {
        guard var flow = flows[id], !flow.isLocallySent, flow.replayOf == nil, flow.error == nil, !flow.interrupted else { return }
        func take(_ snapshot: MessageSnapshot?, into message: inout MessageSnapshot, open: Bool) -> Bool {
            guard open, var preview = snapshot?.body else { return false }
            if preview.kind == .unavailable, let current = message.streamPreview, current.kind != .unavailable { return false }
            preview.truncated = true
            preview.replayUTF8 = nil
            streamPreviewBytes += preview.size - (message.streamPreview?.size ?? 0)
            message.streamPreview = preview
            return true
        }
        let request = take(event.request, into: &flow.request, open: flow.request.body == nil)
        let response = take(event.response, into: &flow.response, open: flow.status == nil && flow.response.body == nil)
        guard request || response else { return }
        flows[id] = flow
        valueTrace?.invalidate(id)
        columnValues.invalidate(id)
        if sessionID == nil { stoppedContentChangedForCLI() }
        if query.searchesBodies { invalidateContentMatch(id) }
        enforceStreamPreviewLimit()
    }

    /// Stream previews have their own budget, so they never push out the previews HAR exports. The
    /// oldest go first; the selected flow's last.
    private func enforceStreamPreviewLimit() {
        guard streamPreviewBytes > streamPreviewLimit else { return }
        for id in order where id != selectedID {
            dropStreamPreviews(id)
            if streamPreviewBytes <= streamPreviewLimit { return }
        }
        if let selectedID { dropStreamPreviews(selectedID) }
    }

    private func dropStreamPreviews(_ id: String) {
        guard var flow = flows[id], flow.streamPreviewSize > 0 else { return }
        streamPreviewBytes -= flow.streamPreviewSize
        flow.request.streamPreview = nil
        flow.response.streamPreview = nil
        flows[id] = flow
        valueTrace?.invalidate(id)
        columnValues.invalidate(id)
        if sessionID == nil { stoppedContentChangedForCLI() }
        if query.searchesBodies { invalidateContentMatch(id) }
    }

    private func size(_ flow: TrafficFlow) -> Int {
        (flow.request.body?.size ?? 0) + (flow.response.body?.size ?? 0) + (flow.rewriteEvidence?.size ?? 0)
    }

    static let sides: [(StoredRecord.Side, WritableKeyPath<TrafficFlow, MessageSnapshot>)] =
        [(.request, \.request), (.response, \.response)]

    private func storeCapture(_ record: StoredRecord, in spool: BodySpool) -> Bool {
        let file = BodyFileName(spoolID: spool.id, name: record.name)
        let current = flows[record.flowID].flatMap { $0.message(record.side).stored }
        if flows[record.flowID] == nil || current?.released == true || retiringBodies[file] != nil {
            if record.bytes > 0 { retireFile(record.name, bytes: record.diskBytes, in: spool) }
            return false
        }
        if let previous = current, previous.onDisk, record.bytes == 0 {
            retireFile(record.name, bytes: previous.diskBytes, in: spool)
        }
        return store(record)
    }

    func store(_ record: StoredRecord, urlSessionDelivered: Bool? = nil) -> Bool {
        guard var flow = flows[record.flowID] else { return false }
        let side: WritableKeyPath<TrafficFlow, MessageSnapshot> = record.side == .request ? \.request : \.response
        let previousBytes = TrafficRow.bodyBytes(flow[keyPath: side])
        if let previous = flow[keyPath: side].stored, previous.onDisk { storedBytes -= previous.diskBytes }
        var body = record.body
        body.urlSessionDelivered = urlSessionDelivered
        flow[keyPath: side].stored = body
        storedBytes += record.diskBytes
        if storedSize(flow) > 0 { storedIDs.insert(record.flowID) }
        else { storedIDs.remove(record.flowID) }
        flows[record.flowID] = flow
        valueTrace?.invalidate(record.flowID)
        columnValues.invalidate(record.flowID)
        // A stored record may supply a missing Content-Type without changing the byte count.
        if query.contentFilter != nil || query.searchesFullBodies { invalidateContentMatch(record.flowID) }
        if sessionID == nil { stoppedContentChangedForCLI() }
        guard previousBytes != TrafficRow.bodyBytes(flow[keyPath: side]) else { return false }
        updateRow(for: flow)
        return true
    }

    /// A spoolDiscarded notification invalidates the capture references. File removal still needs
    /// confirmation, and any readers of the old files keep their charge.
    private func forgetStoredBodies() {
        guard let bodies, completeBodies == .kept else { return }
        clearCaptureBodies(in: bodies)
        completeBodies = .unavailable
        discardSpool(bodies, capture: true)
    }

    private func clearCaptureBodies(in spool: BodySpool) {
        retireRetainedBodies(in: spool)
        for (id, flow) in flows where bodySpool(for: flow) === spool && (flow.request.stored != nil || flow.response.stored != nil) {
            var flow = flow
            storedBytes -= storedSize(flow)
            storedIDs.remove(id)
            flow.request.stored = nil
            flow.response.stored = nil
            flows[id] = flow
            valueTrace?.invalidate(id)
            columnValues.invalidate(id)
            if query.contentFilter != nil || query.searchesFullBodies { invalidateContentMatch(id) }
            if sessionID == nil { stoppedContentChangedForCLI() }
        }
    }

    private func retireRetainedBodies(in spool: BodySpool) {
        for id in storedIDs {
            guard let flow = flows[id], bodySpool(for: flow) === spool else { continue }
            for (side, path) in Self.sides {
                guard let body = flow[keyPath: path].stored, body.onDisk else { continue }
                trackRetirement(BodySpool.bodyName(flowID: id, side: side), bytes: body.diskBytes, in: spool)
            }
        }
    }

    @discardableResult
    private func trackRetirement(_ name: String, bytes: Int, in spool: BodySpool, evicted: Bool = false) -> Bool {
        let file = BodyFileName(spoolID: spool.id, name: name)
        if let previous = retiringBodies[file] {
            if bytes > previous.bytes {
                retiringBodies[file]?.bytes = bytes
                retiringBytes += bytes - previous.bytes
            }
            return false
        }
        retiringBodies[file] = RetiringBody(spool: spool, bytes: bytes, evicted: evicted)
        retiringBytes += bytes
        return true
    }

    func retireFile(_ name: String, bytes: Int, in spool: BodySpool, evicted: Bool = false) {
        if trackRetirement(name, bytes: bytes, in: spool, evicted: evicted) {
            spool.delete([name], report: removalReport(spool))
        }
    }

    private func removalReport(_ spool: BodySpool, discover: Bool = false) -> BodySpool.NameReport {
        { [weak self, weak spool] name, outcome in
            guard let self, let spool else { return }
            let file = BodyFileName(spoolID: spool.id, name: name)
            if discover, self.retiringBodies[file] == nil {
                switch outcome {
                case .failed(_, let bytes, _):
                    self.trackRetirement(name, bytes: bytes, in: spool)
                case .gone(let pins) where !pins.inodes.isEmpty:
                    self.trackRetirement(name, bytes: pins.inodes.values.reduce(0, +), in: spool)
                case .gone:
                    break
                }
            }
            self.settleRemoval(file, outcome: outcome)
        }
    }

    private func settleRemoval(_ file: BodyFileName, outcome: BodySpool.NameRemoval) {
        guard let body = retiringBodies[file] else { return }
        let exportBytes: Int
        switch outcome {
        case .failed(let error, _, let pins):
            exportBytes = pins.exportBytes
            retiringBodies[file]?.state = .failed(error, .now())
            scheduleCleanupRetry()
        case .gone(let pins):
            exportBytes = pins.exportBytes
            if pins.inodes.isEmpty {
                retiringBodies.removeValue(forKey: file)
                retiringBytes -= body.bytes
                if overlap == file { overlap = nil }
            } else {
                retiringBodies[file]?.state = .unlinked(Set(pins.inodes.keys))
            }
        }
        retiringBodies[file]?.exportBytes = exportBytes
        retiringExportBytes += exportBytes - body.exportBytes
        if exportBytes > body.exportBytes {
            enforceStoredLimit()
            refreshSelection()
        }
        scheduleOutgoingRecheck()
    }

    private func scheduleOutgoingRecheck() {
        // A retired directory can report many names at once. Recheck after applying their outcomes.
        guard !outgoingRecheckScheduled else { return }
        outgoingRecheckScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            outgoingRecheckScheduled = false
            startOutgoingWriters()
        }
    }

    private func discardSpool(_ spool: BodySpool, capture: Bool = false) {
        inventorySpool(SpoolInventory(spool: spool, kind: .discard, capture: capture))
    }

    private func inventorySpool(_ inventory: SpoolInventory) {
        let spool = inventory.spool
        let id = inventory.id
        inventories[id] = inventory
        inventories[id]?.failure = nil
        let report = removalReport(spool, discover: inventory.capture)
        switch inventory.kind {
        case .unreferenced(let kept):
            spool.removeUnreferenced(keeping: kept, report: report) { [weak self] result in
                self?.settleInventory(id, result: result)
            }
        case .discard:
            let names = Set(retiringBodies.keys.filter { $0.spoolID == spool.id }.map(\.name))
            spool.discard(known: names, report: report) { [weak self] result in
                guard let self else { return }
                switch result {
                case .inventoryFailed(let error):
                    self.settleInventory(id, result: .failure(error))
                case .directory(let removal):
                    self.settleInventory(id, result: .success(()))
                    self.settleDirectory(spool, result: removal)
                }
            }
        }
    }

    private func settleInventory(_ id: UUID, result: Result<Void, POSIXError>) {
        switch result {
        case .success:
            inventories.removeValue(forKey: id)
            scheduleOutgoingRecheck()
        case .failure(let error):
            // Unknown files can still be linked. Keep capture admission paused until we see the names.
            inventories[id]?.failure = (error, .now())
            scheduleCleanupRetry()
        }
    }

    private func settleDirectory(_ spool: BodySpool, result: Result<Void, POSIXError>) {
        switch result {
        case .success:
            failedDirectories.removeValue(forKey: spool.id)
        case .failure(let error):
            failedDirectories[spool.id] = (spool, error, .now())
            scheduleCleanupRetry()
        }
    }

    private func scheduleCleanupRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            self?.retryCleanup()
        }
    }

    private func retryCleanup() {
        retryScheduled = false
        let failed = retiringBodies.compactMap { file, body -> (BodyFileName, DispatchTime)? in
            guard case .failed(_, let since) = body.state else { return nil }
            return (file, since)
        }.sorted { $0.1 < $1.1 }
        for (file, _) in failed.prefix(64) {
            guard let body = retiringBodies[file], case .failed(let error, _) = body.state else { continue }
            retiringBodies[file]?.state = .retrying(error)
            body.spool.delete([file.name], report: removalReport(body.spool))
        }
        let directories = failedDirectories.values.sorted { $0.failedAt < $1.failedAt }.prefix(16)
        for failure in directories {
            let spool = failure.spool
            failedDirectories.removeValue(forKey: spool.id)
            spool.retryDirectoryRemoval { [weak self] result in
                self?.settleDirectory(spool, result: result)
            }
        }
        let incomplete = inventories.values.compactMap { inventory -> (SpoolInventory, DispatchTime)? in
            inventory.failure.map { (inventory, $0.failedAt) }
        }.sorted { $0.1 < $1.1 }
        for (inventory, _) in incomplete.prefix(16) { inventorySpool(inventory) }
        if failed.count > 64 || !failedDirectories.isEmpty || incomplete.count > 16 { scheduleCleanupRetry() }
        startOutgoingWriters()
    }

    private func storedSize(_ flow: TrafficFlow) -> Int {
        Self.sides.reduce(0) { total, side in
            total + (flow[keyPath: side.1].stored.map { $0.onDisk ? $0.diskBytes : 0 } ?? 0)
        }
    }

    private func releaseStored(_ id: String) {
        guard storedIDs.remove(id) != nil, var flow = flows[id], storedSize(flow) > 0 else { return }
        deleteStoredBodies(of: flow)
        releaseSettledSpool(for: id)
        for (_, path) in Self.sides {
            if var stored = flow[keyPath: path].stored, stored.onDisk {
                storedBytes -= stored.diskBytes
                stored.released = true
                flow[keyPath: path].stored = stored
                releasedBodies = releasedBodies == Int.max ? Int.max : releasedBodies + 1
            }
        }
        flows[id] = flow
        valueTrace?.invalidate(id)
        columnValues.invalidate(id)
        if query.searchesFullBodies { invalidateContentMatch(id) }
        if sessionID == nil { stoppedContentChangedForCLI() }
    }

    private func deleteStoredBodies(of flow: TrafficFlow, evicted: Bool = false) {
        guard let spool = bodySpool(for: flow) else { return }
        for (side, path) in Self.sides {
            guard let body = flow[keyPath: path].stored, body.onDisk else { continue }
            retireFile(BodySpool.bodyName(flowID: flow.id, side: side), bytes: body.diskBytes, in: spool, evicted: evicted)
        }
    }

    /// Oldest unselected bodies go first; the selected flow and its replay root go last.
    private func enforceStoredLimit() {
        let activeReservations = replayJobs.values.reduce(0) { $0 + ($1.cancelled ? 0 : $1.budget) }
        // A snapshot shares extents with retained files. After retirement it can keep those
        // extents alive until the export and its readers close, so they still use retention room.
        let retainedLimit = max(0, storedLimit - activeReservations - retiringExportBytes)
        guard storedBytes > retainedLimit else { return }
        releaseOldestFirst(where: { storedIDs.contains($0) }, until: { storedBytes <= retainedLimit }, releaseStored)
    }

    func enforceLimits() {
        #if DEBUG
        let evictionStart = busyDiagnosticProbe?.clock()
        #endif
        if order.count > rowLimit || urlBytes > urlLimit { evictOldestRows() }
        #if DEBUG
        busyDiagnosticProbe?.finish(\.eviction, from: evictionStart)
        let storedStart = busyDiagnosticProbe?.clock()
        #endif
        enforceStoredLimit()
        #if DEBUG
        busyDiagnosticProbe?.finish(\.storedRelease, from: storedStart)
        let previewStart = busyDiagnosticProbe?.clock()
        defer { busyDiagnosticProbe?.finish(\.previewRelease, from: previewStart) }
        #endif
        guard previewBytes > previewLimit else { return }
        releaseOldestFirst(where: { previewIDs.contains($0) }, until: { previewBytes <= previewLimit }, releasePreviews)
    }

    /// The original the selected row replays, if it is a replay.
    private var selectedRoot: String? { selectedID.flatMap { flows[$0]?.replayOf } }

    /// Releases rows oldest first until `fits`, sparing the selected row and the original it replays: when
    /// the rest are not enough, the selected row goes next and the original only if that is still not enough.
    private func releaseOldestFirst(where eligible: (String) -> Bool = { _ in true }, until fits: () -> Bool,
                                    _ release: (String) -> Void) {
        let root = selectedRoot
        for id in order where id != selectedID && id != root && eligible(id) {
            release(id)
            if fits() { return }
        }
        if let selectedID { release(selectedID) }
        if !fits(), let root { release(root) }
    }

    /// Drops the oldest rows until the row and URL limits hold, keeping the selected row and the original it
    /// replays. One pass over the order however many rows go, so a batch at the limit stays cheap.
    private func evictOldestRows() {
        let selectedRoot = self.selectedRoot
        var replays: [String: [String]] = [:]
        if replayCount > 0 {
            #if DEBUG
            busyDiagnosticProbe?.phases.replayScans += 1
            #endif
            for id in order {
                if let root = flows[id]?.replayOf { replays[root, default: []].append(id) }
            }
        }
        guard replays.isEmpty else {
            var removed = Set<String>()
            for id in order {
                guard order.count - removed.count > rowLimit || urlBytes > urlLimit else { break }
                guard id != selectedID, id != selectedRoot, !removed.contains(id) else { continue }
                // Evict dependent replays with their root, so retained links always resolve.
                for removedID in [id] + (replays[id] ?? []) where removed.insert(removedID).inserted {
                    if removeFlow(removedID, evicted: true) {
                        evicted = evicted == Int.max ? Int.max : evicted + 1
                    }
                }
            }
            order.removeAll { removed.contains($0) }
            return
        }
        // Without replays each row goes by its position alone, so nothing hashes the whole order.
        var positions: [Int] = []
        for (index, id) in order.enumerated() {
            guard order.count - positions.count > rowLimit || urlBytes > urlLimit else { break }
            guard id != selectedID, id != selectedRoot else { continue }
            positions.append(index)
            if removeFlow(id, evicted: true) {
                evicted = evicted == Int.max ? Int.max : evicted + 1
            }
        }
        guard let first = positions.first, let last = positions.last else { return }
        if last - first + 1 == positions.count {
            order.removeSubrange(first...last)
        } else {
            var kept: [String] = []
            kept.reserveCapacity(order.count - positions.count)
            var next = 0
            for (index, id) in order.enumerated() {
                if next < positions.count, positions[next] == index { next += 1 } else { kept.append(id) }
            }
            order = kept
        }
    }

    @discardableResult
    private func removeFlow(_ id: String, evicted: Bool = false) -> Bool {
        connectionTest?.observation?.removed(id)
        cliObserver?.remove(id)
        rows.removeValue(forKey: id)
        metadataFilterMembership.removeValue(forKey: id)
        rowChanges.removed.append(id)
        guard let removed = flows.removeValue(forKey: id) else { return false }
        valueTrace?.invalidate(id)
        columnValues.invalidate(id)
        if removed.replayOf != nil { replayCount -= 1 }
        if evicted, sessionID != nil, removed.tunnel == nil, !removed.isLocallySent {
            ruleEvictions.insert(id)
        }
        if sessionID == nil { stoppedContentChangedForCLI() }
        if query.hasContent {
            invalidateContentMatch(id)
            contentMatches.remove(id)
        }
        adjustScope(removed.appScope, by: -1)
        adjustScope(removed.domainScope, by: -1)
        previewBytes -= size(removed)
        previewIDs.remove(id)
        streamPreviewBytes -= removed.streamPreviewSize
        streamWindowBytes -= streamHistories.removeValue(forKey: id)?.data.count ?? 0
        webSocketBytes -= removed.webSocket?.payloadBytes ?? 0
        webSocketMessages -= removed.webSocket?.messages.count ?? 0
        urlBytes -= removed.url?.utf8.count ?? 0
        storedBytes -= storedSize(removed)
        storedIDs.remove(id)
        // Completion releases the reservation after its writer has closed and the file is gone.
        cancelReplay(id)
        deleteStoredBodies(of: removed, evicted: evicted)
        releaseSettledSpool(for: id)
        settledBodyAvailability[id] = nil
        return true
    }

    private func releasePreviews(_ id: String) {
        guard previewIDs.remove(id) != nil, var flow = flows[id], size(flow) > 0 else { return }
        valueTrace?.invalidate(id)
        columnValues.invalidate(id)
        previewBytes -= flow.rewriteEvidence?.size ?? 0
        flow.rewriteEvidence = nil
        for side in [\TrafficFlow.request, \TrafficFlow.response] {
            if var body = flow[keyPath: side].body, body.size > 0 {
                previewBytes -= body.size
                body.kind = .released
                body.text = nil
                flow[keyPath: side].body = body
                released = released == Int.max ? Int.max : released + 1
            }
        }
        flows[id] = flow
        if sessionID == nil { stoppedContentChangedForCLI() }
        if query.searchesBodies { invalidateContentMatch(id) }
    }
}
