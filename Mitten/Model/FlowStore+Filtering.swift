import Foundation

/// Counts are per body, including nonmatches that passed the other filters.
struct BodySearchCoverage: Equatable {
    var partial = 0
    var unavailable = 0
    var skipped = 0

    mutating func count(_ result: FullBodySearch.Result, by delta: Int) {
        partial += delta * result.partial
        unavailable += delta * result.unavailable
        skipped += delta * result.skipped
    }

    var summary: String {
        var parts: [String] = []
        if partial > 0 { parts.append("\(partial.formatted()) partial") }
        if unavailable > 0 { parts.append("\(unavailable.formatted()) unavailable") }
        if skipped > 0 { parts.append("\(skipped.formatted()) skipped") }
        return parts.joined(separator: " · ")
    }
}

extension FlowStore {
    func setFilter(_ value: String) {
        filter = value
        query = TrafficQuery(value)
        refilter()
    }

    func endBodySearch() {
        setFilter(TrafficQuery.removingFullBodyTerms(from: filter))
    }

    func selectProtocolFilter(_ choice: TrafficProtocolFilter?) {
        guard choice != query.protocolFilter else { return }
        setFilter(query.replacingQuickFilters(transport: choice, type: query.contentFilter))
    }

    func toggleContentFilter(_ choice: TrafficContentFilter) {
        let type = query.contentFilter == choice ? nil : choice
        setFilter(query.replacingQuickFilters(transport: query.protocolFilter, type: type))
    }

    func setHideSystemTraffic(_ hide: Bool) {
        guard hide != query.hidesSystemTraffic else { return }
        setFilter(query.replacingQuickFilters(transport: query.protocolFilter, type: query.contentFilter, hideSystem: hide))
    }

    // A send or explicit navigation clears conflicting search terms. Only reveal system
    // traffic when the destination itself is a system request.
    func clearFilterForReveal(of id: String) {
        if query.hidesSystemTraffic, let flow = flows[id], query.includesSource(of: flow, target: target) {
            setFilter("system:hide")
        } else {
            setFilter("")
        }
    }

    var hasFilter: Bool { !query.isEmpty }
    var hasScope: Bool { scope != .all }
    var scopedCount: Int {
        if !hasScope { return retainedCount }
        return (appEntries + domainEntries).first { $0.scope == scope }?.count ?? 0
    }

    func setScope(_ value: TrafficScope) {
        scope = value
        refilter()
    }

    func refreshRows() {
        // Assigning an observed property notifies its readers even when the value is the same.
        if retainedCount != order.count { retainedCount = order.count }
        let changes = rowChanges
        rowChanges = RowChanges(all: false)
        if query.hasContent {
            if !searchingContent && !contentChanges.isEmpty {
                reconcileContentChanges(startingWith: contentMatches)
            }
            if query.searchesFullBodies {
                if bodySearchCoverage != pendingCoverage { bodySearchCoverage = pendingCoverage }
                if !changes.all, shownIDs == contentMatches, !changes.touched.contains(where: shownIDs.contains) {
                    return
                }
                shownIDs = contentMatches
            } else {
                // The next metadata refresh must rebuild its membership.
                rowChanges.all = true
            }
            visibleRows = order.compactMap { contentMatches.contains($0) ? rows[$0] : nil }
        } else if query.isEmpty && !hasScope {
            if changes.all || !changes.touched.isEmpty || !changes.removed.isEmpty || visibleRows.count != order.count {
                var next: [TrafficRow] = []
                next.reserveCapacity(order.count)
                for id in order {
                    if let row = rows[id] { next.append(row) }
                }
                visibleRows = next
            }
        } else {
            func included(_ id: String) -> Bool {
                if let cached = metadataFilterMembership[id] { return cached }
                guard let flow = flows[id] else { return false }
                let included = matches(flow)
                metadataFilterMembership[id] = included
                return included
            }
            // A touched row counts when it is shown, or now belongs. An evicted one counts when it was shown.
            if !changes.all, !changes.removed.contains(where: shownIDs.contains),
               !changes.touched.contains(where: { flows[$0] != nil && (included($0) || shownIDs.contains($0)) }) {
                return
            }
            shownIDs.removeAll(keepingCapacity: true)
            visibleRows = order.compactMap { id in
                guard included(id), let row = rows[id] else { return nil }
                shownIDs.insert(id)
                return row
            }
        }
    }

