import Darwin
import Dispatch
import Foundation

extension FlowEvent {
    // Only ordinary payloads may be shed. Lifecycle and control events are required.
    var optionalPreview: Bool {
        if type == .preview { return true }
        guard type == .websocket, let webSocket else { return false }
        return (webSocket.kind == .text || webSocket.kind == .binary)
            && webSocket.injected != true && webSocket.edited != true && webSocket.dropped != true
    }
}

final class EventSocket: @unchecked Sendable {
    enum End: Sendable { case eof, overflow }
    enum WriteFailure: Error, Sendable { case full, closed }
    /// Safe startup categories only; never retain a frame or its arbitrary fields for exit reporting.
    enum StartupFailure: String, Sendable {
        case versionMismatch, classifierUnavailable, rulesUnavailable
    }
    typealias FenceCompletion = @MainActor @Sendable (Bool) -> Void

    private struct InputFence: Sendable {
        let id: UUID
        let cutoff: ContinuousClock.Instant
        let completion: FenceCompletion
        var remaining: Int
    }

    static let batchByteLimit = 4 * 1024 * 1024
    static let batchFrameLimit = 256
    static let outgoingLimit = 1024 * 1024
    // Darwin's FIONREAD = _IOR('f', 127, int). Swift does not import this macro.
    private static let readableByteCount: UInt = 0x4004667f
    /// After a fatal write, how long the engine's earlier frames may still be read before the channel ends.
    static let inputDrainDeadline: DispatchTimeInterval = .milliseconds(500)

    let path: String
    var rulesPath: String { directory + "/rules" }
    private let directory: String
    private let queue = DispatchQueue(label: "Mitten event reader", qos: .userInitiated,
                                      autoreleaseFrequency: .workItem)
    private let listener: Int32
    private var acceptSource: DispatchSourceRead?
    private var readSource: DispatchSourceRead?
    // The engine's connection while it can take commands. The read source owns and closes the descriptor.
    private var connection: Int32 = -1
    private var outgoing = Data()
    private var writeRetryScheduled = false
    private var peer: pid_t = 0
    private var peerExited = false
    private var startupSession: String?
    private var startupReady = false
    private var startupFailure: StartupFailure?
    private var started = false
    private var descriptorOpen = false
    private var closeWaiters: [@Sendable () -> Void] = []
    private var flushSource: DispatchSourceTimer?
    /// The batching timer runs only while a batch or an input fence waits, so an idle capture wakes nothing.
    private var flushArmed = false
    static let flushInterval: DispatchTimeInterval = .milliseconds(50)
    /// The first delivery after a quiet spell. Half an interval keeps the old average wait, and keeps the timer out
    /// of step with a writer that itself sends every 50 ms, which would otherwise deliver its batches in pairs.
    static let firstFlushDelay: DispatchTimeInterval = .milliseconds(25)
    private var parser = FrameReader()
    private var frames: [EventFrame] = []
    private var batchBytes = 0
    /// HTTP previews have their own allowance. WebSocket messages can use the rest
    /// of the batch. Track their wire sizes to displace just enough for required events.
    private var previewFrames = 0
    private var previewBytes = 0
    private var webSocketSizes: [Int] = []
    private var droppedPreviews = 0
    static let previewFrameAllowance = 32
    static let previewByteAllowance = 1024 * 1024
    private var outstandingDeliveries = 0
    private var deliveryOutstanding: Bool { outstandingDeliveries > 0 }
    private var finalDeliveryPosted = false
    private var end: End?
    private var inputEnded = false
    private var closed = false
    private var handler: (@MainActor ([EventFrame], End?) -> Void)?
    private var inputFence: InputFence?
    private var readSuspendedForFence = false

