import SwiftUI

/// Only structural labels belong here. URLs, header names, payloads and the selected value stay in the inspector.
struct ValueTraceView: View {
    let store: FlowStore
    let trace: ValueTraceSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(Theme.purple).accessibilityHidden(true)
                Text("Value trace").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                if let result = trace.result {
                    Text(result.hits.count == 1 ? "1 location" : "\(result.hits.count.formatted()) locations")
                }
                Text("·  All retained traffic at start").foregroundStyle(Theme.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button(trace.task == nil ? "Back to Traffic" : "Cancel") { store.dismissValueTrace() }
                    .buttonStyle(FlatButtonStyle())
                    .fixedSize()
                    .accessibilityIdentifier("end-value-trace")
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Theme.chrome)
            .hairline()
            if let result = trace.result {
                let gaps = Self.coverage(result)
                if !gaps.isEmpty {
                    Label(gaps, systemImage: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .bannerStrip(horizontal: 12, vertical: 4, background: Theme.chrome)
                        .help("Some data could not be searched. Select a value again to trace a fresh snapshot.")
                }
                if result.hits.isEmpty {
                    Text(gaps.isEmpty ? "No exact matches" : "No exact matches in the data searched")
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(result.hits.indices, id: \.self) { index in
                                row(result.hits[index], index: index)
                            }
                        }
                    }
                }
            } else if trace.failed {
                Text("Trace interrupted. Select the value again to retry.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Tracing across retained traffic…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(Theme.control)
        .foregroundStyle(Theme.ink)
        .background(Theme.canvas)
        .clipped()
    }

    private func row(_ hit: ValueTrace.Hit, index: Int) -> some View {
        let selected = trace.position == index
        let current = trace.canOpen(hit)
        let number = trace.arrivals[hit.flowID]?.formatted() ?? "—"
        return Button { trace.open(index, in: store) } label: {
            HStack(spacing: 10) {
                Text(Self.time(hit.timestamp)).font(Theme.meta)
                    .frame(width: 96, alignment: .leading)
                    .foregroundStyle(Theme.secondary)
                Text("#\(number)").font(Theme.meta.weight(.semibold))
                    .foregroundStyle(Theme.purple).frame(minWidth: 55, alignment: .leading)
                Text(Self.label(hit.location)).lineLimit(1)
                if hit.count > 1 { Text("×\(hit.count.formatted())").foregroundStyle(Theme.secondary) }
                Spacer(minLength: 0)
                if current {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
                        .accessibilityHidden(true)
                } else {
                    Text("Changed or evicted").foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 29)
            .background(selected ? Theme.selectionMark.opacity(0.16) : index.isMultiple(of: 2) ? Color.clear : Theme.chrome)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!current)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("value-trace-location-\(index)")
        .help(current ? "Show this exchange. Conflicting filters may be cleared." : "Trace again to update these results.")
    }

    private static func time(_ timestamp: Double?) -> String {
        guard let timestamp, WebSocketEvent.isValidTimestamp(timestamp) else { return "—" }
        return Date(timeIntervalSince1970: timestamp).formatted(
            .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(3)))
    }

    static func label(_ location: ValueTrace.Location) -> String {
        switch location {
        case .url: "Request URL"
        case .requestHeader(let index): "Request header \(index)"
        case .responseHeader(let index): "Response header \(index)"
        case .requestBody: "Request body"
        case .responseBody: "Response body"
        case .webSocket(let sequence, let sent): "WebSocket · \(sent ? "Sent" : "Received") #\(sequence)"
        }
    }

    static func coverage(_ result: ValueTrace.Result) -> String {
        var parts: [String] = []
        if result.limited { parts.append("Trace limit reached") }
        if result.partial > 0 { parts.append("\(result.partial.formatted()) partial") }
        if result.unavailable > 0 { parts.append("\(result.unavailable.formatted()) unavailable") }
        if result.skipped > 0 { parts.append("\(result.skipped.formatted()) skipped") }
        return parts.joined(separator: " · ")
    }
}
