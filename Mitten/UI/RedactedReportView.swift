import SwiftUI

/// Both the review sheet and the reopened report display only the frozen report DTO.
struct RedactedReportView: View {
    let report: RedactedReport
    let isPreview: Bool
    @State private var selection: Int?

    init(report: RedactedReport, isPreview: Bool) {
        self.report = report
        self.isPreview = isPreview
        _selection = State(initialValue: report.rows.indices.first)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            disclosure
            GeometryReader { geometry in
                HStack(spacing: 10) {
                    entries
                        .frame(width: (geometry.size.width - 10) * 0.51)
                    details
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .font(Theme.control)
        .foregroundStyle(Theme.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.shield")
                    .foregroundStyle(Theme.orange)
                    .accessibilityHidden(true)
                Text(isPreview
                     ? "Review before sharing. Status, order, endpoint groups, and timing, size and count ranges may still identify traffic."
                     : "Status, order, endpoint groups, and timing, size and count ranges may still identify traffic.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("report-disclosure")
            }
            SheetRule()
            HStack(alignment: .top, spacing: 12) {
                disclosureItem("Retained", "Order, methods, status, local endpoint groups, ranges, counts and source availability.",
                               identifier: "report-retained")
                disclosureItem("Removed", "URLs, field names and values, payloads, note text, timestamps, exact sizes and identities.",
                               identifier: "report-removed")
                disclosureItem("Uninspectable", "Missing, partial, released, unsupported and opaque data are indicated where recorded.",
                               identifier: "report-uninspectable")
            }
        }
        .padding(10)
        .flatField()
    }

    private func disclosureItem(_ title: String, _ description: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Text(description)
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private var entries: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text(report.rows.count == 1 ? "1 entry" : "\(report.rows.count.formatted()) entries")
                    .fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("report-entry-count")
                Spacer(minLength: 2)
                Text(report.scope == .selection ? "Selected traffic" : "Filtered traffic")
                    .foregroundStyle(Theme.secondary)
                    .accessibilityIdentifier("report-scope")
            }
            .padding(10)
            .background(Theme.chrome)
            .hairline()

            if report.rows.isEmpty {
                Text("No entries in this report")
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columns(number: "No.", kind: "Type", group: "Group", result: "Result")
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.chrome)
                    .hairline()
                    .accessibilityHidden(true)
                List(selection: $selection) {
                    ForEach(report.rows.indices, id: \.self) { index in
                        let row = report.rows[index]
                        entry(row, selected: selection == index)
                            .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                            .tag(index)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 26)
                .accessibilityLabel("Report entries")
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.inspector)
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider, lineWidth: 0.5).allowsHitTesting(false) }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func columns(number: String, kind: String, group: String, result: String) -> some View {
        HStack(spacing: 6) {
            Text(number).monospacedDigit().frame(width: 34, alignment: .leading)
            Text(kind).frame(width: 74, alignment: .leading)
            Text(group).monospacedDigit().frame(width: 43, alignment: .leading)
            Text(result).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
    }

    private func entry(_ row: RedactedReport.Row, selected: Bool) -> some View {
        let kind = row.kind == .http ? row.method.reportLabel : row.kind.reportLabel
        let result = row.outcome == .response ? row.status.map(String.init) ?? row.outcome.reportLabel : row.outcome.reportLabel
        return columns(number: String(row.ordinal), kind: kind,
                       group: row.endpointGroup.map(String.init) ?? "—", result: result)
            .selectionInk(Theme.ink, selected: selected)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Entry \(row.ordinal), \(kind), \(row.endpointLabel), \(result)")
            .accessibilityIdentifier("report-row-\(row.ordinal)")
    }

    @ViewBuilder private var details: some View {
        if let selection, report.rows.indices.contains(selection) {
            RedactedReportEntryView(row: report.rows[selection])
                .id(selection)
        } else {
            Text("Select an entry to inspect its report fields.")
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.inspector, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct RedactedReportEntryView: View {
    let row: RedactedReport.Row

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Entry \(row.ordinal)")
                    .fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("report-detail")
                Spacer(minLength: 4)
                Text(row.kind.reportLabel).foregroundStyle(Theme.secondary)
            }
            .padding(10)
            .background(Theme.chrome)
            .hairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    section("Exchange") {
                        field("Method", row.method.reportLabel)
                        field("HTTP status", row.kind == .opaque ? "Not applicable" : row.status.map(String.init) ?? "Unavailable")
                        field("Outcome", row.outcome.reportLabel)
                        field("Elapsed", row.elapsed.reportLabel)
                        field("Endpoint", row.endpointLabel)
                        if row.endpointGroup != nil {
                            Text("Group numbers are local to this report. Equal complete HTTP(S) targets share a group, ignoring the query string.")
                                .foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        field("Query components", row.kind == .opaque ? "Not applicable" : row.queryCount.reportLabel)
                        field("Note present", row.notePresent ? "Yes" : "No")
                    }
                    if row.kind != .opaque {
                        message(row.request, title: "Request")
                        message(row.response, title: "Response")
                    }
                    if let socket = row.webSocket {
                        section("Source WebSocket") {
                            field("State", socket.state.reportLabel)
                            field("Retained messages", socket.retainedMessages.reportLabel)
                            field("Omitted messages", socket.omittedMessages.reportLabel)
                            field("Retained preview truncated", socket.payloadTruncated ? "Yes" : "No")
                            Text("Message contents and close details are removed.")
                                .foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let opaque = row.opaque {
                        section("Opaque connection") {
                            field("Bytes sent", opaque.sent.reportLabel)
                            field("Bytes received", opaque.received.reportLabel)
                            Text("The underlying exchanges could not be inspected.")
                                .foregroundStyle(Theme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    section("Removed from this entry") {
                        Text("Addresses and paths, query names and values, header and trailer names and values, payloads, note text, timestamps, exact durations and sizes, application and rule identities and error details.")
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(Theme.secondary)
                    }
                }
                .padding(10)
            }
            .defaultScrollAnchor(.top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.inspector)
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider, lineWidth: 0.5).allowsHitTesting(false) }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            SheetRule()
            content()
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .foregroundStyle(Theme.secondary)
                .frame(width: 122, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func message(_ message: RedactedReport.Message?, title: String) -> some View {
        section("\(title) metadata") {
            if let message {
                field("Header count", message.headers.reportLabel)
                field("Trailer count", message.trailers.reportLabel)
                field("Source preview", message.body.preview.reportLabel)
                field("Preview truncation recorded", message.body.previewTruncated ? "Yes" : "No")
                field("Source storage", message.body.storage.reportLabel)
                if let har = message.body.harRepresentation {
                    field("Supplied HAR content", har.reportLabel)
                    Text("The supplied content may differ from the wire body.")
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                field("Body size", message.body.size.reportLabel)
                field("Size basis", message.body.sizeBasis.reportLabel)
            } else {
                Text("No message recorded.").foregroundStyle(Theme.secondary)
            }
        }
    }
}

private extension RedactedReport.Row {
    var endpointLabel: String {
        if let endpointGroup { return "Group \(endpointGroup)" }
        switch endpoint {
        case .grouped: return "Group unavailable"
        case .missing: return "Missing"
        case .truncated: return "Truncated"
        case .unsupported: return "Unsupported"
        case .notApplicable: return "Not applicable"
        }
    }
}

private extension RedactedReport.Kind {
    var reportLabel: String {
        switch self {
        case .http: "HTTP"
        case .webSocket: "WebSocket"
        case .opaque: "Opaque"
        }
    }
}

private extension RedactedReport.Method {
    var reportLabel: String {
        switch self {
        case .get: "GET"
        case .head: "HEAD"
        case .post: "POST"
        case .put: "PUT"
        case .delete: "DELETE"
        case .connect: "CONNECT"
        case .options: "OPTIONS"
        case .trace: "TRACE"
        case .patch: "PATCH"
        case .other: "Other"
        case .unknown: "Unknown"
        case .notApplicable: "Not applicable"
        }
    }
}

private extension RedactedReport.Outcome {
    var reportLabel: String {
        switch self {
        case .response: "Response"
        case .error: "Error"
        case .interrupted: "Interrupted"
        case .pending: "Pending"
        case .unknown: "Unknown"
        case .active: "Active"
        case .closed: "Closed"
        case .ended: "Ended"
        }
    }
}

private extension RedactedReport.CountBucket {
    var reportLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .zero: "0"
        case .one: "1"
        case .twoToFive: "2–5"
        case .sixToTwenty: "6–20"
        case .twentyOneToHundred: "21–100"
        case .overHundred: "Over 100"
        }
    }
}

private extension RedactedReport.SizeBucket {
    var reportLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .zero: "0 bytes"
        case .under1KiB: "1–1023 bytes"
        case .under16KiB: "1–<16 KiB"
        case .under256KiB: "16–<256 KiB"
        case .under1MiB: "256 KiB–<1 MiB"
        case .oneMiBOrMore: "1 MiB or more"
        }
    }
}

private extension RedactedReport.ElapsedBucket {
    var reportLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .under10ms: "Under 10 ms"
        case .under100ms: "10–<100 ms"
        case .under1s: "100 ms–<1 s"
        case .under10s: "1–<10 s"
        case .tenSecondsOrMore: "10 s or more"
        }
    }
}

private extension RedactedReport.FieldCount {
    var reportLabel: String {
        let availability: String
        switch state {
        case .complete: availability = "Complete"
        case .truncated: availability = "Truncated"
        case .missing: availability = "Missing"
        }
        return "\(count.reportLabel) · \(availability)"
    }
}

private extension RedactedReport.Preview {
    var reportLabel: String {
        switch self {
        case .missing: "Missing"
        case .empty: "Empty"
        case .text: "Text recorded"
        case .binary: "Binary recorded"
        case .unavailable: "Unavailable"
        case .released: "Released"
        case .streamText: "Stream text recorded"
        case .streamBinary: "Stream binary recorded"
        case .streamUnavailable: "Stream unavailable"
        }
    }
}

private extension RedactedReport.HARRepresentation {
    var reportLabel: String {
        switch self {
        case .absent: "Absent"
        case .empty: "Empty"
        case .text: "Text"
        case .base64: "Base64"
        case .unsupported: "Unsupported"
        }
    }
}

private extension RedactedReport.Storage {
    var reportLabel: String {
        switch self {
        case .notRecorded: "Not recorded"
        case .complete: "Complete"
        case .partial: "Partial"
        case .unavailable: "Unavailable"
        case .released: "Released"
        }
    }
}

private extension RedactedReport.SizeBasis {
    var reportLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .reported: "Reported size"
        case .storedComplete: "Complete stored body"
        case .storedPrefix: "Stored prefix only"
        }
    }
}

private extension RedactedReport.WebSocketState {
    var reportLabel: String {
        switch self {
        case .unknown: "Unknown"
        case .active: "Active"
        case .closed: "Closed"
        case .ended: "Ended"
        }
    }
}
