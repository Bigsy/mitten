import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum CertificateAppPicker {
    static func select(_ url: URL, guide: CertificateSetup.GuideAdmission?, trusted: () -> Bool,
                       resolve: @escaping @Sendable (URL) throws -> DevelopmentAppGrant = {
                           try DevelopmentAppGrant(bundleURL: $0)
                       }) async throws -> DevelopmentAppGrant {
        let selected = try await Task.detached { try resolve(url) }.value
        guard !Task.isCancelled, guide?.isCurrent() != false else { throw CancellationError() }
        if trusted() { guide?.watch(.app(selected)) }
        return selected
    }

    static func enable(_ grant: DevelopmentAppGrant, guide: CertificateSetup.GuideAdmission?,
                       apply: (DevelopmentAppGrant, (() -> Bool)?) async throws -> Void) async throws {
        try await apply(grant, guide?.isCurrent)
        guide?.watch(.app(grant))
    }
}

struct CertificateSetup: View {
    struct Inspection: Sendable {
        let scope: TrafficScope
        let path: String?
        let session: String?
    }

    struct GuideAdmission {
        let capture: CaptureSession
        let session: String
        let isCurrent: () -> Bool
        let hasQueuedReplacement: () -> Bool

        @MainActor @discardableResult
        func watch(_ grant: GuidedHTTPSGrant) -> Bool {
            isCurrent() && capture.watchGuidedHTTPS(grant, in: session)
        }
    }

    @Environment(\.dismiss) private var dismiss
    let capture: CaptureSession
    let publicOnly: Bool
    var scope: TrafficScope? = nil
    var pickedGrant: DevelopmentAppGrant? = nil
    var guided: GuidedHTTPSCandidate? = nil
    var guideAdmission: GuideAdmission? = nil
    var inspection: Inspection? = nil
    @State private var identity: CaptureCertificate?
    @State private var canInstall = false
    @State private var recorded = false
    @State private var status: CertificateTrust?
    @State private var busy = false
    @State private var message: String?
    @State private var appGrant: DevelopmentAppGrant?
    @State private var appMessage: String?
    @State private var choosingApp = false
    @State private var localhostPort = ""
    @State private var usingExplicitPicker = false
    @State private var verifiedService: DevelopmentServiceGrant?
    @State private var inspectionTarget: HTTPSInspectionTarget?

    private var guidedTarget: GuidedHTTPSCandidate? { usingExplicitPicker ? nil : guided }
    private var canReview: Bool { guideAdmission?.isCurrent() != false }
    private var trustReady: Bool { status?.installed == true && status?.rule == .ssl }
    private var explicitAppEvidence: Bool { pickedGrant != nil || (scope == nil && appGrant != nil) }

    private var reviewScope: TrafficScope? {
        scope ?? appGrant.map { TrafficScope(kind: .app, key: $0.id, title: $0.title) }
    }

    private func savedAppGrant(for scope: TrafficScope) -> DevelopmentAppGrant? {
        if explicitAppEvidence {
            guard let evidence = appGrant?.evidence else { return nil }
            return capture.appGrant(for: scope, matching: evidence)
        }
        return capture.appGrant(for: scope)
    }

