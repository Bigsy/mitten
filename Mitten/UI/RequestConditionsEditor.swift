import SwiftUI

private extension RuleConditions.Source {
    var title: String {
        switch self {
        case .header: "Header"
        case .query: "Query"
        case .json: "JSON"
        }
    }

    var example: String {
        switch self {
        case .header: "X-Region"
        case .query: "region"
        case .json: "$.operationName"
        }
    }
}

private extension RuleConditions.Comparison {
    var title: String {
        switch self {
        case .equals: "equals"
        case .notEquals: "does not equal"
        case .contains: "contains"
        case .exists: "exists"
        case .missing: "is missing"
        case .greaterThan: "is greater than"
        case .lessThan: "is less than"
        }
    }

    var takesValue: Bool { self != .exists && self != .missing }
}

extension RuleConditions {
    var countLabel: String {
        if items.count == 1 { return "1 condition" }
        return (mode == .all ? "All " : "Any of ") + "\(items.count) conditions"
    }
}

/// Only show the kinds of tests in the list. A comparison value can contain a secret.
struct RuleConditionSummary: View {
    let rule: SavedRule

    var body: some View {
        if let conditions = rule.conditions {
            let sources = RuleConditions.Source.allCases.filter { source in
                conditions.items.contains { $0.source == source }
            }.map(\.title).joined(separator: ", ")
            Label("\(conditions.countLabel) · \(sources)", systemImage: "slider.horizontal.3")
                .font(Theme.meta).foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("rule-condition-summary")
        }
    }
}

struct RequestConditionsButton: View {
    @Binding var conditions: RuleConditions?
    var allowsJSON = true
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Label((conditions?.countLabel ?? "Conditions") + "…", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(FlatButtonStyle(height: 24))
        .fixedSize()
        .help("Narrow this rule by request header, query parameter or JSON value.")
        .accessibilityIdentifier("edit-request-conditions")
        .sheet(isPresented: $open) {
            RequestConditionsEditor(initial: conditions, allowsJSON: allowsJSON) { conditions = $0 }
        }
        #if DEBUG
        .task {
            if PreviewFlags.launch.contains("--preview") && PreviewFlags.launch.contains("--conditions-editor") {
                open = true
            }
        }
        #endif
    }
}

/// Each row keeps its own field identity and draft even while an existence check hides the value.
struct RequestConditionsDraft {
    struct Row: Identifiable {
        let id = UUID()
        var source: RuleConditions.Source = .header
        var name = ""
        var comparison: RuleConditions.Comparison = .equals
        var value = ""

        var item: RuleConditions.Item {
            .init(source: source, name: name, comparison: comparison,
                  value: comparison.takesValue ? value : nil)
        }
    }

    var mode: RuleConditions.Mode
    var rows: [Row]

    init(_ initial: RuleConditions?) {
        mode = initial?.mode ?? .all
        rows = initial?.items.map {
            Row(source: $0.source, name: $0.name, comparison: $0.comparison, value: $0.value ?? "")
        } ?? [Row()]
    }

    mutating func addExample(_ example: Row) {
        if rows.count == 1, let row = rows.first, row.name.isEmpty, row.value.isEmpty {
            rows = [example]
        } else if rows.count < RuleConditions.maximumItems {
            rows.append(example)
        }
    }

    func validated(allowsJSON: Bool) throws -> RuleConditions? {
        guard !rows.isEmpty else { return nil }
        for (index, row) in rows.enumerated() {
            if !allowsJSON && row.source == .json {
                throw ReplayProblem(message: "Remove the JSON condition or turn off upload throttling first.")
            }
            do { try row.item.validate() }
            catch { throw ReplayProblem(message: "Condition \(index + 1) · \(error.localizedDescription)") }
        }
        let result = RuleConditions(mode: mode, items: rows.map(\.item))
        try result.validate()
        return result
    }
}

private struct RequestConditionsEditor: View {
    @State private var draft: RequestConditionsDraft
    let allowsJSON: Bool
    let apply: (RuleConditions?) -> Void
    @Environment(\.dismiss) private var dismiss

    init(initial: RuleConditions?, allowsJSON: Bool, apply: @escaping (RuleConditions?) -> Void) {
        _draft = State(initialValue: RequestConditionsDraft(initial))
        self.allowsJSON = allowsJSON
        self.apply = apply
    }

    private var problem: String? {
        do { _ = try draft.validated(allowsJSON: allowsJSON); return nil }
        catch { return error.localizedDescription }
    }

