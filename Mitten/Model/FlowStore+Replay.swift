import Foundation

extension FlowStore {
    /// A sent body waiting for room on disk.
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

    var checkingCaptureFiles: Bool { retirements.checkingCaptureFiles }
    var reservedReplayBytes: Int { replayJobs.values.reduce(retirements.bytes - replacementOverlapBytes) { $0 + $1.budget } }
    var replacementOverlapBytes: Int { retirements.overlapBytes }
    private var availableReplayBytes: Int { checkingCaptureFiles ? 0 : max(0, storedLimit - storedBytes - reservedReplayBytes) }
    // Only live rows can queue outgoing retention. Row eviction cancels the intent.
    private var queuedReplayBytes: Int { replayJobs.values.reduce(0) { $0 + ($1.outgoing?.bytes ?? 0) } }
    /// Replays still waiting to keep an outgoing body. For tests.
    var pendingOutgoingCount: Int { replayJobs.values.count { $0.outgoing != nil } }

    func cancelReplays() {
        for id in replayJobs.keys { cancelReplay(id) }
    }

    func cancelReplay(_ id: String) {
        replayJobs[id]?.outgoing = nil
        replayJobs[id]?.cancelled = true
        replayJobs[id]?.task?.cancel()
        replayJobs[id]?.writer?.cancel()
        removeSettledReplay(id)
    }

    func editRequest(_ flowID: String) async throws -> ReplayDraft {
        try Task.checkCancellation()
        let (source, spool) = try requestSource(flowID, action: .edit)
        var draft = try await ReplayInput.offMain { try source.input.loadDraft(from: spool) }
        try Task.checkCancellation()
        try validate(source, action: .edit, requiresSelection: true)
        draft.source = source
        return draft
    }

    func curlRequest(_ flowID: String) async throws -> CurlCommand {
        try Task.checkCancellation()
        let (source, spool) = try requestSource(flowID, action: .curl)
        let command = try await ReplayInput.offMain { try CurlCommand(source.input, from: spool) }
        try Task.checkCancellation()
        try validate(source, action: .curl, requiresSelection: true)
        return command
    }

    private func requestSource(_ flowID: String, action: RequestAction) throws -> (ReplaySource, BodySpool?) {
        guard let flow = flows[flowID] else { throw ReplayProblem(message: "This request is no longer in the inspector.") }
        let spool = bodySpool(for: flow)
        let input = try ReplayInput(flow, hasSpool: spool != nil)
        try input.validate(action)
        return (ReplaySource(generation: replayGeneration, flowID: flowID, input: input,
                             spoolID: input.wire == nil ? nil : spool?.id), spool)
    }

    private func validate(_ source: ReplaySource, action: RequestAction, requiresSelection: Bool = false) throws {
        guard source.generation == replayGeneration, !requiresSelection || selectedID == source.flowID,
              let (current, _) = try? requestSource(source.flowID, action: action),
              current.input == source.input, current.spoolID == source.spoolID else {
            throw ReplayProblem(message: "The request changed or its complete body was released. Choose the request again.")
        }
    }

    func sendEditedRequest(_ draft: ReplayDraft) async throws {
        try Task.checkCancellation()
        guard draft.wire != nil, let source = draft.source else {
            try sendRequest(draft)
            return
        }
        try validate(source, action: .edit)
        _ = try draft.validated()
        let spool = flows[source.flowID].flatMap(bodySpool(for:))
        let reader = try await ReplayInput.offMain {
            let reader = try source.input.open(from: spool)
            for index in 0..<reader.chunkCount { _ = try ReplayInput.readChunk(reader, index) }
            return reader
        }
        try Task.checkCancellation()
        try sendRequest(draft, reader: reader)
    }

    func sendRequest(_ draft: ReplayDraft) throws {
        try sendRequest(draft, reader: nil)
    }

