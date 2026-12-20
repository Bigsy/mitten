#if DEBUG
import AppKit
import Darwin
import Foundation
import Synchronization

/// Workload shapes and measurements for Scripts/bench-traffic.py.
/// Nothing here runs unless a busy preview is launched with MITTEN_BENCH_REPORT.
enum BusyBench {
    enum Body: String, Sendable { case large, small, json, binary }

    struct Config: Sendable {
        let report: URL
        var seconds: Int?
        var flowsPerBatch = 5
        var body = Body.large
        var seedRows = 0
        var webSockets = 0
        var webSocketMessages = 0
        var storedBytes = 256 * 1024
        var select: String?
        var interact: [String] = []
        var minimize = false
        var idle = false
        /// Spreads the timed exchanges over this many domains, as a long All Apps capture does in the sidebar.
        var hosts: Int?
        /// Fixture rows start at 1,000 seconds while the seeded tunnels use the wall clock, which
        /// leaves arrival order and start order permanently different. Rebased rows start after them.
        var rebase = true
        let epoch = Date().timeIntervalSince1970 + 60

        init?(arguments: [String], environment: [String: String]) {
            guard arguments.contains("--preview"), arguments.contains("--busy-fixture"),
                  let path = environment["MITTEN_BENCH_REPORT"], !path.isEmpty else { return nil }
            report = URL(fileURLWithPath: path)
            func number(_ key: String, _ range: ClosedRange<Int>) -> Int? {
                environment[key].flatMap(Int.init).map { min(max($0, range.lowerBound), range.upperBound) }
            }
            seconds = number("MITTEN_BENCH_SECONDS", 5...600)
            flowsPerBatch = number("MITTEN_BENCH_FLOWS", 1...50) ?? 5
            body = environment["MITTEN_BENCH_BODY"].flatMap(Body.init) ?? .large
            seedRows = number("MITTEN_BENCH_SEED", 0...20_000) ?? 0
            webSockets = number("MITTEN_BENCH_WS", 0...64) ?? 0
            webSocketMessages = webSockets == 0 ? 0 : number("MITTEN_BENCH_WS_MESSAGES", 0...200) ?? 0
            storedBytes = number("MITTEN_BENCH_STORED_BYTES", 1...(1024 * 1024)) ?? storedBytes
            select = environment["MITTEN_BENCH_SELECT"]
            interact = environment["MITTEN_BENCH_INTERACT"]?.split(separator: ",").map(String.init) ?? []
            minimize = environment["MITTEN_BENCH_MINIMIZE"] == "1"
            idle = environment["MITTEN_BENCH_IDLE"] == "1"
            hosts = number("MITTEN_BENCH_HOSTS", 1...2_000)
            rebase = environment["MITTEN_BENCH_REBASE"] != "0"
        }

        /// The first fixture index the timed stream uses, after the preview's own rows and the seeds.
        var firstIndex: Int { 40 + seedRows }
        /// Batches between one socket closing and its replacement opening.
        static let rotation = 100

        func socketFrames(batches: Int) -> Int {
            guard webSockets > 0 else { return 0 }
            let rotations = webSockets > 1 ? (batches - 1) / Self.rotation : 0
            return batches * webSocketMessages + rotations * 3
        }

        func started(_ index: Int) -> Double { epoch + Double(index) / 100 }
    }

    static let config = Config(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)

    // About 48 KiB of nested JSON: under the preview limit, so each row keeps a complete document.
    private static let document: String = {
        let item = #"{"sku":"PARCEL-0000","warehouse":"bristol","quantity":12,"price":{"amount":1999,"currency":"GBP"},"tags":["fragile","tracked"]}"#
        return "[" + Array(repeating: item, count: 48 * 1024 / (item.utf8.count + 1)).joined(separator: ",") + "]"
    }()

    /// Gives one fixture exchange the run's body shape and a start time that follows arrival order.
    static func shape(_ frames: [EventFrame], index: Int, body: Body, config: Config) -> [EventFrame] {
        frames.map { frame in
            guard case .event(var event) = frame else { return frame }
            if config.rebase {
                let fixtureStart = 1_000 + Double(index)
                if event.started != nil { event.started = config.started(index) }
                if let ended = event.ended { event.ended = config.started(index) + (ended - fixtureStart) }
            }
            if let hosts = config.hosts, let url = event.url, var components = URLComponents(string: url) {
                components.host = "h\(index % hosts).parcel.test"
                event.url = components.string ?? url
            }
            if event.type == .response, let preview = event.response?.body, preview.kind != .empty {
                switch body {
                case .large: break
                case .small:
                    let text = #"{"status":"ok","index":\#(index)}"#
                    event.response?.body = .init(kind: .text, text: text, mime: "application/json",
                                                 byteCount: text.utf8.count, replayUTF8: true)
                case .json:
                    let text = #"{"index":\#(index),"items":\#(document)}"#
                    event.response?.body = .init(kind: .text, text: text, mime: "application/json",
                                                 byteCount: text.utf8.count, replayUTF8: true)
                case .binary:
                    event.response?.headers = [Header("Content-Type", "application/octet-stream")]
                    event.response?.body = .init(kind: .binary, mime: "application/octet-stream", byteCount: 5 * 1024 * 1024)
                }
            }
            return .event(event)
        }
    }