    var body: some View {
        SheetScaffold(title: "Request Conditions", subtitle: "Check the original request after matching the rule’s scope and URL.") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Match")
                    FlatSegments("Match conditions", selection: $draft.mode,
                                 [FlatChoice("All (AND)", .all), FlatChoice("Any (OR)", .any)])
                    .accessibilityIdentifier("condition-mode")
                    Spacer()
                    Text("\(draft.rows.count) of \(RuleConditions.maximumItems)").foregroundStyle(Theme.secondary)
                    Menu {
                        Button("Missing authorization header") {
                            draft.addExample(.init(source: .header, name: "Authorization", comparison: .missing))
                        }
                        Button("Query parameter · region") {
                            draft.addExample(.init(source: .query, name: "region", value: "eu"))
                        }
                        if allowsJSON {
                            Button("GraphQL operation · ShipOrder") {
                                draft.addExample(.init(source: .json, name: "$.operationName", value: "ShipOrder"))
                            }
                            Button("JSON-RPC method · createPatient") {
                                draft.addExample(.init(source: .json, name: "$.method", value: "createPatient"))
                            }
                            Button("Quantity above 100") {
                                draft.addExample(.init(source: .json, name: "$.quantity", comparison: .greaterThan, value: "100"))
                            }
                        }
                    } label: {
                        FlatMenuLabel(title: "Examples")
                    }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(FlatButtonStyle())
                    .fixedSize().disabled(draft.rows.count >= RuleConditions.maximumItems)
                    .accessibilityIdentifier("condition-examples")
                    Button { draft.rows.append(.init()) } label: {
                        Label("Add Condition", systemImage: "plus")
                    }
                    .buttonStyle(FlatButtonStyle())
                    .disabled(draft.rows.count >= RuleConditions.maximumItems)
                    .accessibilityIdentifier("condition-add")
                }
                if draft.rows.isEmpty {
                    SheetEmptyState(systemImage: "slider.horizontal.3", title: "No conditions",
                                    message: "The rule will apply to every request matching its scope and URL.")
                } else {
                    rows
                }
                if let problem {
                    SheetNote.problem(problem)
                } else if draft.rows.contains(where: { $0.source == .json }) {
                    SheetNote("JSON needs a complete, buffered, uncompressed JSON request. Use paths like $.items[0].sku. Unreadable data never counts as missing.")
                } else if draft.rows.contains(where: { $0.source == .query }) {
                    SheetNote("An exact URL already includes the query. Use a path pattern to match changing parameters. Names and values are case-sensitive.")
                } else if !allowsJSON {
                    SheetNote("Upload throttling begins at the request headers. Turn it off to test JSON fields.")
                } else {
                    SheetNote("Header names ignore case. Query names and values are case-sensitive. Use “is missing” to check for an absent field.")
                }
                SheetNote("Names and values are saved locally in plain text. Avoid passwords and tokens.",
                          systemImage: "lock")
            }
        } footer: {
            Button("Remove All") { draft.rows.removeAll() }
                .buttonStyle(FlatButtonStyle(kind: .quiet, height: 28))
                .disabled(draft.rows.isEmpty)
                .accessibilityIdentifier("condition-clear")
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction).buttonStyle(FlatButtonStyle(height: 28))
                .accessibilityIdentifier("condition-cancel")
            Button(draft.rows.isEmpty ? "Remove Conditions" : "Use Conditions") {
                do { apply(try draft.validated(allowsJSON: allowsJSON)); dismiss() }
                catch { return }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
            .disabled(problem != nil)
            .accessibilityIdentifier("condition-apply")
        }
        .resizableSheet(.conditions)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                FieldLabel("Source").frame(width: 92, alignment: .leading)
                FieldLabel("Field or path").frame(maxWidth: .infinity, alignment: .leading)
                FieldLabel("Test").frame(width: 138, alignment: .leading)
                FieldLabel("Value").frame(maxWidth: .infinity, alignment: .leading)
                Spacer().frame(width: 24)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Theme.chrome)
            SheetRule()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach($draft.rows) { $row in
                            RequestConditionRow(row: $row, allowsJSON: allowsJSON) { [id = row.id] in
                                draft.rows.removeAll { $0.id == id }
                            }
                        }
                    }
                    .padding(10)
                }
                .onChange(of: draft.rows.count) { before, after in
                    if after > before, let id = draft.rows.last?.id { reader.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        // An outline without a fill, so the fields in the rows stand out from it.
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .pixelBorder(Theme.fieldEdge, cornerRadius: 8)
    }
}

private struct RequestConditionRow: View {
    @Binding var row: RequestConditionsDraft.Row
    let allowsJSON: Bool
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            FlatMenuPicker(label: "Source", title: row.source.title, selection: $row.source, height: 26, fills: true) {
                ForEach(RuleConditions.Source.allCases, id: \.self) { source in
                    Text(source.title).tag(source).disabled(source == .json && !allowsJSON)
                }
            }
            .frame(width: 92)
            .accessibilityIdentifier("condition-source")
            TextField("Field or path", text: $row.name, prompt: Text(row.source.example))
                .lineField().accessibilityIdentifier("condition-name")
            FlatMenuPicker("Comparison", selection: $row.comparison, height: 26, fills: true,
                           RuleConditions.Comparison.allCases.map { FlatChoice($0.title, $0) })
                .frame(width: 138)
            .accessibilityIdentifier("condition-comparison")
            if row.comparison.takesValue {
                TextField("Value", text: $row.value, prompt: Text("Value"))
                    .lineField().accessibilityIdentifier("condition-value")
            } else {
                Text("No value").foregroundStyle(Theme.tertiary)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            Button(action: remove) {
                Image(systemName: "minus.circle").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove condition")
            .accessibilityIdentifier("condition-remove")
            .frame(width: 24)
        }
    }
}
