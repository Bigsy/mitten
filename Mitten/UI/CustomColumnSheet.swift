import SwiftUI

struct CustomColumnSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var source: TrafficCustomColumn.Source
    @State private var name: String
    @State private var label: String
    private let id: UUID
    private let configured: Bool
    private let save: (TrafficCustomColumn?) -> Void

    init(column: TrafficCustomColumn?, save: @escaping (TrafficCustomColumn?) -> Void) {
        _source = State(initialValue: column?.source ?? .requestHeader)
        _name = State(initialValue: column?.name ?? "")
        _label = State(initialValue: column?.label ?? "")
        id = column?.id ?? UUID()
        configured = column != nil
        self.save = save
    }

    var body: some View {
        let sourceColumn = TrafficCustomColumn(id: id, source: source, name: name)
        let column = TrafficCustomColumn(id: id, source: source, name: name, label: label)
        SheetScaffold(title: configured ? "Edit Custom Column" : "Add Custom Column",
                      subtitle: "Show a value from each request or response in the traffic table.") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Source").accessibilityHidden(true)
                    Picker("Source", selection: $source) {
                        ForEach(TrafficCustomColumn.Source.allCases, id: \.self) { source in
                            Text(source.title).tag(source)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityIdentifier("custom-column-source")
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel(nameTitle).accessibilityHidden(true)
                    TextField(nameTitle, text: $name, prompt: Text(verbatim: namePrompt))
                        .lineField()
                        .autocorrectionDisabled()
                        .focused($nameFocused)
                        .accessibilityLabel(nameTitle)
                        .accessibilityIdentifier("custom-column-name")
                    if sourceColumn == nil && !name.isEmpty {
                        SheetNote.problem(nameGuidance)
                    } else {
                        SheetNote(nameGuidance)
                    }
                    if isJSON {
                        SheetNote("Requires a complete JSON body of up to 256 KiB.")
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    FieldLabel("Column title", hint: "optional").accessibilityHidden(true)
                    TextField("Column title", text: $label, prompt: Text("Automatic"))
                        .lineField(mono: false)
                        .accessibilityLabel("Column title, optional")
                        .accessibilityIdentifier("custom-column-title")
                    if label.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > 128 {
                        SheetNote.problem("Use a column title of up to 128 UTF-8 bytes.")
                    } else {
                        SheetNote("Leave blank to use the source and name. Up to 128 UTF-8 bytes.")
                    }
                }
            }
            .onSubmit { if let column { apply(column) } }
        } footer: {
            if configured {
                Button("Remove Column", role: .destructive) { apply(nil) }
                    .buttonStyle(FlatButtonStyle(kind: .danger, height: 28))
                    .accessibilityIdentifier("custom-column-remove")
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button(configured ? "Apply" : "Add Column") { if let column { apply(column) } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
                .disabled(column == nil)
                .accessibilityIdentifier("custom-column-save")
        }
        .frame(width: 440)
        .defaultFocus($nameFocused, true)
    }

    private var isJSON: Bool { source == .requestJSON || source == .responseJSON }

    private var nameTitle: String {
        switch source {
        case .requestHeader, .responseHeader: return "Header name"
        case .query: return "Parameter name"
        case .requestJSON, .responseJSON: return "JSON path"
        }
    }

    private var namePrompt: String {
        switch source {
        case .requestHeader, .responseHeader: return "X-Request-ID"
        case .query: return "request_id"
        case .requestJSON, .responseJSON: return "$.items[0].id"
        }
    }

    private var nameGuidance: String {
        switch source {
        case .requestHeader, .responseHeader:
            return "Enter an HTTP header name of up to 128 ASCII characters, with no spaces or colon. Matching ignores case."
        case .query:
            return "Enter the exact decoded parameter name (up to 256 UTF-8 bytes). Case and spaces are significant."
        case .requestJSON, .responseJSON:
            return "Use $ or a path such as $.items[0].id or $[\"key.with.dots\"]. Up to 2,048 UTF-8 bytes and 64 components. No wildcards."
        }
    }

    private func apply(_ column: TrafficCustomColumn?) {
        save(column)
        dismiss()
    }
}