    /// Concurrent socket connections for the timed stream. Socket 0 stays open for the whole run;
    /// the others close and reopen in turn, as connections do in a long capture.
    struct Sockets {
        let config: Config
        let session: String
        private var sequences: [Int: Int] = [:]
        private var active: [Int]
        private var next: Int
        private var ordinal = 0

        init(config: Config, session: String) {
            self.config = config
            self.session = session
            active = Array(0..<config.webSockets)
            next = config.webSockets
        }

        static func id(_ socket: Int) -> String { "bench-ws-\(socket)" }

        static func opening(_ socket: Int, session: String, started: Double) -> [EventFrame] {
            let headers = [Header("Connection", "Upgrade"), Header("Upgrade", "websocket")]
            let upgrade = FlowEvent(sessionID: session, type: .response, flowID: id(socket), method: "GET",
                                    url: "https://api.parcel.test/v1/tracking/\(socket)", started: started - 0.004,
                                    ended: started - 0.002, status: 101, statusReason: "Switching Protocols",
                                    request: .init(headers: headers), response: .init(headers: headers),
                                    origin: .init(pid: PreviewFixture.target.pid, path: PreviewFixture.parcelPath))
            let open = WebSocketEvent(kind: .open, sequence: 0, timestamp: started - 0.002)
            return [.event(upgrade), .event(.init(sessionID: session, type: .websocket, flowID: id(socket), webSocket: open))]
        }

        mutating func frames(batch: Int) -> [EventFrame] {
            guard config.webSockets > 0 else { return [] }
            let time = config.started(config.firstIndex + batch * config.flowsPerBatch)
            var frames: [EventFrame] = []
            if config.webSockets > 1, batch > 0, batch % Config.rotation == 0 {
                let closing = active.remove(at: 1)
                let close = WebSocketEvent(kind: .close, sequence: (sequences[closing] ?? 0) + 1, timestamp: time - 0.003,
                                           code: 1000, reason: "Tracking complete")
                frames.append(.event(.init(sessionID: session, type: .websocket, flowID: Self.id(closing), webSocket: close)))
                frames += Self.opening(next, session: session, started: time)
                active.append(next)
                next += 1
            }
            for _ in 0..<config.webSocketMessages {
                let socket = active[ordinal % active.count]
                let sequence = (sequences[socket] ?? 0) + 1
                sequences[socket] = sequence
                let data = Data(#"{"order":\#(ordinal),"state":"packed","socket":\#(socket),"note":"synthetic tracking update"}"#.utf8)
                let message = WebSocketEvent(kind: .text, sequence: sequence, timestamp: time - 0.001,
                                             fromClient: ordinal % 3 == 0, byteCount: data.count, payload: data)
                frames.append(.event(.init(sessionID: session, type: .websocket, flowID: Self.id(socket), webSocket: message)))
                ordinal += 1
            }
            return frames
        }
    }

    struct Sample: Encodable {
        let atNS: UInt64
        let processCPUNS: UInt64
        let mainCPUNS: UInt64
        let footprint: UInt64
        let instructions: UInt64
        let cycles: UInt64
        let rows: Int
        let evicted: Int
    }

    struct Interaction: Encodable {
        let kind: String
        let atNS: UInt64
        let settleNS: UInt64
        let passes: Int
    }

    struct WindowState: Encodable {
        var visibleAtStart = false
        var visibleAtEnd = false
        var miniaturized = false
        var width = 0.0
        var height = 0.0
        var scale = 0.0
        var viewportRows = 0
    }

    struct Report: Encodable {
        let pid = getpid()
        let build = ProcessInfo.processInfo.environment["MITTEN_BUSY_BUILD"]
        let options: [String: String]
        let ledger: String?
        let startedNS: UInt64
        let endedNS: UInt64
        let pingIntervalNS: UInt64
        let pingSentNS: [UInt64]
        let pingLatencyNS: [UInt64]
        let samples: [Sample]
        let interactions: [Interaction]
        let window: WindowState
        let selectionAtStart: String?
        let selectionAtEnd: String?
        let rowLimit: Int
    }

