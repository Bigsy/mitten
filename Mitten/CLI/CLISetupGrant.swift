import Foundation

/// Consent is tied to one manually started standalone listener. Retain only
/// public setup facts. In particular, never copy the listener credential.
@MainActor
struct CLISetupGrant {
    let origin: ClientSetup.Origin
    let runtime: ClientSetup.Runtime
    let receipt: CLISetupReceipt
    private let window: UUID
    private weak var run: CaptureSession.Run?

    static func canOffer(in capture: CaptureSession) -> Bool {
        guard capture.canShareWithCLI, capture.mode == .proxyListener, capture.phase == .live,
              let run = capture.run, !run.startedByCLI, !run.ended,
              case .proxyListener(let port) = run.mode, CaptureSession.validListenerPort(port),
              capture.listenerState == .live, !capture.listenerCommandInFlight,
              let listener = capture.listener, listener.port == port, listener == run.listener
        else { return false }
        return true
    }

    static func eligible(in capture: CaptureSession, origin: ClientSetup.Origin) -> Bool {
        canOffer(in: capture) && !origin.isIP && capture.developmentCATrusted &&
            capture.run?.certificate != nil && !capture.recoveringPolicy && !capture.inspectionChangePending &&
            capture.policyBatch == nil && capture.policyQueue.isEmpty &&
            capture.currentPolicy?.development == true && capture.currentPolicy?.paused == false &&
            capture.isHTTPSInspectionActive(.domain(origin.host))
    }

    init?(capture: CaptureSession, origin: ClientSetup.Origin, runtime: ClientSetup.Runtime) {
        guard Self.eligible(in: capture, origin: origin), let listener = capture.listener,
              let certificate = capture.run?.certificate else { return nil }
        self.origin = origin
        self.runtime = runtime
        receipt = CLISetupReceipt(origin: origin.url, runtime: runtime.rawValue, port: listener.port,
                                  requiresPassword: listener.requiresPassword,
                                  publicCASHA256: certificate.fingerprint)
        window = capture.windowGeneration
        run = capture.run
    }

    func isCurrent(in capture: CaptureSession) -> Bool {
        guard let run, capture.run === run, capture.windowGeneration == window,
              Self.canOffer(in: capture), capture.developmentCATrusted, !capture.recoveringPolicy,
              capture.currentPolicy?.development == true, capture.currentPolicy?.paused == false,
              capture.isHTTPSInspectionActive(.domain(origin.host)),
              capture.listenerPort == receipt.port,
              capture.listener?.requiresPassword == receipt.requiresPassword,
              run.certificate?.fingerprint == receipt.publicCASHA256 else { return false }
        return true
    }
}

extension CLIInspector {
    static func canOfferClientSetup(in capture: CaptureSession) -> Bool {
        capture.cliAccess == nil && !capture.fileBusy && CLISetupGrant.canOffer(in: capture)
    }

    static func canStartClientSetup(in capture: CaptureSession, origin: ClientSetup.Origin) -> Bool {
        capture.cliAccess == nil && !capture.fileBusy && CLISetupGrant.eligible(in: capture, origin: origin)
    }
}
