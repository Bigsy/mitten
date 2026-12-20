import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct JavaTrustSheet: View {
    let engine: URL?
    let preview: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var custom = false
    @State private var choosing = false
    @State private var source: URL?
    @State private var password = ""
    @State private var store: JavaTrustStore?
    @State private var busy = false
    @State private var copied = false
    @State private var issue: String?
    @State private var notice: String?

    init(engine: URL?, preview: Bool, flags: PreviewFlags = .launch) {
        self.engine = engine
        self.preview = preview
        #if DEBUG
        if preview {
            _custom = State(initialValue: flags.contains("--custom-trust-preview"))
            if flags.contains("--created-trust-preview") {
                let name = String(repeating: "0123456789ABCDEF", count: 2)
                let path = "/Users/demo/Library/Application Support/Mitten/JavaTrust/\(name)-\(name).p12"
                _store = State(initialValue: JavaTrustStore(url: URL(fileURLWithPath: path)))
            }
        }
        #endif
    }

    var body: some View {
        SheetScaffold(title: "Java Trust Store",
                      subtitle: "Trust Mitten’s public CA in a test JVM. This lets that JVM accept certificates issued by Mitten for any host. Routing and HTTPS inspection are configured separately.") {
            VStack(alignment: .leading, spacing: 12) {
                if let store {
                    existing(store)
                } else {
                    setup
                }
                SheetRule()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        FieldLabel("Manual setup")
                        Text("Save the public CA as a PEM file for another client.")
                            .foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    Button("Export Certificate…", action: export)
                        .buttonStyle(FlatButtonStyle(height: 26))
                }
                if let issue { SheetNote.problem(issue) }
                if let notice { SheetNote(notice) }
            }
            .disabled(busy || preview)
        } footer: {
            if busy {
                ProgressView().controlSize(.small)
                Text("Preparing Java trust…")
            } else if preview { Text("Preview").foregroundStyle(Theme.secondary) }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
                .disabled(busy)
        }
        .frame(width: 504)
        .interactiveDismissDisabled(busy)
        .onAppear {
            guard !preview else { return }
            do { store = try JavaTrustStore.current(in: CaptureRuntime.supportDirectory()) }
            catch { issue = error.localizedDescription }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            do {
                source = try result.get()
                password = ""
                issue = nil
            } catch { issue = "Couldn’t select that trust store." }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldLabel("Start with")
            Picker("Start with", selection: $custom) {
                Text("JDK defaults").tag(false)
                Text("Existing trust store").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .onChange(of: custom) { password = ""; issue = nil; notice = nil }
            if custom {
                Text("Choose a JKS or PKCS12 store containing only trusted certificates. Mitten reads the original and adds its CA to a separate copy.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Choose File…") { choosing = true }
                        .buttonStyle(FlatButtonStyle())
                    Text(source?.lastPathComponent ?? "No file selected")
                        .lineLimit(1).truncationMode(.middle).help(source?.path ?? "")
                }
                SecureField("Source store password", text: $password).lineField(mono: false)
            } else {
                Text("Include the installed JDK’s cacerts roots and Mitten’s public CA. Your JDK and macOS trust settings stay unchanged.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            SheetNote("Requires JDK 17 or later. The temporary copy stays on this Mac until you remove it here.")
            Button("Create Temporary Trust Store", action: create)
                .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
                .disabled(choosing || (custom && source == nil))
                .accessibilityIdentifier("java-trust-create")
        }
    }

    private func existing(_ store: JavaTrustStore) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldLabel("Temporary trust store")
            Text(store.url.path).font(Theme.mono).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("Replace existing trust store options in your test JVM with the copied flags and restart it. The copy contains public certificates only and needs no password.")
                .fixedSize(horizontal: false, vertical: true)
            Button(copied ? "Copied" : "Copy JVM Flags") { copy(store) }
                .buttonStyle(FlatButtonStyle(kind: .primary, height: 28))
            SheetNote("To undo, stop the test JVM and remove the flags before deleting the copy. Running JVMs may keep the CA in memory.")
            Button("Remove Temporary Trust Store", role: .destructive) {
                resetMessages()
                do {
                    try store.remove()
                    self.store = nil
                    notice = "Temporary trust store removed."
                } catch { issue = error.localizedDescription }
            }
            .buttonStyle(FlatButtonStyle(height: 26))
        }
    }

    private func resetMessages() {
        copied = false
        issue = nil
        notice = nil
    }

    private func create() {
        resetMessages()
        let input = custom ? source : nil
        let secret = custom ? password : ""
        password = ""
        busy = true
        Task {
            defer { busy = false }
            do {
                store = try await Task.detached { [engine] in
                    let ca = try CaptureCertificate.prepare(in: CaptureRuntime.confdir(), engine: engine, exportPublic: false)
                    return try JavaTrustStore.create(in: CaptureRuntime.supportDirectory(), certificate: ca,
                                                     source: input, password: secret)
                }.value
            } catch { issue = error.localizedDescription }
        }
    }

    private func copy(_ store: JavaTrustStore) {
        resetMessages()
        busy = true
        Task {
            defer { busy = false }
            do {
                let flags = try await Task.detached {
                    try store.flags(for: CaptureCertificate.existing(in: CaptureRuntime.confdir()))
                }.value
                let board = NSPasteboard.general
                board.clearContents()
                copied = board.setString(flags, forType: .string)
                if !copied { issue = "Couldn’t copy the JVM flags." }
            } catch { issue = error.localizedDescription }
        }
    }

    private func export() {
        guard let window = NSApp.keyWindow else { return }
        resetMessages()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Mitten-CA.pem"
        panel.title = "Export Public CA Certificate"
        panel.message = "Choose a new file for the public certificate."
        busy = true
        Task {
            defer { busy = false }
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
            do {
                try await Task.detached { [engine] in
                    let ca = try CaptureCertificate.prepare(in: CaptureRuntime.confdir(), engine: engine, exportPublic: false)
                    try PrivateFS.writeExclusive(ca.pem, to: url.path)
                }.value
                notice = "Exported \(url.lastPathComponent)."
            } catch let error as POSIXError where error.code == .EEXIST {
                issue = "That file already exists. Choose a new name."
            } catch { issue = error.localizedDescription }
        }
    }
}
