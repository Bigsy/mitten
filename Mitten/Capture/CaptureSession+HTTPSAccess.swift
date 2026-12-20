import AppKit
import Foundation

extension CaptureSession {
    struct GuidedHTTPSProgress: Equatable {
        let session: String
        let grant: GuidedHTTPSGrant
        let after: Double
        var observedID: String?
        var revealID: String?
    }

    var liveGuideSession: String? {
        guard phase == .live, !recoveringPolicy, (capturesApps || mode == .proxyListener),
              let session = store.sessionID, store.presentationID == session else { return nil }
        return session
    }

    func acceptsGuidedHTTPS(_ candidate: GuidedHTTPSCandidate) -> Bool {
        guard liveGuideSession == candidate.session else { return false }
        guard let flow = store.flows[candidate.flowID] else { return true }
        switch candidate.target {
        case .app: return mode != .proxyListener && GuidedHTTPSCandidate.app(from: flow, session: candidate.session) == candidate
        case .service: return GuidedHTTPSCandidate.service(from: flow, session: candidate.session) == candidate
        }
    }

    func isGuidedHTTPSActive(_ grant: GuidedHTTPSGrant, in session: String) -> Bool {
        guard liveGuideSession == session, developmentCATrusted, let currentPolicy else { return false }
        switch grant {
        case .app(let app):
            return !changedApps.contains(app.id) && currentPolicy.httpsApps.contains(app.id) &&
                currentPolicy.apps.contains(app.evidence) && developmentHTTPS.apps.contains { $0.evidence == app.evidence }
        case .service(let service):
            return !changedServices.contains(service.domain) && currentPolicy.httpsServices?.contains(service) == true &&
                developmentHTTPS.services?.contains(service) == true
        }
    }

    @discardableResult
    func watchGuidedHTTPS(_ grant: GuidedHTTPSGrant, in session: String) -> Bool {
        guard isGuidedHTTPSActive(grant, in: session) else { return false }
        guidedHTTPS = .init(session: session, grant: grant, after: Date().timeIntervalSince1970)
        return true
    }

    func clearGuidedHTTPS() { guidedHTTPS = nil }

    func discardInactiveGuidedHTTPS() {
        if let guidedHTTPS, !isGuidedHTTPSActive(guidedHTTPS.grant, in: guidedHTTPS.session) { clearGuidedHTTPS() }
    }

    // MARK: Development HTTPS

    nonisolated static func trusted(_ certificate: CaptureCertificate) -> Bool {
        guard let status = try? CertificateTrust.read(certificate) else { return false }
        return status.installed && status.rule == .ssl
    }

    /// Reads the CA's trust off the main actor.
    nonisolated private static func isTrusted(_ certificate: CaptureCertificate) async -> Bool {
        await Task.detached { trusted(certificate) }.value
    }

    func appGrant(for scope: TrafficScope, matching evidence: PolicyGrant? = nil) -> DevelopmentAppGrant? {
        developmentHTTPS.apps.first { $0.id == scope.key && (evidence == nil || $0.evidence == evidence) }
    }

    func isAppHTTPSActive(_ scope: TrafficScope) -> Bool {
        currentPolicy?.httpsApps.contains(scope.key) == true
    }

    func serviceGrant(for scope: TrafficScope) -> DevelopmentServiceGrant? {
        developmentHTTPS.services?.first { $0.domain == scope.key }
    }

    func isServiceHTTPSActive(_ scope: TrafficScope) -> Bool {
        currentPolicy?.httpsServices?.contains(where: { $0.domain == scope.key }) == true ||
            currentPolicy?.httpsDomains.contains(scope.key) == true
    }

    func savedHTTPSInspection(for scope: TrafficScope) -> HTTPSInspectionTarget? {
        switch scope.kind {
        case .app: developmentHTTPS.inspection?.apps.first { $0.app == scope.key }.map(HTTPSInspectionTarget.app)
        case .domain: developmentHTTPS.inspection?.domains.contains(scope.key) == true ? .domain(scope.key) : nil
        default: nil
        }
    }

    func isHTTPSInspectionActive(_ target: HTTPSInspectionTarget) -> Bool {
        switch target {
        case .app(let app): currentPolicy?.inspectionApps?.contains(app) == true
        case .domain(let domain): currentPolicy?.httpsDomains.contains(domain) == true
        }
    }

