import AppKit
import SwiftUI

/// The inspector for a tunnel row (capture everything, slice (a)): one connection Mitten relayed without
/// decrypting it. It shows the connection, not a request: Edit & Resend, Copy as cURL, Mock This Response,
/// breakpoints and HAR export do not apply.
struct TunnelInspector: View {
    struct HTTPSActions {
        let appTitle: String
        let app: () -> Void
        let service: (() -> Void)?
        let enabled: Bool
    }

    struct InspectionActions {
        let app: (() -> Void)?
        let domain: (() -> Void)?
        let enabled: Bool
    }

    let flow: TrafficFlow
    let tunnel: FlowTunnel
    var https: HTTPSActions?
    var inspection: InspectionActions?
    var noteLine: FlowNoteLine?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(flow.method ?? "TLS")
                    .font(Theme.mono.weight(.bold))
                    .foregroundStyle(Theme.secondary)
                Text(endpoint)
                    .font(Theme.mono)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Connection")
                // An open tunnel reads Active, not the pending ellipsis a request waiting for its response shows.
                StatusBadge(text: flow.statusText, code: nil, error: flow.isErrored, pending: false, mocked: false)
                if let started = openSince {
                    // An open tunnel's duration ticks, as its table row's does.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.duration(started: started, ended: context.date.timeIntervalSince1970))
                            .foregroundStyle(Theme.secondary)
                    }
                } else {
                    Text(Self.duration(started: flow.started, ended: flow.ended)).foregroundStyle(Theme.secondary)
                }
                if let https {
                    Menu {
                        Button(https.appTitle, action: https.app)
                        if let service = https.service { Button("Review This Test Service…", action: service) }
                    } label: {
                        Label("Unlock HTTPS", systemImage: "lock.open.fill")
                    }
                    .menuStyle(.button)
                    .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.liveInk), height: 24))
                    .fixedSize()
                    .disabled(!https.enabled)
                    .accessibilityIdentifier("live-guide-https-help")
                }
            }
            .font(Theme.meta)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Theme.chrome)

            HStack(spacing: 6) {
                Image(systemName: flow.method == "TCP" ? "point.3.connected.trianglepath.dotted" : "lock")
                    .accessibilityHidden(true)
                Text(note)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .background(Theme.chrome)
            .hairline()

            if let noteLine {
                noteLine.row {
                    if let inspection {
                        Menu("Inspect HTTPS…") {
                            if let domain = inspection.domain { Button("Review This Domain…", action: domain) }
                            if let app = inspection.app { Button("Review This App…", action: app) }
                        }
                        .fixedSize()
                        .disabled(!inspection.enabled)
                        .accessibilityIdentifier("inspect-https")
                    }
                }
                .hairline()
            }

            ScrollView {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
                    section("Connection")
                    row("Domain key", tunnel.key)
                    row("SNI", tunnel.sni ?? (flow.method == "TLS" ? "None sent" : "—"))
                    row("ALPN offered", tunnel.alpn.map { $0.isEmpty ? "None" : $0.joined(separator: ", ") } ?? "—")
                    row("Port", tunnel.port.map(String.init) ?? "—")
                    row("Destination", tunnel.destination ?? "—")
                    row("Upstream", upstream)
                    if let error = flow.error { row("Error", error) }
                    section("Traffic")
                    row("Sent", bytes(tunnel.sent))
                    row("Received", bytes(tunnel.received))
                    row("Started", time(flow.started))
                    row("Ended", flow.ended.map { time($0) } ?? (flow.interrupted ? "Still open when capture stopped or was saved" : "Open"))
                    section("App")
                    row("App", flow.source == "proxyListener" ? "Proxy client" : (flow.origin?.name ?? "—"))
                    row("Identity", flow.origin?.appIdentity ?? "—")
                    row("Process", flow.origin.map { "\($0.processName ?? $0.name) · PID \($0.pid)" } ?? "—")
                    row("Path", flow.origin?.path ?? "—")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(Theme.ink)
        .background(Theme.inspector)
    }

    private var endpoint: String {
        tunnel.key + (tunnel.port.map { ":\($0)" } ?? "")
    }

    private var note: String {
        if flow.method == "TCP" { return "Raw connection: Mitten relays its bytes and shows no requests." }
        return https == nil ? "Mitten relays this encrypted connection and shows its endpoints and byte counts."
            : "Mitten sees this encrypted connection’s endpoints and byte counts. Choose Unlock HTTPS to read its requests."
    }

    private var upstream: String {
        guard let local = tunnel.upstreamLocal, let remote = tunnel.upstreamRemote else { return "—" }
        return "\(local) → \(remote)"
    }

    private var openSince: Double? {
        flow.ended == nil && flow.isPending ? flow.started : nil
    }

    /// A saved file can hold any finite timestamps: format only an interval Duration can represent.
    static func duration(started: Double?, ended: Double?) -> String {
        guard let started, let ended, ended >= started, (ended - started).isFinite, ended - started < 1e9 else { return "—" }
        return Duration.seconds(ended - started).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    private func section(_ title: String) -> some View {
        GridRow {
            Text(title.uppercased())
                .font(Theme.sectionHeader)
                .foregroundStyle(Theme.secondary)
                .gridCellColumns(2)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(Theme.control)
                .foregroundStyle(Theme.secondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(Theme.mono)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func bytes(_ count: Int64) -> String {
        count < 1024 ? ByteSize.text(count) : "\(ByteSize.text(count)) (\(count.formatted()) bytes)"
    }

    private func time(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .standard)
    }
}
