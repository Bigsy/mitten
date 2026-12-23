import SwiftUI

struct BaselineComparisonSheet: View {
    let store: FlowStore
    let pair: BaselineComparison.Pair

    var body: some View {
        Group {
            if let open = store.baselineComparison, open.pair == pair {
                ResponseComparisonView(comparison: open.responses, acceptsBodyResult: { section, bodies in
                    store.isCurrentBaselineComparison(pair, section: section, bodies: bodies)
                })
                .id(pair.id)
            }
        }
        .resizableSheet(.comparison)
    }
}

struct ReplayComparisonSheet: View {
    let comparison: ResponseComparison?
    /// The request can be checked again while this is open. The size and the way out stay.
    let checking: Bool
    let done: () -> Void

    var body: some View {
        Group {
            if checking {
                SheetScaffold(title: ResponseComparison.Kind.replay.title) {
                    ProgressView("Checking request…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } footer: {
                    Spacer()
                    Button("Done", action: done).keyboardShortcut(.cancelAction)
                        .buttonStyle(FlatButtonStyle(height: 28))
                }
            } else if let comparison {
                ResponseComparisonView(comparison: comparison)
            }
        }
        .resizableSheet(.comparison)
        // The inspector behind is disabled while it checks, and a sheet inherits that.
        .environment(\.isEnabled, true)
    }
}

/// The content of a comparison sheet. The view that presents it sets the size.
struct ResponseComparisonView: View {
    enum BodyMode: String, CaseIterable {
        case text = "Text"
        case json = "JSON"
    }

    struct JSONExclusions {
        static let limit = 32
        private var sections: [ResponseComparison.Section: Set<String>] = [:]

        func paths(in section: ResponseComparison.Section) -> Set<String> {
            sections[section, default: []]
        }

        mutating func exclude(_ path: String, in section: ResponseComparison.Section) {
            guard paths(in: section).count < Self.limit else { return }
            sections[section, default: []].insert(path)
        }

        mutating func restore(_ path: String, in section: ResponseComparison.Section) {
            sections[section]?.remove(path)
        }
    }

    private struct BodyInput: Equatable {
        let section: ResponseComparison.Section
        let pair: BodyPair
        let mode: BodyMode
        let excludedPaths: Set<String>
    }

    // Keep at most one section's results and one set of JSON exclusions.
    struct BodyResults {
        let section: ResponseComparison.Section
        let pair: BodyPair
        var text: BodyPair.Result?
        var json: SemanticJSONDiff?
        var excludedPaths: Set<String> = []

        func matching(_ section: ResponseComparison.Section, pair: BodyPair) -> Self? {
            self.section == section && self.pair == pair ? self : nil
        }

        func json(excluding paths: Set<String>) -> SemanticJSONDiff? {
            excludedPaths == paths ? json : nil
        }
    }

    let comparison: ResponseComparison
    let acceptsBodyResult: (ResponseComparison.Section, BodyPair) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var section: ResponseComparison.Section
    @State private var bodyMode: BodyMode
    @State private var exclusions: JSONExclusions
    @State private var results: BodyResults?
    #if DEBUG
    struct SelectionForTesting {
        let section: Binding<ResponseComparison.Section>
        let bodyMode: Binding<BodyMode>
    }
    var observeSelectionForTesting: ((SelectionForTesting) -> Void)?
    #endif

    init(comparison: ResponseComparison,
         acceptsBodyResult: @escaping (ResponseComparison.Section, BodyPair) -> Bool = { _, _ in true }) {
        self.comparison = comparison
        self.acceptsBodyResult = acceptsBodyResult
        var initial = comparison.initialSection
        var initialMode = BodyMode.text
        var initialExclusions = JSONExclusions()
        #if DEBUG
        let flags = PreviewFlags.launch
        if flags.contains("--preview") {
            if flags.contains("--compare-requests") { initial = .requests }
            if flags.contains("--compare-json") {
                initialMode = .json
                if let path = flags.value(after: "--exclude-json-path"), path.hasPrefix("$"), path.utf8.count <= 2048,
                   path.utf8.allSatisfy({ (0x20..<0x7f).contains($0) }) {
                    initialExclusions.exclude(path, in: initial)
                }
            }
        }
        #endif
        _section = State(initialValue: initial)
        _bodyMode = State(initialValue: initialMode)
        _exclusions = State(initialValue: initialExclusions)
    }

