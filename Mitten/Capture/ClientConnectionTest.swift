import Foundation
import Observation
import os

/// An explicit local check. It observes only its own relay marker, independently
/// of any CLI grant or the currently selected client guide.
@MainActor
@Observable
final class ClientConnectionTest {
    struct Scope: Equatable {
        let origin: ClientSetup.Origin
        let port: Int
        let inspected: Bool
        fileprivate let session: String
        fileprivate let window: UUID
        fileprivate let generation: UUID
        fileprivate let revision: Int
        fileprivate let fingerprint: String?
    }

    struct Result {
        let title: String
        let detail: String
        let probeID: UUID
        let decoded: Bool

        init(cancelled probeID: UUID) {
            self.probeID = probeID
            title = "Test cancelled"
            detail = "The service may already have received the request. Check the probe ID before retrying."
            decoded = false
        }

        init(probeID: UUID, transport: ClientProbeTransport.Result, evidence: CLIClientCheck) {
            self.probeID = probeID
            decoded = evidence.state == "decoded" && evidence.status != nil
            let trustFailure = transport.exitCode == 60
            if decoded, let status = evidence.status {
                title = "HTTPS inspected · HTTP \(status)"
                var facts: [String] = []
                if evidence.mocked == true { facts.append("A mock supplied this response.") }
                if evidence.mapped == true { facts.append("Map Remote changed the destination.") }
                if transport.exitCode != 0 { facts.append("curl did not finish receiving the response.") }
                if facts.isEmpty {
                    facts.append(status >= 400 ? "The request reached HTTP. Review the response in Mitten." :
                        "Mitten decoded this request. Check your own client with a fresh connection.")
                }
                detail = facts.joined(separator: " ")
            } else if transport.connection == "proxyAuthentication" {
                title = "Proxy authentication failed · 407"
                detail = "Check the active listener’s credentials before testing again."
            } else if transport.connection == "launchFailed" {
                title = "Couldn’t start the test"
                detail = "Check that macOS curl is available and the listener is live."
            } else if evidence.state == "ambiguous" || evidence.state == "incomplete" {
                title = evidence.state == "ambiguous" ? "Multiple exchanges observed" : "Incomplete capture"
                detail = "Check the probe ID in Mitten before attributing a response."
            } else if trustFailure {
                title = "curl couldn’t verify the certificate"
                detail = evidence.state == "opaque" ? "The TLS tunnel stayed opaque. Check the origin certificate and curl’s trust." :
                    "Check the certificate name and issuer for this host. Keep TLS verification enabled."
            } else if evidence.state == "opaque" {
                title = "TLS tunnel only"
                detail = "Routing worked. Check Inspect HTTPS for this exact host and the TLS server name."
            } else if evidence.state == "failed" {
                title = "Exchange failed"
                detail = "Open the matching request in Mitten to inspect the connection error."
            } else if transport.exitCode == 63 {
                title = "Response exceeded the test limit"
                detail = "curl stopped at the 1 MiB response limit. Look for the probe ID in Mitten."
            } else if transport.exitCode == 77 {
                title = "Couldn’t read the public certificate"
                detail = "Check the capture CA before testing again."
            } else if transport.exitCode == 28 || (transport.connection == "connected" && transport.exitCode == nil) {
                title = "Connection test timed out"
                detail = "Check for a breakpoint or a slow service. The request may already have arrived."
            } else if evidence.state == "pending" {
                title = "Waiting for response evidence"
                detail = "Look for the probe ID in Mitten. Delivery can finish after the test."
            } else if transport.connection == "connected" {
                title = "Proxy connected · No exchange observed"
                detail = "Check the TLS handshake and recording in Mitten. A proxy connection alone gives no HTTP status."
            } else {
                title = "No connection observed"
                detail = "Check that the listener is live and the destination is reachable."
            }
        }
    }