    func developmentEndpoint(for scope: TrafficScope) -> String? {
        guard scope.kind == .domain else { return nil }
        return store.flows.values
            .filter { flow in
                guard flow.domainScope == scope, let sni = flow.tunnel?.sni, sni.utf8.allSatisfy({ $0 < 128 }),
                      AppIdentity.domainKey(sni) == scope.key, let endpoint = flow.tunnel?.destination else { return false }
                return DevelopmentServiceGrant.approvalURL(domain: scope.key, endpoint: endpoint) != nil
            }
            .max { ($0.started ?? 0) < ($1.started ?? 0) }?.tunnel?.destination
    }

    func developmentTarget(for scope: TrafficScope) -> TargetLabel? {
        guard scope.kind == .app, scope.key.hasPrefix("bundle:"), scope != .mitten else { return nil }
        return store.flows.values
            .filter { $0.appScope == scope && $0.origin?.path != nil && $0.origin?.system != true }
            .max { ($0.started ?? 0) < ($1.started ?? 0) }?.origin
    }

    /// Trust is usually changed in another app, such as Keychain Access, System Settings or a terminal, so it is
    /// read again as soon as Mitten becomes active. Each read asks the keychain, so the steady check is slow.
    func monitorDevelopmentTrust(_ current: Run) {
        current.trustMonitor?.cancel()
        current.trustActivation?.cancel()
        current.trustMonitor = every(Self.trustCheckInterval, while: current, waitingFirst: true) { session, _ in
            await session.refreshDevelopmentTrust()
            return true
        }
        current.trustActivation = Task { [weak self, weak current] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                guard let self, let current, self.run === current, !current.ended else { return }
                await self.refreshDevelopmentTrust()
            }
        }
    }

    func refreshDevelopmentTrust(read: (CaptureCertificate) async -> Bool = { await CaptureSession.isTrusted($0) }) async {
        guard let current = run, !current.ended, current.policy?.development == true,
              let certificate = current.certificate else { return }
        let generation = current.trustGeneration
        let trusted = await read(certificate)
        guard !Task.isCancelled, isCurrentTrustRead(current, generation: generation) else { return }
        await updateDevelopmentTrust(trusted, for: current)
    }

    private func isCurrentTrustRead(_ current: Run, generation: UUID) -> Bool {
        run === current && !current.ended && current.trustGeneration == generation
    }

    func accountCARemoved(_ removed: CaptureCertificate) async {
        guard let current = run, !current.ended, current.project == nil,
              current.certificate.map({ $0.der == removed.der }) != false else { return }
        if phase == .starting {
            // Preparation can already have read trust even when it has yet to publish its CA.
            stop()
        } else if current.policy?.development == true {
            await updateDevelopmentTrust(false, for: current)
        }
    }

    func updateDevelopmentTrust(_ trusted: Bool, for current: Run) async {
        guard run === current, !current.ended else { return }
        if !trusted { current.trustGeneration = UUID() }
        guard developmentCATrusted != trusted else { return }
        if !trusted, phase == .starting {
            stop()
            return
        }
        guard phase == .live else { return }
        developmentCATrusted = trusted
        discardInactiveGuidedHTTPS()
        if trusted {
            let generation = current.trustGeneration
            let trustStillGranted = { current.trustGeneration == generation && self.developmentCATrusted }
            if case .proxyListener = current.mode {
                for domain in developmentHTTPS.inspection?.domains ?? [] {
                    guard run === current, trustStillGranted() else { return }
                    guard developmentHTTPS.inspection?.domains.contains(domain) == true else { continue }
                    _ = await applyPolicy(.setHTTPSInspection(.domain(domain), true), whileAdmitted: trustStillGranted)
                }
                return
            }
            let grants = developmentHTTPS.apps
            let available = await Task.detached { grants.filter(\.isAvailable) }.value
            for grant in available where developmentHTTPS.apps.contains(grant) && !changedApps.contains(grant.id) {
                guard run === current, trustStillGranted() else { return }
                if let port = desiredPolicy?.localhostPorts?[grant.id],
                   desiredPolicy?.mockGrant(for: grant.id, localhostPort: port) != grant.evidence { continue }
                _ = await applyPolicy(.grantDevelopmentApp(grant.evidence), whileAdmitted: trustStillGranted)
            }
            for service in developmentHTTPS.services ?? [] where !changedServices.contains(service.domain) {
                guard run === current, trustStillGranted() else { return }
                _ = await applyPolicy(.grantDevelopmentService(service), whileAdmitted: trustStillGranted)
            }
            let inspection = developmentHTTPS.inspection ?? HTTPSInspection()
            let targets = inspection.apps.map(HTTPSInspectionTarget.app) + inspection.domains.map(HTTPSInspectionTarget.domain)
            for target in targets {
                guard run === current, trustStillGranted() else { return }
                let saved = developmentHTTPS.inspection ?? HTTPSInspection()
                switch target {
                case .app(let app): guard saved.apps.contains(app) else { continue }
                case .domain(let domain): guard saved.domains.contains(domain) else { continue }
                }
                _ = await applyPolicy(.setHTTPSInspection(target, true), whileAdmitted: trustStillGranted)
            }
            if run === current, trustStillGranted(), desiredPolicy?.localhostPorts != nil {
                _ = await applyPolicy(.resumeLocalhostHTTPS, whileAdmitted: trustStillGranted)
            }
        } else {
            disableRulesNeedingTrust()
            await applyRevocation(.suspendDevelopmentHTTPS, in: current)
        }
    }

    func setHTTPSInspection(_ target: HTTPSInspectionTarget, enabled: Bool, session: String? = nil) async throws {
        if case .app = target, mode == .proxyListener {
            throw ReplayProblem(message: "Proxy clients can only be approved by exact HTTPS domain.")
        }
        guard !inspectionChangePending else {
            throw ReplayProblem(message: "Another HTTPS inspection change is still being applied. Try again in a moment.")
        }
        inspectionChangePending = true
        defer { inspectionChangePending = false }

        func updatedSettings() -> DevelopmentHTTPSGrants {
            var next = developmentHTTPS
            var inspection = next.inspection ?? HTTPSInspection()
            inspection.set(target, enabled: enabled)
            next.inspection = inspection
            return next
        }
        if !enabled {
            let next = updatedSettings()
            try next.save(to: defaults)
            developmentHTTPS = next
            try await applySavedRevocation(.setHTTPSInspection(target, false))
            return
        }

        guard let current = run, phase == .live, currentPolicy?.development == true, current.id == session,
              let certificate = current.certificate else {
            throw ReplayProblem(message: "The capture changed. Select a connection from the current capture and try again.")
        }
        let generation = current.trustGeneration
        guard await Self.isTrusted(certificate), isCurrentTrustRead(current, generation: generation) else {
            throw ReplayProblem(message: "Install and trust Mitten’s HTTPS certificate first.")
        }
        await updateDevelopmentTrust(true, for: current)
        let admitted = {
            self.isCurrentTrustRead(current, generation: generation) && self.developmentCATrusted &&
                self.liveGuideSession == session
        }
        guard admitted() else { throw ReplayProblem(message: "Capture or CA trust changed. Review HTTPS inspection again.") }
        try updatedSettings().validate()
        let previous: HTTPSInspectionTarget?
        switch target {
        case .app(let app): previous = desiredPolicy?.inspectionApps?.first { $0.app == app.app }.map(HTTPSInspectionTarget.app)
        case .domain: previous = isHTTPSInspectionActive(target) ? target : nil
        }
        let outcome = await applyPolicy(.setHTTPSInspection(target, true), whileAdmitted: admitted)
        try outcome.requireInstalled()
        do {
            guard admitted() else { throw ReplayProblem(message: "Capture or CA trust changed. Review HTTPS inspection again.") }
            let next = updatedSettings()
            try next.save(to: defaults)
            developmentHTTPS = next
        } catch {
            if let live = run, isHTTPSInspectionActive(target) {
                let restore = developmentCATrusted ? previous : nil
                await applyRevocation(.setHTTPSInspection(restore ?? target, restore != nil), in: live)
            }
            throw error
        }
    }

    func commitHTTPSGrant(_ grant: GuidedHTTPSGrant, whileAdmitted: (() -> Bool)?) async throws {
        func approving(in settings: DevelopmentHTTPSGrants) -> DevelopmentHTTPSGrants {
            var next = settings
            switch grant {
            case .app(let app): next.approveHTTPS(app)
            case .service(let service):
                next.services = (next.services ?? []).filter { $0.domain != service.domain } + [service]
            }
            return next
        }

        try approving(in: developmentHTTPS).validate()
        let previous = desiredPolicy
        let intent: PolicyIntent
        switch grant {
        case .app(let app): intent = .grantDevelopmentApp(app.evidence)
        case .service(let service): intent = .grantDevelopmentService(service)
        }
        let result = await applyPolicy(intent, whileAdmitted: whileAdmitted)
        try result.requireInstalled()
        do {
            guard whileAdmitted?() != false else {
                throw ReplayProblem(message: "Capture or the reviewed target changed. Select a fresh TLS connection and try again.")
            }
            let confirmed = approving(in: developmentHTTPS)
            try confirmed.save(to: defaults)
            developmentHTTPS = confirmed
            switch grant {
            case .app(let app): changedApps.remove(app.id)
            case .service(let service): changedServices.remove(service.domain)
            }
        } catch {
            await undoHTTPSGrant(grant, previous: previous)
            throw error
        }
    }

    private func undoHTTPSGrant(_ grant: GuidedHTTPSGrant, previous: CapturePolicyDocument?) async {
        if let live = run {
            let restore: PolicyIntent
            switch grant {
            case .app(let app):
                let original = previous?.apps.first { $0.app == app.id }
                let https = developmentCATrusted && !changedApps.contains(app.id) &&
                    previous?.httpsApps.contains(app.id) == true
                restore = .restoreDevelopmentApp(installed: app.evidence, previous: original, https: https,
                                                 localhost: previous?.localhostPorts?[app.id])
            case .service(let service):
                let original = developmentCATrusted && !changedServices.contains(service.domain)
                    ? previous?.httpsServices?.first { $0.domain == service.domain } : nil
                restore = .restoreDevelopmentService(installed: service, previous: original)
            }
            await applyRevocation(restore, in: live)
        }
    }

    func grantDevelopmentHTTPS(_ grant: DevelopmentAppGrant, whileAdmitted: (() -> Bool)? = nil) async throws {
        guard let current = run, phase == .live, currentPolicy?.development == true,
              let certificate = current.certificate, whileAdmitted?() != false else {
            throw ReplayProblem(message: "Start capture before enabling HTTPS.")
        }
        guard developmentAppChanges.insert(grant.id).inserted else { throw Self.appChangePending }
        defer { developmentAppChanges.remove(grant.id) }
        let generation = current.trustGeneration
        let available = await Task.detached { grant.isAvailable && Self.trusted(certificate) }.value
        guard isCurrentTrustRead(current, generation: generation), available, whileAdmitted?() != false else {
            throw ReplayProblem(message: "Review the app’s signing identity and trust Mitten’s current HTTPS CA first.")
        }
        await updateDevelopmentTrust(true, for: current)
        let admitted = { current.trustGeneration == generation && self.developmentCATrusted && whileAdmitted?() != false }
        guard run === current, !current.ended, admitted() else {
            throw ReplayProblem(message: "Capture or CA trust changed. Review HTTPS access and try again.")
        }
        try await commitHTTPSGrant(.app(grant), whileAdmitted: admitted)
    }

    func revokeDevelopmentHTTPS(_ grant: DevelopmentAppGrant) async throws {
        guard developmentAppChanges.insert(grant.id).inserted else { throw Self.appChangePending }
        defer { developmentAppChanges.remove(grant.id) }
        var next = developmentHTTPS
        next.apps.removeAll { $0.id == grant.id }
        try next.save(to: defaults)
        developmentHTTPS = next
        changedApps.remove(grant.id)
        discardInactiveGuidedHTTPS()
        disableRuleIntents { $0.app == grant.id && $0.localhostPort == nil }
        try await applySavedRevocation(.revokeDevelopmentApp(grant.id))
    }

    @discardableResult
    func grantDevelopmentService(domain: String, endpoint: String, whileAdmitted: (() -> Bool)? = nil) async throws -> DevelopmentServiceGrant {
        guard let current = run, phase == .live, currentPolicy?.development == true,
              let certificate = current.certificate, whileAdmitted?() != false else {
            throw ReplayProblem(message: "Start capture before enabling HTTPS.")
        }
        guard developmentServiceChanges.insert(domain).inserted else { throw Self.serviceChangePending }
        defer { developmentServiceChanges.remove(domain) }
        let generation = current.trustGeneration
        let service = try await DevelopmentServiceGrant.approve(domain: domain, endpoint: endpoint)
        let trusted = await Self.isTrusted(certificate)
        guard isCurrentTrustRead(current, generation: generation), trusted, whileAdmitted?() != false else {
            throw ReplayProblem(message: "Start capture and trust Mitten’s current HTTPS CA first.")
        }
        await updateDevelopmentTrust(true, for: current)
        let admitted = { current.trustGeneration == generation && self.developmentCATrusted && whileAdmitted?() != false }
        guard run === current, !current.ended, admitted() else {
            throw ReplayProblem(message: "Capture or CA trust changed. Review HTTPS access and try again.")
        }
        try await commitHTTPSGrant(.service(service), whileAdmitted: admitted)
        return service
    }

    func revokeDevelopmentService(_ service: DevelopmentServiceGrant) async throws {
        guard developmentServiceChanges.insert(service.domain).inserted else { throw Self.serviceChangePending }
        defer { developmentServiceChanges.remove(service.domain) }
        var next = developmentHTTPS
        next.services?.removeAll { $0.domain == service.domain }
        try next.save(to: defaults)
        developmentHTTPS = next
        changedServices.remove(service.domain)
        discardInactiveGuidedHTTPS()
        try await applySavedRevocation(.revokeDevelopmentService(service.domain))
    }

    func grantLocalhost(_ grant: DevelopmentLocalhostGrant) async throws {
        guard phase == .live, currentPolicy?.development == true, let current = run else {
            throw ReplayProblem(message: "Start capture before enabling localhost access.")
        }
        guard supportsScopedLocalhost else {
            throw ReplayProblem(message: Self.localhostUnsupported)
        }
        guard grant.port > 0 else { throw ReplayProblem(message: "Enter a TCP port from 1 to 65535.") }
        guard developmentAppChanges.insert(grant.id).inserted else { throw Self.appChangePending }
        defer { developmentAppChanges.remove(grant.id) }
        let available = await Task.detached { grant.client.isAvailable }.value
        guard run === current, !current.ended, available else {
            throw ReplayProblem(message: "The app’s signing identity or capture session changed. Review localhost access and try again.")
        }
        var next = developmentHTTPS
        next.approveLocalhost(grant)
        try next.validate()
        let result = await applyPolicy(.grantLocalhost(grant.client.evidence, grant.port, https: developmentCATrusted))
        try result.requireInstalled()
        var confirmed = developmentHTTPS
        confirmed.approveLocalhost(grant)
        do {
            try confirmed.save(to: defaults)
            developmentHTTPS = confirmed
        } catch {
            if let live = run {
                await applyRevocation(.revokeLocalhost(grant.id), in: live)
            }
            throw error
        }
    }

    func revokeLocalhost(_ grant: DevelopmentLocalhostGrant) async throws {
        guard developmentAppChanges.insert(grant.id).inserted else { throw Self.appChangePending }
        defer { developmentAppChanges.remove(grant.id) }
        var next = developmentHTTPS
        next.localhost?.removeAll { $0.id == grant.id }
        try next.save(to: defaults)
        developmentHTTPS = next
        try await applySavedRevocation(.revokeLocalhost(grant.id))
    }

    static let localhostUnsupported = "Update Mitten Network Extension to enable scoped localhost capture."
    private static let appChangePending = ReplayProblem(message: "Wait for the pending access change for this app.")
    private static let serviceChangePending = ReplayProblem(message: "Wait for the pending access change for this test service.")

    /// Applies a revocation the settings already hold. An All Apps startup may already have read the saved
    /// grant but cannot accept an update yet, so it stops. A recovery run starts from its own seed and takes
    /// the queued change once ready; a local project run never reads the grants.
    private func applySavedRevocation(_ intent: PolicyIntent) async throws {
        if phase == .starting, let starting = run, starting.project == nil, !starting.recoveringPolicy {
            stop()
            return
        }
        guard let current = run, currentPolicy != nil || recoveringPolicy else { return }
        try await applyRevocation(intent, in: current).requireInstalled()
    }

    /// Applies a change that withdraws access. If the engine cannot confirm it, capture stops.
    @discardableResult
    func applyRevocation(_ intent: PolicyIntent, in current: Run) async -> PolicyOutcome {
        let result = await applyPolicy(intent)
        stopIfRevocationUnconfirmed(result, in: current)
        return result
    }

    private func stopIfRevocationUnconfirmed(_ result: PolicyOutcome, in current: Run) {
        switch result {
        case .refused, .unavailable:
            guard run === current, !current.ended else { return }
            cancelPolicyRequests(with: .stopped)
            finish(current, issue: CaptureIssue(
                message: "Capture stopped because the engine could not confirm the revocation.", action: .retry))
        default: break
        }
    }
}
