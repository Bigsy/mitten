import AppKit
import Foundation
import UniformTypeIdentifiers

/// For the signed guest checks. Each file covers one lease and only the configured fixture endpoint.
struct AcceptanceTrace {
    let endpoint: String
    let file: FileHandle

    init?(session: String) throws {
        guard UserDefaults.standard.bool(forKey: "MittenAcceptanceMenu"),
              let path = ProcessInfo.processInfo.environment["MITTEN_ACCEPTANCE_TRACE"], path.hasPrefix("/"),
              let endpoint = ProcessInfo.processInfo.environment["MITTEN_ACCEPTANCE_ORIGIN"], !endpoint.isEmpty else { return nil }
        file = try PrivateFS.createExclusive("\(path)-\(session).jsonl")
        self.endpoint = endpoint
    }

    func record(_ frames: [EventFrame], from session: String) {
        var batch = Data()
        for frame in frames {
            guard case .event(let event) = frame, event.sessionID == session,
                  event.destination == endpoint || event.upstream?.remote == endpoint,
                  let origin = event.origin, let connection = origin.flowID,
                  [.tunnel, .request, .response, .error].contains(event.type) else { continue }
            let marker = event.url.flatMap { URLComponents(string: $0) }?.queryItems?
                .first(where: { $0.name == "marker" })?.value
            let fields: [String: Any?] = [
                "sessionID": session, "type": event.type.rawValue, "flowID": event.flowID,
                "providerFlowID": connection, "pid": origin.pid, "revision": origin.policyRevision,
                "marker": marker, "upstreamLocal": event.upstream?.local, "upstreamRemote": event.upstream?.remote,
                "state": event.state, "sent": event.sent, "received": event.received,
                "started": event.started, "ended": event.ended
            ]
            guard let json = try? JSONSerialization.data(withJSONObject: fields.compactMapValues { $0 }) else { continue }
            batch.append(json)
            batch.append(10)
        }
        if !batch.isEmpty { try? file.write(contentsOf: batch) }
    }
}

#if DEBUG
/// The hidden acceptance hook: guest scripts load policies from
/// JSON files through the app's own control channel. Debug builds only; AcceptanceTrace above stays in
/// Release, where signed builds run the guest checks.
enum AcceptancePolicy {
    /// Shows the Capture menu's Acceptance submenu.
    static let menuKey = "MittenAcceptanceMenu"
    /// For guest scripts: Load Policy… reads this path instead of asking for a file.
    static let policyFileKey = "MittenAcceptancePolicyFile"

    private struct Entry: Decodable {
        let app: String
        var roots: [String]?
        var executable: String?
        var binding: String?
    }

    private struct File: Decodable {
        var apps: [Entry]?
        var httpsApps: [String]?
        var httpsDomains: [String]?
        var system: Bool?
        var paused: Bool?
    }

    /// A policy from a file. A grant without a binding gets the one read from its code on disk now; a bundle
    /// grant without roots gets Launch Services' copies of the app.
    static func read(_ url: URL, revision: Int, requireBindings: Bool = false) throws -> CapturePolicyDocument {
        let data = try Data(contentsOf: url)
        guard data.count <= EngineControl.commandLimit else {
            throw CapturePolicyDocument.Problem(message: "The policy file is larger than \(ByteSize.text(EngineControl.commandLimit)).")
        }
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: data) }
        catch { throw CapturePolicyDocument.Problem(message: "The policy file is not valid JSON for a policy.") }
        var grants: [PolicyGrant] = []
        // An executable alias is renamed to the canonical path the extension verifies.
        var renamed: [String: String] = [:]
        for entry in file.apps ?? [] {
            if requireBindings && entry.binding == nil {
                throw CapturePolicyDocument.Problem(message: "\(entry.app) has no saved binding. A starting policy must name each grant's approved team or unsigned.")
            }
            if entry.app.hasPrefix("bundle:") {
                let id = String(entry.app.dropFirst("bundle:".count))
                let roots = (entry.roots ?? AppIdentity.roots(for: id)).map { AppIdentity.canonical($0) ?? $0 }
                guard let first = roots.first else {
                    throw CapturePolicyDocument.Problem(message: "No copy of \(id) was found for its bundle roots.")
                }
                guard let binding = entry.binding ?? AppIdentity.binding(of: URL(fileURLWithPath: first)) else {
                    throw CapturePolicyDocument.Problem(message: "\(entry.app) failed code signature validation.")
                }
                grants.append(PolicyGrant(app: entry.app, roots: roots, binding: binding))
            } else if entry.app.hasPrefix("path:") {
                let given = String(entry.app.dropFirst("path:".count))
                let path = AppIdentity.canonical(given) ?? given
                guard let binding = entry.binding ?? AppIdentity.binding(of: URL(fileURLWithPath: path)) else {
                    throw CapturePolicyDocument.Problem(message: "\(entry.app) failed code signature validation.")
                }
                renamed[entry.app] = "path:" + path
                grants.append(PolicyGrant(app: "path:" + path, executable: path, binding: binding))
            } else {
                throw CapturePolicyDocument.Problem(message: "\(entry.app) is not a bundle: or path: identity.")
            }
        }
        let policy = CapturePolicyDocument(revision: revision, apps: grants,
                                           httpsApps: (file.httpsApps ?? []).map { renamed[$0] ?? $0 },
                                           httpsDomains: file.httpsDomains ?? [], system: file.system ?? false,
                                           paused: file.paused ?? false)
        try policy.validate()
        return policy
    }

    @MainActor
    static func loadPolicy(into capture: CaptureSession) {
        guard let url = choose(defaultsKey: policyFileKey, title: "Load Policy") else { return }
        Task { @MainActor in
            let message: String
            do {
                let policy = try read(url, revision: (capture.currentPolicy?.revision ?? 0) + 1)
                switch await capture.applyPolicy(.acceptance(policy)) {
                case .installed(let revision): message = "Installed revision \(revision)."
                case .refused(let reason): message = "Refused: \(reason). The previous revision stays."
                case .superseded: message = "A newer capture change replaced this policy during recovery."
                case .providerTimeout: message = "Mitten Network Extension did not confirm the change, so capture stopped and every app now connects directly."
                case .stopped: message = "Capture stopped before the change was confirmed. Nothing was restarted."
                case .unavailable(let reason): message = reason
                }
            } catch {
                message = error.localizedDescription
            }
            show("Load Policy", message)
        }
    }

    @MainActor
    private static func choose(defaultsKey: String, title: String) -> URL? {
        if let path = UserDefaults.standard.string(forKey: defaultsKey), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = [.json]
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    private static func show(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
#endif