    static func scope(in capture: CaptureSession, origin: ClientSetup.Origin) -> Scope? {
        guard !origin.isIP, let session = capture.liveGuideSession, let run = capture.run,
              run.id == session, !run.ended, !run.startedByCLI, !capture.fileBusy,
              capture.listenerState == .live, !capture.listenerCommandInFlight,
              let listener = capture.listener, CaptureSession.validListenerPort(listener.port),
              let policy = capture.currentPolicy, !policy.paused, !capture.inspectionChangePending,
              capture.policyBatch == nil, capture.policyQueue.isEmpty else { return nil }
        let inspected = capture.isHTTPSInspectionActive(.domain(origin.host))
        if inspected && (policy.development != true || !capture.developmentCATrusted || run.certificate == nil) { return nil }
        return Scope(origin: origin, port: listener.port, inspected: inspected, session: session,
                     window: capture.windowGeneration, generation: capture.listenerGeneration,
                     revision: policy.revision, fingerprint: inspected ? run.certificate?.fingerprint : nil)
    }

    private var reviewed: Scope?
    var reviewing: Bool { reviewed != nil }
    private(set) var activeProbeID: UUID?
    var running: Bool { activeProbeID != nil }
    private(set) var result: Result?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private weak var store: FlowStore?
    @ObservationIgnored private(set) var observation: CLIClientObservation?

    typealias Transport = @Sendable (ClientSetup.Origin, ProxyListenerConfiguration, Data?, UUID, UUID,
                                    @escaping @Sendable () -> Bool) async -> ClientProbeTransport.Result
    private let perform: Transport
    init(perform: @escaping Transport = { origin, listener, pem, probe, marker, authorized in
        await ClientProbeTransport.run(origin: origin, listener: listener, certificatePEM: pem,
                                       probeID: probe, marker: marker, authorized: authorized)
    }) { self.perform = perform }

    deinit { task?.cancel() }

    func review(_ scope: Scope) {
        guard !running else { return }
        reviewed = scope
        result = nil
    }

    func send(in capture: CaptureSession, scope: Scope, whilePresented: @escaping @MainActor () -> Bool = { true }) {
        guard !running else { return }
        defer { reviewed = nil }
        guard reviewed == scope, whilePresented(), Self.scope(in: capture, origin: scope.origin) == scope,
              let listener = capture.listener, capture.store.connectionTest == nil else { return }
        let pem = scope.inspected ? capture.run?.certificate?.pem : nil
        let probe = UUID()
        let observer = CLIClientObservation(id: probe.uuidString, origin: scope.origin)
        guard let marker = UUID(uuidString: observer.marker) else { return }
        activeProbeID = probe
        store = capture.store
        capture.store.connectionTest = self
        observation = observer
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak capture] in
            guard let capture, let self, capture.store.connectionTest === self,
                  self.observation === observer, whilePresented() else { return false }
            return Self.scope(in: capture, origin: scope.origin) == scope
        }
        task = Task { [weak self, perform] in
            guard !Task.isCancelled else { return }
            let transport = await perform(scope.origin, listener, pem, probe, marker) {
                // The relay checks after connecting and before sending auth.
                // Do not wait indefinitely for a busy app to confirm the scope.
                if Thread.isMainThread { return MainActor.assumeIsolated { current() } }
                let ready = DispatchSemaphore(value: 0)
                let allowed = OSAllocatedUnfairLock(initialState: false)
                DispatchQueue.main.async {
                    let valid = current()
                    allowed.withLock { $0 = valid }
                    ready.signal()
                }
                return ready.wait(timeout: .now() + .milliseconds(500)) == .success && allowed.withLock { $0 }
            }
            // curl can finish before the engine's event batch is applied.
            let deadline = ContinuousClock.now + .seconds(2)
            while transport.connection == "connected", !Task.isCancelled, .now < deadline,
                  ["pending", "unobserved"].contains(observer.result.state) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, self.observation === observer else { return }
            let valid = current()
            self.cancel()
            if valid && transport.connection != "cancelled" {
                self.result = Result(probeID: probe, transport: transport, evidence: observer.result)
            }
        }
    }

    func cancelSend() {
        guard let activeProbeID else { cancel(); return }
        cancel()
        result = Result(cancelled: activeProbeID)
    }

    func cancel() {
        task?.cancel()
        task = nil
        if store?.connectionTest === self { store?.connectionTest = nil }
        store = nil
        observation = nil
        activeProbeID = nil
        reviewed = nil
        result = nil
    }
}
