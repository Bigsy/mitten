import Foundation
import SwiftUI

struct WebSocketInspectorIdentity: Hashable {
    let presentation: String?
    let flow: String
}

struct WebSocketInspector<Handshake: View>: View {
    private enum Section { case messages, handshake }

    let history: WebSocketHistory
    let noteLine: FlowNoteLine?
    let controls: WebSocketControls?
    var graphQLProtocol: GraphQLWebSocketProtocol? = nil
    var traceValue: ((String) -> Void)?
    var traceDestination: ValueTraceDestination?
    @ViewBuilder let handshake: () -> Handshake
    @State private var section = Section.messages
    @State private var direction = WebSocketMessageSearch.Direction.all
    @State private var query = ""
    @State private var selectedID: Int?
    @State private var following = false
    @State private var results = WebSocketSearchCache()
    @State private var graphQLIndex: GraphQLWebSocketIndex?
    @State private var graphQLReveal: RevealedMessage?
    @State private var dismissedSectionTrace: UUID?
    @State private var dismissedMessageTrace: UUID?

    private struct RevealedMessage: Equatable {
        let id: Int
        let revision: UUID
    }

    private struct GraphQLJob: Equatable, Sendable {
        let subprotocol: GraphQLWebSocketProtocol
        let revision: WebSocketHistory.Revision
    }

    private var currentGraphQLIndex: GraphQLWebSocketIndex? {
        guard graphQLIndex?.revision == history.revision, graphQLIndex?.subprotocol == graphQLProtocol else { return nil }
        return graphQLIndex
    }

    private func displayedSection(hasLinkedMessage: Bool) -> Section {
        guard let traceDestination, dismissedSectionTrace != traceDestination.revision else { return section }
        switch traceDestination.location {
        case .requestHeader, .responseHeader, .requestBody, .responseBody: return .handshake
        case .webSocket where hasLinkedMessage: return .messages
        default: return section
        }
    }

    private var linkedMessage: RevealedMessage? {
        guard let traceDestination, case .webSocket(let sequence, let fromClient) = traceDestination.location,
              history.messages.contains(where: { $0.sequence == sequence && $0.fromClient == fromClient
                  && $0.kind == .text && $0.payload?.isEmpty == false }) else { return nil }
        return RevealedMessage(id: sequence, revision: traceDestination.revision)
    }

