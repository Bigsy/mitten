import Foundation

/// Shared by the private startup file and the live setListener command.
/// Only an explicit passwordFree choice can encode an unauthenticated listener.
struct ProxyListenerConfiguration: Encodable, Equatable, Sendable {
    enum Access: Equatable, Sendable {
        case password(String)
        case passwordFree
    }

    let port: Int
    let access: Access
    var requiresPassword: Bool { access != .passwordFree }
    var proxyURL: String { "http://127.0.0.1:\(port)" }

    private enum CodingKeys: String, CodingKey { case port, password, authentication }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(port, forKey: .port)
        switch access {
        case .password(let password): try values.encode(password, forKey: .password)
        case .passwordFree: try values.encode("none", forKey: .authentication)
        }
    }
}

enum ControlError: Error, Equatable {
    /// The engine refused the command, with its error code, for example `notPaused`.
    case rejected(String)
    case timedOut
    case closed
    /// The socket rejected the frame before it was queued.
    case unsent
    case oversized
    /// The socket's outgoing queue is full because the engine is not reading. The command was not sent.
    case queueFull
}

/// The version 1 wire shape for a saved rule.
private struct SavedRulePayload: Encodable {
    struct Match: Encodable {
        let kind: String
        var method: String? = nil
        var url: String? = nil
        var scheme: SavedRule.Scheme? = nil
        var host: String? = nil
        var port: Int? = nil
        var path: String? = nil
    }

    struct Action: Encodable {
        var mock: ResponseMock.Reply? = nil
        var `break`: [PausePhase]? = nil
        var mapRemote: String? = nil
        var destinationPath: String? = nil
        var rewrite: RewriteEdit? = nil
        var simulation: NetworkSimulation? = nil
    }

    struct Route: Encodable {
        let addresses: [String]
    }

    let id: UUID
    let app: String?
    let scope: SavedRule.Scope?
    let executablePath: String?
    let localhostPort: UInt16?
    let enabled = true
    let attemptSeries: UUID?
    let match: Match
    let action: Action
    let conditions: RuleConditions?
    let route: Route?

    init(_ rule: SavedRule, bodyFile: SavedMockBodyStore.Reference?) {
        id = rule.id
        app = rule.app
        scope = rule.scope
        executablePath = rule.executablePath
        localhostPort = rule.localhostPort
        conditions = rule.conditions
        attemptSeries = rule.action.simulation?.attemptLimit != nil ? rule.attemptSeries : nil
        switch rule.match {
        case .exact(let method, let url):
            match = Match(kind: "exact", method: method, url: url)
        case .pattern(let method, let scheme, let host, let port, let path):
            match = Match(kind: "pattern", method: method, scheme: scheme, host: host, port: port, path: path)
        }
        switch rule.action {
        case .mock(let reply):
            action = Action(mock: bodyFile.map { reply.replacingBody(with: $0) } ?? reply)
            route = rule.cachedAddresses.isEmpty ? nil : Route(addresses: rule.cachedAddresses)
        case .breakpoint(let phases):
            action = Action(break: phases)
            route = nil
        case .mapRemote(let origin, let path):
            action = Action(mapRemote: origin.url, destinationPath: path?.escaped)
            route = nil
        case .rewrite(let edit):
            action = Action(rewrite: edit)
            route = nil
        case .simulation(let settings):
            action = Action(simulation: settings)
            route = nil
        }
    }
}

/// Sends versioned commands to the engine over the event socket and matches each answer by its ID.
///
/// Commands are newline-delimited JSON objects: `{"v":1,"id":"7","type":"resume","flowID":"…","phase":"request"}`.
/// The engine answers on the event stream with `{"type":"answer","id":"7","ok":true}`, or `ok` false and
/// an `error` code. Paused and released events report which flows the engine holds.
@MainActor
@Observable
final class EngineControl {
    nonisolated static let version = 1
    // The engine's limit, shared with event frames.
    nonisolated static let commandLimit = 512 * 1024

    private struct Command: Encodable {
        var v = EngineControl.version
        let id: String
        let type: String
        var rules: [SavedRulePayload]? = nil
        var policyRevision: Int? = nil
        var flowID: String? = nil
        var phase: PausePhase? = nil
        var edits: BreakpointEdits? = nil
        /// setPolicy: every field of the policy document, at the top level of the command.
        var policy: CapturePolicyDocument? = nil
        var listener: ProxyListenerConfiguration? = nil
        var webSocket: WebSocketCommand? = nil

