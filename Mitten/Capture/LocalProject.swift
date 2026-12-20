import Darwin
import Foundation
import Security

struct LocalProjectRequest: Sendable {
    struct Compose: Sendable {
        let networkID: String
        let origin: String
    }

    let name: String
    let http: UInt16?
    let https: UInt16?
    let upstreamCA: URL?
    let compose: Compose?

    init(name: String, http: String, https: String, upstreamCA: URL?, networkID: String? = nil, origin: String? = nil) throws {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 80,
              label.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw CertificateIssue("Enter a project name of up to 80 characters.")
        }
        self.name = label
        self.http = try Self.port(http)
        self.https = try Self.port(https)
        guard self.http != nil || self.https != nil else { throw CertificateIssue("Enter at least one origin port.") }
        guard self.https == nil || upstreamCA?.isFileURL == true else {
            throw CertificateIssue("Choose the public CA certificate for the HTTPS origin.")
        }
        self.upstreamCA = self.https == nil ? nil : upstreamCA
        if let networkID, let origin {
            let networkID = networkID.trimmingCharacters(in: .whitespacesAndNewlines)
            let origin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
            guard OrbStackRelay.isID(networkID) else { throw CertificateIssue("Enter the full Compose network ID.") }
            guard origin.range(of: #"^[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil else {
                throw CertificateIssue("Enter one lowercase Compose service name.")
            }
            guard self.http == nil || self.http != self.https else {
                throw CertificateIssue("Use separate HTTP and HTTPS origin ports for Compose capture.")
            }
            self.compose = Compose(networkID: networkID, origin: origin)
        } else if networkID == nil, origin == nil {
            self.compose = nil
        } else {
            throw CertificateIssue("Enter both the Compose network ID and origin service name.")
        }
    }

    private static func port(_ text: String) throws -> UInt16? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(value), port > 0 else {
            throw CertificateIssue("Origin ports must be from 1 to 65535.")
        }
        return port
    }

    var ports: [String: UInt16] {
        var ports: [String: UInt16] = [:]
        ports["http"] = http
        ports["https"] = https
        return ports
    }

    var origins: [String] {
        let host = compose?.origin ?? "127.0.0.1"
        return [http.map { "http://\(host):\($0)" }, https.map { "https://\(host):\($0)" }].compactMap { $0 }
    }

    var proxyHost: String { compose == nil ? "127.0.0.1" : "host.docker.internal" }
}

struct LocalProjectDetails: Equatable, Sendable {
    let id: String
    let name: String
    let proxyHost: String
    let port: UInt16
    let origins: [String]
    let file: URL
}

struct LocalProjectFiles: Sendable {
    private struct Engine: Encodable {
        let version = 1
        let ports: [String: UInt16]
        let password: String
        let audit: Bool
        let orbstack: OrbStackRelay.Route?
    }

    private struct Client: Encodable {
        let version = 1
        let proxyHost: String
        let proxyPort: UInt16
        let username = "mitten"
        let password: String
        let origins: [String]
        let captureCA: String?
    }

    let directory: URL
    let executable: URL
    let upstreamCA: URL?
    let relay: OrbStackRelay?
    private let captureCA: URL?
    private let password: String
    private let proxyHost: String
    var engineConfig: URL { directory.appending(path: "engine.json") }
    var clientFile: URL { directory.appending(path: "client.json") }
    private var pendingClient: URL { directory.appending(path: "client.pending") }

