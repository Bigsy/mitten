import Foundation

/// Watched localhost ports: capture every client's connections to a port on this Mac, whatever made them.
extension CaptureSession {
    static let watchedPortsUnsupported = "Update Mitten Network Extension to watch localhost ports."

    /// The ports to watch, saved across launches. All Apps capture starts with them.
    var savedWatchedPorts: [UInt16] { developmentHTTPS.watchedPorts ?? [] }

    /// Whether the running capture has confirmed the port.
    func isWatching(_ port: UInt16) -> Bool { currentPolicy?.watchedPorts?.contains(port) == true }

    /// Whether watching the port would start capturing it now.
    func canOfferWatch(_ port: UInt16) -> Bool {
        phase == .live && capturesApps && supportsWatchedPorts && !isWatching(port) && listenerPort != Int(port)
    }

    /// Saves the port. While All Apps is live, the capture has to confirm it first.
    func watchPort(_ port: UInt16) async throws {
        guard port > 0 else { throw ReplayProblem(message: "Enter a TCP port from 1 to 65535.") }
        guard listenerPort != Int(port) else {
            throw ReplayProblem(message: "Port \(port) is Mitten’s own proxy listener.")
        }
        guard phase == .idle || phase == .live else {
            throw ReplayProblem(message: "Wait for capture to finish starting or stopping, then try again.")
        }
        guard watchedPortChanges.insert(port).inserted else { throw Self.watchChangePending }
        defer { watchedPortChanges.remove(port) }
        func watching(in settings: DevelopmentHTTPSGrants) throws -> DevelopmentHTTPSGrants {
            var next = settings
            next.watchedPorts = CapturePolicyDocument.setting(port, watched: true, in: next.watchedPorts)
            guard next.watchedPorts?.count ?? 0 <= CapturePolicyDocument.watchedPortLimit else {
                throw ReplayProblem(message: "Mitten can watch \(CapturePolicyDocument.watchedPortLimit) ports. Stop watching one first.")
            }
            try next.validate()
            return next
        }

        let next = try watching(in: developmentHTTPS)
        guard phase == .live, capturesApps else {
            try next.save(to: defaults)
            developmentHTTPS = next
            return
        }
        guard supportsWatchedPorts else { throw ReplayProblem(message: Self.watchedPortsUnsupported) }
        try await applyPolicy(.watchPort(port)).requireInstalled()
        do {
            // Another approval can have been saved while the engine answered.
            let confirmed = try watching(in: developmentHTTPS)
            try confirmed.save(to: defaults)
            developmentHTTPS = confirmed
        } catch {
            if let live = run { await applyRevocation(.stopWatchingPort(port), in: live) }
            throw error
        }
    }

    /// Forgets the port. Connections that only it routed are closed, and clients reconnect directly.
    func stopWatching(_ port: UInt16) async throws {
        guard watchedPortChanges.insert(port).inserted else { throw Self.watchChangePending }
        defer { watchedPortChanges.remove(port) }
        var next = developmentHTTPS
        next.watchedPorts = CapturePolicyDocument.setting(port, watched: false, in: next.watchedPorts)
        try next.save(to: defaults)
        developmentHTTPS = next
        try await applySavedRevocation(.stopWatchingPort(port))
    }

    private static let watchChangePending = ReplayProblem(message: "Wait for the pending change to this port.")
}