    private var afterName: String {
        section == .requests && comparison.kind == .baseline ? "Selected Request" : comparison.kind.after
    }

    private var bodyInput: BodyInput {
        BodyInput(section: section, pair: comparison.bodies(for: section), mode: bodyMode,
                  excludedPaths: bodyMode == .json ? exclusions.paths(in: section) : [])
    }

    var body: some View {
        let input = bodyInput
        SheetScaffold(title: comparison.kind.title) {
            FlatSegments("Compare", selection: $section,
                         ResponseComparison.Section.allCases.map { FlatChoice($0.rawValue, $0) })
                .accessibilityIdentifier("comparison-section")
        } content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if section == .requests {
                        RequestComparisonFields(requests: comparison.requests, before: comparison.kind.before, after: afterName)
                    } else {
                        responseFields
                    }
                    SheetRule().padding(.vertical, 12)
                    bodyDetails(input)
                }
                // Room for the highlight behind a changed row, which reaches past the text.
                .padding(.horizontal, 5)
            }
            #if DEBUG
            // Reveal the fixture's body after asynchronous loading without foreground scrolling.
            .defaultScrollAnchor(PreviewFlags.launch.contains("--preview") && PreviewFlags.launch.contains("--compare-json")
                                 ? .bottom : nil)
            .defaultScrollAnchor(.top, for: .alignment)
            #endif
            .id(section)
            .accessibilityIdentifier(section == .requests ? "request-comparison" : "response-comparison")
        } footer: {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(FlatButtonStyle(height: 28))
                .keyboardShortcut(.cancelAction)
        }
        .foregroundStyle(Theme.ink)
        #if DEBUG
        .onAppear { observeSelectionForTesting?(.init(section: $section, bodyMode: $bodyMode)) }
        #endif
        .task(id: input) { await compareBody(input) }
    }

    private func compareBody(_ input: BodyInput) async {
        var next = results?.matching(input.section, pair: input.pair)
            ?? BodyResults(section: input.section, pair: input.pair)
        switch input.mode {
        case .text where next.text == nil:
            if next.json == nil {
                guard let diff = try? await input.pair.compareForDisplay() else { return }
                next.text = diff.text
                next.json = diff.json
            } else {
                guard let text = try? await input.pair.compare() else { return }
                next.text = text
            }
        case .json where next.json(excluding: input.excludedPaths) == nil:
            guard let json = try? await input.pair.compareJSON(excluding: input.excludedPaths) else { return }
            next.json = json
            next.excludedPaths = input.excludedPaths
        default:
            return
        }
        guard !Task.isCancelled, input == bodyInput, acceptsBodyResult(input.section, input.pair) else { return }
        results = next
    }

    @ViewBuilder private func bodyDetails(_ input: BodyInput) -> some View {
        HStack {
            Text("Body").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Spacer()
            FlatSegments("Body view", selection: $bodyMode, BodyMode.allCases.map { FlatChoice($0.rawValue, $0) })
            .accessibilityIdentifier("comparison-body-mode")
        }
        .padding(.bottom, 8)

        if input.mode == .json, input.section == .responses,
           comparison.original.isHARRepresentation || comparison.replay.isHARRepresentation {
            Text("HAR responses show the supplied content, which may differ from the wire.")
                .foregroundStyle(Theme.secondary)
                .padding(.bottom, 8)
        }

        if !input.excludedPaths.isEmpty {
            excludedPaths(input.excludedPaths, in: input.section)
        }

        let current = results?.matching(input.section, pair: input.pair)
        if input.mode == .text, let text = current?.text {
            textDetails(text)
        } else if input.mode == .json, let json = current?.json(excluding: input.excludedPaths) {
            jsonDetails(json, input: input)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(section == .requests ? "Comparing request bodies…" : "Comparing response bodies…")
            }
            .foregroundStyle(Theme.secondary)
        }
    }

    @ViewBuilder private var responseFields: some View {
        columns {
            Text("Status").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
        } original: {
            requestHeading(comparison.original.request, name: comparison.kind.before)
        } replay: {
            requestHeading(comparison.replay.request, name: comparison.kind.after)
        }
        .padding(.bottom, 6)

        columns {
            Text(comparison.statusChange).foregroundStyle(Theme.secondary)
        } original: {
            Text(verbatim: comparison.original.statusLabel)
                .accessibilityLabel("\(comparison.kind.before) status: \(comparison.original.statusLabel)")
        } replay: {
            Text(verbatim: comparison.replay.statusLabel)
                .accessibilityLabel("\(comparison.kind.after) status: \(comparison.replay.statusLabel)")
        }
        .textSelection(.enabled)
        SheetRule().padding(.vertical, 12)
        headers
    }

    private func requestHeading(_ request: ResponseComparison.RequestIdentity, name: String) -> some View {
        let sameURL = comparison.original.request.url == comparison.replay.request.url
        let start = request.started.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        let time = start?.formatted(date: .abbreviated, time: .standard)
        let sameSecond = comparison.original.request.started.map(floor) == comparison.replay.request.started.map(floor)
        let detail = sameSecond || time == nil ? "Request \(FormattedPayload.visibleText(request.id))" : time
        return VStack(alignment: .leading, spacing: 3) {
            Text(name).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Text("\(Text(verbatim: request.method).foregroundStyle(Theme.method(request.method)).fontWeight(.semibold)) \(Text(URLStyle.attributed(url: request.url)))")
                .font(Theme.mono)
                .lineLimit(3)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .help(request.url)
            if sameURL, let detail {
                Text(detail).foregroundStyle(Theme.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
        .textSelection(.enabled)
    }

    @ViewBuilder private var headers: some View {
        Text("Headers").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            .padding(.bottom, 6)
        let original = comparison.original
        let replay = comparison.replay
        if comparison.headersMayBeCombined {
            Text("Repeated fields may be combined in locally sent responses.")
                .foregroundStyle(Theme.secondary)
                .padding(.bottom, 4)
        }
        if !original.hasHeaderList || !replay.hasHeaderList {
            Text("Header comparison is incomplete.")
                .foregroundStyle(Theme.secondary)
            columns {
                EmptyView()
            } original: {
                headerAvailability(original, name: comparison.kind.before)
            } replay: {
                headerAvailability(replay, name: comparison.kind.after)
            }
        }
        let fields = comparison.compareHeaders(includingMatches: comparison.kind == .baseline)
        if fields.isEmpty && original.hasHeaderList && replay.hasHeaderList {
            Text(comparison.headersMayBeCombined ? "Reported headers match" : "Headers are identical")
                .foregroundStyle(Theme.secondary)
        }
        ForEach(fields) { change in
            columns {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: FormattedPayload.visibleText(change.id)).font(Theme.mono.weight(.semibold))
                    Text(change.kind).foregroundStyle(Theme.secondary)
                }
            } original: {
                headerValues(change.original, side: original, name: comparison.kind.before)
            } replay: {
                headerValues(change.replay, side: replay, name: comparison.kind.after)
            }
            .padding(.vertical, 5)
            .textSelection(.enabled)
        }
    }

    private func headerAvailability(_ side: ResponseComparison.Side, name: String) -> some View {
        let label: String
        if side.headers == nil { label = "Headers unavailable" }
        else if side.headersTruncated { label = "Headers truncated" }
        else { label = side.headersMayBeCombined ? "Reported headers" : "Complete headers" }
        return Text(label).foregroundStyle(Theme.secondary)
            .accessibilityLabel("\(name): \(label)")
    }

    @ViewBuilder private func headerValues(_ values: [String], side: ResponseComparison.Side, name: String) -> some View {
        if values.isEmpty {
            let label = side.hasHeaderList ? "Absent" : "Unavailable"
            Text(label).foregroundStyle(Theme.secondary)
                .accessibilityLabel("\(name): \(label)")
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(values.indices, id: \.self) { i in
                    let value = values[i]
                    let label = value.isEmpty ? "Empty value" : FormattedPayload.visibleText(value)
                    Text(verbatim: label)
                        .font(value.isEmpty ? Theme.control : Theme.mono)
                        .foregroundStyle(value.isEmpty ? Theme.secondary : Theme.ink)
                        .accessibilityLabel("\(name): \(label)")
                }
            }
        }
    }

    @ViewBuilder private func textDetails(_ result: BodyPair.Result) -> some View {
        switch result {
        case .identical(let empty):
            Text(empty ? "Both bodies are empty" : "Body text is identical")
                .foregroundStyle(Theme.secondary)
        case .detailLimit:
            Text("Body text changed. The line diff is too large to display.")
                .foregroundStyle(Theme.secondary)
        case let .unavailable(original, replay):
            columns {
                Text("Unavailable").foregroundStyle(Theme.secondary)
            } original: {
                Text(original).accessibilityLabel("\(comparison.kind.before): \(original)")
            } replay: {
                Text(replay).accessibilityLabel("\(afterName): \(replay)")
            }
        case .changed(let changes):
            HStack(spacing: 14) {
                Label("\(comparison.kind.before) · removed", systemImage: "minus")
                Label("\(afterName) · added", systemImage: "plus")
            }
            .foregroundStyle(Theme.secondary)
            .padding(.bottom, 7)
            ForEach(changes.indices, id: \.self) { index in
                let change = changes[index]
                if let line = change.original { bodyLine(line, added: false) }
                if let line = change.replay { bodyLine(line, added: true) }
            }
        }
    }

    private func bodyLine(_ line: BodyPair.LineChange, added: Bool) -> some View {
        let tint = added ? Theme.green : Theme.red
        var content = AttributedString(line.prefix)
        var change = AttributedString(line.changed)
        change.font = Theme.mono.weight(.bold)
        change.backgroundColor = tint.opacity(0.22)
        content += change
        content += AttributedString(line.suffix)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(added ? "+" : "−").fontWeight(.bold).accessibilityHidden(true)
            Text(line.number.formatted())
                .foregroundStyle(Theme.secondary)
                .frame(width: 32, alignment: .trailing)
                .accessibilityLabel("\(added ? afterName : comparison.kind.before), \(added ? "added" : "removed") line \(line.number)")
            Text(content).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            if let note = line.note {
                Text(note).font(Theme.control).foregroundStyle(Theme.secondary)
            }
        }
        .font(Theme.mono)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.09))
    }

    private func excludedPaths(_ paths: Set<String>, in section: ResponseComparison.Section) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Excluded JSON paths").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Text("Exclusions apply to JSON in this section. Text compares the complete bodies.")
                .foregroundStyle(Theme.secondary)
            ForEach(paths.sorted(), id: \.self) { path in
                HStack(alignment: .firstTextBaseline) {
                    jsonPath(path)
                    Spacer(minLength: 8)
                    Button("Undo") { exclusions.restore(path, in: section) }
                        .buttonStyle(FlatButtonStyle(kind: .quiet))
                        .accessibilityLabel("Undo exclusion for \(path)")
                }
            }
            if paths.count == JSONExclusions.limit {
                Text("Exclusion limit reached. Undo a path to exclude another.")
                    .foregroundStyle(Theme.secondary)
            }
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder private func jsonDetails(_ result: SemanticJSONDiff, input: BodyInput) -> some View {
        switch result {
        case .changes(let changes):
            if changes.isEmpty {
                Text(input.excludedPaths.isEmpty ? "JSON bodies match" : "No JSON differences outside excluded paths")
                    .foregroundStyle(Theme.secondary)
            } else {
                columns {
                    EmptyView()
                } original: {
                    Text(comparison.kind.before).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                } replay: {
                    Text(afterName).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                }
                .padding(.bottom, 4)
                ForEach(changes, id: \.path) { change in
                    jsonChange(change, input: input)
                }
            }
        case let .unavailable(original, replay):
            columns {
                Text("JSON unavailable").foregroundStyle(Theme.secondary)
            } original: {
                Text(original).accessibilityLabel("\(comparison.kind.before): \(original)")
            } replay: {
                Text(replay).accessibilityLabel("\(afterName): \(replay)")
            }
        case .detailLimit(let reason):
            let verdict = input.excludedPaths.isEmpty ? "JSON bodies differ." : "JSON differs outside excluded paths."
            Text(verbatim: "\(verdict) \(reason)").foregroundStyle(Theme.secondary)
        }
    }

    private func jsonChange(_ change: SemanticJSONDiff.Change, input: BodyInput) -> some View {
        let kind = change.original == nil ? "Added" : change.replay == nil ? "Removed" : "Changed"
        return columns {
            VStack(alignment: .leading, spacing: 2) {
                jsonPath(change.path)
                Text(kind).foregroundStyle(Theme.secondary)
            }
        } original: {
            jsonValue(change.original, name: comparison.kind.before)
        } replay: {
            HStack(alignment: .top, spacing: 8) {
                jsonValue(change.replay, name: afterName)
                Spacer(minLength: 0)
                Button("Exclude") {
                    guard input == bodyInput, acceptsBodyResult(input.section, input.pair) else { return }
                    exclusions.exclude(change.path, in: input.section)
                }
                .buttonStyle(FlatButtonStyle(kind: .quiet))
                .disabled(input.excludedPaths.count >= JSONExclusions.limit)
                .accessibilityLabel("Exclude JSON path \(change.path)")
            }
        }
        .padding(.vertical, 6)
        .background { ChangedRow() }
        .padding(.bottom, 4)
    }

    private func jsonPath(_ path: String) -> some View {
        Text(verbatim: path)
            .font(Theme.mono.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func jsonValue(_ value: String?, name: String) -> some View {
        let label = value ?? "Missing"
        return Text(verbatim: label)
            .font(value == nil ? Theme.control : Theme.mono)
            .foregroundStyle(value == nil ? Theme.secondary : Theme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityLabel("\(name): \(label)")
    }

}

/// The highlight behind a row whose two sides differ. It reaches past the text, so the columns stay in line.
private struct ChangedRow: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 4).fill(Theme.controlFill.opacity(0.55)).padding(.horizontal, -5)
    }
}

