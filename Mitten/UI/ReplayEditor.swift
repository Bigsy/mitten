import SwiftUI
import UniformTypeIdentifiers

struct ReplayEditor: View {
    @State var draft: ReplayDraft
    let send: (ReplayDraft) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sendError: String?
    @State private var sendTask: Task<Void, Never>?
    @State private var choosingImportFile = false
    @State private var requestImport: ImportState?
    @State private var importError: String?
    @State private var manualURL: RequestImport.ManualURL?
    private enum ImportState {
        case openingFile(ImportFormat)
        case reading(ImportFormat, UUID, Task<Void, Never>)
        case choosingRequest(ImportFormat, RequestImport)
    }
    private enum Field: Hashable { case method, url }
    @FocusState private var focusedField: Field?

    private var validation: String? {
        do { _ = try draft.validated(); return nil } catch { return error.localizedDescription }
    }

    var body: some View {
        Group {
            switch requestImport {
            case .reading(let format, _, _):
                VStack(spacing: 16) {
                    ProgressView("Opening \(format.document)…")
                    Button("Cancel", action: cancelImport).keyboardShortcut(.cancelAction)
                        .buttonStyle(FlatButtonStyle(height: 28))
                        .accessibilityLabel(Text(format.cancelLabel))
                }
                .padding(20)
            case .choosingRequest(let format, let catalog):
                ImportedRequestPicker(format: format, catalog: catalog, cancel: cancelImport) { request, missingURL in
                    draft = request
                    sendError = nil
                    manualURL = missingURL
                    requestImport = nil
                }
            case .openingFile, nil:
                editor.disabled(requestImport != nil)
                    .task { focusedField = draft.originalID == nil ? .url : .method }
            }
        }
        .frame(width: 660, height: 580)
        .background(Theme.canvas)
        .fileImporter(isPresented: $choosingImportFile, allowedContentTypes: [.json], allowsMultipleSelection: false,
                      onCompletion: openImport, onCancellation: cancelImport)
        .onDisappear {
            sendTask?.cancel()
            cancelImport()
        }
    }

    private var editor: some View {
        let validation = validation
        return SheetScaffold(title: draft.originalID == nil ? "New Request" : "Edit & Resend",
                             subtitle: draft.originalID == nil
                                 ? "Compose a request. Only Send Request contacts the server; capture can stay stopped."
                                 : "Edit a copy. Only Send Request contacts the server; the original stays in the inspector.") {
            if draft.originalID == nil {
                ForEach(ImportFormat.allCases, id: \.self) { format in
                    Button("\(format.action)…") {
                        guard sendTask == nil, requestImport == nil else { return }
                        importError = nil
                        requestImport = .openingFile(format)
                        choosingImportFile = true
                    }
                    .buttonStyle(FlatButtonStyle(height: 26))
                    .accessibilityLabel(Text(format.action))
                    .disabled(sendTask != nil)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    TextField("Method", text: $draft.method).lineField()
                        .foregroundStyle(Theme.method(draft.method))
                        .frame(width: 90).accessibilityLabel("Request method")
                        .focused($focusedField, equals: .method)
                    TextField("URL", text: $draft.url, prompt: Text(verbatim: "https://example.com/path")).lineField()
                        .accessibilityLabel("Request URL")
                        .focused($focusedField, equals: .url)
                }
                .disabled(sendTask != nil)
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Headers", hint: "one Name: Value per line")
                    ReplayTextEditor(text: $draft.headers, label: "Request headers")
                        .font(.system(.body, design: .monospaced)).frame(height: 125)
                        .accessibilityLabel("Request headers")
                        .flatField()
                        .disabled(sendTask != nil)
                }
                VStack(alignment: .leading, spacing: 5) {
                    if let wire = draft.wire {
                        FieldLabel("Body", hint: "unchanged")
                        Text("\(StoredBody.size(wire.request.stored.bytes)) of captured bytes")
                            .foregroundStyle(Theme.secondary)
                        if let coding = wire.coding {
                            Text("Managed Content-Encoding: \(coding)").foregroundStyle(Theme.secondary)
                        }
                        if let reason = draft.wireReason { Text(reason).foregroundStyle(Theme.secondary) }
                        Spacer(minLength: 0)
                    } else {
                        FieldLabel("Body", hint: "UTF-8 text")
                        ReplayTextEditor(text: $draft.body, label: "Request body")
                            .font(.system(.body, design: .monospaced)).frame(minHeight: 100)
                            .accessibilityLabel("Request body")
                            .flatField()
                            .disabled(sendTask != nil)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetNote("Host, length and connection headers are managed by the transport. Redirects are shown without following them. TLS certificates are verified using system trust.")
                    if let importError { SheetNote.problem(importError) }
                    if let manualURL {
                        if draft.url.isEmpty {
                            SheetNote("\(manualURL.reason) Enter a complete HTTP or HTTPS URL.")
                        }
                        ScrollView(.horizontal) {
                            Text(URLStyle.attributed(url: manualURL.target)).font(Theme.meta)
                                .fixedSize().textSelection(.enabled)
                        }
                        .frame(height: 20)
                    }
                    if draft.originalID == nil && draft.url.isEmpty {
                        if manualURL == nil {
                            SheetNote("Enter an HTTP or HTTPS URL to begin.", systemImage: "arrow.up")
                        }
                    } else if let issue = validation ?? sendError {
                        SheetNote.problem(issue)
                    }
                }
            }
        } footer: {
            Spacer()
            if sendTask != nil { ProgressView().controlSize(.small).accessibilityLabel("Verifying request body") }
            Button("Cancel") { sendTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button("Send Request") {
                guard requestImport == nil, sendTask == nil else { return }
                let request = draft
                sendError = nil
                sendTask = Task { @MainActor in
                    defer { sendTask = nil }
                    do { try await send(request); dismiss() }
                    catch is CancellationError { }
                    catch { sendError = error.localizedDescription }
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
            .disabled(validation != nil || sendTask != nil || requestImport != nil)
        }
    }

    private func openImport(_ result: Result<[URL], Error>) {
        guard case .openingFile(let format) = requestImport else { return }
        do {
            guard let url = try result.get().first else { cancelImport(); return }
            let id = UUID()
            requestImport = .reading(format, id, Task { @MainActor in
                do {
                    let catalog = try await ReplayInput.offMain { try format.read(from: url) }
                    guard case .reading(_, id, _) = requestImport, !Task.isCancelled else { return }
                    requestImport = .choosingRequest(format, catalog)
                } catch {
                    guard case .reading(_, id, _) = requestImport, !Task.isCancelled else { return }
                    importError = error.localizedDescription
                    requestImport = nil
                }
            })
        } catch {
            importError = error.localizedDescription
            requestImport = nil
        }
    }

    private func cancelImport() {
        if case .reading(_, _, let task) = requestImport { task.cancel() }
        requestImport = nil
    }
}