    private struct Shared {
        var outstanding = false
        var pingSentNS: [UInt64] = []
        var pingLatencyNS: [UInt64] = []
        var mainCPUNS: UInt64 = 0
        var rows = 0
        var evicted = 0
        var samples: [Sample] = []
        var ticks = 0
    }

    private final class Recorder: Sendable {
        let state = Mutex(Shared())
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    private static let pingInterval: UInt64 = 10_000_000

    private static func processUsage() -> (cpu: UInt64, footprint: UInt64, instructions: UInt64, cycles: UInt64) {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return (0, 0, 0, 0) }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = info.ri_user_time + info.ri_system_time
        return (ticks * UInt64(timebase.numer) / UInt64(timebase.denom), info.ri_phys_footprint, info.ri_instructions, info.ri_cycles)
    }

    @MainActor
    final class Run {
        let config: Config
        private let store: FlowStore
        private weak var window: NSWindow?
        private let recorder = Recorder()
        private let queue = DispatchQueue(label: "Mitten bench probe", qos: .userInteractive)
        private var timer: DispatchSourceTimer?
        private var driver: Task<Void, Never>?
        private var interactions: [Interaction] = []
        private var state = WindowState()
        private var startedNS: UInt64 = 0
        private var selectionAtStart: String?

        init(_ config: Config, store: FlowStore, window: NSWindow?) {
            self.config = config
            self.store = store
            self.window = window ?? NSApp.windows.first { $0.isVisible && $0.contentView != nil }
        }

        /// Fills the table before the timed stream, then applies the run's sockets and selection.
        func seed(session: String) {
            let spool = store.bodies != nil
            var index = 40
            while index < config.firstIndex {
                let end = min(index + 250, config.firstIndex)
                let frames = (index..<end).flatMap { item in
                    BusyBench.shape(PreviewFixture.events(for: item, withLargeBody: true,
                                                          flowID: spool ? PreviewFixture.busyID(item) : nil,
                                                          allApps: store.target == nil, session: session),
                                    index: item, body: .small, config: config)
                }
                store.apply(frames, from: session)
                index = end
            }
            for socket in 0..<config.webSockets {
                store.apply(Sockets.opening(socket, session: session, started: config.started(config.firstIndex) - 0.005),
                            from: session)
            }
            switch config.select {
            case "none": store.selectedID = nil
            case "ws": store.selectedID = Sockets.id(0)
            case "first": store.selectedID = store.order.first
            case let id?: store.selectedID = id
            case nil: break
            }
        }

        func start() {
            if config.minimize { window?.miniaturize(nil) }
            state.visibleAtStart = window?.occlusionState.contains(.visible) ?? false
            state.width = Double(window?.frame.width ?? 0)
            state.height = Double(window?.frame.height ?? 0)
            state.scale = Double(window?.backingScaleFactor ?? 0)
            if let table { state.viewportRows = table.rows(in: table.visibleRect).length }
            selectionAtStart = store.selectedID
            startedNS = BusyBench.now
            let recorder = recorder
            let store = store
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(BusyBench.pingInterval)), leeway: .microseconds(200))
            timer.setEventHandler {
                let sent = BusyBench.now
                let (post, sample) = recorder.state.withLock { state -> (Bool, Bool) in
                    state.ticks += 1
                    let post = !state.outstanding
                    if post { state.outstanding = true }
                    return (post, state.ticks % 100 == 1)
                }
                if post {
                    DispatchQueue.main.async {
                        let latency = BusyBench.now - sent
                        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        let counts = MainActor.assumeIsolated { (store.order.count, store.evicted) }
                        recorder.state.withLock {
                            $0.pingSentNS.append(sent)
                            $0.pingLatencyNS.append(latency)
                            $0.mainCPUNS = cpu
                            $0.rows = counts.0
                            $0.evicted = counts.1
                            $0.outstanding = false
                        }
                    }
                }
                if sample {
                    let usage = BusyBench.processUsage()
                    recorder.state.withLock {
                        $0.samples.append(.init(atNS: sent, processCPUNS: usage.cpu, mainCPUNS: $0.mainCPUNS,
                                                footprint: usage.footprint, instructions: usage.instructions,
                                                cycles: usage.cycles, rows: $0.rows, evicted: $0.evicted))
                    }
                }
            }
            timer.resume()
            self.timer = timer
            if !config.interact.isEmpty { driver = Task { await self.interact() } }
        }