    static func prepare(_ request: LocalProjectRequest, engine: URL?, audit: Bool) throws -> Self {
        let directory = URL(fileURLWithPath: try PrivateFS.makeTempDirectory(prefix: "mitten-project"), isDirectory: true)
        var relay: OrbStackRelay?
        do {
            let executable: URL
            let captureCA: URL?
            let upstreamCA: URL?
            if let source = request.upstreamCA {
                guard let engine else { throw CertificateIssue("Mitten’s capture engine is missing.") }
                executable = engine // Certificate preparation verifies the same executable before launching it.
                let publicCA = directory.appending(path: "upstream.pem")
                try PrivateFS.writeExclusive(CaptureCertificate.readPublic(source).pem, to: publicCA.path)
                upstreamCA = publicCA
                captureCA = try CaptureCertificate.prepare(in: directory, engine: executable).publicURL
            } else {
                executable = try CaptureRuntime.verifyEngine(engine)
                captureCA = nil
                upstreamCA = nil
            }
            try Task.checkCancellation()
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw CertificateIssue("Could not generate the local proxy credential.")
            }
            let password = bytes.hex()
            if let compose = request.compose {
                relay = try OrbStackRelay.prepare(networkID: compose.networkID, host: compose.origin, in: directory)
            }
            let files = Self(directory: directory, executable: executable, upstreamCA: upstreamCA, relay: relay,
                             captureCA: captureCA, password: password, proxyHost: request.proxyHost)
            try PrivateFS.writeExclusive(JSONEncoder().encode(Engine(ports: request.ports, password: password, audit: audit, orbstack: relay?.route)),
                                         to: files.engineConfig.path)
            return files
        } catch {
            let removed = relay?.remove() ?? true
            try? FileManager.default.removeItem(at: directory)
            if !removed, let relay { throw OrbStackCleanupIssue(owner: relay.route.owner) }
            throw error
        }
    }

    func stageClient(port: UInt16, origins: [String]) throws {
        let client = Client(proxyHost: proxyHost, proxyPort: port, password: password, origins: origins, captureCA: captureCA?.path)
        try PrivateFS.writeExclusive(JSONEncoder().encode(client), to: pendingClient.path)
    }

    /// For tests and older callers: `PrivateFS.writeExclusive`.
    static func writePrivate(_ data: Data, to url: URL) throws {
        try PrivateFS.writeExclusive(data, to: url.path)
    }

    func publishClient() throws {
        guard rename(pendingClient.path, clientFile.path) == 0 else {
            throw POSIXError.current
        }
    }

    @discardableResult
    func discard() -> Bool {
        let removed = relay?.remove() ?? true
        try? FileManager.default.removeItem(at: directory)
        return removed
    }
}

/// Debug acceptance audit at the app event boundary. Payloads and headers never enter this file.
final class LocalProjectAudit {
    private let markerPrefix: String
    private let write: (Data) throws -> Void
    private var failed = false

    convenience init?(session: String) throws {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard UserDefaults.standard.bool(forKey: AcceptancePolicy.menuKey),
              let path = environment["MITTEN_PROJECT_TRACE"], path.hasPrefix("/"),
              let prefix = environment["MITTEN_PROJECT_MARKER_PREFIX"],
              prefix.range(of: #"^[a-z0-9-]{8,64}$"#, options: .regularExpression) != nil else { return nil }
        let file = try PrivateFS.createExclusive("\(path)-\(session).jsonl")
        self.init(markerPrefix: prefix, write: { try file.write(contentsOf: $0) })
        #else
        return nil
        #endif
    }

    init(markerPrefix: String, write: @escaping (Data) throws -> Void) {
        self.markerPrefix = markerPrefix
        self.write = write
    }

    func record(_ frames: [EventFrame], end: EventSocket.End?, droppedPreviews: Int, settled: Bool = false) -> Bool {
        guard !failed else { return false }
        do {
            let batch = try encode(frames, end: end, droppedPreviews: droppedPreviews, settled: settled)
            if !batch.isEmpty { try write(batch) }
            return true
        } catch {
            // A later successful write cannot repair a gap in this evidence.
            failed = true
            return false
        }
    }

    private func encode(_ frames: [EventFrame], end: EventSocket.End?, droppedPreviews: Int, settled: Bool) throws -> Data {
        var batch = Data()
        func append(_ fields: [String: Any?]) throws {
            let line = try JSONSerialization.data(withJSONObject: fields.compactMapValues { $0 })
            batch.append(line)
            batch.append(10)
        }
        for frame in frames {
            guard case .event(let event) = frame else { try append(["type": "invalid"]); continue }
            let pathMarker = event.url.flatMap { URLComponents(string: $0) }?.path.split(separator: "/").last.map(String.init)
            let marker = pathMarker.flatMap {
                $0.hasPrefix(markerPrefix) && $0.range(of: #"^[a-z0-9-]{8,128}$"#, options: .regularExpression) != nil ? $0 : nil
            }
            let diagnostic = event.type == .diagnostic || event.type == .projectTrace
            try append(["type": event.type.rawValue, "session": event.sessionID, "flowID": event.flowID,
                    "marker": marker, "status": event.status, "port": event.listenerPort,
                    "connection": event.projectConnection, "peer": event.projectPeer, "destination": event.destination,
                    "upstreamLocal": event.upstream?.local, "upstreamRemote": event.upstream?.remote,
                    "category": diagnostic ? event.category : nil, "reason": diagnostic ? event.reason : nil,
                    "storedFlowIDs": event.bodies?.map(\.flowID)])
        }
        if let end { try append(["type": end == .eof ? "eof" : "overflow", "droppedPreviews": droppedPreviews]) }
        if settled { try append(["type": "settled", "droppedPreviews": droppedPreviews]) }
        return batch
    }
}