        private enum CodingKeys: String, CodingKey { case v, id, type, rules, policyRevision, flowID, phase, edits, port, webSocket }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(v, forKey: .v)
            try container.encode(id, forKey: .id)
            try container.encode(type, forKey: .type)
            try container.encodeIfPresent(rules, forKey: .rules)
            try container.encodeIfPresent(policyRevision, forKey: .policyRevision)
            try container.encodeIfPresent(flowID, forKey: .flowID)
            try container.encodeIfPresent(phase, forKey: .phase)
            try container.encodeIfPresent(edits, forKey: .edits)
            try container.encodeIfPresent(webSocket, forKey: .webSocket)
            if type == "setListener" {
                if let listener { try listener.encode(to: encoder) }
                else { try container.encodeNil(forKey: .port) }
            }
            // The document's own keys go into the same object.
            try policy?.encode(to: encoder)
        }
    }

    private struct Pending {
        let continuation: CheckedContinuation<Void, Error>
        let timer: Task<Void, Never>
    }

    private enum WebSocketRelease: Equatable {
        case cancel
        case resume(Int)

        var command: WebSocketCommand {
            switch self {
            case .cancel: .init(action: .cancel)
            case .resume(let sequence): .init(action: .resume, sequence: sequence)
            }
        }
    }

    private struct WebSocketArm {
        let id: String
        let owner: UUID?
        var revoked = false
        var release: WebSocketRelease?
    }

    /// Queues a frame for the engine and reports at once if it could not be queued.
    typealias Writer = @Sendable (Data, @escaping @Sendable (ControlError?) -> Void) -> Void

    let session: String
    private var write: Writer?
    private let timeout: Duration
    private var nextID = 1
    private var pending: [String: Pending] = [:]
    /// Flows the engine holds, by flow ID. Only tests read it.
    private(set) var paused: [String: PausePhase] = [:]
    private(set) var breakpointHolds: [BreakpointHold] = []
    private(set) var webSocketBreaks: [String: WebSocketBreak] = [:]
    // Match the engine's active WebSocket control limit, including commands whose outcome is uncertain.
    private static let webSocketArmLimit = 64
    @ObservationIgnored private var webSocketArms: [String: WebSocketArm] = [:]
    @ObservationIgnored private var webSocketArmCommands: [String: String] = [:]
    /// Answers that matched no waiting command, such as one that arrives after its timeout. Only tests read it.
    private(set) var unmatchedAnswers = 0

    init(session: String, timeout: Duration = .seconds(5), write: @escaping Writer) {
        self.session = session
        self.timeout = timeout
        self.write = write
    }

    /// A processed app-queue observation, never an engine query or a promise of actionability.
    /// The caller must first establish exact HTTP exchange correlation.
    func observedQueuePhases(for flowID: String, in expectedSession: String) -> [PausePhase]? {
        guard write != nil, session == expectedSession else { return nil }
        var request = false
        var response = false
        for hold in breakpointHolds where hold.id.session == expectedSession && hold.id.flow == flowID {
            switch hold.id.phase {
            case .request: request = true
            case .response: response = true
            }
        }
        var phases: [PausePhase] = []
        if request { phases.append(.request) }
        if response { phases.append(.response) }
        return phases
    }

    struct RuleReplacement {
        fileprivate let id: String
        fileprivate let frame: Data
    }

    /// Encode the actual frame before the publication writes any body files.
    func prepareRules(_ rules: [SavedRule], policyRevision: Int,
                      bodyFiles: [UUID: SavedMockBodyStore.Reference] = [:]) throws -> RuleReplacement {
        let enabled = try rules.filter(\.enabled).map { rule in
            try rule.validateConditions()
            return SavedRulePayload(rule, bodyFile: bodyFiles[rule.id])
        }
        guard enabled.count <= SavedMockBodyStore.ruleLimit else { throw ControlError.oversized }
        let id = takeID()
        let command = Command(id: id, type: "setRules", rules: enabled, policyRevision: policyRevision)
        return RuleReplacement(id: id, frame: try encode(command, frameLimit: Self.commandLimit))
    }

    func sendRules(_ replacement: RuleReplacement) async throws {
        try await send(replacement.frame, id: replacement.id)
    }

    /// For tests: the app encodes the frame before it writes body files, then sends it
    /// (`prepareRules`, `sendRules`).
    func setRules(_ rules: [SavedRule], policyRevision: Int) async throws {
        try await sendRules(prepareRules(rules, policyRevision: policyRevision))
    }

    /// Releases a paused flow unchanged.
    func resume(_ flowID: String, phase: PausePhase, edits: BreakpointEdits? = nil) async throws {
        try await send(Command(id: takeID(), type: "resume", flowID: flowID, phase: phase, edits: edits))
    }

    /// Kills a paused flow. Its client sees the connection close.
    func abort(_ flowID: String, phase: PausePhase) async throws {
        try await send(Command(id: takeID(), type: "abort", flowID: flowID, phase: phase))
    }

    func webSocket(_ command: WebSocketCommand, flowID: String, owner: UUID? = nil) async throws {
        try command.validate(current: webSocketBreaks[flowID])
        guard write != nil else { throw ControlError.unsent }
        let id = takeID()
        let frame = try encode(Command(id: id, type: "websocketControl", flowID: flowID, webSocket: command))
        if command.action == .arm {
            guard webSocketArms[flowID] == nil, webSocketArms.count < Self.webSocketArmLimit
            else { throw ControlError.rejected("busy") }
            webSocketArms[flowID] = WebSocketArm(id: id, owner: owner)
            webSocketArmCommands[id] = flowID
        } else if let owner, command.action != .send, webSocketArms[flowID]?.owner != owner {
            throw ControlError.rejected("notHeld")
        }
        try await send(frame, id: id, webSocket: true)
    }

    /// Ending a CLI grant leaves manual breakpoints alone. If a message arrived
    /// after Cancel was queued, resume that exact hold unchanged.
    func releaseWebSocketBreaks(owner: UUID, flowID: String? = nil) {
        for (flow, arm) in webSocketArms where arm.owner == owner && (flowID == nil || flowID == flow) {
            webSocketArms[flow]?.revoked = true
            releaseRevokedWebSocketArm(flow)
        }
    }

    private func releaseRevokedWebSocketArm(_ flowID: String) {
        guard var arm = webSocketArms[flowID], arm.revoked, let owner = arm.owner,
              let state = webSocketBreaks[flowID] else { return }
        let release: WebSocketRelease = switch state {
        case .armed: .cancel
        case .held(let message, _): .resume(message.sequence)
        }
        guard arm.release != release else { return }
        arm.release = release
        webSocketArms[flowID] = arm
        let id = arm.id
        Task { [weak self] in
            guard let self, self.webSocketArms[flowID]?.id == id,
                  self.webSocketArms[flowID]?.release == release else { return }
            try? await self.webSocket(release.command, flowID: flowID, owner: owner)
        }
    }

    private func clearWebSocketArm(_ flowID: String) {
        if let arm = webSocketArms.removeValue(forKey: flowID) {
            webSocketArmCommands[arm.id] = nil
        }
    }

    private func answerWebSocketArm(_ id: String, accepted: Bool) {
        guard let flow = webSocketArmCommands.removeValue(forKey: id),
              webSocketArms[flow]?.id == id else { return }
        if !accepted { webSocketArms[flow] = nil }
    }

    func act(on id: BreakpointHold.ID, _ action: BreakpointAction) async throws {
        guard id.session == session, breakpointHolds.contains(where: { $0.id == id }) else {
            throw ReplayProblem(message: "This flow is no longer paused.")
        }
        do {
            switch action {
            case .resume(let edits): try await resume(id.flow, phase: id.phase, edits: edits)
            case .abort: try await abort(id.flow, phase: id.phase)
            }
        } catch let error as ControlError {
            let message: String
            switch error {
            case .rejected("notPaused"), .closed: message = "This flow is no longer paused."
            case .oversized, .rejected("tooLarge"):
                message = "The complete edit exceeds the command limit. Shorten it or resume unchanged."
            case .rejected("destinationLocked"): message = "Keep the original URL scheme, host and port."
            case .rejected("invalidURL"): message = "Use an absolute HTTP or HTTPS URL with a valid path and no fragment."
            case .rejected("invalidMethod"): message = "Enter a valid HTTP method. CONNECT and TRACE are unavailable."
            case .rejected("bodyNotAllowed"): message = "The selected method or status requires an empty body."
            case .rejected("bodyLocked"): message = "The original body must be sent unchanged."
            case .rejected("invalidCharset"): message = "The edited body must match a UTF-8 or ASCII content type."
            case .rejected("invalidHeaders"):
                message = "Check the header names and values. Transport-managed headers cannot be set here."
            case .timedOut: message = "Mitten did not receive confirmation. The queue updates when the engine releases the flow."
            case .unsent, .queueFull: message = "Mitten could not send the command. Try again."
            case .rejected: message = "The engine refused this edit. You can resume unchanged or abort."
            }
            throw ReplayProblem(message: message)
        }
    }

    /// How long the app waits for a setPolicy answer: longer than the extension's 2 s acknowledgement
    /// limit plus the engine's own work. A later answer is an uncertain outcome.
    nonisolated static let policyTimeout: Duration = .seconds(10)
    /// The heartbeat's interval and the deadline for each answer.
    nonisolated static let pingInterval: Duration = .seconds(2)

    /// Installs the next policy revision. The engine answers once the extension has installed its routing.
    func setPolicy(_ policy: CapturePolicyDocument) async throws {
        try await send(Command(id: takeID(), type: "setPolicy", policy: policy), timeout: Self.policyTimeout)
    }

    /// A nil configuration revokes the listener and all of its existing clients.
    func setListener(_ listener: ProxyListenerConfiguration?) async throws {
        try await send(Command(id: takeID(), type: "setListener", listener: listener), timeout: Self.policyTimeout)
    }

    /// The heartbeat: answered by the engine's event loop, so a stopped or stalled engine misses it.
    func ping() async throws {
        try await send(Command(id: takeID(), type: "ping"), timeout: Self.pingInterval)
    }

    func receive(_ frames: [EventFrame]) {
        for case .event(let event) in frames where event.sessionID == session {
            switch event.type {
            case .answer:
                answer(event)
            case .websocketControl:
                guard let flowID = event.flowID else { continue }
                switch event.state {
                case "armed":
                    webSocketBreaks[flowID] = .armed
                    releaseRevokedWebSocketArm(flowID)
                case "held":
                    if let message = event.webSocket, let expires = event.expires {
                        webSocketBreaks[flowID] = .held(message, expires: expires)
                        releaseRevokedWebSocketArm(flowID)
                    }
                case "idle":
                    webSocketBreaks[flowID] = nil
                    clearWebSocketArm(flowID)
                default: break
                }
            case .websocket:
                if event.webSocket?.kind == .close, let flowID = event.flowID {
                    webSocketBreaks[flowID] = nil
                    clearWebSocketArm(flowID)
                }
            case .paused:
                if let flowID = event.flowID, let phase = event.phase {
                    paused[flowID] = phase
                    if let message = event.hold, let expires = event.expires {
                        let id = BreakpointHold.ID(session: session, flow: flowID, phase: phase)
                        if !breakpointHolds.contains(where: { $0.id == id }) {
                            breakpointHolds.append(BreakpointHold(id: id, message: message, expires: expires))
                        }
                    }
                }
            case .released:
                if let flowID = event.flowID, paused[flowID] == event.phase { paused[flowID] = nil }
                breakpointHolds.removeAll { $0.id.flow == event.flowID && $0.id.phase == event.phase }
            default:
                break
            }
        }
    }

    /// Ends the channel: waiting commands fail, and the engine resumes every paused flow once the socket closes.
    func close() {
        write = nil
        paused.removeAll()
        breakpointHolds.removeAll()
        webSocketBreaks.removeAll()
        webSocketArms.removeAll()
        webSocketArmCommands.removeAll()
        let waiting = pending
        pending.removeAll()
        for entry in waiting.values {
            entry.timer.cancel()
            entry.continuation.resume(throwing: ControlError.closed)
        }
    }

    private func takeID() -> String {
        defer { nextID += 1 }
        return String(nextID)
    }

    // Saved rule publication counts framing before staging. Other control commands retain
    // their existing JSON-object limit.
    private func encode(_ command: Command, frameLimit: Int = EngineControl.commandLimit + 1) throws -> Data {
        var frame = try JSONEncoder().encode(command)
        frame.append(10)
        guard frame.count <= frameLimit else { throw ControlError.oversized }
        return frame
    }

    private func send(_ command: Command, timeout: Duration? = nil) async throws {
        try await send(encode(command), id: command.id, timeout: timeout)
    }

    private func send(_ frame: Data, id: String, timeout: Duration? = nil, webSocket: Bool = false) async throws {
        guard let write else {
            if webSocket { answerWebSocketArm(id, accepted: false) }
            throw webSocket ? ControlError.unsent : ControlError.closed
        }
        let timeout = timeout ?? self.timeout
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.settle(id, with: .failure(ControlError.timedOut))
            }
            pending[id] = Pending(continuation: continuation, timer: timer)
            write(frame) { [weak self] failure in
                guard let failure else { return }
                Task { @MainActor in
                    if webSocket { self?.answerWebSocketArm(id, accepted: false) }
                    let error: ControlError = webSocket && failure == .closed ? .unsent : failure
                    self?.settle(id, with: .failure(error))
                }
            }
        }
    }

    private func answer(_ event: FlowEvent) {
        guard let id = event.id else {
            unmatchedAnswers += 1
            return
        }
        let accepted = event.ok == true
        // A timeout settles the caller. The engine's answer still decides who owns a pending arm.
        answerWebSocketArm(id, accepted: accepted)
        guard pending[id] != nil else {
            unmatchedAnswers += 1
            return
        }
        settle(id, with: accepted ? .success(()) : .failure(ControlError.rejected(event.error ?? "unknown")))
    }

    private func settle(_ id: String, with result: Result<Void, ControlError>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timer.cancel()
        entry.continuation.resume(with: result.mapError { $0 as Error })
    }
}
