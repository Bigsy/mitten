import Foundation

/// What the app says when a capture cannot start or ends by itself.
extension CaptureSession {
    static func hasDiagnostic(_ category: String, in events: some Sequence<FlowEvent>) -> Bool {
        events.contains { $0.type == .diagnostic && $0.category == category }
    }

    /// Before `ready`, the engine can report that it cannot run this capture at all.
    func startupFailure(in events: some Sequence<FlowEvent>) -> CaptureIssue? {
        if let unavailable = events.first(where: { $0.type == .diagnostic && $0.category == "listenerUnavailable" }) {
            return Self.listenerProblem(unavailable.reason)
        }
        if Self.hasDiagnostic("versionMismatch", in: events) {
            return startupIssue(.versionMismatch)
        }
        if Self.hasDiagnostic("classifierUnavailable", in: events) {
            return startupIssue(.classifierUnavailable)
        }
        if Self.hasDiagnostic("rulesUnavailable", in: events) {
            return startupIssue(.rulesUnavailable)
        }
        return nil
    }

    private func startupIssue(_ failure: EventSocket.StartupFailure) -> CaptureIssue {
        switch failure {
        case .versionMismatch:
            return CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine does not have mitmproxy_rs 0.12.16.",
                                              replacement: "The engine in MITTEN_MITMDUMP does not have mitmproxy_rs 0.12.16.")
        case .classifierUnavailable:
            return CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine cannot tell tunnels from intercepted connections.",
                                              replacement: "The engine in MITTEN_MITMDUMP cannot tell tunnels from intercepted connections.")
        case .rulesUnavailable:
            return CaptureIssue(message: "Mitten Network Extension did not confirm the capture rules. Reinstall the complete signed app.",
                                action: .reinstall)
        }
    }

    func exitIssue(_ current: Run, socketClosed: Bool, startupFailure: EventSocket.StartupFailure? = nil) -> CaptureIssue {
        if case .proxyListener = current.mode {
            return Self.listenerProblem(nil)
        }
        if current.project != nil {
            return Self.projectIssue(phase == .starting ? "The local project listener could not start."
                                                        : "The local project listener closed.")
        }
        if phase == .starting, let startupFailure { return startupIssue(startupFailure) }
        switch current.bytes.latest {
        case .proxyFailed:
            return CaptureIssue(message: "macOS didn’t add Mitten’s proxy configuration.", action: .retry,
                                setupFailure: .proxyConfiguration)
        case .approvalFailed:
            return CaptureIssue(message: "macOS did not approve Mitten Network Extension. Enable it in System Settings, then start capture again.", action: .approval)
        case .policyBlocked:
            return CaptureIssue(message: "Your administrator blocks Mitten Network Extension.", action: .administrator,
                                setupFailure: .policyBlocked)
        case .extensionDamaged(let code):
            return CaptureIssue(message: "This copy of Mitten is damaged or incomplete (error \(code)). Reinstall it from the original download.",
                                action: .reinstall, setupFailure: .damaged)
        case .activationFailed(let code):
            return CaptureIssue(message: "macOS couldn’t activate Mitten Network Extension (error \(code)).",
                                action: .retry, setupFailure: .activation(code))
        case .extensionDisconnected:
            return CaptureIssue(message: "The network extension disconnected. Start again to reconnect.", action: .retry)
        case .restartRequired:
            return CaptureIssue(message: "Restart your Mac to finish updating Mitten Network Extension.", action: .retry,
                                setupFailure: .restartRequired)
        case .redirectorStartup(let failure) where phase == .starting:
            let message: String
            switch failure {
            case .helperSignal:
                message = "Mitten’s extension helper ended after a signal. Retry capture. If the problem persists, quit and reopen Mitten."
            case .helperExit:
                message = "Mitten’s extension helper reported a startup failure. Retry capture. If the problem persists, quit and reopen Mitten."
            case .controlTimeout:
                message = "The capture engine timed out waiting for the extension’s local connection. Try starting capture again."
            case .rejectedPeerTimeout:
                message = "The capture engine timed out after rejecting a local connection. Try again with the complete signed app."
            case .rejectedPeerCategoryTimeout(let category):
                message = "The capture engine timed out after rejecting a local connection (\(category.rawValue)). The cause and peer are unknown. Try starting capture again."
            }
            return CaptureIssue(message: message, action: .retry)
        case .redirectorFailed where phase == .starting:
            return CaptureIssue(message: "Mitten Network Extension could not start. Check its status in System Settings.", action: .approval)
        default:
            if phase == .starting && !current.approvalActive {
                return CaptureIssue(message: "Capture could not start. Check network extension approval in System Settings.", action: .approval)
            }
            return CaptureIssue(message: socketClosed ? "The engine’s event connection closed." : "The capture engine exited. Start again to reconnect.",
                                action: .retry)
        }
    }
}
