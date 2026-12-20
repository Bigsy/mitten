import Foundation

extension CaptureSession {
    func stopLocalProjectForQuit() async {
        guard let current = run, current.project != nil else { return }
        quittingProject = true
        cancelFileWork?()
        await waitForStop(current)
    }

    @discardableResult
    func startLocalProject(_ project: LocalProjectRequest,
                           prepare: @escaping @Sendable (LocalProjectRequest, URL?, Bool) throws -> LocalProjectFiles = {
                               try LocalProjectFiles.prepare($0, engine: $1, audit: $2)
                           }) -> Bool {
        guard canStartLocalProject else { return false }
        let (current, local) = beginProject(project)
        let executable = executable
        do { local.audit = try LocalProjectAudit(session: current.id) } catch {
            finish(current, issue: Self.projectIssue("Could not open the local project verification log."))
            return true
        }
        let audit = local.audit != nil
        let preparation = Task.detached(priority: .userInitiated) {
            Result { try prepare(project, executable, audit) }
        }
        current.cancelPreparation = { preparation.cancel() }
        let deadline = ContinuousClock.now + Self.projectReadyLimit
        local.deadline = deadline
        current.watcher = Task { [weak self, weak current] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self, let current, self.run === current, self.phase == .starting else { return }
            self.finish(current, issue: Self.projectIssue("The local project listener did not become ready."))
        }
        Task {
            let result = await preparation.value
            current.cancelPreparation = nil
            guard run === current else {
                if case .success(let files) = result { _ = await Task.detached { files.discard() }.value }
                return
            }
            guard !current.ended else {
                if case .success(let files) = result { local.files = files }
                if case .failure(let error) = result, let cleanup = error as? OrbStackCleanupIssue {
                    local.cleanupConfirmed = false
                    issue = Self.projectIssue(cleanup.localizedDescription)
                }
                complete(current)
                return
            }
            do {
                let files = try result.get()
                local.files = files
                if let relay = files.relay {
                    local.relayWatch = every(Self.relayCheckInterval, while: current) { session, current in
                        guard relay.isAlive else {
                            session.finish(current, issue: Self.projectIssue("The OrbStack relay stopped."))
                            return false
                        }
                        return true
                    }
                }
                try launch(current, executable: files.executable, directory: files.directory)
            } catch {
                if error is OrbStackCleanupIssue { local.cleanupConfirmed = false }
                finish(current, issue: Self.projectIssue(error.localizedDescription))
            }
        }
        return true
    }

    func beginProject(_ request: LocalProjectRequest) -> (Run, LocalProjectRun) {
        let local = LocalProjectRun(request)
        let current = beginRun(mode: .project(local))
        mode = .localProject(name: request.name, details: nil)
        return (current, local)
    }

    static func projectIssue(_ message: String) -> CaptureIssue {
        CaptureIssue(message: message, action: .localProject)
    }

    /// A local project: the engine is a regular proxy on a loopback port it picks, configured by the project's files.
    static func projectLaunch(_ files: LocalProjectFiles) -> EngineLaunch {
        var arguments = ["--quiet", "--mode", "regular", "--listen-host", "127.0.0.1", "--listen-port", "0",
                         "--set", "connection_strategy=lazy", "--set", "upstream_cert=false", "--set", "http2=false",
                         "--set", "rawtcp=false", "--set", "websocket=false", "--set", "http_connect_send_host_header=true"]
        if let trust = files.upstreamCA { arguments += ["--set", "ssl_verify_upstream_trusted_ca=\(trust.path)"] }
        return EngineLaunch(arguments: arguments,
                            environment: ["MITTEN_PROJECT_CONFIG": files.engineConfig.path, "PYTHONDONTWRITEBYTECODE": "1"])
    }

    func receiveProject(_ frames: [EventFrame], end: EventSocket.End?, current: Run, project: LocalProjectRun) {
        if phase == .starting {
            if end != nil {
                finish(current, issue: Self.projectIssue("The local project listener closed before it was ready."))
                return
            }
            guard let index = frames.firstIndex(where: {
                guard case .event(let event) = $0, event.sessionID == current.id else { return false }
                return event.type == .ready
            }) else { return }
            do {
                guard case .event(let ready) = frames[index], ready.mode == "localProject",
                      let port = ready.listenerPort, port > 0, !project.request.ports.values.contains(port),
                      let files = project.files else {
                    throw CertificateIssue("The engine did not report a valid local project listener.")
                }
                try files.stageClient(port: port, origins: project.request.origins)
                #if DEBUG
                afterProjectClientStagingForTesting?()
                #endif
                let engineRunning = current.child?.isRunning == true
                #if DEBUG
                let peerRunning = engineRunning || project.testPeer
                #else
                let peerRunning = engineRunning
                #endif
                guard run === current, !current.ended, phase == .starting, !quittingProject, peerRunning,
                      files.relay?.isAlive != false,
                      let deadline = project.deadline, ContinuousClock.now < deadline,
                      current.socket?.claimProjectReadiness() == true else {
                    throw CertificateIssue("The local project listener closed before it was ready.")
                }
                try files.publishClient()
                goLive(current, ready: ready)
                store.setScope(.all)
                let request = project.request
                mode = .localProject(name: request.name, details: .init(id: current.id, name: request.name, proxyHost: request.proxyHost,
                                                                         port: port, origins: request.origins, file: files.clientFile))
                startHeartbeat(current)
                applyProjectFrames(Array(frames.dropFirst(index + 1)), from: current.id)
            } catch {
                finish(current, issue: Self.projectIssue(error.localizedDescription))
            }
            return
        }
        applyProjectFrames(frames, from: current.id)
        if end != nil { finish(current, issue: exitIssue(current, socketClosed: true)) }
    }

    private func applyProjectFrames(_ frames: [EventFrame], from session: String) {
        store.apply(frames.filter {
            guard case .event(let event) = $0 else { return true }
            return event.type != .projectTrace
        }, from: session, allowsRuleDecisions: false)
    }
}