    func refilter() {
        filterApplication = FilterApplication(selectionRevision: selectedID == nil ? nil : selectionRevision,
                                              membership: selectedID == nil ? .excluded : .pending)
        contentSearch?.cancel()
        contentSearch = nil
        searchingContent = false
        awaitingContentResults = false
        metadataFilterMembership.removeAll(keepingCapacity: true)
        rowChanges.all = true
        contentMatches.removeAll(keepingCapacity: true)
        bodySearchResults.removeAll(keepingCapacity: true)
        pendingCoverage = BodySearchCoverage()
        if bodySearchCoverage != pendingCoverage { bodySearchCoverage = pendingCoverage }
        contentChanges.removeAll(keepingCapacity: true)
        pendingContentIDs.removeAll(keepingCapacity: true)
        revealAfterContentSearch = nil
        if query.hasContent {
            if query.canSearchInline(flows.values) {
                contentChanges.formUnion(order)
            } else {
                // Keep the current table and inspector usable while their new membership is pending.
                contentMatches = Set(visibleRows.compactMap { row in
                    guard let flow = flows[row.id], matchesScopeAndSource(flow) else { return nil }
                    return row.id
                })
                awaitingContentResults = true
                searchContent(in: flows.values, startingWith: [], delay: .milliseconds(30))
            }
        }
        refreshRows()
        refreshSelection()
    }

    private func reconcileContentChanges(startingWith found: Set<String>) {
        // A live row may have changed or been evicted while a snapshot was being searched.
        let pending = contentChanges
        var current = found.subtracting(pending)
        let changed = pending.compactMap { flows[$0] }
        contentChanges.removeAll(keepingCapacity: true)
        if query.canSearchInline(changed) {
            for flow in changed where matches(flow) { current.insert(flow.id) }
            searchingContent = false
        } else {
            pendingContentIDs = pending
            searchContent(in: changed, startingWith: current)
        }
        contentMatches = current
    }

    private func searchContent(in snapshot: some Collection<TrafficFlow> & Sendable,
                               startingWith found: Set<String>, delay: Duration? = nil) {
        let (query, scope, target) = (query, scope, target)
        // A single window can hold bodies from a previous session, live capture and local replays.
        let spools: [String: BodySpool] = query.searchesFullBodies ? snapshot.reduce(into: [:]) { map, flow in
            if flow.request.stored?.onDisk == true || flow.response.stored?.onDisk == true {
                map[flow.id] = bodySpool(for: flow)
            }
        } : [:]
        #if DEBUG
        let checkpoint = contentSearchCheckpointForTesting
        #endif
        searchingContent = true
        contentSearch = Task.detached(priority: .userInitiated) { [weak self] in
            if let delay {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
            var matches = found
            var results: [String: FullBodySearch.Result] = [:]
            for flow in snapshot {
                guard !Task.isCancelled else { return }
                if scope.matches(flow), query.matches(flow, target: target, cancelled: { Task.isCancelled }, matchFullBody: { terms in
                    guard let result = try? FullBodySearch.search(flow, terms: terms, spool: spools[flow.id]) else { return false }
                    results[flow.id] = result
                    return result.matched
                }) {
                    matches.insert(flow.id)
                }
                #if DEBUG
                if let checkpoint { await checkpoint(flow.id) }
                #endif
            }
            await self?.finishContentSearch(matches, results: results)
        }
    }

    private func finishContentSearch(_ found: Set<String>, results: [String: FullBodySearch.Result]) {
        guard !Task.isCancelled else { return }
        // Changed and evicted IDs are reconciled against fresh snapshots below.
        for (id, result) in results where !contentChanges.contains(id) {
            bodySearchResults[id] = result
            pendingCoverage.count(result, by: 1)
        }
        contentSearch = nil
        awaitingContentResults = false
        pendingContentIDs.removeAll(keepingCapacity: true)
        reconcileContentChanges(startingWith: found)
        if let reveal = revealAfterContentSearch, !pendingContentIDs.contains(reveal) {
            revealAfterContentSearch = nil
            if reveal == selectedID, flows[reveal] != nil {
                explicitNavigationRevision = UUID()
                if !contentMatches.contains(reveal) {
                    clearFilterForReveal(of: reveal)
                    return
                }
            }
        }
        refreshRows()
        refreshSelection()
    }

    func matches(_ flow: TrafficFlow) -> Bool {
        scope.matches(flow) && query.matches(flow, target: target)
    }

    // These inexpensive checks take effect immediately, even during a background content search.
    func matchesScopeAndSource(_ flow: TrafficFlow) -> Bool {
        scope.matches(flow) && query.includesSource(of: flow, target: target)
    }

    func invalidateContentMatch(_ id: String) {
        contentChanges.insert(id)
        if let old = bodySearchResults.removeValue(forKey: id) {
            pendingCoverage.count(old, by: -1)
        }
        guard searchingContent else { return }
        if !awaitingContentResults || (query.hidesSystemTraffic && flows[id].map(matchesScopeAndSource) == false) {
            contentMatches.remove(id)
        }
    }

    func contentMembershipPending(_ id: String) -> Bool {
        awaitingContentResults || pendingContentIDs.contains(id) || contentChanges.contains(id)
    }
}
