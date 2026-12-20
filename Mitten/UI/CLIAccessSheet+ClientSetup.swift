import SwiftUI

extension CLIAccessSheet {
    static let clientSetupDisclosure = "Allows mitten client plan --setup to read the listener port, password requirement and public CA SHA-256 fingerprint for this origin and runtime."
    static let clientSetupLimits = "Proxy credentials and private keys stay private. Capture controls and HTTPS approval stay in Mitten. You run the test."
    static let clientSetupGrantReader = "Any process running as you that can read the grant file can use it."
    static let clientChecksDisclosure = "Share the latest observed run’s connection state for this origin and runtime. For one matching exchange, also share the HTTP status and whether it was mocked, mapped or streamed. Other traffic, paths, headers and bodies stay private."

    struct ClientSetupScope: Equatable {
        let window: UUID
        let presentation: String?
        let session: String
        let origin: ClientSetup.Origin
        let runtime: ClientSetup.Runtime
        let port: Int
        let requiresPassword: Bool
        let certificateDER: Data
        let policyRevision: Int
    }

    struct ClientSetupConsent {
        var purpose: Purpose = .readOnly { didSet { if oldValue != purpose { reconcile(with: nil) } } }
        var originText = "" { didSet { if oldValue != originText { reconcile(with: nil) } } }
        var runtime: ClientSetup.Runtime? { didSet { if oldValue != runtime { reconcile(with: nil) } } }
        private var clientCheckScope: ClientSetupScope?
        private var approvedScope: ClientSetupScope?

        var origin: ClientSetup.Origin? {
            guard let origin = ClientSetup.Origin(originText), !origin.isIP else { return nil }
            return origin
        }

        mutating func reconcile(with scope: ClientSetupScope?) {
            if clientCheckScope != scope { clientCheckScope = nil }
            if approvedScope != scope { approvedScope = nil }
        }

        mutating func allowClientChecks(_ allowed: Bool, scope: ClientSetupScope?) {
            let nextScope = allowed && purpose == .clientSetup ? scope : nil
            if clientCheckScope != nextScope { approvedScope = nil }
            clientCheckScope = nextScope
        }

        func allowsClientChecks(for scope: ClientSetupScope?) -> Bool {
            guard purpose == .clientSetup, let scope else { return false }
            return clientCheckScope == scope
        }

        mutating func approve(_ allowsSetup: Bool, scope: ClientSetupScope?) {
            approvedScope = allowsSetup && purpose == .clientSetup ? scope : nil
        }

        func isApproved(for scope: ClientSetupScope?) -> Bool {
            guard purpose == .clientSetup, let scope else { return false }
            return approvedScope == scope
        }

        init(purpose: Purpose = .readOnly, originText: String = "", runtime: ClientSetup.Runtime? = nil) {
            self.purpose = purpose
            self.originText = originText
            self.runtime = runtime
        }
    }
}

extension CLIAccessSheet.Request {
    @MainActor func offersClientSetup(in capture: CaptureSession) -> Bool {
        guard case .readOnly = self, canIssue(in: capture, allowsControl: false) else { return false }
        return CLIInspector.canOfferClientSetup(in: capture)
    }

    @MainActor func clientSetupScope(in capture: CaptureSession,
                                    consent: CLIAccessSheet.ClientSetupConsent) -> CLIAccessSheet.ClientSetupScope? {
        guard consent.purpose == .clientSetup, let origin = consent.origin, let runtime = consent.runtime,
              offersClientSetup(in: capture), CLIInspector.canStartClientSetup(in: capture, origin: origin),
              let listener = capture.listener, let run = capture.run, let certificate = run.certificate,
              let policy = capture.currentPolicy else { return nil }
        return .init(window: capture.windowGeneration, presentation: capture.store.presentationID, session: run.id,
                     origin: origin, runtime: runtime, port: listener.port, requiresPassword: listener.requiresPassword,
                     certificateDER: certificate.der, policyRevision: policy.revision)
    }

    @MainActor func shareClientSetup(in capture: CaptureSession, consent: CLIAccessSheet.ClientSetupConsent) throws {
        // The scope is rebuilt from the presented request and current session at issuance.
        guard let scope = clientSetupScope(in: capture, consent: consent), consent.isApproved(for: scope) else {
            throw CaptureFileError.changed
        }
        try CLIInspector.startClientSetup(capture: capture, origin: scope.origin, runtime: scope.runtime,
                                          allowsClientChecks: consent.allowsClientChecks(for: scope))
    }
}

struct CLIClientSetupConsentForm: View {
    @Binding var consent: CLIAccessSheet.ClientSetupConsent
    @Binding var clientChecks: Bool
    @Binding var approval: Bool
    let scope: CLIAccessSheet.ClientSetupScope?
    let issue: String?
    let preview: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                FieldLabel("Exact HTTPS origin", hint: "DNS name and optional port")
                TextField("https://api.example.test:8443", text: $consent.originText).lineField()
                    .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupOrigin: $0] }
            }
            Picker("Runtime", selection: $consent.runtime) {
                ForEach(ClientSetup.Runtime.allCases) { runtime in
                    Text(runtime.title).tag(Optional(runtime))
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("cli-setup-runtime")

            if let origin = consent.origin {
                VStack(alignment: .leading, spacing: 4) {
                    FieldLabel("Review scope", hint: consent.runtime?.title)
                    Text(verbatim: origin.url).font(Theme.mono).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let scope {
                        listener(port: scope.port, requiresPassword: scope.requiresPassword)
                    }
                    #if DEBUG
                    if preview, let peer = ClientSetup.Context.preview.peer {
                        listener(port: peer.port, requiresPassword: peer.password)
                    }
                    #endif
                }
                .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupScope: $0] }
            }

            if let issue {
                SheetNote.problem(issue)
            } else if scope != nil || preview {
                SheetNote("HTTPS inspection is active for this exact host.", systemImage: "checkmark.circle")
            }

            Text(CLIAccessSheet.clientSetupDisclosure)
                .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupDisclosure: $0] }
            SheetNote(CLIAccessSheet.clientSetupLimits)
            SheetNote(CLIAccessSheet.clientSetupGrantReader, systemImage: "lock")
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Also allow CLI client checks", isOn: $clientChecks)
                    .toggleStyle(.checkbox)
                    .disabled(scope == nil)
                    .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupCheckConsent: $0] }
                SheetNote(CLIAccessSheet.clientChecksDisclosure)
                    .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupCheckDisclosure: $0] }
            }
            Toggle("Allow this CLI Client Setup plan", isOn: $approval)
                .disabled(scope == nil)
                .anchorPreference(key: CLIAccessSheet.LayoutAnchors.self, value: .bounds) { [.setupConsent: $0] }
        }
    }

    private func listener(port: Int, requiresPassword: Bool) -> some View {
        Text(verbatim: "127.0.0.1:\(port) · \(requiresPassword ? "Password required" : "No password required")")
            .foregroundStyle(Theme.secondary)
    }
}
