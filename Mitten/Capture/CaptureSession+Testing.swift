import Foundation

#if DEBUG
extension CaptureSession {
    var queuedPolicyRequestsForTesting: Int { policyQueue.count }

    func confirmDevelopmentTrustForTesting(_ trusted: Bool) async {
        if let run { await updateDevelopmentTrust(trusted, for: run) }
    }

    func commitHTTPSGrantForTesting(_ grant: GuidedHTTPSGrant, whileAdmitted: @escaping () -> Bool) async throws {
        try await commitHTTPSGrant(grant, whileAdmitted: whileAdmitted)
    }

    /// Tests: the run startForTesting starts. All Apps with its starting policy, or a local project with files
    /// already prepared.
    enum TestRun {
        case allApps(policy: CapturePolicyDocument = .empty(), heartbeat: Bool = false, writePolicyFiles: Bool = false,
                     preserveTrafficView: Bool = false)
        case localProject(LocalProjectRequest, files: LocalProjectFiles)
        case proxyListener(port: Int)
    }

    /// Runs the real session with this process as the engine. The socket must still report ready.
    func startForTesting(_ kind: TestRun = .allApps(), socket: EventSocket, bodies: BodySpool? = nil) -> String {
        switch kind {
        case .allApps(let policy, let heartbeat, let writePolicyFiles, let preserveTrafficView):
            let current = beginRun(preserveTrafficView: preserveTrafficView)
            developmentCATrusted = policy.development == true
            attachTestEngine(to: current, socket: socket, bodies: bodies, policy: policy)
            current.testHeartbeat = heartbeat
            if writePolicyFiles,
               let files = try? Self.writePolicyFiles(policy, in: URL(fileURLWithPath: socket.rulesPath).deletingLastPathComponent()) {
                current.policyFiles = [files.policy, files.routing]
            }
            return current.id
        case .localProject(let request, let files):
            let (current, local) = beginProject(request)
            local.files = files
            local.deadline = ContinuousClock.now + .seconds(10)
            local.testPeer = true
            current.socket = socket
            current.bodies = bodies
            socket.start { [weak self, weak current] frames, end in
                guard let self, let current else { return }
                self.receive(frames, end: end, from: current)
            }
            return current.id
        case .proxyListener(let port):
            let current = beginRun(mode: .proxyListener(port: port))
            mode = .proxyListener
            listenerState = .starting
            current.listener = .init(port: port, access: .password(String(repeating: "a", count: 64)))
            attachTestEngine(to: current, socket: socket, bodies: bodies, policy: .empty())
            return current.id
        }
    }

    /// Delivers events to the current run as its engine's socket would, in either mode.
    func receiveForTesting(_ events: [FlowEvent], end: EventSocket.End? = nil) {
        guard let run else { return }
        receive(events.map(EventFrame.event), end: end, from: run)
    }

    func engineExitedForTesting(stderr: String) async {
        guard let run else { return }
        run.bytes.append(Data(stderr.utf8), stream: 1)
        await childExited(run)
    }

    func attachTestEngine(to current: Run, socket: EventSocket, bodies: BodySpool?, policy: CapturePolicyDocument) {
        current.socket = socket
        current.control = Self.control(for: socket, session: current.id)
        current.bodies = bodies
        current.policy = policy
        socket.start(peer: getpid(), startupSession: current.id) { [weak self, weak current] frames, end in
            guard let self, let current else { return }
            self.receive(frames, end: end, from: current)
        }
    }
}
#endif