    private func sendRequest(_ draft: ReplayDraft, reader: BodyReader?) throws {
        if let source = draft.source { try validate(source, action: .edit) }
        guard (draft.wire == nil) == (reader == nil) else { throw ReplayProblem(message: "Verify the complete request before sending.") }
        let request = try draft.prepared()
        if let originalID = draft.originalID {
            guard flows[originalID] != nil else {
                throw ReplayProblem(message: "The original request is no longer in this capture.")
            }
        }
        let original = draft.originalID.flatMap { flows[$0] }
        guard rowLimit >= (original == nil ? 1 : 2),
              draft.url.utf8.count + (original?.url?.utf8.count ?? 0) <= urlLimit else {
            throw ReplayProblem(message: "The request and any original cannot fit within the capture retention limits.")
        }
        // A presentation can start with a composed request, without starting capture.
        let presentationID = self.presentationID ?? UUID().uuidString
        self.presentationID = presentationID
        let id = (original == nil ? "request-" : "replay-") + UUID().uuidString
        let requestPreview: BodyPreview
        if let reader {
            requestPreview = .init(kind: .binary, byteCount: reader.length)
        } else if let body = request.httpBody {
            let truncated = body.count > BodyPreview.limit
            let text = replayPreviewText(body.prefix(BodyPreview.limit), prefix: truncated)
            requestPreview = .init(kind: .text, text: text, truncated: truncated,
                                   byteCount: body.count, replayUTF8: !truncated)
        } else {
            requestPreview = .init(kind: .empty, byteCount: 0, replayUTF8: true)
        }
        let event = FlowEvent(sessionID: presentationID, type: .request, flowID: id,
                              method: draft.method, url: draft.url, started: Date().timeIntervalSince1970,
                              request: .init(headers: request.allHTTPHeaderFields?.map { Header($0.key, $0.value) } ?? [],
                                             body: requestPreview))
        let initial = TrafficFlow(id: id, isLocallySent: true, replayOf: draft.originalID,
                                  appScope: original == nil ? .mitten : original?.appScope)
        if upsert(event, id: id, initial: initial).headers { headerSnapshotRevision &+= 1 }
        let generation = replayGeneration
        let diskCap = BodySpoolPolicy.current.bodyLimit
        let requestDisk = reader != nil || requestPreview.truncated == true ? BodyFormat.diskSize(requestPreview.byteCount ?? 0) : 0
        let requestBudget = requestDisk <= diskCap ? requestDisk : 0
        let responseBudget = min(max(0, availableReplayBytes - queuedReplayBytes - requestBudget), diskCap)
        if responseBudget > 0 { ensureReplayBodies() }
        let responseDestination = responseBudget > 0 ? replayBodies.map {
            ReplayBodyDestination(spool: $0, row: id, side: .response, diskBudget: responseBudget)
        } : nil
        let unavailableResponse: StoredBody.Reason = responseBudget == 0 ? .sessionLimit : .writeFailed
        // The response delegate can create a writer as soon as the task resumes.
        replayJobs[id] = ReplayJob(responseBudget: responseDestination?.diskBudget ?? 0)
        let transport = ReplayTransport(reader: reader, responseDestination: responseDestination) { [weak self] response, status, error, record in
            Task { @MainActor in
                guard let self else {
                    responseDestination?.discard()
                    return
                }
                let live = self.replayGeneration == generation && self.flows[id] != nil
                if live {
                    let event = FlowEvent(sessionID: presentationID, type: error == nil ? .response : .error,
                                          flowID: id, ended: Date().timeIntervalSince1970, status: status,
                                          reason: error, response: response)
                    if self.upsert(event, id: id).headers { self.headerSnapshotRevision &+= 1 }
                }
                var kept = record
                if responseDestination == nil, let body = response.body, body.kind != .unavailable, (body.byteCount ?? 0) > 0 {
                    kept = StoredRecord(flowID: id, side: .response, bytes: 0, complete: false, reason: unavailableResponse)
                }
                self.finishReplaySide(.response, id: id, destination: responseDestination, record: kept, live: live)
                if live {
                    self.enforceLimits()
                    self.refreshScopes()
                    self.refreshRows()
                    self.refreshSelection()
                }
                self.startOutgoingWriters()
            }
        }
        replayJobs[id]?.task = transport.send(request)
        // Selecting the new row can evict the source. The verified reader already belongs to the send.
        clearFilterForReveal(of: id)
        reveal(id)
        selectedID = id
        enforceLimits()
        if requestDisk > 0 {
            if requestBudget == 0 {
                rejectOutgoing(id, reason: .bodyLimit)
            } else if requestBudget > storedLimit - queuedReplayBytes {
                rejectOutgoing(id, reason: .sessionLimit)
            } else {
                let coding = request.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                replayJobs[id]?.outgoing = OutgoingReplayBody(bytes: requestBudget, body: request.httpBody, reader: reader,
                                                             coding: coding?.isEmpty == true ? nil : coding,
                                                             deadline: .now() + outgoingWait)
            }
        }
        startOutgoingWriters()
        refreshScopes()
        refreshRows()
        refreshSelection()
    }