    var body: some View {
        SheetScaffold(title: publicOnly ? "Public CA Certificate" : "HTTPS Certificate",
                      subtitle: publicOnly
                          ? "Use this public certificate with a test client that manages its own trust roots."
                          : "Trust this public CA for SSL in your macOS account. Apps using your account’s trust settings can accept certificates issued by Mitten for any host. You choose which traffic Mitten inspects.") {
            VStack(alignment: .leading, spacing: 16) {
                if !publicOnly || identity != nil { certificateCard }
                if !publicOnly {
                    Group {
                    if !canReview {
                        Text("The capture or selected connection changed. Close this sheet and select a fresh TLS connection.")
                            .foregroundStyle(Theme.secondary)
                    } else if let inspection {
                        inspectionAccess(inspection)
                    } else if let guidedTarget {
                        guidedAccess(guidedTarget)
                    } else if let scope = reviewScope {
                        if scope.kind == .app {
                            appAccess(scope)
                            if pickedGrant == nil && guideAdmission == nil { localhostAccess(scope) }
                        }
                        else { serviceAccess(scope) }
                    } else {
                        savedInspectionAccess
                        if !capture.developmentHTTPS.apps.isEmpty || capture.developmentHTTPS.services?.isEmpty == false
                            || capture.developmentHTTPS.localhost?.isEmpty == false {
                            savedAccess
                        }
                        Button("Choose Development App…") { choosingApp = true }
                            .buttonStyle(FlatButtonStyle(height: 26))
                            .disabled(busy || capture.phase != .live || !canReview)
                    }
                    }
                    .buttonStyle(FlatButtonStyle(height: 26))
                    DisclosureGroup("Firefox and managed browsers") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Restart Firefox and make a fresh request. In Settings → Privacy & Security → Certificates, check whether Firefox trusts third-party roots installed on this Mac. For a managed profile, check about:policies and ask your administrator about ImportEnterpriseRoots.")
                                .foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Link("Firefox certificate authority settings", destination: URL(string: "https://support.mozilla.org/en-US/kb/setting-certificate-authorities-firefox")!)
                        }.padding(.top, 5)
                    }
                    if status?.protectsDenyRule == true {
                        SheetNote("Removing your custom account rule could enable administrator trust. Review both rules in Keychain Access.",
                                  systemImage: "exclamationmark.triangle.fill", tint: Theme.liveInk)
                    } else {
                        SheetNote(status?.hasCustomRule == true
                                  ? "Remove deletes this public certificate and its custom trust settings for your account."
                                  : "macOS asks you to authorize the trust change. Remove this certificate here when debugging is finished.")
                    }
                }
                if let message { Text(message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                if let appMessage { SheetNote(appMessage) }
            }
        } footer: {
            Group {
                if busy { ProgressView().controlSize(.small) }
                if !publicOnly {
                    Button("Refresh") { Task { await refresh(); await verifyExistingGuidedGrant() } }
                        .buttonStyle(FlatButtonStyle(height: 28))
                        .disabled(!canReview)
                    if let status, let identity {
                        if canInstall && !status.hasCustomRule && (!status.installed || status.rule != .ssl) {
                            Button("Install & Trust…") { Task {
                                guard canReview else { return }
                                await refresh(.install, expected: identity)
                                await verifyExistingGuidedGrant()
                            } }
                            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
                            .disabled(!canReview)
                        }
                        if status.canRemove(recorded: recorded) {
                            Button("Remove…", role: .destructive) { Task {
                                guard canReview else { return }
                                await refresh(.remove, expected: identity)
                            } }
                            .buttonStyle(FlatButtonStyle(height: 28))
                            .disabled(!canReview)
                        }
                    }
                } else if let identity {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([identity.publicURL]); dismiss() }
                        .buttonStyle(FlatButtonStyle(height: 28))
                }
                Spacer()
                Button(reviewScope != nil && reviewScope.flatMap(savedAppGrant(for:)) == nil
                       && reviewScope.flatMap(capture.serviceGrant(for:)) == nil
                       && (pickedGrant != nil || capture.developmentHTTPS.localhost?.contains(where: { $0.id == reviewScope?.key }) != true)
                       ? "Cancel" : "Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            }
            .disabled(busy)
        }
        .frame(width: 540)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosingApp, allowedContentTypes: [.applicationBundle]) { result in
            guard canReview else { return }
            switch result {
            case .success(let url):
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        appGrant = try await CertificateAppPicker.select(url, guide: guideAdmission, trusted: { trustReady })
                        if let appGrant { loadLocalhostPort(app: appGrant.id) }
                        appMessage = nil
                    } catch is CancellationError {
                    } catch { appMessage = error.localizedDescription }
                }
            case .failure(let error): appMessage = error.localizedDescription
            }
        }
        .onChange(of: guideAdmission?.hasQueuedReplacement() == true && !busy && !choosingApp) { _, queued in
            if queued { dismiss() }
        }
        .task {
            if let inspection {
                await resolveInspection(inspection)
            } else if let guidedTarget, case .app = guidedTarget.target {
                await resolveGuidedApp(guidedTarget)
            } else if let scope, scope.kind == .app {
                await resolveApp(scope)
            }
            await refresh()
            await verifyExistingGuidedGrant()
            if guideAdmission != nil, guided == nil, canReview, !Task.isCancelled { choosingApp = true }
        }
    }

    private func resolveInspection(_ selection: Inspection) async {
        do {
            switch selection.scope.kind {
            case .app:
                guard let path = selection.path else {
                    throw ReplayProblem(message: "Mitten has no verified executable for this row. Select a fresh TLS connection from the app.")
                }
                inspectionTarget = try await Task.detached {
                    try HTTPSInspectionTarget.app(path: path, identity: selection.scope.key)
                }.value
            case .domain:
                guard AppIdentity.domainKey(selection.scope.key) == selection.scope.key else {
                    throw ReplayProblem(message: "Mitten could not read a host name or IP address from this connection.")
                }
                inspectionTarget = .domain(selection.scope.key)
            case .all: break
            }
        } catch { appMessage = error.localizedDescription }
    }

    /// The CA's state in the user keychain and its fingerprint, on one recessed card.
    private var certificateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !publicOnly {
                HStack(alignment: .firstTextBaseline) {
                    Text("Default user keychain").foregroundStyle(Theme.secondary)
                    Spacer()
                    Text(status?.description ?? (busy ? "Checking…" : "Unavailable"))
                        .fontWeight(.semibold)
                        .foregroundStyle(trustReady ? Theme.green : Theme.ink)
                }
                .accessibilityElement(children: .combine)
                if status?.administratorSettings == true {
                    Text("This Mac also has administrator trust settings for this CA. Your administrator manages those settings separately.")
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let identity {
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel("SHA-256 fingerprint")
                    Text(identity.fingerprint).font(Theme.meta).foregroundStyle(Theme.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.controlFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func inspectionAccess(_ selection: Inspection) -> some View {
        let saved = capture.savedHTTPSInspection(for: selection.scope)
        let current = selection.session != nil && selection.session == capture.liveGuideSession
        return VStack(alignment: .leading, spacing: 7) {
            Text(selection.scope.title).font(.system(size: 13, weight: .semibold))
            Text(selection.scope.kind == .app
                 ? "Inspect HTTPS from this app or executable on new connections."
                 : "Inspect HTTPS to this exact host from apps whose traffic Mitten routes.")
            if case .app(let grant) = inspectionTarget, let path = grant.roots?.first ?? grant.executable {
                Text(path).font(.system(size: 11)).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }
            if let saved {
                Text(capture.isHTTPSInspectionActive(saved) ? "Inspection enabled" :
                     trustReady ? "Inspection saved. Start capture to apply it." : "Inspection saved. Waiting for certificate trust.")
                    .foregroundStyle(Theme.secondary)
                Button("Disable HTTPS Inspection", role: .destructive) { changeInspection(saved, enabled: false) }
            }
            if let inspectionTarget, saved != inspectionTarget {
                Button(saved == nil ? "Enable HTTPS Inspection" : "Approve This Copy") {
                    changeInspection(inspectionTarget, enabled: true)
                }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                .disabled(!trustReady || !current)
            }
            if !trustReady {
                Text("Install and trust Mitten’s certificate to enable inspection. Clients with separate trust settings or certificate pinning may reject it.")
                    .foregroundStyle(Theme.secondary)
            } else if !current {
                Text("Select a connection from a running capture to enable inspection.").foregroundStyle(Theme.secondary)
            }
        }
    }

    @ViewBuilder private var savedInspectionAccess: some View {
        if let saved = capture.developmentHTTPS.inspection, !saved.apps.isEmpty || !saved.domains.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel("HTTPS Inspection")
                ForEach(saved.apps, id: \.app) { app in
                    savedInspectionRow(app.roots?.first ?? app.executable ?? app.app, target: .app(app))
                }
                ForEach(saved.domains, id: \.self) { domain in
                    savedInspectionRow(domain, target: .domain(domain))
                }
            }
        }
    }

    private func savedInspectionRow(_ title: String, target: HTTPSInspectionTarget) -> some View {
        HStack {
            Text(title).lineLimit(2).truncationMode(.middle)
            Spacer()
            Button("Disable", role: .destructive) { changeInspection(target, enabled: false) }
                .accessibilityLabel("Disable HTTPS inspection for \(title)")
        }
    }

    private func changeInspection(_ target: HTTPSInspectionTarget, enabled: Bool) {
        perform {
            try await capture.setHTTPSInspection(target, enabled: enabled, session: inspection?.session)
            appMessage = enabled ? "Make a fresh connection to see its requests." : nil
        }
    }

    /// Marks the sheet busy, then runs `work`; a failure becomes the app message.
    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { await running(work) }
    }

    /// Runs `work` with the sheet busy; a failure becomes the app message.
    @MainActor private func performing(_ work: () async throws -> Void) async {
        busy = true
        await running(work)
    }

    @MainActor private func running(_ work: () async throws -> Void) async {
        defer { busy = false }
        do { try await work() } catch { appMessage = error.localizedDescription }
    }

    private func guidedAccess(_ target: GuidedHTTPSCandidate) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(target.scope.title).font(.system(size: 13, weight: .semibold))
            switch target.target {
            case .app:
                guidedAppAccess(target)
            case .service(let domain, let endpoint):
                guidedServiceAccess(domain, endpoint: endpoint, candidate: target)
            }
            if !trustReady {
                Text("Trust the certificate first. Then review HTTPS access for this target.")
                    .foregroundStyle(Theme.secondary)
            }
        }
    }

    @ViewBuilder
    private func guidedAppAccess(_ candidate: GuidedHTTPSCandidate) -> some View {
        Text("HTTPS access applies to this signed main executable on remote TCP ports 80, 443, 8080 and 8443.")
        if let appGrant, let path = appGrant.evidence.developmentCode?.path {
            Text(path).font(.system(size: 11)).foregroundStyle(Theme.secondary).textSelection(.enabled)
            let scope = candidate.scope
            let exact = capture.appGrant(for: scope)?.evidence == appGrant.evidence
            let active = capture.isGuidedHTTPSActive(.app(appGrant), in: candidate.session)
            if exact {
                guidedGrantStatus(active)
                Button("Revoke HTTPS Access", role: .destructive) { Task { await revoke(appGrant) } }
                    .disabled(busy)
            } else if capture.appGrant(for: scope) != nil {
                Text("Enabling HTTPS here replaces the saved approval for another copy or build.")
                    .foregroundStyle(Theme.secondary)
            }
            if trustReady && !active && (!exact || capture.changedApps.contains(appGrant.id)) {
                Button("Enable HTTPS for This App") { enableGuidedApp(appGrant, candidate: candidate) }
                    .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                    .disabled(busy)
            }
        } else if appMessage != nil {
            Button("Choose Development App…") {
                usingExplicitPicker = true
                choosingApp = true
                appMessage = nil
            }.disabled(busy)
        }
    }

    @ViewBuilder
    private func guidedServiceAccess(_ domain: String, endpoint: String, candidate: GuidedHTTPSCandidate) -> some View {
        Text("HTTPS access applies to \(domain) at \(endpoint) with the server certificate verified over trusted HTTPS.")
            .textSelection(.enabled)
        let saved = capture.serviceGrant(for: candidate.scope)
        let exact = verifiedService.flatMap { $0 == saved ? $0 : nil }
        let active = exact.map { capture.isGuidedHTTPSActive(.service($0), in: candidate.session) } == true
        if let exact {
            guidedGrantStatus(active)
            Button("Revoke HTTPS Access", role: .destructive) { Task { await revokeService(exact) } }
                .disabled(busy)
        } else if saved != nil {
            Text("Enabling HTTPS here can replace the saved approval for this server name.")
                .foregroundStyle(Theme.secondary)
        }
        if trustReady && !active {
            Button("Verify Service & Enable HTTPS") { enableGuidedService(domain, endpoint: endpoint) }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                .disabled(busy)
            Text("Mitten checks /.well-known/mitten-https on this service.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
        }
    }

    private func guidedGrantStatus(_ active: Bool) -> some View {
        Text(active ? "HTTPS enabled. Close this sheet and send a fresh request." : "Saved HTTPS grant is waiting for capture or trust.")
            .foregroundStyle(Theme.secondary)
    }

    private func resolveGuidedApp(_ candidate: GuidedHTTPSCandidate) async {
        busy = true
        defer { busy = false }
        let result = await Task.detached { Result { try candidate.resolveApp() } }.value
        guard canReview, !Task.isCancelled else { return }
        switch result {
        case .success(let grant): appGrant = grant
        case .failure(let error): appMessage = error.localizedDescription
        }
    }

    private func verifyExistingGuidedGrant() async {
        guard let guideAdmission, canReview, trustReady else { return }
        guard let candidate = guidedTarget else {
            if explicitAppEvidence, let appGrant { guideAdmission.watch(.app(appGrant)) }
            return
        }
        switch candidate.target {
        case .app:
            if let appGrant, candidate.verifiesApp(appGrant) { guideAdmission.watch(.app(appGrant)) }
        case .service(let domain, let endpoint):
            guard let saved = capture.serviceGrant(for: candidate.scope), saved.endpoint == endpoint,
                  capture.isGuidedHTTPSActive(.service(saved), in: candidate.session) else { return }
            busy = true
            defer { busy = false }
            do {
                let confirmed = try await DevelopmentServiceGrant.approve(domain: domain, endpoint: endpoint)
                guard canReview, !Task.isCancelled else { return }
                verifiedService = confirmed
                if confirmed == saved { guideAdmission.watch(.service(confirmed)) }
            } catch {
                if canReview { appMessage = error.localizedDescription }
            }
        }
    }

    private func enableGuidedApp(_ grant: DevelopmentAppGrant, candidate: GuidedHTTPSCandidate) {
        let admitted = { canReview && candidate.verifiesApp(grant) }
        guard admitted() else {
            appGrant = nil
            appMessage = "The reviewed executable changed. Select a fresh TLS connection or choose the app explicitly."
            return
        }
        perform {
            try await capture.grantDevelopmentHTTPS(grant, whileAdmitted: admitted)
            guideAdmission?.watch(.app(grant))
        }
    }

    private func enableGuidedService(_ domain: String, endpoint: String) {
        guard canReview else { return }
        perform {
            let grant = try await capture.grantDevelopmentService(domain: domain, endpoint: endpoint,
                                                                   whileAdmitted: { canReview })
            guard canReview else { return }
            appMessage = nil
            verifiedService = grant
            guideAdmission?.watch(.service(grant))
        }
    }

    private func appAccess(_ scope: TrafficScope) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(scope.title).font(.system(size: 13, weight: .semibold))
            Text("Enable HTTPS access for this app’s approved main executable on remote TCP ports 80, 443, 8080 and 8443. A new build or location needs fresh approval.")
            if explicitAppEvidence, let path = appGrant?.evidence.developmentCode?.path {
                Text(path).font(.system(size: 11)).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }
            let saved = savedAppGrant(for: scope)
            if let saved {
                let active = capture.isAppHTTPSActive(scope)
                    && (!explicitAppEvidence || capture.currentPolicy?.apps.contains(saved.evidence) == true)
                Text(active ? "HTTPS enabled" :
                     capture.changedApps.contains(scope.key) ? "The signed executable changed" :
                     capture.developmentCATrusted ? "Waiting for the approved app and capture" : "Waiting for CA trust")
                    .foregroundStyle(Theme.secondary)
                Button("Revoke HTTPS Access", role: .destructive) { Task { await revoke(saved) } }.disabled(busy)
            } else if explicitAppEvidence, capture.appGrant(for: scope) != nil {
                Text("An HTTPS approval exists for another copy or build. Enabling HTTPS here replaces that approval.")
                    .foregroundStyle(Theme.secondary)
            }
            if saved == nil || (explicitAppEvidence && capture.changedApps.contains(scope.key)),
               let appGrant, trustReady {
                Button("Enable HTTPS for This App") {
                    perform {
                        try await CertificateAppPicker.enable(appGrant, guide: guideAdmission, apply: capture.grantDevelopmentHTTPS)
                    }
                }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                .disabled(busy || !canReview || (pickedGrant != nil && capture.phase != .live))
            }
        }
    }

    private func localhostAccess(_ scope: TrafficScope) -> some View {
        let saved = capture.developmentHTTPS.localhost?.first { $0.id == scope.key }
        let port = UInt16(localhostPort).flatMap { $0 > 0 ? $0 : nil }
        let agrees = saved?.client == appGrant && saved?.port == port
        let active = capture.currentPolicy?.localhostPorts?[scope.key] == saved?.port
        return VStack(alignment: .leading, spacing: 7) {
            FieldLabel("Localhost Capture")
            Text("Approve this signed build’s traffic to one TCP port on 127.0.0.1 and ::1. HTTPS inspection requires trust in Mitten’s CA. A new build or location needs fresh approval.")
            if let saved {
                LabeledContent("localhost:\(String(saved.port))", value: active ? "Enabled" : "Waiting for the approved app and capture")
                Button("Revoke Localhost Access", role: .destructive) { Task { await revokeLocalhost(saved) } }
                    .disabled(busy)
            }
            if capture.phase == .live, !capture.supportsScopedLocalhost {
                Text(CaptureSession.localhostUnsupported).foregroundStyle(Theme.secondary)
            } else if let appGrant {
                HStack {
                    TextField("Localhost TCP port", text: $localhostPort).lineField().frame(width: 150)
                        .accessibilityLabel("Localhost TCP port")
                    Button(saved == nil ? "Approve Localhost Capture" : "Update Localhost Access") {
                        guard let port else { return }
                        perform {
                            try await capture.grantLocalhost(DevelopmentLocalhostGrant(client: appGrant, port: port))
                            appMessage = nil
                        }
                    }
                    .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                    .disabled(port == nil || (saved != nil && active && agrees) || !capture.supportsScopedLocalhost)
                }.disabled(busy || capture.phase != .live)
            }
        }
    }

    private var savedAccess: some View {
        VStack(alignment: .leading, spacing: 6) {
            FieldLabel("Saved Development Access")
            ForEach(capture.developmentHTTPS.apps) { grant in
                HStack {
                    Text(grant.title)
                    Spacer()
                    Button("Revoke", role: .destructive) { Task { await revoke(grant) } }.disabled(busy)
                }
            }
            ForEach(capture.developmentHTTPS.services ?? []) { grant in
                HStack {
                    Text(grant.domain)
                    Spacer()
                    Button("Revoke", role: .destructive) { Task { await revokeService(grant) } }.disabled(busy)
                }
            }
            ForEach(capture.developmentHTTPS.localhost ?? []) { grant in
                HStack {
                    Text("\(grant.client.title) · localhost:\(String(grant.port))")
                    Spacer()
                    Button("Revoke", role: .destructive) { Task { await revokeLocalhost(grant) } }.disabled(busy)
                        .accessibilityLabel("Revoke localhost access for \(grant.client.title)")
                }
            }
        }
    }

    private func serviceAccess(_ scope: TrafficScope) -> some View {
        let saved = capture.serviceGrant(for: scope)
        let endpoint = capture.developmentEndpoint(for: scope) ?? saved?.endpoint
        return VStack(alignment: .leading, spacing: 7) {
            Text(scope.title).font(.system(size: 13, weight: .semibold))
            Text("This grant covers HTTPS to one test service for apps whose traffic Mitten already routes. The service must opt in over trusted HTTPS. Approval covers the current server certificate and \(endpoint ?? "the recorded destination").")
            if let saved {
                Text(capture.isServiceHTTPSActive(scope) ? "HTTPS enabled" :
                     capture.changedServices.contains(scope.key) ? "Server certificate changed" :
                     capture.developmentCATrusted ? "Waiting for capture" : "Waiting for CA trust")
                    .foregroundStyle(Theme.secondary)
                Button("Revoke HTTPS Access", role: .destructive) {
                    Task { await revokeService(saved) }
                }.disabled(busy)
            }
            if let endpoint, !capture.isServiceHTTPSActive(scope), trustReady {
                Button("Verify Service & Enable HTTPS") {
                    perform { try await capture.grantDevelopmentService(domain: scope.key, endpoint: endpoint) }
                }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
                .disabled(busy)
                Text("Mitten checks /.well-known/mitten-https on the service over HTTPS.")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            } else if endpoint == nil {
                Text("First capture a TLS connection with a server name and an IP destination.")
                    .foregroundStyle(Theme.secondary)
            }
        }
    }

    @MainActor private func resolveApp(_ scope: TrafficScope) async {
        appMessage = nil
        if let pickedGrant {
            let available = await Task.detached { pickedGrant.isAvailable }.value
            if available && pickedGrant.id == scope.key {
                appGrant = pickedGrant
            } else {
                appMessage = "The picked app’s signature or location changed. Pick the app again."
            }
            return
        }
        loadLocalhostPort(app: scope.key)
        guard let target = capture.developmentTarget(for: scope) else { return }
        do { appGrant = try await Task.detached { try DevelopmentAppGrant(target: target) }.value }
        catch { appMessage = error.localizedDescription }
    }

    private func loadLocalhostPort(app: String) {
        localhostPort = capture.developmentHTTPS.localhost?.first { $0.id == app }.map { String($0.port) } ?? ""
    }

    @MainActor private func revokeLocalhost(_ grant: DevelopmentLocalhostGrant) async {
        await performing {
            try await capture.revokeLocalhost(grant)
            appMessage = nil
        }
    }

    @MainActor private func revoke(_ grant: DevelopmentAppGrant) async {
        await performing { try await capture.revokeDevelopmentHTTPS(grant) }
    }

    @MainActor private func revokeService(_ grant: DevelopmentServiceGrant) async {
        await performing { try await capture.revokeDevelopmentService(grant) }
    }

    @MainActor private func refresh(_ action: CertificateTrust.Action? = nil, expected: CaptureCertificate? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        status = nil
        identity = nil
        let engine = capture.executable
        do {
            if publicOnly {
                identity = try await Task.detached {
                    try CaptureCertificate.prepare(in: CaptureRuntime.confdir(), engine: engine)
                }.value
                return
            }
            let registration = try TrustRegistration(directory: CaptureRuntime.supportDirectory())
            let signer: @Sendable () throws -> CaptureCertificate = {
                try CaptureCertificate.prepare(in: CaptureRuntime.confdir(), engine: engine, exportPublic: false)
            }
            if let action, let expected {
                do {
                    let session = capture
                    let (withdrawal, result) = await Task.detached {
                        var withdrawal: Task<Void, Never>?
                        let result = Result {
                            try registration.change(action, identity: expected, operations: CertificateTrust.operations(for: expected),
                                                    didWithdrawTrust: {
                                withdrawal = Task { @MainActor in await session.accountCARemoved(expected) }
                            }) {
                                guard try signer().der == expected.der else {
                                    throw CertificateIssue("The capture CA changed. Review its new fingerprint.")
                                }
                            }
                        }
                        return (withdrawal, result)
                    }.value
                    await withdrawal?.value
                    try result.get()
                    if action == .install { await capture.refreshDevelopmentTrust() }
                    if action == .remove && !canInstall {
                        identity = expected
                        recorded = false
                        status = try await Task.detached { try CertificateTrust.read(expected) }.value
                        message = "Removed from your account. Refresh to check the current capture CA."
                        return
                    }
                } catch { message = error.localizedDescription }
            }
            let selection = try await Task.detached { try registration.selection(prepare: signer) }.value
            identity = selection.identity
            canInstall = selection.canInstall
            recorded = selection.recorded
            message = message ?? selection.message
            status = try await Task.detached { try CertificateTrust.read(selection.identity) }.value
        } catch {
            message = [message, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        }
    }
}
