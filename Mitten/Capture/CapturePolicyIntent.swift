import Foundation

extension CaptureSession {
    enum PolicyIntent {
        case pause(Bool)
        case showSystemProcesses(Bool)
        case grantDevelopmentApp(PolicyGrant)
        case revokeDevelopmentApp(String)
        case grantLocalhost(PolicyGrant, UInt16, https: Bool = false)
        case revokeLocalhost(String)
        case watchPort(UInt16)
        case stopWatchingPort(UInt16)
        case registerRuleIdentity(PolicyGrant)
        case grantDevelopmentService(DevelopmentServiceGrant)
        case revokeDevelopmentService(String)
        case setHTTPSInspection(HTTPSInspectionTarget, Bool)
        case restoreDevelopmentApp(installed: PolicyGrant, previous: PolicyGrant?, https: Bool, localhost: UInt16?)
        case restoreDevelopmentService(installed: DevelopmentServiceGrant, previous: DevelopmentServiceGrant?)
        case resumeLocalhostHTTPS
        case suspendDevelopmentHTTPS
        #if DEBUG
        /// The internal acceptance menu deliberately replaces the entire policy with a fixture.
        case acceptance(CapturePolicyDocument)
        #endif

        func apply(to policy: inout CapturePolicyDocument) {
            switch self {
            case .pause(let paused): policy.paused = paused
            case .showSystemProcesses(let show): policy.system = show
            case .grantDevelopmentApp(let grant):
                policy.approveDevelopmentIdentity(grant)
                if !policy.httpsApps.contains(grant.app) { policy.httpsApps.append(grant.app) }
            case .revokeDevelopmentApp(let app):
                policy.httpsApps.removeAll { $0 == app }
                if policy.localhostPorts?[app] == nil { policy.apps.removeAll { $0.app == app } }
            case .grantLocalhost(let grant, let port, let https):
                policy.approveDevelopmentIdentity(grant)
                if policy.localhostPorts == nil { policy.localhostPorts = [:] }
                policy.localhostPorts?[grant.app] = port
                if https { policy.localhostHTTPS = true }
            case .revokeLocalhost(let app):
                policy.removeLocalhostPort(for: app)
                if !policy.httpsApps.contains(app) { policy.apps.removeAll { $0.app == app } }
            case .watchPort(let port):
                policy.watchedPorts = CapturePolicyDocument.setting(port, watched: true, in: policy.watchedPorts)
            case .stopWatchingPort(let port):
                policy.watchedPorts = CapturePolicyDocument.setting(port, watched: false, in: policy.watchedPorts)
            case .registerRuleIdentity(let grant):
                if !policy.apps.contains(where: { $0.app == grant.app }) { policy.apps.append(grant) }
            case .grantDevelopmentService(let service):
                var services = policy.httpsServices ?? []
                services.removeAll { $0.domain == service.domain }
                services.append(service)
                policy.httpsServices = services
            case .revokeDevelopmentService(let domain):
                policy.httpsServices?.removeAll { $0.domain == domain }
            case .setHTTPSInspection(let target, let enabled):
                var inspection = HTTPSInspection(apps: policy.inspectionApps ?? [], domains: policy.httpsDomains)
                inspection.set(target, enabled: enabled)
                policy.inspectionApps = inspection.apps.isEmpty ? nil : inspection.apps
                policy.httpsDomains = inspection.domains
            case .restoreDevelopmentApp(let installed, let previous, let https, let localhost):
                let app = installed.app
                guard policy.apps.first(where: { $0.app == app }) == installed else { return }
                let restoreHTTPS = https && policy.httpsApps.contains(app)
                policy.httpsApps.removeAll { $0 == app }
                policy.apps.removeAll { $0.app == app }
                policy.removeLocalhostPort(for: app)
                if let previous { policy.apps.append(previous) }
                if restoreHTTPS { policy.httpsApps.append(app) }
                if let localhost {
                    if policy.localhostPorts == nil { policy.localhostPorts = [:] }
                    policy.localhostPorts?[app] = localhost
                }
            case .restoreDevelopmentService(let installed, let previous):
                guard let index = policy.httpsServices?.firstIndex(of: installed) else { return }
                if let previous { policy.httpsServices?[index] = previous }
                else { policy.httpsServices?.remove(at: index) }
            case .resumeLocalhostHTTPS:
                policy.localhostHTTPS = true
            case .suspendDevelopmentHTTPS:
                policy.suspendHTTPS()
            #if DEBUG
            case .acceptance(let fixture):
                let revision = policy.revision
                policy = fixture
                policy.revision = revision
            #endif
            }
        }
    }

    enum PolicyOutcome: Equatable {
        case installed(revision: Int)
        case refused(String)
        case providerTimeout
        case stopped
        case superseded
        case unavailable(String)

        var message: String {
            switch self {
            case .installed: "The engine confirmed the change."
            case .refused(let reason): "The engine refused the capture change (\(reason))."
            case .unavailable(let reason): reason
            case .providerTimeout: "Capture stopped while waiting for macOS to confirm the change."
            case .stopped: "Capture stopped before confirming the change."
            case .superseded: "A newer capture change replaced this one."
            }
        }

        /// Throws the outcome's message unless the engine installed the change.
        func requireInstalled() throws {
            guard case .installed = self else { throw ReplayProblem(message: message) }
        }
    }
}
