import SwiftUI

struct RewriteEvidenceView: View {
    let evidence: RewriteEvidence
    @State private var showingValues = false

    private var field: String {
        let name = FormattedPayload.visibleText(evidence.name)
        switch evidence.kind {
        case .header: return "Header · \(name)"
        case .query: return "Query · \(name)"
        case .json: return "JSON · \(name)"
        case .status: return "HTTP status"
        }
    }

    var body: some View {
        if let reason = evidence.reason {
            Text(Self.skipMessage(reason)).font(Theme.control).foregroundStyle(Theme.secondary)
        } else {
            Button("Compare Rewrite…") { showingValues = true }
                .buttonStyle(FlatButtonStyle(kind: .quiet))
                .accessibilityIdentifier("compare-rewrite")
                .sheet(isPresented: $showingValues) {
                    SheetScaffold(title: evidence.phase == .request ? "Request rewrite" : "Response rewrite") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: field).font(Theme.mono).lineLimit(2).truncationMode(.middle)
                                .help(field).textSelection(.enabled)
                            RewriteValuesView(kind: evidence.kind, before: evidence.before, after: evidence.after)
                            SheetNote("Only the changed field is shown. Its original value is omitted from saved captures.")
                        }
                    } footer: {
                        Spacer()
                        Button("Done") { showingValues = false }.keyboardShortcut(.cancelAction)
                            .buttonStyle(FlatButtonStyle(height: 28))
                    }
                    .resizableSheet(.rewriteComparison)
                }
                #if DEBUG
                .onAppear {
                    if PreviewFlags.launch.contains("--preview"), PreviewFlags.launch.contains("--rewrite-evidence") {
                        showingValues = true
                    }
                }
                #endif
        }
    }

    private static func skipMessage(_ reason: String) -> String {
        switch reason {
        case "streamed": "The message was streamed."
        case "incomplete": "The complete message was unavailable."
        case "trailers": "The message included trailers."
        case "unsupportedEncoding": "The content encoding or charset is unsupported."
        case "unsupportedMediaType": "The content type is unsupported."
        case "bodyBound": "The message is partial or its headers depend on the original body."
        case "invalidJSON": "The JSON was invalid or contained duplicate keys."
        case "invalidQuery": "The query could not be decoded safely."
        case "missingTarget": "The selected field was absent."
        case "ambiguousTarget": "More than one field matched."
        case "connectionHeader": "The connection controls this header."
        case "tooLarge": "The message exceeded the rewrite limit."
        case "unchanged": "The field already had the requested value."
        case "ruleRevoked": "The rule or its approval changed."
        case "capturePaused": "Capture was paused."
        default: "This message could not be rewritten safely."
        }
    }
}

/// The editor and recorded change use the same missing/empty semantics. The JSON
/// paths in this view are relative to the field, which can itself be an object.
struct RewriteValuesView: View {
    let kind: RewriteEdit.Kind
    let before: String?
    let after: String?
    #if DEBUG
    @State private var semantic = PreviewFlags.launch.contains("--preview") && PreviewFlags.launch.contains("--rewrite-json-changes")
    #else
    @State private var semantic = false
    #endif

    var body: some View {
        let pair = BodyPair(original: before.map(BodySource.retained) ?? .unavailable("Missing"),
                            replay: after.map(BodySource.retained) ?? .unavailable("Missing"))
        VStack(alignment: .leading, spacing: 6) {
            if kind == .json, before != nil, after != nil {
                Picker("Comparison", selection: $semantic) {
                    Text("Values").tag(false)
                    Text("JSON Changes").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if semantic, kind == .json, before != nil, after != nil {
                RewriteJSONChanges(pair: pair)
                    .help("Paths start at the selected JSON member. Minus shows the original and plus shows the replacement.")
            } else {
                HStack(alignment: .top, spacing: 12) {
                    value(before, label: "Original")
                    value(after, label: "Rewritten")
                }
            }
        }
    }

    private func value(_ value: String?, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Group {
                if let value, !value.isEmpty {
                    RewriteValueText(value: value, label: label)
                } else {
                    Text(value == nil ? "Missing" : "Empty value").foregroundStyle(Theme.secondary)
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.inspector, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

private struct RewriteValueText: View {
    let value: String
    let label: String
    @State private var prepared: (BodySource, FormattedPayload)?

    var body: some View {
        let source = BodySource.retained(value)
        Group {
            if let prepared, prepared.0 == source {
                SelectablePayload(payload: prepared.1, label: label)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: source) {
            let payload = await offMain { [value] in
                FormattedPayload(string: FormattedPayload.visibleText(value, multiline: true)).forDisplay()
            }
            if !Task.isCancelled { prepared = (source, payload) }
        }
    }
}

private struct RewriteJSONChanges: View {
    let pair: BodyPair
    @State private var result: (BodyPair, SemanticJSONDiff)?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if let result, result.0 == pair {
                    switch result.1 {
                    case .changes(let changes):
                        if changes.isEmpty { Text("The JSON values are equivalent.") }
                        ForEach(changes, id: \.path) { change in
                            Text(verbatim: change.path).fontWeight(.semibold)
                            Text(verbatim: "− " + (change.original ?? "Missing")).foregroundStyle(Theme.red)
                            Text(verbatim: "+ " + (change.replay ?? "Missing")).foregroundStyle(Theme.green)
                            Divider()
                        }
                    case .unavailable: Text("JSON comparison unavailable. Check Values for the original text.")
                    case .detailLimit(let reason): Text("JSON values differ. \(reason)")
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .font(Theme.mono).textSelection(.enabled)
        }
        .task(id: pair) {
            guard let changes = try? await pair.compareJSON(), !Task.isCancelled else { return }
            result = (pair, changes)
        }
    }
}
