#if DEBUG
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// The synthetic Parcel writer and its receipt. All recorded frame identities are fixture ordinals.
enum BusyPreview {
    /// Only the explicit busy preview reads this switch. Ordinary sessions never install a probe.
    static func diagnosticsEnabled(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains("--preview") && arguments.contains("--busy-fixture") && environment["MITTEN_BUSY_DIAGNOSTICS"] == "1"
    }

    struct Stamp: Sendable {
        let wall: UInt64
        let cpu: UInt64?

        static func read() -> Self {
            var cpu = timespec()
            let available = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu) == 0
            return .init(wall: DispatchTime.now().uptimeNanoseconds,
                         cpu: available ? UInt64(cpu.tv_sec) * 1_000_000_000 + UInt64(cpu.tv_nsec) : nil)
        }
    }

    struct Span: Encodable, Sendable {
        enum CPUState: String, Encodable { case notMeasured, available, unavailable }
        var calls = 0
        var wallNS: UInt64 = 0
        var threadCPUNS: UInt64?
        var cpuState = CPUState.notMeasured

        mutating func add(from start: Stamp, to end: Stamp) {
            let cpu = start.cpu.flatMap { first in end.cpu.flatMap { $0 >= first ? $0 - first : nil } }
            threadCPUNS = calls == 0 ? cpu : threadCPUNS.flatMap { sum in cpu.map { sum + $0 } }
            calls += 1
            wallNS += end.wall >= start.wall ? end.wall - start.wall : 0
            cpuState = threadCPUNS == nil ? .unavailable : .available
        }
    }

    struct Phases: Encodable, Sendable {
        var applications = 0
        var ingestion = Span()
        var eviction = Span()
        var storedRelease = Span()
        var previewRelease = Span()
        var refresh = Span()
        var evictedRows = 0
        var previewReleases = 0
        var bodyReleases = 0
        var replayScans = 0
    }

    @MainActor final class ApplyProbe {
        let clock: @Sendable () -> Stamp
        var phases = Phases()
        init(clock: @escaping @Sendable () -> Stamp) { self.clock = clock }
        func finish(_ phase: WritableKeyPath<Phases, Span>, from start: Stamp?) {
            if let start { phases[keyPath: phase].add(from: start, to: clock()) }
        }
    }

    /// One fixed-size record per acknowledged delivery; contains only counts and clocks.
    struct DiagnosticDelivery: Encodable, Sendable {
        let sequence: Int
        let frames: Int
        let bytes: Int
        let enqueuedNS: UInt64
        let enteredNS: UInt64
        let handledNS: UInt64
        let acknowledgedNS: UInt64
        let oldestPendingAgeNS: UInt64
        let handler: Span
        let phases: Phases
    }

    struct DiagnosticReport: Encodable, Sendable {
        var posted = 0
        var acknowledged = 0
        var postedFrames = 0
        var acknowledgedFrames = 0
        var omittedRecords = 0
        var pendingNS: UInt64 = 0
        var above75PercentNS: UInt64 = 0
        var above90PercentNS: UInt64 = 0
        var pendingBehindDeliveryNS: UInt64 = 0
        var blockedFlushes = 0
        var maxBlockedDeliveryAgeNS: UInt64 = 0
        var allowanceDrops = 0
        var roomDrops = 0
        var displacedPreviews = 0
        var deliveries: [DiagnosticDelivery] = []
    }

    final class Diagnostics: Sendable {
        static let capacity = 4_096
        let clock: @Sendable () -> Stamp
        let apply: ApplyProbe
        private struct State {
            var report = DiagnosticReport()
            var changedNS: UInt64?
            var pendingBytes = 0
            var outstanding = 0
            var oldestPendingNS: UInt64?
            var oldestDeliveryNS: UInt64?

            mutating func advance(to now: UInt64) {
                let elapsed = changedNS.map { now >= $0 ? now - $0 : 0 } ?? 0
                if pendingBytes > 0 {
                    report.pendingNS += elapsed
                    if outstanding > 0 { report.pendingBehindDeliveryNS += elapsed }
                }
                if pendingBytes >= EventSocket.batchByteLimit * 3 / 4 { report.above75PercentNS += elapsed }
                if pendingBytes >= EventSocket.batchByteLimit * 9 / 10 { report.above90PercentNS += elapsed }
                changedNS = now
            }
        }
        private let state = Mutex(State())

        @MainActor init(clock: @escaping @Sendable () -> Stamp = { Stamp.read() }) {
            self.clock = clock
            apply = ApplyProbe(clock: clock)
            state.withLock { $0.report.deliveries.reserveCapacity(Self.capacity) }
        }

        func occupancy(bytes: Int, at now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            state.withLock {
                $0.advance(to: now)
                if $0.pendingBytes == 0, bytes > 0 { $0.oldestPendingNS = now }
                if bytes == 0 { $0.oldestPendingNS = nil }
                $0.pendingBytes = bytes
            }
        }

        func blockedFlush(at now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            state.withLock {
                $0.advance(to: now)
                $0.report.blockedFlushes += 1
                if let start = $0.oldestDeliveryNS {
                    $0.report.maxBlockedDeliveryAgeNS = max($0.report.maxBlockedDeliveryAgeNS, now - start)
                }
            }
        }

        func drop(allowance: Bool, displaced: Int = 0) {
            state.withLock {
                if displaced > 0 { $0.report.displacedPreviews += displaced }
                else if allowance { $0.report.allowanceDrops += 1 }
                else { $0.report.roomDrops += 1 }
            }
        }

        func enqueue(frames: Int, at now: UInt64) -> (sequence: Int, age: UInt64) {
            state.withLock {
                $0.advance(to: now)
                $0.report.posted += 1
                $0.report.postedFrames += frames
                $0.outstanding += 1
                if $0.oldestDeliveryNS == nil { $0.oldestDeliveryNS = now }
                let age = $0.oldestPendingNS.map { now - $0 } ?? 0
                $0.pendingBytes = 0
                $0.oldestPendingNS = nil
                return ($0.report.posted, age)
            }
        }

        func acknowledge(_ delivery: DiagnosticDelivery) {
            state.withLock {
                $0.advance(to: delivery.acknowledgedNS)
                $0.outstanding -= 1
                if $0.outstanding == 0 { $0.oldestDeliveryNS = nil }
                $0.report.acknowledged += 1
                $0.report.acknowledgedFrames += delivery.frames
                if $0.report.deliveries.count < Self.capacity { $0.report.deliveries.append(delivery) }
                else { $0.report.omittedRecords += 1 }
            }
        }

        func report() -> DiagnosticReport { state.withLock { $0.report } }
    }

    enum Outcome: String, Encodable {
        case completed, overflowed, producerError, readerError, incomplete, cancelled

        var issue: String? {
            switch self {
            case .completed, .cancelled: return nil
            case .overflowed: return "Busy preview stopped because the traffic buffer filled."
            case .producerError: return "Busy preview stopped because the fixture writer failed."
            case .readerError: return "Busy preview stopped because the socket could not finish reading."
            case .incomplete: return "Busy preview stopped before all fixture traffic arrived."
            }
        }
    }

    struct Workload: Sendable {
        var seconds: Int? = nil
        var options: [String] = []
        var plannedBatches: Int = 0
        let plannedFrames: Int
        let produce: @Sendable (FileHandle, inout WriterReport) async throws -> Void
    }

    struct Batch: Encodable {
        let firstOrdinal: Int
        let frames: Int
        let bytes: Int
        let deadlineLagNS: UInt64
        let prepareNS: UInt64
        let writeNS: UInt64
        let written: Bool
    }

    struct WriterReport: Encodable {
        var startedNS = now
        var scheduleStartedNS: UInt64?
        var endedNS: UInt64?
        var completed = false
        var stage = "open"
        var error: Int?
        var errorDomain: String?
        var recordAttempts = 0
        var recordFailures = 0
        var encodedBytes = 0
        var batches: [Batch] = []

        var writtenFrames: Int { batches.reduce(0) { $0 + ($1.written ? $1.frames : 0) } }

        mutating func send(_ bytes: Data, first: Int, count: Int, lag: UInt64 = 0, prepare: UInt64 = 0,
                           to file: FileHandle, write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws {
            try Task.checkCancellation()
            stage = "write"
            let start = now
            var written = false
            defer {
                batches.append(.init(firstOrdinal: first, frames: count, bytes: bytes.count, deadlineLagNS: lag,
                                     prepareNS: prepare, writeNS: now - start, written: written))
            }
            try write(file, bytes)
            written = true
            stage = "produce"
        }
    }

    struct ReceiverReport: Encodable {
        struct Refusal: Encodable {
            let ordinal: Int?
            let kind: String
            let bytes: Int
            let pendingFrames: Int
            let pendingBytes: Int
            let limits: [String]
        }

        struct Delivery: Encodable {
            let enqueuedNS: UInt64
            let frames: Int
            let enqueueToHandlerNS: UInt64
            let handlerNS: UInt64
            let enqueueToAcknowledgementNS: UInt64
        }

        var inputEnd: String?
        var readErrno: Int32?
        var firstRefusal: Refusal?
        var highWaterFrames = 0
        var highWaterBytes = 0
        var admitted: [String: Int] = [:]
        var admittedOrdinals: [Int] = []
        var delivered: [String: Int] = [:]
        var deliveredOrdinals: [Int] = []
        var applied: [String: Int] = [:]
        var appliedOrdinals: [Int] = []
        var droppedOrdinals: [Int] = []
        var optionalDrops = 0
        var applyNS: [UInt64] = []
        var acknowledgements: [Delivery] = []
        var sentinelOrdinal: Int?

        mutating func observe(_ observation: EventSocket.PreviewObservation) {
            switch observation {
            case .admitted(let frame, let frames, let bytes):
                let (kind, ordinal) = identity(frame)
                admitted[kind, default: 0] += 1
                if let ordinal { admittedOrdinals.append(ordinal) }
                highWaterFrames = max(highWaterFrames, frames)
                highWaterBytes = max(highWaterBytes, bytes)
            case .dropped(let frame):
                optionalDrops += 1
                if let ordinal = identity(frame).1 { droppedOrdinals.append(ordinal) }
            case .refused(let frame, let size, let frames, let bytes):
                let (kind, ordinal) = identity(frame)
                var limits: [String] = []
                if frames == EventSocket.batchFrameLimit { limits.append("frames") }
                if bytes + size > EventSocket.batchByteLimit { limits.append("bytes") }
                firstRefusal = .init(ordinal: ordinal, kind: kind, bytes: size, pendingFrames: frames,
                                     pendingBytes: bytes, limits: limits)
            case .inputEnded(let reason):
                switch reason {
                case .eof: inputEnd = "eof"
                case .overflow: inputEnd = "overflow"
                case .readError(let error): inputEnd = "readError"; readErrno = error
                case .incompleteFrame: inputEnd = "incompleteFrame"
                case .cancelled: inputEnd = "cancelled"
                case .writerFailed: inputEnd = "writerFailed"
                }
            case .acknowledged(let enqueued, let entered, let handled, let acknowledged, let frames):
                acknowledgements.append(.init(enqueuedNS: enqueued, frames: frames, enqueueToHandlerNS: entered - enqueued,
                                              handlerNS: handled - entered, enqueueToAcknowledgementNS: acknowledged - enqueued))
            }
        }

        mutating func recordDelivery(_ frames: [EventFrame], applied didApply: Bool, duration: UInt64) {
            if didApply { applyNS.append(duration) }
            for frame in frames {
                let (kind, ordinal) = identity(frame)
                delivered[kind, default: 0] += 1
                if let ordinal { deliveredOrdinals.append(ordinal) }
                guard didApply else { continue }
                applied[kind, default: 0] += 1
                if let ordinal { appliedOrdinals.append(ordinal) }
                if kind == "sentinel" { sentinelOrdinal = ordinal }
            }
        }
    }

    struct Retention: Encodable {
        let rows: Int
        let evicted: Int
        let previewBytes: Int
        let storedBytes: Int
        let releasedBodies: Int
        let selection: String?

        @MainActor init(_ store: FlowStore) {
            rows = store.order.count
            evicted = store.evicted
            previewBytes = store.previewBytes
            storedBytes = store.storedBytes
            releasedBodies = store.releasedBodies
            selection = store.selectedID
        }
    }

    struct Receipt: Encodable {
        let runID: String
        let pid = getpid()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        let buildLabel = ProcessInfo.processInfo.environment["MITTEN_BUSY_BUILD"]
        let buildHashes: [String: String]
        let startedNS: UInt64
        let endedNS: UInt64
        let seconds: Int?
        let options: [String]
        let seedRows: Int
        let plannedBatches: Int
        let plannedFrames: Int
        let attemptedWriteBytes: Int
        let writtenFrames: Int
        let wholeBatchWrites: Int
        let writeFailures: Int
        let appliedFromUnconfirmedWrites: Int
        let unappliedFullyWrittenFrames: Int
        let unappliedSuffix: Int
        let unappliedWithinPrefix: Int
        let outcome: Outcome
        let writer: WriterReport
        let receiver: ReceiverReport
        let retention: Retention
        let diagnostics: DiagnosticReport?
    }

    static let sentinel = "busy-fixture-end"
    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func identity(_ frame: EventFrame) -> (String, Int?) {
        guard case .event(let event) = frame else { return ("invalid", nil) }
        return (isSentinel(frame) ? "sentinel" : event.type.rawValue, event.fixtureOrdinal)
    }

    private static func isSentinel(_ frame: EventFrame) -> Bool {
        guard case .event(let event) = frame else { return false }
        return event.type == .diagnostic && event.category == sentinel
    }

    @MainActor
    static func run(in store: FlowStore, id: String, workload: Workload, ledgerURL: URL,
                    diagnostics: Bool = false,
                    openWriter: @escaping @Sendable (String) throws -> FileHandle = { try PreviewFixture.openWriter($0) },
                    automaticFlush: Bool = true,
                    holdAcknowledgement: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
                    observe: @escaping @Sendable (EventSocket.PreviewObservation) -> Void = { _ in },
                    socketReady: (EventSocket) -> Void = { _ in }) async throws -> Receipt {
        try Task.checkCancellation()
        guard store.sessionID == id else { throw CancellationError() }
        let started = now
        let seedRows = store.order.count
        let bodies = store.bodies
        var retention = Retention(store)
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                            reason: "Running the busy socket fixture")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let receiver = Mutex(ReceiverReport())
        let diagnosticProbe = diagnostics ? Diagnostics() : nil
        let ledger: FileHandle
        let socket: EventSocket
        let buildHashes: [String: String]
        do {
            ledger = try PrivateFS.createExclusive(ledgerURL.path)
            buildHashes = try loadedBuildHashes()
            socket = try EventSocket()
        } catch {
            store.end()
            store.settleBodies(id)
            throw error
        }
        defer { try? ledger.close() }

        let (terminal, finish) = AsyncStream<EventSocket.End>.makeStream()
        // A cancelled SwiftUI task still waits for the reader to deliver its admitted prefix.
        let drain = Task { @MainActor in
            var iterator = terminal.makeAsyncIterator()
            return await iterator.next()
        }
        socket.observePreview(.init(automaticFlush: automaticFlush, holdAcknowledgement: holdAcknowledgement,
                                    diagnostics: diagnosticProbe) { event in
            receiver.withLock { $0.observe(event) }
            observe(event)
        })
        socket.start { frames, end in
            let previousProbe = store.busyDiagnosticProbe
            store.busyDiagnosticProbe = diagnosticProbe?.apply
            defer { store.busyDiagnosticProbe = previousProbe }
            let current = store.sessionID == id
            let start = now
            if current, !frames.isEmpty { store.apply(frames.filter { !isSentinel($0) }, from: id) }
            let duration = now - start
            if current { retention = Retention(store) }
            receiver.withLock { $0.recordDelivery(frames, applied: current, duration: duration) }
            if let end {
                finish.yield(end)
                finish.finish()
            }
        }
        store.beginBusyPreviewWrites(id)
        socketReady(socket)

        let writer = Task.detached(priority: .userInitiated) {
            var report = WriterReport()
            do {
                try Task.checkCancellation()
                let file = try openWriter(socket.path)
                defer { try? file.close() }
                guard socket.confirmPreviewConnection() else { throw POSIXError(.ENOTCONN) }
                report.stage = "produce"
                try await workload.produce(file, &report)
                try Task.checkCancellation()
                report.stage = "close"
                try file.close()
                report.stage = "done"
                report.completed = true
            } catch {
                let error = error as NSError
                report.error = error.code
                report.errorDomain = error.domain
                if report.stage == "open" || report.stage == "close" { socket.finishPreviewInput(.writerFailed) }
            }
            report.endedNS = now
            return report
        }
        let end = await withTaskCancellationHandler {
            await drain.value
        } onCancel: {
            writer.cancel()
            socket.finishPreviewInput(.cancelled)
        }
        if end == .overflow || receiver.withLock({ $0.inputEnd == "readError" }) { writer.cancel() }
        let produced = await writer.value
        socket.stop()
        await socket.waitUntilClosed()
        store.finishBusyPreviewWrites(id)

        let received = receiver.withLock { $0 }
        let current = store.sessionID == id
        if current {
            store.end()
            store.settleBodies(id)
        }
        if let bodies { await Task { try? await bodies.waitForPendingCleanup() }.value }
        let covered = (received.appliedOrdinals + received.droppedOrdinals).sorted()
        let fullyWritten = Set(produced.batches.filter(\.written).flatMap { $0.firstOrdinal..<($0.firstOrdinal + $0.frames) })
        let last = min(workload.plannedFrames, covered.last ?? 0)
        let outcome: Outcome
        if end == .overflow { outcome = .overflowed }
        else if Task.isCancelled || !current { outcome = .cancelled }
        else if received.inputEnd == "readError" { outcome = .readerError }
        else if !produced.completed || produced.recordFailures > 0 { outcome = .producerError }
        else if received.inputEnd != "eof" { outcome = .readerError }
        else if received.sentinelOrdinal == workload.plannedFrames, produced.writtenFrames == workload.plannedFrames,
                covered == Array(1...workload.plannedFrames), received.appliedOrdinals == received.appliedOrdinals.sorted(),
                received.applied["invalid"] == nil, received.applied.values.reduce(0, +) == received.appliedOrdinals.count {
            outcome = .completed
        } else { outcome = .incomplete }

        let receipt = Receipt(runID: id, buildHashes: buildHashes, startedNS: started, endedNS: now,
                              seconds: workload.seconds, options: workload.options,
                              seedRows: seedRows, plannedBatches: workload.plannedBatches, plannedFrames: workload.plannedFrames,
                              attemptedWriteBytes: produced.batches.reduce(0) { $0 + $1.bytes }, writtenFrames: produced.writtenFrames,
                              wholeBatchWrites: produced.batches.filter(\.written).count,
                              writeFailures: produced.batches.filter { !$0.written }.count,
                              appliedFromUnconfirmedWrites: Set(received.appliedOrdinals).subtracting(fullyWritten).count,
                              unappliedFullyWrittenFrames: fullyWritten.subtracting(covered).count,
                              unappliedSuffix: workload.plannedFrames - last,
                              unappliedWithinPrefix: last - Set(covered.filter { $0 > 0 && $0 <= last }).count,
                              outcome: outcome, writer: produced, receiver: received, retention: retention,
                              diagnostics: diagnosticProbe?.report())
        try ledger.write(contentsOf: JSONEncoder().encode(receipt) + Data([10]))
        return receipt
    }

    // Foundation on macOS uses the system's per-user temporary directory even with TMPDIR set.
    static func scratchDirectory(_ environment: [String: String]) -> URL? {
        environment["MITTEN_BUSY_SCRATCH"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func loadedBuildHashes() throws -> [String: String] {
        guard let executable = Bundle.main.executableURL else { throw POSIXError(.ENOENT) }
        let debugLibrary = executable.deletingLastPathComponent()
            .appendingPathComponent("\(executable.lastPathComponent).debug.dylib")
        let binaries = FileManager.default.fileExists(atPath: debugLibrary.path) ? [executable, debugLibrary] : [executable]
        var hashes: [String: String] = [:]
        for binary in binaries {
            let file = try FileHandle(forReadingFrom: binary)
            defer { try? file.close() }
            var hash = SHA256()
            while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
            hashes[binary.lastPathComponent] = hash.finalize().hex()
        }
        return hashes
    }

    static func parcel(id: String, bodies: BodySpool?, allApps: Bool, headerFixture: Bool,
                       arguments: [String], environment: [String: String]) -> Workload {
        let bench = BusyBench.config
        let seconds = bench?.seconds ?? max(60, min(environment["MITTEN_BUSY_SECONDS"].flatMap(Int.init) ?? 60, 180))
        let prebuilt = environment["MITTEN_BUSY_PREBUILT"] == "1"
        let batches = seconds * 20
        let flows = bench?.flowsPerBatch ?? 5
        let planned = batches * (flows * 2 + (bodies == nil ? 0 : 1)) + (bench?.socketFrames(batches: batches) ?? 0)
            + (headerFixture ? 2 : 0) + 1
        let flags = ["--empty-preview", "--header-fixture", "--header-column-off", "--header-response", "--multipart-fixture",
                     "--compact", "--light", "--dark", "--compare-baseline", "--compare-requests", "--compare-json",
                     "--traffic-filter", "--scope-cycle", "--select"].filter(arguments.contains)
        let scratch = scratchDirectory(environment)
        let options = flags + [allApps ? "allApps" : "app", bodies == nil ? "noSpool" : "spool", prebuilt ? "prebuilt" : "live"]
            + (scratch == nil ? [] : ["privateScratch"])
        return Workload(seconds: seconds, options: options, plannedBatches: batches + 1, plannedFrames: planned) { file, report in
            try await produceParcel(to: file, report: &report, id: id, bodies: bodies, allApps: allApps,
                                    headerFixture: headerFixture, batches: batches, prebuilt: prebuilt,
                                    scratch: scratch ?? FileManager.default.temporaryDirectory)
        }
    }

    static func encode(_ frames: [EventFrame], first: Int, using encoder: JSONEncoder = JSONEncoder()) throws -> Data {
        var bytes = Data()
        for (offset, frame) in frames.enumerated() {
            guard case .event(var event) = frame else { throw POSIXError(.EINVAL) }
            event.fixtureOrdinal = first + offset
            bytes.append(try encoder.encode(event))
            bytes.append(10)
        }
        return bytes
    }

    private static func produceParcel(to file: FileHandle, report: inout WriterReport, id: String, bodies: BodySpool?,
                                      allApps: Bool, headerFixture: Bool, batches: Int, prebuilt: Bool, scratch: URL) async throws {
        let encoder = JSONEncoder()
        var ordinal = 1
        let bench = BusyBench.config
        var sockets = bench.map { BusyBench.Sockets(config: $0, session: id) }
        func prepare(_ batch: Int, report: inout WriterReport) throws -> (Data, Int, Int) {
            try Task.checkCancellation()
            let flows = bench?.flowsPerBatch ?? 5
            let indices = (0..<flows).map { (bench?.firstIndex ?? 40) + batch * flows + $0 }
            // Socket frames come first so a connection opened in this batch arrives before its exchanges.
            var frames = sockets?.frames(batch: batch) ?? []
            frames += indices.flatMap { index in
                let events = PreviewFixture.events(for: index, withLargeBody: true,
                                                   flowID: bodies == nil ? nil : PreviewFixture.busyID(index),
                                                   allApps: allApps, headerFixture: headerFixture, session: id)
                return bench.map { BusyBench.shape(events, index: index, body: $0.body, config: $0) } ?? events
            }
            if headerFixture && batch == 79 { frames.append(PreviewFixture.headerFixtureCompletion(in: id)) }
            if headerFixture && batch == 179 { frames.append(PreviewFixture.headerFixtureReplacement(in: id)) }
            if let bodies {
                report.recordAttempts += indices.count
                let records = indices.compactMap { PreviewFixture.spoolBody($0, in: bodies, bytes: bench?.storedBytes ?? 256 * 1024) }
                report.recordFailures += indices.count - records.count
                guard records.count == indices.count else { throw POSIXError(.EIO) }
                frames.append(.event(FlowEvent(sessionID: id, type: .stored, bodies: records)))
            }
            defer { ordinal += frames.count }
            let bytes = try encode(frames, first: ordinal, using: encoder)
            report.encodedBytes += bytes.count
            return (bytes, ordinal, frames.count)
        }

        // The comparison uses the same timestamp-independent sample bytes and encrypted body files,
        // staged before the timed socket loop. Use disk so the writer does not retain the whole stream.
        var staging: FileHandle?
        var indexed: [(bytes: Int, first: Int, count: Int)] = []
        if prebuilt {
            let url = scratch.appendingPathComponent("mitten-busy-\(id).wire")
            let scratch = try PrivateFS.createExclusive(url.path, flags: O_RDWR)
            try FileManager.default.removeItem(at: url)
            staging = scratch
            for batch in 0..<batches {
                let (bytes, first, count) = try prepare(batch, report: &report)
                try scratch.write(contentsOf: bytes)
                indexed.append((bytes.count, first, count))
            }
            try scratch.seek(toOffset: 0)
        }

        try await Task.sleep(for: .milliseconds(500))
        let clock = ContinuousClock()
        let start = clock.now
        let startNS = now
        report.scheduleStartedNS = startNS
        for batch in 0..<batches {
            let delay = (batch + 1) * 50
            try await clock.sleep(until: start + .milliseconds(delay))
            let entered = now
            let deadlineNS = startNS + UInt64(delay) * 1_000_000
            let lag = entered > deadlineNS ? entered - deadlineNS : 0
            let bytes: Data, first: Int, count: Int
            if let staging {
                let item = indexed[batch]
                guard let encoded = try staging.read(upToCount: item.bytes), encoded.count == item.bytes else {
                    throw POSIXError(.EIO)
                }
                (bytes, first, count) = (encoded, item.first, item.count)
            } else {
                (bytes, first, count) = try prepare(batch, report: &report)
            }
            try report.send(bytes, first: first, count: count, lag: lag, prepare: now - entered, to: file)
        }
        let marker = EventFrame.event(.init(sessionID: id, type: .diagnostic, category: sentinel))
        let bytes = try encode([marker], first: ordinal, using: encoder)
        report.encodedBytes += bytes.count
        try report.send(bytes, first: ordinal, count: 1, to: file)
    }
}

extension PreviewFixture {
    /// The busy fixture's flow IDs, in the engine's UUID form, so they name spool files.
    static func busyID(_ index: Int) -> String {
        String(format: "00000000-0000-4000-8000-%012x", index)
    }

    /// Writes one body (256 KiB unless a bench run asks otherwise) into the spool, encrypted as the engine would.
    static func spoolBody(_ index: Int, in bodies: BodySpool, bytes: Int = 256 * 1024) -> StoredRecord? {
        let record = StoredRecord(flowID: busyID(index), side: .response, bytes: bytes, complete: true)
        let contents = Data(repeating: UInt8(truncatingIfNeeded: index), count: record.bytes)
        guard let written = try? bodies.write(record.name, contents: contents), written == record.diskBytes else { return nil }
        return record
    }

    static func openWriter(_ path: String) throws -> FileHandle {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var noSIGPIPE: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        var deadline = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &deadline, socklen_t(MemoryLayout<timeval>.size))
        let result = UnixSocket.withAddress(path) { connect(fd, $0, $1) }
        guard result == 0 else { throw POSIXError.current }
        return file
    }
}
#endif
