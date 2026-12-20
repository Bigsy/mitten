import AppKit
import SwiftUI

@MainActor
enum ProxyListenerPrompt {
    struct Settings {
        let port: Int
        let requirePassword: Bool
    }

    static func start(defaultPort: Int) -> Settings? {
        var result: Settings?
        present(title: "Start Proxy Listener") {
            ListenerStart(port: String(defaultPort)) { settings in
                result = settings
                NSApp.stopModal()
            }
        }
        return result
    }

    static func show(_ capture: CaptureSession) {
        guard let listener = capture.listener else { return }
        present(title: "Proxy Client Configuration") {
            ListenerDetails(capture: capture, listener: listener) { NSApp.stopModal() }
        }
    }

    private static func present<Content: View>(title: String, @ViewBuilder content: () -> Content) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        let host = NSHostingView(rootView: content().padding(22).frame(width: 466).background(Theme.canvas))
        host.safeAreaRegions = []
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.center()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
    }
}

private struct ListenerHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "network")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Theme.blue)
                .frame(width: 40, height: 40)
                .background(Theme.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.bold())
                Text(subtitle).font(Theme.control).foregroundStyle(Theme.secondary)
            }
        }
    }
}

private struct ListenerStart: View {
    @State var port: String
    @State private var requirePassword = true
    let start: (ProxyListenerPrompt.Settings) -> Void

    private var validPort: Int? {
        guard let number = Int(port), CaptureSession.validListenerPort(number) else { return nil }
        return number
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ListenerHeader(title: "Start Proxy Listener", subtitle: "Local to this Mac. System proxy settings stay unchanged.")
            VStack(spacing: 12) {
                HStack {
                    Text("Host")
                    Text("127.0.0.1").font(Theme.mono).foregroundStyle(Theme.secondary)
                    Spacer()
                    Text("Port")
                    TextField("Port", text: $port)
                        .monospacedDigit()
                        .frame(width: 80)
                        .accessibilityLabel("Proxy listener port")
                }
                Divider()
                Toggle(isOn: $requirePassword) {
                    Text("Require a password").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch).controlSize(.small)
                Text(requirePassword
                     ? "Mitten generates a password for this run. After starting, choose Show Client Configuration to copy it."
                     : "Any app or user on this Mac can use the proxy until you stop it. Password protection returns on the next start.")
                    .foregroundStyle(requirePassword ? Theme.secondary : Theme.orange)
                    .font(Theme.control)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                if validPort == nil {
                    Text("Use port 1024–65535.").font(Theme.control).foregroundStyle(Theme.red)
                }
                Spacer()
                Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
                Button("Start Listener") {
                    if let validPort { start(.init(port: validPort, requirePassword: requirePassword)) }
                }
                .disabled(validPort == nil)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
            }
            .buttonStyle(FlatButtonStyle(height: 28))
        }
        .foregroundStyle(Theme.ink)
    }
}

struct ListenerDetails: View {
    let capture: CaptureSession
    let listener: ProxyListenerConfiguration
    let done: () -> Void
    @State private var revealed = false
    @State private var copied: String?

    var body: some View {
        // Read the observable session here so engine failure also invalidates an open panel.
        VStack {
            if capture.listener == listener { settings }
        }
        .onChange(of: capture.listener, initial: true) { _, current in
            if current != listener { done() }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            ListenerHeader(title: "Proxy Client Configuration", subtitle: "Use this HTTP proxy for both HTTP and HTTPS.")
            VStack(spacing: 0) {
                row("Host", "127.0.0.1")
                Divider()
                row("Port", String(listener.port))
                if case .password(let password) = listener.access {
                    Divider()
                    row("Username", "mitten")
                    Divider()
                    row("Password", password, secret: true)
                }
            }
            .padding(.horizontal, 12)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 8) {
                if listener.access == .passwordFree {
                    Label("Leave username and password blank. Any app on this Mac can connect until you stop the listener.", systemImage: "lock.open.fill")
                        .foregroundStyle(Theme.orange)
                } else {
                    Label("The password is private and expires when the listener stops.", systemImage: "lock.fill")
                }
                Label("To inspect HTTPS, approve the exact host in Mitten and trust the Mitten CA in your client.", systemImage: "checkmark.shield")
            }
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { copy("URL", listener.proxyURL) } label: {
                    Label(copied == "URL" ? "Copied" : "Copy Proxy URL",
                          systemImage: copied == "URL" ? "checkmark" : "link")
                }
                .buttonStyle(FlatButtonStyle(height: 28))
                .help("Copy the HTTP proxy address without credentials")
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
            }
        }
        .foregroundStyle(Theme.ink)
        .onExitCommand(perform: done)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            revealed = false
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
    }

    private func row(_ name: String, _ value: String, secret: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(name).font(Theme.control).foregroundStyle(Theme.secondary).frame(width: 78, alignment: .leading)
            if secret {
                if revealed {
                    Text(verbatim: "\(value.prefix(32))\n\(value.dropFirst(32))").font(Theme.mono)
                } else {
                    Text("••••••••••••").font(Theme.mono).accessibilityLabel("Hidden")
                }
                Spacer(minLength: 0)
                Button { revealed.toggle() } label: { Image(systemName: revealed ? "eye.slash" : "eye") }
                    .accessibilityLabel(revealed ? "Hide password" : "Show password")
                    .help(revealed ? "Hide password" : "Show password")
            } else {
                Text(verbatim: value).font(Theme.mono).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            Button { copy(name, value, secret: secret) } label: {
                Image(systemName: copied == name ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel(copied == name ? "\(name) copied" : "Copy \(name)")
            .help("Copy \(name)")
        }
        .buttonStyle(FlatIconButtonStyle())
        .frame(height: secret ? 48 : 38)
    }

    private func copy(_ name: String, _ value: String, secret: Bool = false) {
        guard capture.listener == listener else { return }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: secret ? .currentHostOnly : [])
        if secret { board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
        guard board.setString(value, forType: .string) else { NSSound.beep(); return }
        copied = name
        if secret {
            let change = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                if board.changeCount == change { board.clearContents() }
            }
        }
    }
}
