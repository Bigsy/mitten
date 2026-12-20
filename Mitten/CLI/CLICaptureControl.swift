import Foundation

@MainActor
final class CLICaptureControl {
    enum State: String { case ready, starting, running = "live", stopping, stopped, failed }
    enum Action: String {
        case start = "captureStart", pause = "capturePause", resume = "captureResume", stop = "captureStop"

        var confirmedScope: String {
            switch self {
            case .start, .resume: "live"
            case .pause: "paused"
            case .stop: "stopped"
            }
        }
    }

    let context: CaptureSession.CLIControlContext
    weak var run: CaptureSession.Run?
    var state = State.ready
    var terminalPresentation: String?
    private(set) var operation: CLICaptureOperation?
    private(set) var usedOperations: Set<UUID> = []

    init(_ context: CaptureSession.CLIControlContext) { self.context = context }

    func matchesTarget(in capture: CaptureSession) -> Bool {
        guard let run else { return capture.capturesApps }
        switch run.mode {
        case .allApps:
            return context.listenerPort == nil && capture.capturesApps
        case .proxyListener(let port):
            return context.listenerPort == port &&
                (capture.mode == .proxyListener || (keepsTerminalGrant && capture.run == nil))
        case .project:
            return false
        }
    }

    var keepsTerminalGrant: Bool { state == .stopping || state == .stopped || state == .failed }

    func begin(_ action: Action, id: UUID, spelling: String) {
        usedOperations.insert(id)
        operation = CLICaptureOperation(id: spelling, action: action.rawValue, state: "pending")
    }

    func complete(succeeded: Bool) {
        guard let operation, operation.state == "pending" else { return }
        self.operation = CLICaptureOperation(id: operation.id, action: operation.action,
                                             state: succeeded ? "succeeded" : "failed")
    }
}

extension CaptureSession {
    struct CLIControlContext: Equatable {
        let window: UUID
        let presentation: String?
        let revision: UUID
        let requiresReplacement: Bool
        // Fixed by the approval sheet before publication. A client cannot choose or change the target.
        var listenerPort: Int? = nil
    }

    var canOfferCLICapture: Bool { cliControlContext != nil }

    func canStartCLIControl(listenerPort: Int?) -> Bool {
        guard let listenerPort else { return canRequestCapture }
        return Self.validListenerPort(listenerPort) && canStartLocalProject
    }

    var cliControlContext: CLIControlContext? {
        #if DEBUG
        guard !WindowOptions().preview else { return nil }
        #endif
        guard cliAccess == nil, canStartLocalProject, !shouldOfferFirstUse, capturesApps,
              !preparingMock, !isParcelSample, store.canReplaceForCLI else { return nil }
        return CLIControlContext(window: windowGeneration, presentation: store.presentationID,
                                 revision: store.cliContentRevision, requiresReplacement: !store.order.isEmpty)
    }

    func matchesCLIControlContext(_ context: CLIControlContext) -> Bool {
        context.window == windowGeneration && context.presentation == store.presentationID &&
            context.revision == store.cliContentRevision && (capturesApps || (mode == .proxyListener && context.listenerPort != nil)) &&
            !fileBusy && !preparingMock &&
            !isParcelSample && store.canReplaceForCLI
    }
}