    func startOutgoingWriters() {
        guard queuedReplayBytes > 0 else {
            deadlineTimer?.cancel()
            deadlineTimer = nil
            return
        }
        let waiting = order.filter { replayJobs[$0]?.outgoing != nil }
        let now = DispatchTime.now()
        let generation = replayGeneration
        for id in waiting {
            guard let outgoing = replayJobs[id]?.outgoing else { continue }
            if outgoing.deadline <= now {
                rejectOutgoing(id, reason: outgoingFailure)
                continue
            }

            guard !checkingCaptureFiles else { continue }
            let ordinaryUsed = storedBytes + reservedReplayBytes
            var replace: BodyFileName?
            if outgoing.bytes > storedLimit - ordinaryUsed {
                guard let reader = outgoing.reader, let source = replaceableSource(for: reader),
                      case .unlinked(let pins) = source.state, pins.contains(reader.inode),
                      outgoing.bytes <= storedLimit - ordinaryUsed + source.bytes else { continue }
                replace = reader.file
            }

            ensureReplayBodies()
            guard let spool = replayBodies else {
                rejectOutgoing(id, reason: .writeFailed)
                continue
            }
            guard spool.hasSpaceForReplay(outgoing.bytes) else {
                rejectOutgoing(id, reason: .diskLow)
                continue
            }
            let destination = ReplayBodyDestination(spool: spool, row: id, side: .request, diskBudget: outgoing.bytes)
            // Move the source and reserve the new file in the same main-queue turn.
            if let replace { retirements.allowOverlap(replace) }
            replayJobs[id]?.outgoing = nil
            replayJobs[id]?.requestBudget = outgoing.bytes
            replayJobs[id]?.writer = Task.detached(priority: .utility) { [weak self] in
                let record = Self.keepOutgoing(destination, body: outgoing.body, reader: outgoing.reader, coding: outgoing.coding)
                if let self { await self.finishOutgoing(destination, generation: generation, record: record) }
                else { destination.discard() }
            }
        }

        // Use each scheduled release for at most one queued allocation. An intent's own
        // reader cannot close while it waits for the copy, so it needs the replacement slot.
        let sources = Set(waiting.compactMap { replayJobs[$0]?.outgoing?.reader?.file })
        let independent = retirements.files.reduce(0) { sum, item in
            sum + (item.key == retirements.overlap || sources.contains(item.key) ? 0 : max(0, item.value.bytes - item.value.exportBytes))
        }
        let cancelled = replayJobs.values.reduce(0) { $0 + ($1.cancelled ? $1.budget : 0) }
        var projected = storedLimit - storedBytes - reservedReplayBytes + independent + cancelled
        var canProjectReplacement = retirements.overlap == nil
        var nextDeadline: DispatchTime?
        for id in waiting {
            guard let outgoing = replayJobs[id]?.outgoing else { continue }
            if outgoing.bytes > projected {
                if canProjectReplacement, let reader = outgoing.reader, let source = replaceableSource(for: reader),
                   outgoing.bytes <= projected + source.bytes {
                    canProjectReplacement = false
                    projected += source.bytes
                } else {
                    rejectOutgoing(id, reason: outgoingFailure)
                    continue
                }
            }
            projected -= outgoing.bytes
            nextDeadline = min(nextDeadline ?? outgoing.deadline, outgoing.deadline)
        }
        if let nextDeadline {
            if deadlineTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.setEventHandler { [weak self] in self?.startOutgoingWriters() }
                timer.activate()
                deadlineTimer = timer
            }
            deadlineTimer?.schedule(deadline: nextDeadline)
        } else {
            deadlineTimer?.cancel()
            deadlineTimer = nil
        }
    }

    private func replaceableSource(for reader: BodyReader) -> BodyRetirements.File? {
        guard retirements.overlap == nil, let source = retirements.files[reader.file], source.evicted,
              source.exportBytes == 0, source.bytes <= replacementOverlapLimit else { return nil }
        return source
    }

    private var outgoingFailure: StoredBody.Reason {
        retirements.cleanupFailed ? .writeFailed : .sessionLimit
    }

    private func rejectOutgoing(_ id: String, reason: StoredBody.Reason) {
        replayJobs[id]?.outgoing = nil
        removeSettledReplay(id)
        _ = store(StoredRecord(flowID: id, side: .request, bytes: 0, complete: false, reason: reason))
        // A writer can time out after the last response. No later delivery is guaranteed.
        if !contentChanges.isEmpty { refreshRows() }
        refreshSelection()
    }

    // Runs in a detached task and touches only its arguments.
    private nonisolated static func keepOutgoing(_ destination: ReplayBodyDestination, body: Data?, reader: BodyReader?, coding: String?) -> StoredRecord? {
        let retention = ReplayBodyRetention(destination)
        do {
            try Task.checkCancellation()
            if let reader {
                for index in 0..<reader.chunkCount { retention.append(try ReplayInput.readChunk(reader, index)) }
            } else if let body {
                retention.append(body)
            }
            try Task.checkCancellation()
            return retention.finish(encoding: coding, interrupted: false)
        } catch {
            return StoredRecord(flowID: destination.row, side: destination.side, bytes: 0,
                                complete: false, reason: .writeFailed, encoding: coding)
        }
    }

    private func finishOutgoing(_ destination: ReplayBodyDestination, generation: UUID, record: StoredRecord?) {
        let id = destination.row
        let live = replayGeneration == generation && flows[id] != nil
        finishReplaySide(.request, id: id, destination: destination, record: record, live: live)
        if live {
            enforceLimits()
            if !contentChanges.isEmpty { refreshScopes(); refreshRows() }
            refreshSelection()
        }
        startOutgoingWriters()
    }

    private func finishReplaySide(_ side: StoredRecord.Side, id: String, destination: ReplayBodyDestination?,
                                  record: StoredRecord?, live: Bool) {
        let budget: Int
        switch side {
        case .request:
            budget = replayJobs[id]?.requestBudget ?? 0
            replayJobs[id]?.writer = nil
            replayJobs[id]?.requestBudget = 0
        case .response:
            budget = replayJobs[id]?.responseBudget ?? 0
            replayJobs[id]?.task = nil
            replayJobs[id]?.responseBudget = 0
        }
        if let destination, budget > 0, !live || (record?.bytes ?? 0) == 0 {
            retirements.retire(destination.name, bytes: record.flatMap { $0.bytes > 0 ? $0.diskBytes : nil } ?? budget,
                               in: destination.spool)
        }
        if live, let record, store(record, urlSessionDelivered: side == .response ? true : nil) { refreshRows() }
        removeSettledReplay(id)
    }

    private func removeSettledReplay(_ id: String) {
        if let job = replayJobs[id], job.task == nil, job.writer == nil, job.outgoing == nil {
            replayJobs.removeValue(forKey: id)
        }
    }

    /// The local spool for replay bodies, made on first use.
    private func ensureReplayBodies() {
        if replayBodies == nil { replayBodies = Diagnostics.failOpen("Replay body spool") { try BodySpool(root: localBodySpoolRoot, id: UUID().uuidString) } }
    }
}