        /// A capture with no traffic: sample the open window for the requested time.
        func idle() async {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                                reason: "Sampling the idle traffic window")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            start()
            try? await Task.sleep(for: .seconds(config.seconds ?? 30))
            await finish(ledger: nil)
        }

        func finish(ledger: URL?) async {
            driver?.cancel()
            await driver?.value
            // One last sample after the stream, so the final second is counted.
            try? await Task.sleep(for: .milliseconds(1_100))
            timer?.cancel()
            timer = nil
            state.visibleAtEnd = window?.occlusionState.contains(.visible) ?? false
            if let table { state.viewportRows = table.rows(in: table.visibleRect).length }
            state.miniaturized = window?.isMiniaturized ?? false
            let result = recorder.state.withLock { $0 }
            let environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("MITTEN_BENCH_") || $0.key.hasPrefix("MITTEN_BUSY_") }
            let report = Report(options: environment, ledger: ledger?.path, startedNS: startedNS, endedNS: BusyBench.now,
                                pingIntervalNS: BusyBench.pingInterval, pingSentNS: result.pingSentNS,
                                pingLatencyNS: result.pingLatencyNS, samples: result.samples, interactions: interactions,
                                window: state, selectionAtStart: selectionAtStart, selectionAtEnd: store.selectedID,
                                rowLimit: store.rowLimit)
            do {
                let data = try JSONEncoder().encode(report)
                try data.write(to: config.report.appendingPathExtension("partial"))
                try FileManager.default.moveItem(at: config.report.appendingPathExtension("partial"), to: config.report)
            } catch {
                FileHandle.standardError.write(Data("Bench report could not be written: \(error.localizedDescription)\n".utf8))
            }
        }

        private var table: NSTableView? {
            window?.contentView?.firstDescendant(NSTableView.self) { $0.accessibilityLabel() == "Traffic requests" }
        }

        /// Selects rows in the viewport and scrolls as a reader would, timing each step until the
        /// main run loop has finished the work it caused.
        private func interact() async {
            let selects = config.interact.contains("select")
            let scrolls = config.interact.contains("scroll")
            var step = 0
            try? await Task.sleep(for: .seconds(2))
            if config.interact.contains("trace") {
                guard !Task.isCancelled, let source = store.selectedResponseReference else { return }
                let start = BusyBench.now
                store.traceValue("quantity", from: source)
                guard let trace = store.valueTrace else { return }
                defer { if store.valueTrace === trace { store.dismissValueTrace() } }
                await trace.task?.value
                guard !Task.isCancelled, trace.result?.hits.isEmpty == false else { return }
                let settled = await settle(since: start) { $0 >= 2 }
                interactions.append(.init(kind: "trace", atNS: start, settleNS: settled.elapsed, passes: settled.passes))
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let table, let scroll = table.enclosingScrollView else { continue }
                let start = BusyBench.now
                let kind: String
                let selectedBefore = table.selectedRow
                if scrolls && (!selects || step % 2 == 1) {
                    kind = "scroll"
                    let clip = scroll.contentView
                    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                    var bounds = clip.bounds
                    if (step / (selects ? 2 : 1)) % 8 == 7 { bounds.origin.y = scroll.documentView?.frame.maxY ?? 0 }
                    else { bounds.origin.y -= bounds.height * 0.8 }
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(clip)
                    NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                    NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                } else {
                    kind = "select"
                    let range = table.rows(in: table.visibleRect)
                    let rows = store.visibleRows
                    if range.length > 0, !rows.isEmpty {
                        store.selectedID = rows[min(rows.count - 1, range.location + (step * 7) % range.length)].id
                    }
                }
                let select = kind == "select"
                let settled = await settle(since: start) { passes in
                    !select || passes >= 3 || table.selectedRow != selectedBefore
                }
                interactions.append(.init(kind: kind, atNS: start, settleNS: settled.elapsed, passes: settled.passes))
                step += 1
            }
        }

        private func settle(since start: UInt64, done: @escaping (Int) -> Bool) async -> (elapsed: UInt64, passes: Int) {
            await withCheckedContinuation { continuation in
                var passes = 0
                var observer: CFRunLoopObserver?
                observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue,
                                                              true, CFIndex.max) { _, _ in
                    passes += 1
                    guard done(passes) else {
                        // Ask for another pass so a deferred update is not mistaken for idleness.
                        DispatchQueue.main.async {}
                        return
                    }
                    if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                    observer = nil
                    continuation.resume(returning: (BusyBench.now - start, passes))
                }
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
        }
    }
}
#endif
