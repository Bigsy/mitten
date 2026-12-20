#if DEBUG
import AppKit
import SwiftUI

/// Drives a disposable, LaunchServices-launched app without ordering a window or activating.
@MainActor
enum OrbStackAcceptance {
    private struct Input: Decodable {
        let name: String
        let networkID: String?
        let origin: String?
        let http: String
        let https: String
        let upstreamCA: String?
    }

    private struct ReplayMarkers: Decodable {
        let source: String
        let destination: String
    }

    static func run(_ path: String) {
        let directory = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let temporaryParent = URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath()
        guard directory.deletingLastPathComponent().path == temporaryParent.path,
              directory.lastPathComponent.hasPrefix("mitten-orbstack-proof-"),
              (try? PrivateFS.ensurePrivateDirectory(directory, create: false, repairMode: false)) != nil else {
            FileHandle.standardError.write(Data("Choose a private OrbStack fixture directory under /private/tmp.\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let launch = MittenLaunch()
        app.delegate = launch
        Task {
            do { try await drive(directory, launch: launch) }
            catch {
                try? write(["error": error.localizedDescription], "error.json", in: directory)
                app.terminate(nil)
            }
        }
        withExtendedLifetime(launch) { app.run() }
    }

    private static func drive(_ directory: URL, launch: MittenLaunch) async throws {
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: directory.appending(path: "app-input.json")))
        let request = try LocalProjectRequest(name: input.name, http: input.http, https: input.https,
                                              upstreamCA: input.upstreamCA.map { URL(fileURLWithPath: $0) },
                                              networkID: input.networkID, origin: input.origin)
        let capture = CaptureSession(savedRuleStore: nil)
        launch.windowAppeared(capture)
        try start(capture, request)
        let command = directory.appending(path: "app-command")
        let deadline = ContinuousClock.now + .seconds(300)
        var previous = Data()
        while ContinuousClock.now < deadline {
            if let issue = capture.issue { throw issue }
            var state: [String: Any] = ["phase": String(describing: capture.phase), "pid": Int(getpid())]
            if let details = capture.localProjectDetails {
                state["file"] = details.file.path
                state["session"] = details.id
            }
            let data = try JSONSerialization.data(withJSONObject: state, options: .sortedKeys)
            if data != previous {
                try data.write(to: directory.appending(path: "app-state.json"), options: .atomic)
                previous = data
            }
            if let next = try? String(contentsOf: command, encoding: .utf8) {
                try FileManager.default.removeItem(at: command)
                switch next {
                case "snapshot", "snapshot-edn":
                    try await snapshot(capture, in: directory, publishedEDN: next == "snapshot-edn")
                case "replay-binary" where input.networkID == nil:
                    try await replayBinary(capture.store, in: directory)
                case "release-bodies" where capture.phase == .idle:
                    capture.store.detachBodies(waitingForEngine: false)
                case "clear" where capture.phase == .idle:
                    capture.closeWindow()
                case "stop": capture.stop()
                case "start": try start(capture, request)
                case "quit":
                    // Deliver termination from the AppKit run loop. Its deferred reply must
                    // be able to run on the main actor while AppKit waits.
                    let quit = Timer(timeInterval: 0.01, repeats: false) { _ in
                        MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
                    }
                    RunLoop.main.add(quit, forMode: .default)
                    try await Task.sleep(for: .seconds(30))
                    throw CertificateIssue("The acceptance app did not finish Quit.")
                default: throw CertificateIssue("Unknown OrbStack acceptance command.")
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CertificateIssue("The OrbStack acceptance driver timed out.")
    }

    private static func start(_ capture: CaptureSession, _ request: LocalProjectRequest) throws {
        guard capture.startLocalProject(request) else { throw CertificateIssue("The OrbStack acceptance session could not start.") }
    }

    private static func snapshot(_ capture: CaptureSession, in directory: URL, publishedEDN: Bool) async throws {
        let store = capture.store
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1040, height: 640),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tableHost = NSHostingView(rootView: TrafficTable(store: store))
        window.contentView = tableHost
        tableHost.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        guard let table = findTable(tableHost), table.numberOfRows == store.visibleRows.count else {
            throw CertificateIssue("The native inspector table did not render the live rows.")
        }
        let count = table.numberOfRows
        var flows: [TrafficFlow] = []
        for row in store.visibleRows {
            store.selectedID = row.id
            if let flow = store.selected { flows.append(flow) }
        }
        let edn = flows.first { $0.request.body?.mime == "application/edn" && $0.request.body?.text != nil }
        let form = flows.first { $0.request.body?.mime == "application/x-www-form-urlencoded" }
        let binary = flows.contains { $0.request.body?.mime == "application/octet-stream" }
        var renderedFormResponse: String?
        if let form {
            let host = showInspector(form, store: store, in: window)
            renderedFormResponse = try await renderedBody("Response body", in: host)
        }
        if form == nil, !publishedEDN,
           let flow = edn ?? flows.first(where: { $0.request.body?.text != nil }) ?? flows.first(where: { $0.response.body?.text != nil }) {
            showInspector(flow, store: store, in: window)
        }
        try await capture.exportHAR(HARExport(flows: flows, redacted: false), to: directory.appending(path: "app.har"),
                                    inWindow: capture.windowGeneration, inPresentation: store.presentationID)
        if publishedEDN || form != nil || binary {
            try await capture.exportHAR(HARExport(flows: flows, redacted: true), to: directory.appending(path: "app-redacted.har"),
                                        inWindow: capture.windowGeneration, inPresentation: store.presentationID)
        }
        var rows: [[String: Any]] = []
        for flow in flows {
            store.selectedID = flow.id
            var row: [String: Any] = ["url": flow.url ?? "", "method": flow.method as Any,
                                      "status": flow.status ?? 0, "error": flow.error ?? "", "body": flow.response.body?.text ?? ""]
            if let preview = flow.request.body, preview.mime == "application/edn" {
                row["ednText"] = preview.text
                if publishedEDN {
                    row["renderedRequest"] = try await renderedRequest(flow, store: store, in: window)
                }
            }
            if flow.request.body?.mime == "application/x-www-form-urlencoded" {
                row["formText"] = flow.request.body?.text
                row["requestHeaders"] = flow.request.headers?.map { [$0.name, $0.value] }
                row["responseHeaders"] = flow.response.headers?.map { [$0.name, $0.value] }
                if flow.id == form?.id { row["renderedFormResponse"] = renderedFormResponse }
            }
            if flow.method == "DELETE" {
                row["requestBytes"] = flow.request.body?.byteCount
                row["requestStored"] = flow.request.stored != nil
                row["requestHeaders"] = flow.request.headers?.map { [$0.name, $0.value] }
                if flow.status == 200 {
                    let host = showInspector(flow, store: store, in: window)
                    row["renderedDeleteResponse"] = try await renderedBody("Response body", in: host)
                }
            }
            if let preview = flow.request.body, preview.mime == "application/octet-stream" {
                row["requestKind"] = preview.kind.rawValue
                row["requestMIME"] = preview.mime
                row["requestBytes"] = preview.byteCount
                row["requestHeaders"] = flow.request.headers?.map { [$0.name, $0.value] }
                row["responseHeaders"] = flow.response.headers?.map { [$0.name, $0.value] }
                let host = showInspector(flow, store: store, in: window, requestTab: .hex)
                row["renderedBinaryResponse"] = try await renderedBody("Response body", in: host)
                let draft = try? await store.editRequest(flow.id)
                row["offersEdit"] = draft != nil
                let curl = try? await store.curlRequest(flow.id)
                row["offersCurl"] = curl != nil
                if let spool = store.bodySpool(for: flow), let request = BodyRequest(flow: flow, side: .request),
                   request.stored.complete, let bytes = preview.byteCount {
                    row["hex"] = try await renderedHex(in: host, rows: (bytes + 15) / 16)
                    row["spool"] = spool.path
                    row["unchanged"] = draft?.wire?.request.stored.bytes == bytes && draft?.body.isEmpty == true
                    if let curl {
                        let path = directory.appending(path: "\(flow.id).curl")
                        try curl.text.write(to: path, atomically: true, encoding: .utf8)
                        row["curl"] = path.lastPathComponent
                    }
                }
            }
            if let spool = store.bodySpool(for: flow),
               let request = BodyRequest(flow: flow, side: .request), request.stored.complete {
                let path = directory.appending(path: request.name)
                _ = try await Task.detached { try BodySaver.save(request, from: spool, as: .asCaptured, to: path) }.value
                row["savedRequest"] = path.lastPathComponent
            }
            rows.append(row)
        }
        try write(["nativeRows": count, "rows": rows], "app-rows.json", in: directory)
    }

    private static func replayBinary(_ store: FlowStore, in directory: URL) async throws {
        let markers = try JSONDecoder().decode(ReplayMarkers.self, from: Data(contentsOf: directory.appending(path: "replay.json")))
        guard [markers.source, markers.destination].allSatisfy({
            $0.range(of: #"^[a-z0-9-]{8,128}$"#, options: .regularExpression) != nil
        }) else { throw CertificateIssue("Choose valid fixture replay markers.") }
        for row in store.visibleRows {
            store.selectedID = row.id
            guard let flow = store.selected, let url = flow.url.flatMap(URL.init(string:)),
                  url.scheme == "http", url.host() == "127.0.0.1", url.path() == "/proof/\(markers.source)",
                  flow.request.body?.mime == "application/octet-stream" else { continue }
            var draft = try await store.editRequest(flow.id)
            guard draft.wire != nil else { throw CertificateIssue("The binary fixture was not in Unchanged mode.") }
            draft.url = String(draft.url.dropLast(markers.source.count)) + markers.destination
            var headers = try ReplayDraft.parseHeaders(draft.headers)
                .filter { $0.name.lowercased() != "x-request-marker" }
                .map { "\($0.name): \($0.value)" }
            headers.append("X-Request-Marker: \(markers.destination)")
            draft.headers = headers.joined(separator: "\n")
            try await store.sendEditedRequest(draft)
            return
        }
        throw CertificateIssue("The loopback binary request was not in the inspector.")
    }

    private static func renderedHex(in host: NSView, rows: Int) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let table = findTable(host, label: "Request body bytes"), table.numberOfRows == rows,
               let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? HexRowCell,
               let value = cell.accessibilityLabel(), !value.hasSuffix(": reading") {
                return value
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CertificateIssue("The native inspector did not render the request in Hex.")
    }

    @discardableResult
    private static func showInspector(_ flow: TrafficFlow, store: FlowStore, in window: NSWindow,
                                      requestTab: MessagePane.Tab = .body) -> NSView {
        let inspector = TrafficInspector(flow: flow, target: nil, copyRequest: {},
                                         requestTab: .constant(requestTab), responseTab: .constant(.body),
                                         completeBodies: store.completeBodies(for: flow),
                                         bodies: store.bodySpool(for: flow), live: true)
        let host = NSHostingView(rootView: inspector)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    private static func renderedRequest(_ flow: TrafficFlow, store: FlowStore, in window: NSWindow) async throws -> String {
        // A whole text preview remains the inspector's source. A partial preview can appear during a spool read.
        guard let preview = flow.request.body, preview.kind == .text,
              let request = BodyRequest(flow: flow, side: .request), request.stored.complete,
              preview.byteCount == request.stored.bytes,
              BodyPane.request(flowID: flow.id, side: .request, message: flow.request, showingBody: true) == nil else {
            throw CertificateIssue("The EDN request did not have a complete text preview and stored body.")
        }
        let host = showInspector(flow, store: store, in: window)
        return try await renderedBody("Request body", in: host)
    }

    private static func renderedBody(_ label: String, in host: NSView) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let text = bodyText(in: host, label: label), !text.string.isEmpty { return text.string }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CertificateIssue("The native inspector did not render \(label.lowercased()).")
    }

    private static func bodyText(in view: NSView, label: String) -> NSTextView? {
        view.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == label }
    }

    private static func findTable(_ view: NSView, label: String? = nil) -> NSTableView? {
        view.firstDescendant(NSTableView.self) { label == nil || $0.accessibilityLabel() == label }
    }

    private static func write(_ value: [String: Any], _ name: String, in directory: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
            .write(to: directory.appending(path: name), options: .atomic)
    }
}
#endif
