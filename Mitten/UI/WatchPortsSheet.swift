import SwiftUI

/// Chooses the localhost ports All Apps captures for every client. It lists what is listening now, so the
/// usual case is one switch; a server that is not running yet can be watched by number.
struct WatchPortsSheet: View {
    struct Row: Identifiable, Equatable {
        let port: UInt16
        /// Nil when nothing the user runs is listening on a watched port.
        let server: ListeningPort?
        var id: UInt16 { port }
    }

    let capture: CaptureSession
    /// Shown instead of this Mac's listeners in a preview, where the switches do nothing.
    var fixture: [ListeningPort]? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var listening: [ListeningPort]?
    @State private var number = ""
    @State private var problem: String?
    @State private var started: UInt16?
    @State private var changing = Set<UInt16>()

    /// Servers first, then other apps that happen to listen, each by port. Watched ports stay listed after
    /// their server stops.
    static func rows(watched: [UInt16], listening: [ListeningPort]) -> [Row] {
        let servers = Dictionary(listening.map { ($0.port, $0) }) { first, _ in first }
        let rows = Set(watched).union(servers.keys).sorted().map { Row(port: $0, server: servers[$0]) }
        return rows.filter { $0.server?.isApp != true } + rows.filter { $0.server?.isApp == true }
    }

    var body: some View {
        let watched = capture.savedWatchedPorts
        let rows = Self.rows(watched: watched, listening: listening ?? [])
        SheetScaffold(title: "Watch Localhost Ports",
                      subtitle: "Capture requests from any app to a server on this Mac. Clients need no proxy settings.") {
            VStack(alignment: .leading, spacing: 14) {
                if rows.isEmpty {
                    SheetEmptyState(systemImage: "server.rack",
                                    title: listening == nil ? "Looking for local servers…" : "No local servers found",
                                    message: "Start your server, or enter its port below.")
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows) { row in
                                if row != rows.first { SheetRule() }
                                portRow(row, watched: watched.contains(row.port))
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(CGFloat(rows.count) * 41, 246))
                    .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Another port").accessibilityHidden(true)
                    HStack(spacing: 8) {
                        TextField("Port", text: $number, prompt: Text(verbatim: "3000"))
                            .lineField().frame(width: 110)
                            .accessibilityLabel("Another localhost port")
                            .accessibilityIdentifier("watch-port-number")
                            .onSubmit(watchNumber)
                        Button("Watch", action: watchNumber)
                            .buttonStyle(FlatButtonStyle(height: 26))
                            .disabled(enteredPort == nil || fixture != nil)
                    }
                }
                notes
            }
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
        }
        .frame(width: 460)
        .task {
            if let fixture { listening = fixture; return }
            // Servers start and stop while the sheet is open. Nothing reads them once it closes.
            while !Task.isCancelled {
                listening = await Task.detached(priority: .userInitiated) { ListeningPorts.read() }.value
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder
    private var notes: some View {
        if let problem {
            SheetNote.problem(problem)
        } else if capture.phase == .live, capture.capturesApps, !capture.supportsWatchedPorts, fixture == nil {
            SheetNote.problem(CaptureSession.watchedPortsUnsupported)
        } else if let started, capture.isWatching(started) {
            SheetNote("Watching localhost:\(String(started)). Reload or restart the client, because connections that are already open aren’t captured.",
                      systemImage: "checkmark.circle.fill")
        } else if capture.phase != .live || !capture.capturesApps {
            SheetNote("Mitten watches these ports whenever All Apps capture is running.")
        }
        SheetNote("Every app’s connections to a watched port are captured until you turn it off.", systemImage: "eye")
    }

    private func portRow(_ row: Row, watched: Bool) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: String(row.port)).font(Theme.mono.weight(.semibold)).foregroundStyle(Theme.ink)
                .frame(width: 48, alignment: .leading)
            if let server = row.server {
                Text(server.process).foregroundStyle(Theme.ink).lineLimit(1)
                if let directory = server.directory {
                    Text(directory).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Text("Not running").foregroundStyle(Theme.tertiary)
            }
            Spacer(minLength: 8)
            Toggle("Watch port \(String(row.port))", isOn: Binding(get: { watched }, set: { change(row.port, watch: $0) }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(changing.contains(row.port) || fixture != nil)
                .accessibilityIdentifier("watch-port-\(row.port)")
        }
        .font(Theme.control)
        .frame(height: 40)
    }

    private var enteredPort: UInt16? { UInt16(number.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil } }

    private func watchNumber() {
        guard fixture == nil, let port = enteredPort else { return }
        change(port, watch: true) { number = "" }
    }

    private func change(_ port: UInt16, watch: Bool, then finish: @escaping () -> Void = {}) {
        guard changing.insert(port).inserted else { return }
        problem = nil
        Task {
            defer { changing.remove(port) }
            do {
                if watch { try await capture.watchPort(port) } else { try await capture.stopWatching(port) }
                started = watch ? port : started == port ? nil : started
                finish()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// A watched port in the sidebar. Clicking it filters the table to the port.
struct WatchedPortRow: View {
    let port: UInt16
    let capture: CaptureSession
    let failed: (String) -> Void

    var body: some View {
        let watching = capture.isWatching(port)
        Button {
            capture.store.setScope(.all)
            capture.store.setFilter("port:\(port)")
        } label: {
            HStack(spacing: 8) {
                Image(systemName: watching ? "eye" : "eye.slash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(watching ? Theme.selectionMark : Theme.tertiary)
                    .frame(width: 16, height: 16)
                Text(verbatim: "localhost:\(port)").foregroundStyle(Theme.ink.opacity(watching ? 0.88 : 0.6))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(Theme.control)
            .padding(.horizontal, 6)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(watching ? "Show requests to port \(port)" : "Watched whenever All Apps capture is running")
        .accessibilityLabel("Watched port \(port)")
        .accessibilityValue(watching ? "Capturing" : "Waiting for capture")
        .contextMenu {
            Button("Stop Watching") {
                Task {
                    do { try await capture.stopWatching(port) } catch { failed(error.localizedDescription) }
                }
            }
            .disabled(capture.watchedPortChanges.contains(port))
        }
    }
}