    init() throws {
        directory = try PrivateFS.makeTempDirectory(prefix: "mitten")
        path = directory + "/events"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        do {
            guard listener >= 0 else { throw POSIXError(.EIO) }
            let listener = listener
            let result = UnixSocket.withAddress(path) { bind(listener, $0, $1) }
            guard fcntl(listener, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(listener, F_SETFL, O_NONBLOCK) == 0,
                  result == 0, listen(listener, 4) == 0 else { throw POSIXError(.EIO) }
        } catch {
            if listener >= 0 { Darwin.close(listener) }
            unlink(path)
            rmdir(directory)
            throw error
        }
    }

    /// Accepts one connection, and only from `peer`: the launched engine in a capture, or this
    /// process for previews and tests. The kernel reports the connecting process.
    func start(peer: pid_t = getpid(), startupSession: String? = nil,
               handler: @escaping @MainActor ([EventFrame], End?) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.closed, !self.started, !self.peerExited else { return }
            self.started = true
            self.peer = peer
            self.startupSession = startupSession
            self.handler = handler
            let source = DispatchSource.makeReadSource(fileDescriptor: self.listener, queue: self.queue)
            let descriptor = self.listener
            source.setCancelHandler { Darwin.close(descriptor) }
            source.setEventHandler { [weak self] in _ = self?.acceptConnection() }
            self.acceptSource = source
            #if DEBUG
            if let checkQueued = self.previewProbe?.checkQueuedPeerForTesting {
                checkQueued(self.acceptPreviewPeer())
            }
            #endif
            source.resume()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .distantFuture, repeating: .never)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if let fence = self.inputFence, ContinuousClock.now >= fence.cutoff { self.failInputFence() }
                #if DEBUG
                if self.previewProbe?.automaticFlush == false { return }
                #endif
                // Stop only after a tick with nothing to deliver. Under steady traffic the timer keeps its phase,
                // so batches arriving every 50 ms are not delivered two at a time.
                let waiting = !self.frames.isEmpty || self.end != nil
                self.flush()
                if !waiting { self.disarmFlushIfIdle() }
            }
            self.flushSource = timer
            timer.resume()
        }
    }

    /// Queue the exit cutoff from Foundation's notification without waiting for the main actor.
    func peerDidExit() {
        queue.async { self.finishPeerInput() }
    }

    /// Snapshot final startup evidence off main. Read only an already authenticated connection,
    /// nonblocking and at most 4 MiB, through the normal bounded parser and batch admission.
    /// A closed or unauthenticated peer is never accepted here, even if it queued a connection.
    func startupFailureAfterExit() async -> StartupFailure? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.finishPeerInput()
                continuation.resume(returning: self.startupFailure)
            }
        }
    }

    private func finishPeerInput() {
        peerExited = true
        acceptSource?.cancel()
        // Live and Local Project streams keep their normal delivery/fence ordering. Only an
        // All Apps startup needs a diagnostic snapshot independent of main delivery.
        guard startupSession != nil, !startupReady else { return }
        if let source = readSource, !closed, !inputEnded {
            let fd = Int32(source.handle)
            #if DEBUG
            previewProbe?.beforeExitInputSample?()
            #endif
            var readable: CInt = 0
            if ioctl(fd, Self.readableByteCount, &readable) == 0, readable > 0 {
                #if DEBUG
                previewProbe?.didSampleExitInput?(Int(readable))
                #endif
                var remaining = min(Self.batchByteLimit, Int(readable))
                for _ in 0..<64 {
                    guard !inputEnded, remaining > 0 else { break }
                    let count = readFrames(fd, limit: min(65536, remaining))
                    guard count > 0 else { break }
                    remaining -= count
                }
            }
        }
        // No descendant retaining the descriptor can add frames after the sampled prefix.
        endInput()
    }

    func stop() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.handler = nil
            self.frames.removeAll()
            self.endWrites()
            _ = self.takeInputFence()
            self.readSource?.cancel()
            self.acceptSource?.cancel()
            self.flushSource?.cancel()
            // The accept source owns the listener once started.
            if !self.started { Darwin.close(self.listener) }
            unlink(self.path)
            unlink(self.rulesPath)
            rmdir(self.directory)
        }
    }

    /// Call after Stop. The socket queue orders this callback after any batch it already sent to main.
    func afterPendingDelivery(_ completion: @escaping @MainActor @Sendable () -> Void) {
        queue.async { DispatchQueue.main.async(execute: completion) }
    }

    /// An abruptly exited live engine can leave one admitted batch behind an outstanding ACK.
    /// Post that bounded batch once, ordered after earlier main deliveries, before the owner ends
    /// its presentation. No new reads, ACK wait, or handler wait on the socket queue is needed.
    func deliverPendingBeforeExit() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.postFinalDelivery()
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// On the reader queue, sample the unread byte prefix and deliver it through the normal main handler.
    /// The completion runs on main between that handler and any delivery containing bytes beyond the cut.
    func fenceInput(id: UUID, until cutoff: ContinuousClock.Instant, completion: @escaping FenceCompletion) {
        queue.async {
            let fd = self.connection
            guard !self.closed, !self.inputEnded, fd >= 0, self.inputFence == nil, ContinuousClock.now < cutoff else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            #if DEBUG
            self.previewProbe?.beforeInputFenceSample?()
            #endif
            var readable: CInt = 0
            guard ioctl(fd, Self.readableByteCount, &readable) == 0, readable >= 0 else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.inputFence = InputFence(id: id, cutoff: cutoff, completion: completion, remaining: Int(readable))
            // The timer enforces the cutoff.
            self.armFlush()
            #if DEBUG
            self.previewProbe?.didSampleInputFence?(Int(readable))
            #endif
            if readable == 0 { self.reachInputFence(fd) }
        }
    }

    func cancelInputFence(id: UUID) {
        queue.async {
            if self.inputFence?.id == id { _ = self.takeInputFence() }
        }
    }

    private func takeInputFence() -> InputFence? {
        let fence = inputFence
        inputFence = nil
        if readSuspendedForFence {
            readSuspendedForFence = false
            readSource?.resume()
        }
        return fence
    }

    private func failInputFence() {
        if let fence = takeInputFence() { DispatchQueue.main.async { fence.completion(false) } }
    }

    private func reachInputFence(_ fd: Int32) {
        // A zero byte count also occurs on an idle connection. Peek to honour an observed EOF
        // without consuming any input that arrived after the sample.
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK)
        if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
            finishRead(error: count < 0 ? errno : nil)
        } else if count < 0 && errno == EINTR {
            failInputFence()
        } else if frames.isEmpty {
            if let fence = takeInputFence() { DispatchQueue.main.async { fence.completion(true) } }
        } else if deliveryOutstanding {
            // The ACK will send the final prefix batch. Keep its accumulator free of later bytes.
            readSource?.suspend()
            readSuspendedForFence = true
        } else {
            flush()
        }
    }

    /// The project handoff cannot commit after the reader has observed terminal transport state.
    func claimProjectReadiness() -> Bool {
        queue.sync { !closed && !inputEnded && end == nil && connection >= 0 }
    }

    var projectDroppedPreviews: Int { queue.sync { droppedPreviews } }

    #if DEBUG
    var hasPendingDeliveryForTesting: Bool { queue.sync { deliveryOutstanding } }
    var hasFinalDeliveryForTesting: Bool { queue.sync { finalDeliveryPosted } }
    var isInputFenceSuspendedForTesting: Bool { queue.sync { readSuspendedForFence } }

    enum PreviewInputEnd: Equatable, Sendable {
        case eof, overflow, readError(Int32), incompleteFrame, cancelled, writerFailed
    }

    enum PreviewObservation: Sendable {
        case admitted(EventFrame, frames: Int, bytes: Int)
        case dropped(EventFrame)
        case refused(EventFrame, size: Int, frames: Int, bytes: Int)
        case inputEnded(PreviewInputEnd)
        case acknowledged(enqueued: UInt64, entered: UInt64, handled: UInt64, acknowledged: UInt64, frames: Int)
    }

    struct PreviewProbe: Sendable {
        var automaticFlush = true
        var holdAcknowledgement: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)?
        var checkQueuedPeerForTesting: (@Sendable (Bool) -> Void)?
        var beforeInputFenceSample: (@Sendable () -> Void)?
        var didSampleInputFence: (@Sendable (Int) -> Void)?
        var beforeExitInputSample: (@Sendable () -> Void)?
        var didSampleExitInput: (@Sendable (Int) -> Void)?
        var diagnostics: BusyPreview.Diagnostics?
        let observe: @Sendable (PreviewObservation) -> Void
    }

    private var previewProbe: PreviewProbe?

    /// Configure before starting the Debug fixture. All observations arrive on the reader queue.
    func observePreview(_ probe: PreviewProbe) {
        queue.async { self.previewProbe = probe }
    }

    func flushPreviewForTesting() {
        queue.sync { flush() }
    }

    func enqueueReadForTesting() {
        queue.async {
            if self.connection >= 0 { self.readFrames(self.connection) }
        }
    }

    /// A short-lived same-process writer must stay connected until the listener verifies its peer PID.
    func confirmPreviewConnection() -> Bool {
        queue.sync { acceptPreviewPeer() }
    }

    private func acceptPreviewPeer() -> Bool {
        guard !closed, !inputEnded else { return false }
        while connection < 0, acceptConnection() {}
        return connection >= 0
    }

    /// Close the peer and deliver the admitted prefix, even if the writer never connected.
    func finishPreviewInput(_ reason: PreviewInputEnd) {
        queue.async {
            guard !self.inputEnded, !self.closed else { return }
            self.previewProbe?.observe(.inputEnded(reason))
            self.acceptSource?.cancel()
            self.endWrites()
            self.endInput()
        }
    }
    #endif

    private func acceptConnection() -> Bool {
        guard !closed, !peerExited, !inputEnded, connection < 0 else { return false }
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return false }
        var user: uid_t = 0
        var group: gid_t = 0
        var noSIGPIPE: Int32 = 1
        // A process of the same user that connects first is refused, and the listener waits for the expected peer.
        guard getpeereid(fd, &user, &group) == 0, user == getuid(),
              UnixSocket.peerPID(fd) == peer,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(fd)
            return true
        }
        acceptSource?.cancel()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        descriptorOpen = true
        // Strong capture: the cancel handler must report closure, and it is released after cancellation.
        source.setCancelHandler {
            Darwin.close(fd)
            self.descriptorOpen = false
            let waiters = self.closeWaiters
            self.closeWaiters.removeAll()
            for waiter in waiters { waiter() }
        }
        source.setEventHandler { [weak self] in _ = self?.readFrames(fd) }
        readSource = source
        connection = fd
        source.resume()
        return true
    }

    /// Returns once the engine's connection has closed, or at once if it never connected. Call after `stop()`.
    func waitUntilClosed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.descriptorOpen {
                    self.closeWaiters.append { continuation.resume() }
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Queues one newline-terminated command for the engine, in call order. `completion` runs on the
    /// socket's queue: nil when the frame is queued, `.full` past the outgoing limit, or `.closed`
    /// before the engine connects or after the connection ends.
    func write(_ frame: Data, completion: @escaping @Sendable (WriteFailure?) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.connection >= 0 else { return completion(.closed) }
            guard self.outgoing.count + frame.count <= Self.outgoingLimit else { return completion(.full) }
            self.outgoing.append(frame)
            completion(nil)
            self.drainWrites()
        }
    }

    private func drainWrites() {
        while connection >= 0, !outgoing.isEmpty {
            let count = outgoing.withUnsafeBytes { Darwin.write(connection, $0.baseAddress, $0.count) }
            if count > 0 {
                outgoing.removeFirst(count)
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                // The engine reads commands continuously, so a full buffer clears quickly.
                guard !writeRetryScheduled else { return }
                writeRetryScheduled = true
                queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
                    self?.writeRetryScheduled = false
                    self?.drainWrites()
                }
                return
            } else {
                // A failed write leaves a partial frame on the stream, so commands end now. Frames
                // the engine sent before it went may still be unread: keep reading them, under
                // the usual batch limits, until end of file or a short deadline.
                endWrites()
                queue.asyncAfter(deadline: .now() + Self.inputDrainDeadline) { [weak self] in self?.endInput() }
                return
            }
        }
    }

    private func endInput() {
        guard !inputEnded, !closed else { return }
        end = end ?? .eof
        inputEnded = true
        endWrites()
        _ = takeInputFence()
        readSource?.cancel()
        postFinalDelivery()
    }

    /// Terminal input has no later batch to protect. Main's FIFO delivery order supplies the
    /// ordering; one final bounded post need not depend on the previous handler's ACK.
    private func postFinalDelivery() {
        guard !finalDeliveryPosted else { return }
        flush(allowOutstanding: true)
        finalDeliveryPosted = true
    }

    private func endWrites() {
        connection = -1
        outgoing.removeAll()
    }

    private func fitsInBatch(_ size: Int) -> Bool {
        frames.count < Self.batchFrameLimit && batchBytes + size <= Self.batchByteLimit
    }

    /// Called only when the incoming frame would exceed the batch limit. HTTP previews can
    /// be superseded as bodies arrive, while a WebSocket message is only reported once.
    private func makeRoom(for frame: EventFrame, size: Int) {
        if case .event(let event) = frame, event.type == .preview { return }
        if !webSocketSizes.isEmpty && !deliveryOutstanding {
            flush()
            return
        }
        if previewBytes > 0 {
            let before = frames.count
            frames.removeAll { buffered in
                guard case .event(let event) = buffered, event.type == .preview else { return false }
                #if DEBUG
                previewProbe?.observe(.dropped(buffered))
                #endif
                return true
            }
            droppedPreviews += before - frames.count
            batchBytes -= previewBytes
            #if DEBUG
            previewProbe?.diagnostics?.drop(allowance: false, displaced: before - frames.count)
            previewProbe?.diagnostics?.occupancy(bytes: batchBytes)
            #endif
            // Do not refill the freed space with more HTTP previews in this batch.
            previewFrames = Self.previewFrameAllowance
            previewBytes = 0
        }
        if case .event(let event) = frame, event.optionalPreview { return }
        // Retain the ordered prefix. Sequence numbers let the inspector report gaps.
        while !fitsInBatch(size), let bytes = webSocketSizes.popLast() {
            guard let index = frames.lastIndex(where: { buffered in
                if case .event(let event) = buffered { return event.optionalPreview }
                return false
            }) else { break }
            #if DEBUG
            previewProbe?.diagnostics?.drop(allowance: false, displaced: 1)
            previewProbe?.observe(.dropped(frames[index]))
            #endif
            frames.remove(at: index)
            batchBytes -= bytes
            droppedPreviews += 1
        }
        if !fitsInBatch(size) { flush() }
    }

    @discardableResult
    private func readFrames(_ fd: Int32, limit readLimit: Int = 64 * 1024) -> Int {
        guard !inputEnded, !closed, !readSuspendedForFence else { return 0 }
        // Yield between reads so the batching timer and cancellation can run under load.
        let limit = min(readLimit, inputFence?.remaining ?? Int.max)
        var bytes = [UInt8](repeating: 0, count: limit)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            var decoder = parser
            decoder.consume(Data(bytes.prefix(count))) { frame, size in
                if !fitsInBatch(size) { makeRoom(for: frame, size: size) }
                if case .event(let event) = frame, event.optionalPreview {
                    let overAllowance = event.type == .preview &&
                        (previewFrames >= Self.previewFrameAllowance || previewBytes + size > Self.previewByteAllowance)
                    guard !overAllowance, fitsInBatch(size) else {
                        droppedPreviews += 1
                        #if DEBUG
                        previewProbe?.diagnostics?.drop(allowance: overAllowance)
                        previewProbe?.observe(.dropped(frame))
                        #endif
                        return true
                    }
                    if event.type == .websocket {
                        webSocketSizes.append(size)
                    } else {
                        previewFrames += 1
                        previewBytes += size
                    }
                    frames.append(frame)
                    batchBytes += size
                    #if DEBUG
                    previewProbe?.diagnostics?.occupancy(bytes: batchBytes)
                    previewProbe?.observe(.admitted(frame, frames: frames.count, bytes: batchBytes))
                    #endif
                    return true
                }
                guard fitsInBatch(size) else {
                    // A stalled consumer cannot retain another batch. Keep the accepted prefix and end capture.
                    end = .overflow
                    #if DEBUG
                    previewProbe?.observe(.refused(frame, size: size, frames: frames.count, bytes: batchBytes))
                    previewProbe?.observe(.inputEnded(.overflow))
                    #endif
                    return false
                }
                frames.append(frame)
                batchBytes += size
                self.retainStartupFailure(frame)
                #if DEBUG
                previewProbe?.diagnostics?.occupancy(bytes: batchBytes)
                previewProbe?.observe(.admitted(frame, frames: frames.count, bytes: batchBytes))
                #endif
                return true
            }
            parser = decoder
            if end != nil { endInput(); return count }
            if !frames.isEmpty { armFlush() }
            if inputFence != nil {
                inputFence?.remaining -= count
                if inputFence?.remaining == 0 { reachInputFence(fd) }
            }
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            finishRead(error: count < 0 ? errno : nil)
        } else if errno == EAGAIN {
            failInputFence()
        }
        return count
    }

    private func retainStartupFailure(_ frame: EventFrame) {
        guard !startupReady, case .event(let event) = frame, event.sessionID == startupSession else { return }
        if event.type == .ready, event.mode == nil, event.listenerPort == nil {
            startupReady = true
        } else if event.type == .diagnostic, let category = event.category,
                  let failure = StartupFailure(rawValue: category) {
            // Match CaptureSession's classification priority within the pre-ready prefix.
            let priority: [StartupFailure] = [.versionMismatch, .classifierUnavailable, .rulesUnavailable]
            if startupFailure == nil || priority.firstIndex(of: failure)! < priority.firstIndex(of: startupFailure!)! {
                startupFailure = failure
            }
        }
    }

    private func finishRead(error: Int32?) {
        #if DEBUG
        if let previewProbe {
            let reason: PreviewInputEnd = error.map { .readError($0) } ?? (parser.hasIncompleteFrame ? .incompleteFrame : .eof)
            previewProbe.observe(.inputEnded(reason))
        }
        #endif
        if parser.hasIncompleteFrame, frames.count < Self.batchFrameLimit, batchBytes < Self.batchByteLimit {
            frames.append(.invalid)
            batchBytes += 1
            #if DEBUG
            previewProbe?.diagnostics?.occupancy(bytes: batchBytes)
            previewProbe?.observe(.admitted(.invalid, frames: frames.count, bytes: batchBytes))
            #endif
        }
        endInput()
    }

    private func flush(allowOutstanding: Bool = false) {
        #if DEBUG
        if !closed, !finalDeliveryPosted, deliveryOutstanding, !allowOutstanding, !frames.isEmpty {
            previewProbe?.diagnostics?.blockedFlush()
        }
        #endif
        guard !closed, !finalDeliveryPosted, !deliveryOutstanding || allowOutstanding,
              !frames.isEmpty || end != nil, let handler else { return }
        outstandingDeliveries += 1
        let batch = frames
        #if DEBUG
        let bytes = batchBytes
        #endif
        let terminal = end
        let fence = inputFence?.remaining == 0 ? takeInputFence() : nil
        frames = []
        batchBytes = 0
        previewFrames = 0
        previewBytes = 0
        webSocketSizes.removeAll(keepingCapacity: true)
        end = nil
        #if DEBUG
        let previewProbe = self.previewProbe
        let enqueued = previewProbe == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        let diagnostics = previewProbe?.diagnostics
        let delivery = diagnostics?.enqueue(frames: batch.count, at: enqueued)
        #endif
        DispatchQueue.main.async { [weak self] in
            #if DEBUG
            if let previewProbe, let self {
                let entered = DispatchTime.now().uptimeNanoseconds
                let started = diagnostics?.clock()
                diagnostics?.apply.phases = .init()
                handler(batch, terminal)
                fence?.completion(true)
                let handled = DispatchTime.now().uptimeNanoseconds
                let evidence = diagnostics.map { probe in
                    var span = BusyPreview.Span()
                    if let started { span.add(from: started, to: probe.clock()) }
                    return (span: span, phases: probe.apply.phases)
                }
                let acknowledge: @Sendable () -> Void = {
                    self.queue.async {
                        let acknowledged = DispatchTime.now().uptimeNanoseconds
                        if let delivery, let evidence {
                            diagnostics?.acknowledge(.init(sequence: delivery.sequence, frames: batch.count, bytes: bytes,
                                                          enqueuedNS: enqueued, enteredNS: entered, handledNS: handled,
                                                          acknowledgedNS: acknowledged, oldestPendingAgeNS: delivery.age,
                                                          handler: evidence.span, phases: evidence.phases))
                        }
                        previewProbe.observe(.acknowledged(enqueued: enqueued, entered: entered, handled: handled,
                                                          acknowledged: acknowledged, frames: batch.count))
                        self.acknowledgeDelivery()
                    }
                }
                if let hold = previewProbe.holdAcknowledgement { hold(acknowledge) }
                else { acknowledge() }
                return
            }
            #endif
            handler(batch, terminal)
            fence?.completion(true)
            guard let self else { return }
            self.queue.async { self.acknowledgeDelivery() }
        }
    }

    /// Starts the batching timer for a new batch or fence. While traffic keeps arriving it keeps its 50 ms rhythm.
    private func armFlush() {
        guard !flushArmed, !closed, let flushSource else { return }
        flushArmed = true
        flushSource.schedule(deadline: .now() + Self.firstFlushDelay, repeating: Self.flushInterval, leeway: .milliseconds(8))
    }

    /// Stops the timer once nothing waits for it: no admitted frames, no terminal end and no input fence.
    /// An idle capture then wakes this queue once after its last batch rather than twenty times a second.
    private func disarmFlushIfIdle() {
        guard flushArmed, frames.isEmpty, end == nil, inputFence == nil else { return }
        flushArmed = false
        flushSource?.schedule(deadline: .distantFuture, repeating: .never)
    }

    private func acknowledgeDelivery() {
        if outstandingDeliveries > 0 { outstandingDeliveries -= 1 }
        if !deliveryOutstanding, end != nil || inputFence?.remaining == 0 { flush() }
    }
}
