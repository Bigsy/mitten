import Foundation
import Observation
import os

@MainActor
protocol TerminalLaunch: AnyObject {
    func open() async throws
    var isRunning: Bool { get }
    func close()
}

extension ConfiguredTerminalLaunch: TerminalLaunch {}

/// Owned by the capture window. Leaving the setup popover must not revoke a
/// shell the user just opened. A different listener or policy cannot inherit it.
@MainActor
@Observable
final class ConfiguredTerminalSession {
    typealias Scope = ClientConnectionTest.Scope
    typealias Factory = @MainActor (ClientSetup.Origin, String, Data) throws -> any TerminalLaunch

    private(set) var origin: ClientSetup.Origin?
    private(set) var opening = false
    private(set) var issue: String?
    @ObservationIgnored private var launch: (any TerminalLaunch)?
    @ObservationIgnored private var relay: CLIClientRelay?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    static func scope(in capture: CaptureSession, origin: ClientSetup.Origin) -> Scope? {
        guard let scope = ClientConnectionTest.scope(in: capture, origin: origin), scope.inspected else { return nil }
        return scope
    }

    func start(in capture: CaptureSession, reviewed: Scope,
               makeLaunch: Factory = { try ConfiguredTerminalLaunch(origin: $0, proxyURL: $1, certificatePEM: $2) }) {
        guard origin == nil, Self.scope(in: capture, origin: reviewed.origin) == reviewed,
              let listener = capture.listener, let identity = capture.run?.certificate else { return }
        let id = UUID()
        generation = id
        origin = reviewed.origin
        opening = true
        issue = nil
        do {
            let password: String? = if case .password(let value) = listener.access { value } else { nil }
            let authorized: @MainActor @Sendable () -> Bool = { [weak self, weak capture] in
                guard let self, let capture, self.generation == id, self.launch?.isRunning == true else { return false }
                return Self.scope(in: capture, origin: reviewed.origin) == reviewed
            }
            let route = try CLIClientRelay(origin: reviewed.origin, listenerPort: listener.port,
                                           password: password, reusable: true) {
                // Revalidate after connecting, before sending the listener's password.
                let response = OSAllocatedUnfairLock(initialState: false)
                let ready = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    let allowed = authorized()
                    response.withLock { $0 = allowed }
                    ready.signal()
                }
                return ready.wait(timeout: .now() + .milliseconds(500)) == .success && response.withLock { $0 }
            }
            relay = route
            let shell = try makeLaunch(reviewed.origin, route.proxyURL, identity.pem)
            launch = shell
            monitor = Task { [weak self, weak capture] in
                guard self?.generation == id,
                      capture.flatMap({ Self.scope(in: $0, origin: reviewed.origin) }) == reviewed else {
                    if self?.generation == id { self?.stop() }
                    return
                }
                do { try await shell.open() }
                catch {
                    if self?.generation == id { self?.failedLaunch() }
                    return
                }
                guard self?.generation == id else { return }
                self?.opening = false
                while !Task.isCancelled && authorized() {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                if self?.generation == id { self?.stop() }
            }
        } catch { failedLaunch() }
    }

    private func failedLaunch() {
        stop()
        issue = "Couldn’t open a configured terminal. Check Terminal access and the listener before retrying."
    }

    func stop() {
        generation = UUID()
        monitor?.cancel()
        monitor = nil
        launch?.close()
        launch = nil
        if let relay {
            // A worker can be waiting for a main-actor scope check.
            DispatchQueue.global(qos: .utility).async { relay.stop() }
        }
        relay = nil
        opening = false
        origin = nil
        issue = nil
    }
}
