import SwiftUI

/// A text message containing invisible controls is edited as bytes, so the draft always
/// round-trips and a peer can't disguise the payload shown in the editor.
struct WebSocketDraft: Equatable {
    var fromClient = true
    var binary = false
    var text = ""
    let useBase64: Bool

    init(_ message: WebSocketEvent? = nil) {
        fromClient = message?.fromClient ?? true
        binary = message?.kind == .binary
        let bytes = message?.payload ?? Data()
        if !binary, let value = String(validating: bytes, as: UTF8.self),
           FormattedPayload.visibleText(value, multiline: true) == value {
            text = value
            useBase64 = false
        } else {
            text = bytes.base64EncodedString()
            useBase64 = true
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fromClient == rhs.fromClient && lhs.binary == rhs.binary && lhs.useBase64 == rhs.useBase64
            && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    var payload: Result<Data, MessageError> {
        let limit = WebSocketEvent.payloadLimit
        if useBase64 || binary {
            let tooLarge = MessageError("Use Base64 that decodes to 16 KiB or less.")
            guard text.utf8.count <= ((limit + 2) / 3) * 4 else { return .failure(tooLarge) }
            guard let bytes = Data(base64Encoded: text), bytes.base64EncodedString() == text else {
                return .failure(MessageError("Enter valid Base64, including padding if needed."))
            }
            guard bytes.count <= limit else { return .failure(tooLarge) }
            guard binary || String(validating: bytes, as: UTF8.self) != nil else {
                return .failure(MessageError("Enter Base64 that decodes to valid UTF-8 text."))
            }
            return .success(bytes)
        }
        guard text.utf8.count <= limit else { return .failure(MessageError("Shorten the text to 16 KiB or less.")) }
        return .success(Data(text.utf8))
    }
}

struct WebSocketActions: View {
    let controls: WebSocketControls
    let selected: WebSocketEvent?
    @State private var sheet: Editor?
    @State private var pending = false
    @State private var problem: String?

    private enum Editor: Identifiable {
        case compose(WebSocketEvent?)
        case breakpoint
        var id: Int {
            switch self {
            case .compose(let message): message?.sequence ?? 0
            case .breakpoint: -1
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            if controls.breakpoint != nil {
                Button("Breakpoint…") { sheet = .breakpoint }
                    .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple), height: 22))
            } else {
                Menu {
                    Button("New Message…") { sheet = .compose(nil) }
                    Button("Edit & Resend…") {
                        if let selected, selected.canResend { sheet = .compose(selected) }
                    }
                    .disabled(selected?.canResend != true)
                    Divider()
                    Button("Break on Next to Server") { arm(fromClient: true) }
                    Button("Break on Next to Client") { arm(fromClient: false) }
                } label: {
                    HStack(spacing: 6) {
                        Label("Actions", systemImage: "paperplane")
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
                    }
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(FlatButtonStyle(height: 22))
                .fixedSize()
                .disabled(pending)
            }
        }
        .accessibilityIdentifier("websocket-actions")
        .sheet(item: $sheet) { editor in
            switch editor {
            case .compose(let message):
                WebSocketEditor(controls: controls, original: message).resizableSheet(.webSocketMessage)
            case .breakpoint:
                breakpointEditor
            }
        }
        .alert("WebSocket breakpoint", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private func arm(fromClient: Bool) {
        pending = true
        Task {
            defer { pending = false }
            do {
                try await controls.perform(.init(action: .arm, fromClient: fromClient))
                if controls.breakpoint != nil { sheet = .breakpoint }
            } catch { problem = error.localizedDescription }
        }
    }

    @ViewBuilder private var breakpointEditor: some View {
        Group {
            switch controls.breakpoint {
            case .armed:
                SheetScaffold(title: "Waiting for the Next Message") {
                    SheetNote("The breakpoint expires after 30 seconds. The next matching message will pause for review.")
                } footer: {
                    Spacer()
                    Button("Cancel Breakpoint") {
                        pending = true
                        Task {
                            defer { pending = false }
                            do { try await controls.perform(.init(action: .cancel)) }
                            catch { if controls.breakpoint == .armed { sheet = nil; problem = error.localizedDescription } }
                        }
                    }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(FlatButtonStyle(height: 28))
                    .disabled(pending)
                }
            case .held(let message, let expires):
                WebSocketEditor(controls: controls, original: message, expires: expires).id(message.sequence)
            case nil:
                Text("Breakpoint ended").onAppear { sheet = nil }
            }
        }
        // One size for waiting and for the message, because the sheet stays open from one to the other.
        .resizableSheet(.webSocketMessage)
        .interactiveDismissDisabled()
    }
}

private struct WebSocketEditor: View {
    let controls: WebSocketControls
    let original: WebSocketEvent?
    let expires: TimeInterval?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WebSocketDraft
    @State private var pending = false
    @State private var problem: String?

    init(controls: WebSocketControls, original: WebSocketEvent?, expires: TimeInterval? = nil) {
        self.controls = controls
        self.original = original
        self.expires = expires
        _draft = State(initialValue: WebSocketDraft(original))
    }

    private var held: Bool { expires != nil }
    private var title: String {
        if held { return "Paused WebSocket Message" }
        return original == nil ? "New WebSocket Message" : "Edit & Resend WebSocket Message"
    }

    var body: some View {
        let validation = draft.payload
        let payload = try? validation.get()
        SheetScaffold(title: title) {
            VStack(alignment: .leading, spacing: 10) {
                HighlightedURL(url: FormattedPayload.visibleText(controls.url))
                HStack {
                    FlatSegments("Direction", selection: $draft.fromClient,
                                 [FlatChoice("To server", true), FlatChoice("To client", false)])
                        .disabled(held)
                    FlatSegments("Format", selection: $draft.binary, [FlatChoice("Text", false), FlatChoice("Binary", true)])
                        .disabled(original != nil)
                }
                FieldLabel(draft.binary || draft.useBase64 ? "Base64" : "UTF-8",
                           hint: payload.map { "\($0.count) bytes · 16 KiB limit" })
                ReplayTextEditor(text: $draft.text, label: "WebSocket payload")
                    .flatField().disabled(original?.canResend == false)
                if original?.canResend != false, case .failure(let error) = validation {
                    SheetNote.problem(error.message)
                } else if let problem {
                    SheetNote.problem(problem)
                } else if original?.canResend == false {
                    SheetNote("This preview can’t be edited. Resume unchanged or drop the whole message.")
                } else if expires == nil {
                    SheetNote(draft.fromClient ? "This sends a message to the live server."
                                               : "This delivers a message directly to the connected client.")
                }
                if let expires {
                    HStack {
                        Text("Resumes unchanged under load or in")
                        Text(Date(timeIntervalSince1970: expires), style: .timer).monospacedDigit()
                    }.foregroundStyle(Theme.secondary)
                }
            }
        } footer: {
            if held, let original {
                Button("Drop", role: .destructive) { submit(.init(action: .drop, sequence: original.sequence)) }
                    .buttonStyle(FlatButtonStyle(kind: .danger, height: 28))
                Spacer()
                Button("Resume Unchanged") { submit(.init(action: .resume, sequence: original.sequence)) }
                    .buttonStyle(FlatButtonStyle(height: 28))
            } else {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(FlatButtonStyle(height: 28))
            }
            Button(held ? "Apply & Resume" : draft.fromClient ? "Send to Server" : "Send to Client") {
                guard let payload else { return }
                submit(.init(action: held ? .resume : .send, fromClient: held ? nil : draft.fromClient,
                             kind: draft.binary ? .binary : .text, payload: payload, sequence: held ? original?.sequence : nil))
            }
            .buttonStyle(FlatButtonStyle(kind: .solid(held ? Theme.purple : Theme.blue), height: 28))
            .disabled(payload == nil || original?.canResend == false || (held && original?.payload == payload))
        }
        .disabled(pending)
        .interactiveDismissDisabled(pending || held)
        .onChange(of: draft) { problem = nil }
    }

    private func submit(_ command: WebSocketCommand) {
        guard !pending else { return }
        problem = nil
        pending = true
        Task {
            defer { pending = false }
            do {
                try await controls.perform(command)
                if !held { dismiss() }
            } catch { problem = error.localizedDescription }
        }
    }
}