    var body: some View {
        let linked = linkedMessage
        let traceReveal = dismissedMessageTrace == linked?.revision ? nil : linked
        let retainedReveal = graphQLReveal.flatMap { reveal in history.messages.contains { $0.id == reveal.id } ? reveal : nil }
        let revealed = traceReveal ?? retainedReveal
        let displayed = displayedSection(hasLinkedMessage: linked != nil)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SegmentTrack {
                    sectionButton("Messages", .messages, displayed: displayed, id: "websocket-messages")
                    sectionButton("HTTP Handshake", .handshake, displayed: displayed, id: "websocket-handshake")
                }
                .fixedSize()
                noteLine?.button
                noteLine?.summary
                Spacer(minLength: 0)
                connectionStatus
            }
            .font(Theme.control)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .background(Theme.chrome)
            Theme.divider.frame(height: 1).accessibilityHidden(true)
            switch displayed {
            case .messages: messages(revealed: revealed)
            case .handshake: handshake()
            }
        }
        .onChange(of: linked, initial: true) { _, message in
            guard let message else { return }
            graphQLReveal = nil
            following = false
            selectedID = message.id
        }
        .onChange(of: direction) { dismissReveal() }
        .onChange(of: query) { dismissReveal() }
        .onChange(of: following) { if following { dismissReveal() } }
    }

    private func dismissReveal() {
        dismissedMessageTrace = linkedMessage?.revision
        graphQLReveal = nil
    }

    private func revealGraphQLMessage(_ sequence: Int) {
        dismissReveal()
        following = false
        selectedID = sequence
        graphQLReveal = RevealedMessage(id: sequence, revision: UUID())
    }

    private func sectionButton(_ title: String, _ choice: Section, displayed: Section, id: String) -> some View {
        Button(title) {
            dismissedSectionTrace = traceDestination?.revision
            section = choice
        }
        .buttonStyle(InspectorTabStyle(selected: displayed == choice))
        .accessibilityAddTraits(displayed == choice ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private var connectionStatus: some View {
        let close = history.closed
        let title = close.map { $0.code.map { "Closed · \($0)" } ?? "Closed" }
            ?? (history.ended ? "Ended" : "Open")
        let opened = "Opened at \(WebSocketMessageDisplay.clockTime(history.opened.timestamp))"
        let detail = close.map { "\(opened) · Closed at \(WebSocketMessageDisplay.clockTime($0.timestamp))" }
            ?? (history.ended ? "\(opened) · No close was recorded" : opened)
        return Label(title, systemImage: history.ended ? "circle" : "circle.fill")
            .labelStyle(FlatLabelStyle())
            .font(Theme.control.weight(.medium))
            .foregroundStyle(history.ended ? Theme.secondary : Theme.liveInk)
            .fixedSize()
            .help(detail)
            .accessibilityLabel("WebSocket \(title)")
            .accessibilityValue(detail)
            .accessibilityIdentifier("websocket-connection-state")
    }

    private func messages(revealed: RevealedMessage?) -> some View {
        let visible = visibleMessages(revealed: revealed)
        let selection = WebSocketMessageSearch.retainedSelection(revealed?.id ?? selectedID, in: history, visible: visible)
        let selected = WebSocketMessageSearch.selected(selection, in: visible)
        let graphQLJob = graphQLProtocol.map { GraphQLJob(subprotocol: $0, revision: history.revision) }
        let index = currentGraphQLIndex
        return VStack(spacing: 0) {
            toolbar(selected: selected)
            Theme.divider.frame(height: 1).accessibilityHidden(true)
            GeometryReader { space in
                let stacked = space.size.width < 890 && space.size.height >= 225
                if stacked {
                    VStack(spacing: 0) {
                        timeline(visible, selected: selected, revealed: revealed, graphQL: index, width: space.size.width)
                            .frame(height: (space.size.height - 1) * 0.52)
                        Theme.divider.frame(height: 1).accessibilityHidden(true)
                        payload(selected, graphQL: index, width: space.size.width)
                    }
                } else {
                    let width = min(space.size.width * 0.56, 720)
                    HStack(spacing: 0) {
                        timeline(visible, selected: selected, revealed: revealed, graphQL: index, width: width)
                            .frame(width: width)
                        Theme.divider.frame(width: 1).accessibilityHidden(true)
                        payload(selected, graphQL: index, width: space.size.width - width - 1)
                    }
                }
            }
            if let reason = history.closed?.reason, !reason.isEmpty {
                let display = FormattedPayload.visibleText(reason)
                Text("Close reason: \(display)")
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                    .help(display)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.chrome)
                    .accessibilityIdentifier("websocket-close-reason")
            }
        }
        .onChange(of: selection, initial: true) { _, id in
            if selectedID != id { selectedID = id }
        }
        .task(id: graphQLJob) {
            guard let graphQLJob else { graphQLIndex = nil; return }
            let previous = graphQLIndex
            if previous?.revision == graphQLJob.revision, previous?.subprotocol == graphQLJob.subprotocol { return }
            let updated = try? await offMain { [history] in
                try GraphQLWebSocketIndex(history: history, subprotocol: graphQLJob.subprotocol, previous: previous)
            }
            guard !Task.isCancelled else { return }
            graphQLIndex = updated
        }
        .onDisappear { results.clear() }
    }

    private func visibleMessages(revealed: RevealedMessage?) -> [WebSocketEvent] {
        var visible = results.matches(in: history, direction: direction, query: query)
        guard let revealed, !visible.contains(where: { $0.id == revealed.id }),
              let event = history.messages.first(where: { $0.id == revealed.id }) else { return visible }
        // Include the linked message even when the current timeline filters would hide it.
        visible.insert(event, at: visible.firstIndex(where: { $0.id > event.id }) ?? visible.endIndex)
        return visible
    }

    private func toolbar(selected: WebSocketEvent?) -> some View {
        HStack(spacing: 8) {
            Picker("Message direction", selection: $direction) {
                ForEach(WebSocketMessageSearch.Direction.allCases, id: \.self) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Message direction")
            .accessibilityIdentifier("websocket-direction")

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("Search payloads", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(Theme.ink)
                    .accessibilityIdentifier("websocket-search")
                    .help("Search retained text or hex byte pairs such as DE AD")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear message search")
                }
            }
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .padding(.horizontal, 7)
            .frame(height: 23)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.divider) }
            .frame(maxWidth: 360)

            Spacer(minLength: 0)
            if !history.ended {
                Toggle(isOn: $following) { Label("Follow", systemImage: "arrow.down.to.line") }
                    .toggleStyle(.button)
                    .help("Scroll to new messages as they arrive. Select a message to stop following.")
                    .accessibilityIdentifier("websocket-follow")
            }
            if let controls, !history.ended {
                WebSocketActions(controls: controls, selected: selected)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Theme.chrome)
    }

    private func timeline(_ visible: [WebSocketEvent], selected: WebSocketEvent?, revealed: RevealedMessage?,
                          graphQL: GraphQLWebSocketIndex?, width: CGFloat) -> some View {
        let columns = width >= 480
        let selection = Binding(get: { selected?.id }, set: { id in
            if let id, visible.contains(where: { $0.id == id }) {
                following = false
                selectedID = id
                if let revealed, id != revealed.id { dismissReveal() }
            }
        })
        return VStack(spacing: 0) {
            if columns && !visible.isEmpty {
                WebSocketTimelineColumns {
                    Text("#")
                    Text("Elapsed")
                    Text("Direction")
                    Text("Type")
                    Text("Bytes")
                    Text("Payload")
                }
                .font(Theme.control.weight(.semibold))
                .foregroundStyle(Theme.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.chrome)
                .hairline()
                .accessibilityHidden(true)
            }
            if visible.isEmpty {
                let title = history.messages.isEmpty
                    ? (history.ended ? "No messages captured" : "Waiting for messages…")
                    : "No matching messages"
                Text(title)
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(selection: selection) {
                        ForEach(visible) { event in
                            WebSocketTimelineRow(event: event, openedAt: history.opened.timestamp, columns: columns,
                                                 graphQL: graphQL?.link(for: event.id))
                                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                                .tag(event.id)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel("WebSocket message timeline")
                    .accessibilityIdentifier("websocket-timeline")
                    .onChange(of: following && revealed == nil ? visible.last?.id : nil, initial: true) { _, newest in
                        if let newest { proxy.scrollTo(newest, anchor: .bottom) }
                    }
                    .task(id: revealed) {
                        guard let revealed, visible.contains(where: { $0.id == revealed.id }) else { return }
                        // A link can mount the timeline. Let the list install its rows before using its proxy.
                        await withCheckedContinuation { continuation in
                            DispatchQueue.main.async { continuation.resume() }
                        }
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(revealed.id, anchor: .center)
                    }
                }
            }
            HStack(spacing: 8) {
                if visible.count == history.messages.count {
                    Text(visible.count == 1 ? "1 message" : "\(visible.count) messages")
                } else {
                    Text("\(visible.count) of \(history.messages.count) messages")
                }
                if history.omitted > 0 {
                    Label("\(history.omitted.formatted()) unavailable", systemImage: "exclamationmark.circle")
                        .foregroundStyle(Theme.orange)
                        .help("Messages missed or no longer retained by Mitten")
                        .accessibilityLabel("\(history.omitted.formatted()) messages unavailable")
                        .accessibilityIdentifier("websocket-omitted-count")
                }
            }
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 21, alignment: .leading)
            .background(Theme.chrome)
        }
        .background(Theme.inspector)
    }

    @ViewBuilder private func payload(_ selected: WebSocketEvent?, graphQL: GraphQLWebSocketIndex?, width: CGFloat) -> some View {
        if let selected {
            WebSocketMessageDetail(event: selected, width: width, traceValue: selected.kind == .text ? traceValue : nil,
                                   graphQL: graphQL?.link(for: selected.id), revealGraphQLMessage: revealGraphQLMessage)
                .id(selected.id)
        } else {
            Text("Select a message to see its payload")
                .font(Theme.control)
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Captured previews are bounded, so filtering the current timeline also searches beyond the row snippet.
struct WebSocketMessageSearch {
    enum Direction: String, CaseIterable {
        case all = "All Directions"
        case sent = "Sent"
        case received = "Received"
    }

    let direction: Direction
    private let query: String
    private let bytes: Data?

    init(direction: Direction, query: String) {
        self.direction = direction
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        bytes = Self.hexBytes(self.query)
    }

    func matches(in messages: [WebSocketEvent], after sequence: Int? = nil) -> [WebSocketEvent] {
        if sequence == nil && direction == .all && query.isEmpty { return messages }
        var start = messages.startIndex
        if let sequence, let previous = messages.lastIndex(where: { $0.sequence <= sequence }) {
            start = previous + 1
        }
        return messages[start...].filter { message in
            if direction != .all && message.fromClient != (direction == .sent) { return false }
            guard !query.isEmpty else { return true }
            guard let payload = message.payload else { return false }
            switch message.kind {
            case .text: return message.retainedText().range(of: query, options: .caseInsensitive) != nil
            case .binary: return bytes.flatMap { payload.range(of: $0) } != nil
            case .open, .close: return false
            }
        }
    }

    /// A filter can temporarily hide a selection. Eviction permanently removes it.
    static func retainedSelection(_ id: Int?, in history: WebSocketHistory, visible: [WebSocketEvent]) -> Int? {
        if let id, let first = history.messages.first, id >= first.id { return id }
        return visible.first?.id
    }

    /// A selection only resolves against rows still present in the current, filtered timeline.
    static func selected(_ id: Int?, in visible: [WebSocketEvent]) -> WebSocketEvent? {
        guard let id else { return nil }
        return visible.first { $0.id == id }
    }

    private static func hexBytes(_ query: String) -> Data? {
        var data = Data()
        var high: UInt8?
        for byte in query.utf8 where !JSONBytes.isWhitespace(byte) {
            guard let digit = JSONBytes.hexDigit(byte) else { return nil }
            if let first = high {
                data.append(first << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return data.isEmpty || high != nil ? nil : data
    }
}

/// One cache per inspector identity. A resize or a selection change reuses the same
/// results. For a live search, only messages after the last examined sequence need a scan.
final class WebSocketSearchCache {
    private var search: WebSocketMessageSearch?
    private var searchText = ""
    private var revision: WebSocketHistory.Revision?
    private var visible: [WebSocketEvent] = []

    func clear() {
        search = nil
        searchText = ""
        revision = nil
        visible = []
    }

    func matches(in history: WebSocketHistory, direction: WebSocketMessageSearch.Direction,
                 query: String) -> [WebSocketEvent] {
        guard direction != .all || !query.isEmpty else {
            if revision != nil { clear() }
            return history.messages
        }
        let current = history.revision
        if let search, search.direction == direction, searchText == query {
            guard revision != current else { return visible }
            if let first = history.messages.first {
                if visible.first.map({ $0.sequence < first.sequence }) == true {
                    visible.removeAll { $0.sequence < first.sequence }
                }
                if current.last != revision?.last {
                    visible += search.matches(in: history.messages, after: revision?.last)
                }
            } else {
                visible = []
            }
        } else {
            let filter = WebSocketMessageSearch(direction: direction, query: query)
            search = filter
            searchText = query
            visible = filter.matches(in: history.messages)
        }
        revision = current
        return visible
    }
}

private struct WebSocketTimelineColumns<Order: View, Time: View, Direction: View, Kind: View, Size: View, Preview: View>: View {
    let values: (Order, Time, Direction, Kind, Size, Preview)

    init(@ViewBuilder cells: () -> TupleView<(Order, Time, Direction, Kind, Size, Preview)>) {
        values = cells().value
    }

    var body: some View {
        HStack(spacing: 8) {
            values.0.frame(width: 37, alignment: .trailing)
            values.1.frame(width: 76, alignment: .trailing)
            values.2.frame(width: 70, alignment: .leading)
            values.3.frame(width: 45, alignment: .leading)
            values.4.frame(width: 55, alignment: .trailing)
            values.5.frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
    }
}

private struct WebSocketTimelineRow: View {
    let event: WebSocketEvent
    let openedAt: Double
    let columns: Bool
    let graphQL: GraphQLWebSocketIndex.Link?

    var body: some View {
        let time = WebSocketMessageDisplay.elapsed(event.timestamp, since: openedAt)
        let kind = event.kind == .binary ? "Binary" : "Text"
        let size = ByteSize.text(Int64(event.byteCount ?? 0), compactBytes: true)
        let rawPreview = WebSocketMessageDisplay.preview(event)
        let summary = graphQL.map { "\($0.shortTitle) · ID \($0.message.displayID) · \(rawPreview)" } ?? rawPreview
        let spokenSummary = graphQL.map { "\($0.title) · ID \($0.message.displayID) · \(rawPreview)" } ?? rawPreview
        let displayKind = graphQL?.message.type ?? kind
        let columnSummary = graphQL.map { "\($0.message.type) · \(summary)" } ?? summary
        let flags = WebSocketMessageDisplay.flags(event)
        let direction = event.fromClient == true ? "Sent from client to server" : "Received from server by client"
        Group {
            if columns {
                WebSocketTimelineColumns {
                    Text("\(event.sequence)").font(Theme.meta)
                    Text(time).font(Theme.meta)
                    directionLabel
                    Text(kind)
                    Text(size).font(Theme.meta)
                    HStack(spacing: 4) {
                        Text(verbatim: columnSummary).font(Theme.meta)
                        if let flag = flags.first { flagLabel(flag) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("#\(event.sequence) · \(time)").font(Theme.meta)
                        directionLabel
                        Spacer(minLength: 0)
                        Text(size).font(Theme.meta)
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: displayKind).foregroundStyle(Theme.secondary)
                        Text(verbatim: summary).font(Theme.meta)
                        if let flag = flags.first { flagLabel(flag) }
                    }
                }
            }
        }
        .font(Theme.control)
        .lineLimit(1)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((["Message \(event.sequence)", time, direction, displayKind, "\(event.byteCount ?? 0) bytes", spokenSummary] + flags)
            .joined(separator: ", "))
        .accessibilityIdentifier("websocket-message-\(event.sequence)")
    }

    private var directionLabel: some View {
        let sent = event.fromClient == true
        return Label(sent ? "Sent" : "Received", systemImage: sent ? "arrow.up.right" : "arrow.down.left")
            .labelStyle(FlatLabelStyle())
            .help(sent ? "Client to server" : "Server to client")
    }

    private func flagLabel(_ flag: String) -> some View {
        Text(flag)
            .font(Theme.sectionHeader)
            .padding(.horizontal, 4)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 3))
            .fixedSize()
    }
}

/// Navigate within the observed lifetime without losing the existing search or trace filters.
private struct GraphQLWebSocketLinks: View {
    let sequence: Int
    let link: GraphQLWebSocketIndex.Link
    let reveal: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(Theme.pink)
                    .accessibilityHidden(true)
                Text(verbatim: link.shortTitle)
                    .accessibilityLabel(link.title)
                    .font(Theme.control.weight(.semibold))
                    .lineLimit(1)
                    .help(link.title)
                    .accessibilityIdentifier("websocket-graphql-operation")
                Text(verbatim: link.message.type)
                    .font(Theme.meta)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 3))
                Spacer(minLength: 0)
                Text(link.stateTitle)
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityIdentifier("websocket-graphql-state")
            }
            HStack(spacing: 5) {
                Text(verbatim: "ID \(link.message.displayID)")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .help("GraphQL operation ID \(link.message.displayID)")
                    .accessibilityIdentifier("websocket-graphql-id")
                Spacer(minLength: 0)
                if let lifetime = link.lifetime, let position = lifetime.messages.firstIndex(of: sequence) {
                    if sequence != lifetime.start {
                        Button("Start #\(lifetime.start)") { reveal(lifetime.start) }
                            .help("Show subscription start")
                            .accessibilityIdentifier("websocket-graphql-start")
                    }
                    Button { reveal(lifetime.messages[position - 1]) } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(position == 0)
                    .help("Previous linked message")
                    .accessibilityLabel("Previous linked message")
                    .accessibilityIdentifier("websocket-graphql-previous")
                    Text("\(position + 1) of \(lifetime.messages.count)")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize()
                        .help("Position among retained messages in this operation")
                    Button { reveal(lifetime.messages[position + 1]) } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(position == lifetime.messages.count - 1)
                    .help("Next linked message")
                    .accessibilityLabel("Next linked message")
                    .accessibilityIdentifier("websocket-graphql-next")
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(Theme.control)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.chrome)
        .hairline()
    }
}

private struct WebSocketMessageDetail: View {
    let event: WebSocketEvent
    let width: CGFloat
    let traceValue: ((String) -> Void)?
    let graphQL: GraphQLWebSocketIndex.Link?
    let revealGraphQLMessage: (Int) -> Void
    @State private var formatted: WebSocketMessageDisplay?

    var body: some View {
        let columns = event.kind == .binary ? (width >= 570 ? 16 : width >= 320 ? 8 : 4) : 0
        let flags = WebSocketMessageDisplay.flags(event)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Message #\(event.sequence)")
                    .font(Theme.control.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text(formatted?.format ?? (event.kind == .binary ? "Hex" : "Text"))
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(Theme.chrome)
            .hairline()
            if let graphQL {
                GraphQLWebSocketLinks(sequence: event.sequence, link: graphQL, reveal: revealGraphQLMessage)
            }
            if !flags.isEmpty {
                let sizes = "Retained \(event.payloadBytes.formatted()) of \((event.byteCount ?? 0).formatted()) bytes"
                let notes = flags.map { flag in
                    if flag == "Truncated" { return sizes }
                    if flag == "Edited", let before = event.originalByteCount, let after = event.byteCount {
                        return "Edited · \(before) → \(after) bytes"
                    }
                    return flag
                }
                let title = notes.joined(separator: " · ")
                Text(title)
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .help(title)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .accessibilityIdentifier("websocket-message-notes")
            }
            if event.payload?.isEmpty != false {
                Text(event.payload == nil ? "Payload unavailable" : "Empty message")
                    .font(Theme.control)
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let formatted {
                SelectablePayload(payload: formatted.payload, label: "WebSocket message payload", traceValue: traceValue)
                    .padding(.horizontal, 2)
                    .accessibilityIdentifier("websocket-payload")
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Formatting message")
            }
        }
        .background(Theme.inspector)
        .task(id: columns) {
            let display = await offMain { [event] in WebSocketMessageDisplay(event: event, binaryColumns: columns) }
            guard !Task.isCancelled else { return }
            formatted = display
        }
    }
}

struct WebSocketMessageDisplay: Sendable {
    let payload: FormattedPayload
    let format: String

    init(event: WebSocketEvent, binaryColumns: Int) {
        let data = event.payload ?? Data()
        if event.kind == .binary {
            payload = FormattedPayload(string: Self.hexDump(data, columns: max(1, binaryColumns)))
            format = "Hex"
        } else {
            let text = event.retainedText()
            if !event.isTruncated, let json = JSONFormatter.format(text, outputLimit: 1 << 18) {
                payload = json.forDisplay()
                format = "JSON"
            } else {
                payload = FormattedPayload(string: FormattedPayload.visibleText(text, multiline: true)).forDisplay()
                format = "Text"
            }
        }
    }

    static func elapsed(_ time: Double, since opened: Double) -> String {
        let seconds = time - opened
        return seconds.isFinite ? String(format: "%+.3f s", seconds) : "-"
    }

    static func clockTime(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .standard)
    }

    static func preview(_ event: WebSocketEvent) -> String {
        guard let data = event.payload, !data.isEmpty else { return "-" }
        if event.kind == .binary {
            return HexLayout.hex(data.prefix(16), gap: false) + (data.count > 16 ? " …" : "")
        }
        let snippet = event.retainedText(limit: 128)
        return FormattedPayload.visibleText(snippet) + (data.count > 128 ? "…" : "")
    }

    static func flags(_ event: WebSocketEvent) -> [String] {
        var flags = [String]()
        if event.dropped == true { flags.append("Dropped") }
        if event.edited == true { flags.append("Edited") }
        if event.injected == true { flags.append("Injected") }
        if event.isTruncated { flags.append("Truncated") }
        return flags
    }

    private static func hexDump(_ data: Data, columns: Int) -> String {
        stride(from: data.startIndex, to: data.endIndex, by: columns).map { start in
            let bytes = data[start..<min(start + columns, data.endIndex)]
            let offset = HexLayout.offset(start - data.startIndex, width: 4)
            let hex = HexLayout.hex(bytes)
            let width = columns * 3 - 1 + (columns > 8 ? 1 : 0)
            let padding = String(repeating: " ", count: max(0, width - hex.count))
            return "\(offset)  \(hex)\(padding)  \(HexLayout.ascii(bytes))"
        }.joined(separator: "\n")
    }
}
