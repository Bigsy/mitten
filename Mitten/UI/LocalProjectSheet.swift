import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LocalProjectSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var http = ""
    @State private var https = ""
    @State private var compose = false
    @State private var networkID = ""
    @State private var origin = ""
    @State private var upstreamCA: URL?
    @State private var choosingCA = false
    @State private var issue: String?
    let accepted: (LocalProjectRequest) -> Bool

    var body: some View {
        SheetScaffold(title: "Local Project Session",
                      subtitle: compose ? "Capture GET, HEAD, DELETE and fixed-length JSON, EDN, form or binary POST, PUT and PATCH from one opted-in Compose client." :
                        "Capture GET, HEAD, DELETE and fixed-length JSON, EDN, form or binary POST, PUT and PATCH from one opted-in client on 127.0.0.1.") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Origin network")
                    Picker("Origin network", selection: $compose) {
                        Text("Loopback").tag(false)
                        Text("OrbStack Compose").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                field("Project name", text: $name, id: "local-project-name")
                if compose {
                    HStack(alignment: .top, spacing: 12) {
                        field("Compose network ID", text: $networkID, id: "local-project-network")
                        field("Origin service name", text: $origin, id: "local-project-origin")
                    }
                }
                HStack(alignment: .top, spacing: 12) {
                    field("HTTP origin port", text: $http, id: "local-project-http")
                    field("HTTPS origin port", text: $https, id: "local-project-https")
                }
                if !https.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        FieldLabel("HTTPS origin CA")
                        Button {
                            choosingCA = true
                        } label: {
                            Label(upstreamCA?.lastPathComponent ?? "Choose Certificate…", systemImage: "doc.badge.gearshape")
                        }
                        .buttonStyle(FlatButtonStyle(height: 26))
                        .accessibilityIdentifier("local-project-origin-ca")
                    }
                }
                if let issue { SheetNote.problem(issue) }
            }
        } footer: {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button("Start Session", action: start).keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
                .disabled(choosingCA)
                .accessibilityIdentifier("local-project-start")
        }
        .frame(width: 460)
        .fileImporter(isPresented: $choosingCA, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): upstreamCA = url; issue = nil
            case .failure: issue = "Could not select the origin certificate."
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            FieldLabel(title).accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(verbatim: "")).lineField(mono: false)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
    }

    private func start() {
        guard !choosingCA else { return }
        do {
            let request = try LocalProjectRequest(name: name, http: http, https: https, upstreamCA: upstreamCA,
                                                  networkID: compose ? networkID : nil, origin: compose ? origin : nil)
            if accepted(request) { dismiss() }
            else { issue = "The inspector changed while this sheet was open. Close it and try again." }
        } catch {
            issue = error.localizedDescription
        }
    }
}

struct LocalProjectDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let details: LocalProjectDetails
    let active: Bool

    var body: some View {
        SheetScaffold(title: details.name, subtitle: "Local project session") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Proxy")
                    Text(URLStyle.attributed(host: "\(details.proxyHost):\(String(details.port))", path: ""))
                        .font(Theme.mono).textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Origins")
                    ForEach(details.origins, id: \.self) { origin in
                        HighlightedURL(url: origin).textSelection(.enabled)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Client setup")
                    guidance("For JDK 21, use HTTP/1.1 with redirects disabled. Apply the proxy and its Basic credential only to the listed origins, and load the capture CA into the opted-in client’s SSL context. The credential identifies any client that uses it.")
                    if details.origins.contains(where: { $0.hasPrefix("https:") }) {
                        guidance("For HTTPS, enable Basic CONNECT only in the opted-in JVM with -Djdk.http.auth.tunneling.disabledSchemes=. Direct clients keep their own origin trust.")
                        if details.proxyHost == "host.docker.internal" {
                            guidance("Give the selected service a private copy of the client configuration and a copy of the public capture CA. Use the CA’s path inside that service.")
                        }
                    }
                }
            }
        } footer: {
            Button("Reveal Client Configuration") { NSWorkspace.shared.activateFileViewerSelecting([details.file]) }
                .buttonStyle(FlatButtonStyle(height: 28))
                .disabled(!active)
                .accessibilityIdentifier("local-project-reveal")
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(height: 28))
        }
        .frame(width: 480)
        .onChange(of: active) { if !active { dismiss() } }
    }

    private func guidance(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
