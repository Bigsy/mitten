import SwiftUI

/// The extra row only appears for the selected GraphQL exchange. Complete body reads and operation parsing
/// are cancelled when the selected representation changes or the inspector is hidden.
struct GraphQLHTTPInspector: View {
    let job: GraphQLHTTP.Job
    let showingContent: Bool
    let isCurrent: (GraphQLHTTP.Job) -> Bool
    @State private var loaded: (GraphQLHTTP.Job, GraphQLHTTP.Inspection)?
    @State private var showingDetails = false

    private var activeJob: GraphQLHTTP.Job? { showingContent ? job : nil }

    private var inspection: GraphQLHTTP.Inspection? {
        guard let loaded, loaded.0 == activeJob, isCurrent(loaded.0) else { return nil }
        return loaded.1
    }

    var body: some View {
        HStack(spacing: 8) {
            Label("GraphQL", systemImage: "point.3.connected.trianglepath.dotted")
                .font(Theme.control.weight(.semibold))
                .foregroundStyle(Theme.purple)
                .fixedSize()
            if let inspection {
                Text(verbatim: Self.short(inspection.operationSummary))
                    .font(Theme.mono.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(inspection.operationSummary)
                    .accessibilityIdentifier("graphql-operation")
                Text("·").foregroundStyle(Theme.tertiary)
                Text(inspection.responseSummary)
                    .foregroundStyle(inspection.hasErrors ? Theme.failure : Theme.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .accessibilityIdentifier("graphql-response-summary")
            } else {
                ProgressView().controlSize(.small)
                Text("Reading GraphQL…").foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
            Button("Details…") { showingDetails = true }
                .buttonStyle(FlatButtonStyle(kind: .quiet))
                .disabled(inspection == nil)
                .fixedSize()
                .accessibilityIdentifier("graphql-details")
                .sheet(isPresented: $showingDetails) {
                    Group {
                        if let inspection {
                            GraphQLHTTPDetails(inspection: inspection, transportStatus: transportStatus, importedFromHAR: job.flow.importedFromHAR) {
                                showingDetails = false
                            }
                        } else {
                            ProgressView("Reading GraphQL…")
                        }
                    }
                    .resizableSheet(.graphQL)
                    .foregroundStyle(Theme.ink)
                    .background(Theme.inspector)
                }
        }
        .font(Theme.control)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chrome)
        .task(id: activeJob) {
            loaded = nil
            guard let job = activeJob, isCurrent(job) else {
                showingDetails = false
                return
            }
            guard let result = try? await job.load(), !Task.isCancelled, isCurrent(job) else { return }
            loaded = (job, result)
            #if DEBUG
            if PreviewFlags.launch.contains("--preview"), PreviewFlags.launch.contains("--graphql-details") {
                showingDetails = true
            }
            #endif
        }
        .onChange(of: showingContent) { if !showingContent { showingDetails = false; loaded = nil } }
        .onDisappear { showingDetails = false; loaded = nil }
    }

    private var transportStatus: String {
        job.flow.status == nil ? job.flow.detailStatus : "HTTP \(job.flow.detailStatus)"
    }

    static func short(_ value: String) -> String {
        let prefix = value.utf8.prefix(100)
        return FormattedPayload.visibleText(String(decoding: prefix, as: UTF8.self)) + (prefix.endIndex < value.utf8.endIndex ? "…" : "")
    }
}

private struct GraphQLHTTPDetails: View {
    let inspection: GraphQLHTTP.Inspection
    let transportStatus: String
    let importedFromHAR: Bool
    let done: () -> Void
    @State private var requestIndex = 0
    @State private var responseIndex = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("GraphQL Details").font(.headline)
                    Text(importedFromHAR ? "\(transportStatus) · HAR representation" : transportStatus)
                        .font(Theme.meta).foregroundStyle(Theme.secondary)
                }
                Spacer()
                if inspection.hasErrors {
                    let summary = inspection.positionalResults == nil ? inspection.responseSummary : "Batch · " + inspection.responseSummary
                    Label(summary, systemImage: "exclamationmark.circle.fill")
                        .font(Theme.control.weight(.medium))
                        .foregroundStyle(Theme.failure)
                }
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Theme.divider.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let message = inspection.batchMismatch { problemLine(message) }
                    requestSection
                    Theme.divider.frame(height: 1)
                    responseSection
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var requestSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("REQUEST").font(Theme.sectionHeader).foregroundStyle(Theme.secondary)
                .accessibilityAddTraits(.isHeader)
            switch inspection.request {
            case .unavailable(let reason):
                Text(reason).foregroundStyle(Theme.secondary)
            case .values(let operations, let batch):
                let index = min(requestIndex, operations.count - 1)
                let operation = operations[index]
                if batch {
                    Picker("Batch operation", selection: $requestIndex) {
                        ForEach(operations.indices, id: \.self) { i in
                            let title = GraphQLHTTPInspector.short(operations[i].title)
                            let suffix = inspection.positionalResults.map { " · " + resultLabel($0[i]) } ?? ""
                            Text("\(i + 1) · \(title)\(suffix)").tag(i)
                        }
                    }
                    .onChange(of: operations.count) { requestIndex = min(requestIndex, operations.count - 1) }
                }
                Text(GraphQLHTTPInspector.short(operation.title))
                    .font(Theme.mono.weight(.semibold))
                    .foregroundStyle(Theme.purple)
                    .textSelection(.enabled)
                if let requested = operation.requestedName, requested != operation.name {
                    Text("Requested operation · \(GraphQLHTTPInspector.short(requested))")
                        .font(Theme.mono).foregroundStyle(Theme.secondary).textSelection(.enabled)
                }
                if let problem = operation.problem { problemLine(problem) }
                if let query = operation.query { GraphQLDetailValue(label: "Query", text: query, json: false) }
                if let variables = operation.variables { GraphQLDetailValue(label: "Variables", text: variables, json: true) }
                else if operation.query != nil, operation.problem == nil { Text("Variables not supplied").font(Theme.control).foregroundStyle(Theme.secondary) }
            }
        }
    }

    private func resultLabel(_ result: GraphQLResponse) -> String {
        result.errorCount.map { $0 == 1 ? "1 error" : "\($0) errors" } ?? "Errors unknown"
    }

    @ViewBuilder private var responseSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RESPONSE").font(Theme.sectionHeader).foregroundStyle(Theme.secondary)
                .accessibilityAddTraits(.isHeader)
            switch inspection.response {
            case .unavailable(let reason):
                Text(reason).foregroundStyle(Theme.secondary)
            case .values(let responses, let batch):
                let paired = inspection.positionalResults != nil
                let index = min(paired ? requestIndex : responseIndex, responses.count - 1)
                let response = responses[index]
                if paired {
                    Text("Batch result \(index + 1) of \(responses.count) · by position")
                        .font(Theme.meta).foregroundStyle(Theme.secondary)
                } else if batch {
                    Picker("Batch result", selection: $responseIndex) {
                        ForEach(responses.indices, id: \.self) { i in
                            Text("\(i + 1) · \(resultLabel(responses[i]))").tag(i)
                        }
                    }
                    .onChange(of: responses.count) { responseIndex = min(responseIndex, responses.count - 1) }
                }
                if let count = response.errorCount {
                    let noErrors = inspection.batchMismatch == nil ? "No GraphQL errors" : "No errors in this result"
                    Text(count == 0 ? noErrors : count == 1 ? "1 GraphQL error" : "\(count) GraphQL errors")
                        .font(Theme.control.weight(.medium))
                        .foregroundStyle(count > 0 ? Theme.failure : Theme.secondary)
                }
                if let problem = response.problem { problemLine(problem) }
                if let errors = response.errors { GraphQLDetailValue(label: "Errors", text: errors, json: true) }
            }
        }
    }

    private func problemLine(_ problem: String) -> some View {
        Label(problem, systemImage: "exclamationmark.circle")
            .font(Theme.control).foregroundStyle(Theme.orange)
    }
}

private struct GraphQLDetailValue: View {
    let label: String
    let text: String
    let json: Bool
    @State private var prepared: (String, FormattedPayload, CGFloat)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Theme.control.weight(.medium))
            Group {
                if let prepared, prepared.0.utf8.elementsEqual(text.utf8) {
                    // Long values scroll inside their box. A taller sheet gives them more room.
                    SelectablePayload(payload: prepared.1, label: label)
                        .containerRelativeFrame(.vertical) { height, _ in min(prepared.2, max(190, height * 0.45)) }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 52)
                }
            }
            .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.divider, lineWidth: 1))
        }
        .task(id: BodySource.retained(text)) {
            let result = await offMain { [text, json] in
                let payload = FormattedPayload.format(text: text, whole: true, raw: !json).forDisplay()
                let lines = payload.string.utf8.reduce(1) { $0 + ($1 == 10 ? 1 : 0) }
                return (payload, CGFloat(max(52, lines * 16 + 16)))
            }
            guard !Task.isCancelled else { return }
            prepared = (text, result.0, result.1)
        }
    }
}