private struct RequestComparisonFields: View {
    let requests: RequestComparison
    let before: String
    let after: String
    @State private var showMatching = false

    var body: some View {
        let query = requests.query
        let headers = requests.headers
        let changes = headers.filter(\.differs)
        VStack(alignment: .leading, spacing: 0) {
            columns {
                Text("Request")
            } original: {
                Text(before)
            } replay: {
                Text(after)
            }
            .fontWeight(.semibold)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 6)
            field(requests.method)
            field(requests.url)
            if !query.isEmpty {
                separator("Query · in URL order")
                fields(query)
            }
            SheetRule().padding(.vertical, 10)
            HStack {
                Text("Headers").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Spacer()
                if changes.count != headers.count {
                    Button(showMatching ? "Hide matching" : "Show matching (\(headers.count - changes.count))") {
                        showMatching.toggle()
                    }
                    .buttonStyle(FlatButtonStyle(kind: .quiet))
                    .accessibilityIdentifier("comparison-matching-headers")
                }
            }
            .padding(.bottom, 4)
            if requests.bothHeaderListsEmpty {
                Text("Neither request has recorded headers").foregroundStyle(Theme.secondary)
            } else if !showMatching && changes.isEmpty && !headers.isEmpty {
                Text("Recorded headers match").foregroundStyle(Theme.secondary)
            } else {
                fields(showMatching ? headers : changes)
            }
            ForEach(requests.notes, id: \.self) { note in
                Text(verbatim: note)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
            }
        }
    }

    @ViewBuilder private func separator(_ title: String) -> some View {
        SheetRule().padding(.vertical, 10)
        Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader).padding(.bottom, 4)
    }

    private func fields(_ rows: [RequestComparison.Field]) -> some View {
        ForEach(rows.indices, id: \.self) { index in field(rows[index]) }
    }

    private func field(_ field: RequestComparison.Field) -> some View {
        columns {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: FormattedPayload.visibleText(field.name))
                    .font(Theme.mono.weight(.medium))
                Text(field.kind)
                    .foregroundStyle(field.kind == "Incomplete" ? Theme.orange : Theme.secondary)
            }
        } original: {
            values(field.original, name: before, complete: field.originalComplete)
        } replay: {
            values(field.replay, name: after, complete: field.replayComplete)
        }
        .padding(.vertical, 4)
        .background {
            if field.differs { ChangedRow() }
        }
    }

    @ViewBuilder private func values(_ items: [String], name: String, complete: Bool) -> some View {
        if items.isEmpty {
            let label = complete ? "Absent" : "Unavailable"
            Text(label).foregroundStyle(Theme.secondary).accessibilityLabel("\(name), \(label)")
        } else {
            VStack(alignment: .leading, spacing: 3) {
                if !complete { Text("Partial").foregroundStyle(Theme.orange).accessibilityLabel("\(name), Partial") }
                ForEach(items.indices, id: \.self) { index in
                    let value = items[index]
                    if value.isEmpty {
                        Text("Empty value").foregroundStyle(Theme.secondary)
                            .accessibilityLabel("\(name), Empty value")
                    } else if value.utf8.count > 384 {
                        LongRequestValue(text: value, label: name)
                    } else {
                        let display = FormattedPayload.visibleText(value)
                        Text(verbatim: display)
                            .font(Theme.mono)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .accessibilityLabel("\(name), \(display)")
                    }
                }
            }
        }
    }
}

/// Very long targets and field values use the inspector's scrollable, copy-safe text layout.
private struct LongRequestValue: View {
    let text: String
    let label: String
    @State private var prepared: (String, FormattedPayload)?

    var body: some View {
        Group {
            if let prepared, prepared.0.utf8.elementsEqual(text.utf8) {
                SelectablePayload(payload: prepared.1, label: label)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(height: 84)
        .task(id: Data(text.utf8)) {
            let payload = await offMain { [text] in
                FormattedPayload(string: FormattedPayload.visibleText(text)).forDisplay()
            }
            if !Task.isCancelled { prepared = (text, payload) }
        }
    }
}

private func columns<L: View, O: View, R: View>(@ViewBuilder label: () -> L,
                                                @ViewBuilder original: () -> O,
                                                @ViewBuilder replay: () -> R) -> some View {
    HStack(alignment: .top, spacing: 14) {
        // The clear line keeps the column's width when a row has no label.
        ZStack(alignment: .topLeading) {
            Color.clear.frame(height: 0)
            label()
        }
        .frame(width: 156)
        original().frame(maxWidth: .infinity, alignment: .leading)
        replay().frame(maxWidth: .infinity, alignment: .leading)
    }
}
