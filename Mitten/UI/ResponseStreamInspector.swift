import SwiftUI

struct ResponseStreamInspector: View {
    let format: StreamFormat
    let history: StreamHistory?
    let message: MessageSnapshot
    let flowID: String
    let pending: Bool
    let error: String?
    let spool: BodySpool?
    var diskBodyIsCurrent: (BodyRequest) -> Bool = { _ in true }

    @State private var loaded: Loaded?
    @State private var failedSource: Source?
    @State private var following = false
    @State private var readingAnchor: ScrollItem?

    private enum ScrollItem: Hashable {
        case summary, record(Int), tail, end
    }

    private enum Source: Equatable, Sendable {
        case window(StreamHistory)
        case preview(BodyPreview, whole: Bool)
        case disk(BodyRequest, spool: String, preview: BodyPreview?)
        case tail(BodyRequest, spool: String, history: StreamHistory)
        case unavailable
    }

    private struct Loaded: Equatable, Sendable {
        let source: Source
        var transcript: StreamTranscript
        var label: String
        var notice: String? = nil
        var recoveredEnd = false
        var updating = false
    }

    private var source: Source {
        if !pending, let preview = message.body, preview.kind == .text,
           preview.truncated != true, message.stored?.complete != false,
           history?.terminalByteCount.map({ preview.size == $0 }) ?? true {
            return .preview(preview, whole: error == nil && message.harBody == nil)
        }
        if !pending, let history, history.canReadTail(stored: message.stored),
           let spool, let request = BodyRequest(flowID: flowID, side: .response, message: message) {
            return .tail(request, spool: spool.id, history: history)
        }
        if let history, !history.data.isEmpty { return .window(history) }
        if !pending, let spool, message.stored?.opaqueDelivery != true,
           let request = BodyRequest(flowID: flowID, side: .response, message: message) {
            return .disk(request, spool: spool.id, preview: message.retainedPreview)
        }
        if let preview = message.retainedPreview, preview.kind == .text {
            return .preview(preview, whole: false)
        }
        return .unavailable
    }

    private var current: Loaded? {
        guard let loaded else { return nil }
        if loaded.source == source { return loaded }
        guard case .window(let old) = loaded.source, case .window(let recent) = source,
              let retained = loaded.transcript.retainedOverlap(from: old, to: recent) else { return nil }
        // Keep only the records still retained while the new window is parsed. Preserve the old
        // source identity so Follow moves once the new result actually arrives.
        var visible = loaded
        visible.transcript = retained
        visible.label = "Recent stream · \(BodyText.size(recent.data.count))"
        visible.notice = Self.windowNotice(recent)
        visible.updating = true
        return visible
    }

    private func terminalNotice(for current: Loaded?) -> String? {
        guard !pending, let history, current?.recoveredEnd != true else { return nil }
        if let end = history.expectedEnd(stored: message.stored) {
            if end > history.end {
                return "\((end - history.end).formatted()) trailing stream bytes were missed by the live window."
            }
            return nil
        }
        return "Final byte count unavailable. Later stream bytes may be missing."
    }

    var body: some View {
        let current = self.current
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    Text(format.title).fixedSize()
                    Text(format == .sse ? "SSE" : "NDJSON").fixedSize()
                }
                .font(Theme.control.weight(.semibold))
                .accessibilityLabel(format.title)
                .help(format.title)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Label(pending ? "Receiving" : error == nil ? "Ended" : "Interrupted",
                      systemImage: pending ? "waveform.path" : error == nil ? "checkmark.circle" : "exclamationmark.circle")
                    .font(Theme.meta)
                    .foregroundStyle(pending ? Theme.liveInk : error == nil ? Theme.secondary : Theme.failure)
                    .fixedSize()
                    .accessibilityIdentifier("response-stream-state")
                if pending {
                    Toggle(isOn: $following) { Label("Follow", systemImage: "arrow.down.to.line") }
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .fixedSize()
                        .help("Scroll to the newest stream data. Scrolling manually stops following.")
                        .accessibilityIdentifier("response-stream-follow")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.chrome)
            .hairline()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 0) {
                            if let error { notice(error, failure: true) }
                            if history?.released == true { notice("Recent stream bytes released from memory.") }
                            if let terminalNotice = terminalNotice(for: current) { notice(terminalNotice) }
                            if let current {
                                streamSummary(current)
                            } else if source == .unavailable {
                                notice(pending ? "Waiting for stream bytes…" :
                                        history?.terminalByteCount == 0 ? "Empty stream." : "No stream text retained.")
                            } else if failedSource == source {
                                notice("Stream text could not be read.", failure: true)
                            } else {
                                notice("Reading stream…")
                            }
                        }
                        .id(ScrollItem.summary)
                        if let current {
                            ForEach(current.transcript.records) { record in
                                recordView(record).id(ScrollItem.record(record.id))
                            }
                            if let tail = current.transcript.partialTail {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(format == .sse ? "Undispatched tail" : "Unterminated line")
                                        .font(Theme.meta.weight(.medium))
                                        .foregroundStyle(Theme.secondary)
                                    payload(tail)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.controlFill.opacity(0.35))
                                .accessibilityIdentifier("response-stream-tail")
                                .id(ScrollItem.tail)
                            }
                        }
                        Color.clear.frame(height: 1)
                            .accessibilityHidden(true)
                            .id(ScrollItem.end)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .scrollTargetLayout()
                }
                .scrollPosition(id: $readingAnchor, anchor: .top)
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting || phase == .tracking { following = false }
                }
                .onChange(of: current?.transcript.records.first?.id) { _, first in
                    // When the actual reading row was evicted, the oldest surviving record is
                    // the nearest available content. Never scroll an existing reading row away.
                    guard !following, let first, case .record(let anchor)? = readingAnchor, anchor < first else { return }
                    readingAnchor = .record(first)
                }
                .task(id: following ? current?.source : nil) {
                    guard following, current != nil else { return }
                    // Let the scroll targets from the new parse mount before revealing the tail.
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                    guard !Task.isCancelled, following else { return }
                    proxy.scrollTo(ScrollItem.end, anchor: .bottom)
                }
            }
            .accessibilityIdentifier("response-stream-records")
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .task(id: source) {
            let source = self.source
            let format = self.format
            failedSource = nil
            let result: Loaded?
            switch source {
            case .window(let history):
                result = await offMain { Self.windowResult(history, source: source) }
            case .preview(let preview, let whole):
                result = await offMain {
                    Self.textResult(preview.text ?? "", whole: whole, source: source, format: format,
                                    label: whole ? "Complete response text" : "Retained body preview")
                }
            case .tail(let request, _, let history):
                guard let spool else { return }
                do {
                    result = try await offMain {
                        let tail = try StreamTranscript.VerifiedTail.read(request, from: spool)
                        let offsetNote = tail.offset > 0 ? "\(tail.offset.formatted()) earlier bytes omitted." : nil
                        return Loaded(source: source, transcript: StreamTranscript.parse(format: format, data: tail.data, offset: tail.offset),
                                      label: "Verified stored stream · \(BodyText.size(tail.data.count))",
                                      notice: offsetNote, recoveredEnd: true)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if history.data.isEmpty { result = nil }
                    else { result = await offMain { Self.windowResult(history, source: source) } }
                }
            case .disk(let request, _, let preview):
                guard let spool else { return }
                do {
                    let body = try await BodyLoader.loadDetached(request, spool)
                    guard !Task.isCancelled, diskBodyIsCurrent(request) else { return }
                    if let text = body.searchText {
                        result = await offMain {
                            Self.textResult(text, whole: body.isWhole && request.harBody == nil,
                                            source: source, format: format,
                                            label: request.harBody == nil ? "Stored response text" : "HAR response representation")
                        }
                    } else if let text = preview?.text {
                        result = await offMain {
                            Self.textResult(text, whole: false, source: source, format: format, label: "Retained body preview")
                        }
                    } else {
                        result = nil
                    }
                } catch {
                    guard !Task.isCancelled, diskBodyIsCurrent(request) else { return }
                    if let text = preview?.text {
                        result = await offMain {
                            Self.textResult(text, whole: false, source: source, format: format, label: "Retained body preview")
                        }
                    } else {
                        result = nil
                    }
                }
            case .unavailable:
                result = nil
            }
            guard !Task.isCancelled else { return }
            switch source {
            case .disk(let request, _, _), .tail(let request, _, _):
                guard diskBodyIsCurrent(request) else { return }
            default: break
            }
            loaded = result
            if result == nil, source != .unavailable { failedSource = source }
        }
    }

    private nonisolated static func windowResult(_ history: StreamHistory, source: Source) -> Loaded {
        Loaded(source: source,
               transcript: StreamTranscript.parse(format: history.format, data: history.data, offset: history.offset),
               label: "Recent stream · \(BodyText.size(history.data.count))", notice: windowNotice(history))
    }

    private nonisolated static func windowNotice(_ history: StreamHistory) -> String? {
        let notes = [
            history.offset > 0 ? "\(history.offset.formatted()) earlier bytes outside this window." : nil,
            history.skippedUpdates ? "Some earlier stream updates were missed." : nil
        ].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private nonisolated static func textResult(_ text: String, whole: Bool, source: Source, format: StreamFormat,
                                   label: String) -> Loaded {
        let data = Data(text.utf8.prefix(StreamTranscript.bodyLimit))
        let complete = whole && data.count == text.utf8.count
        return Loaded(source: source, transcript: StreamTranscript.parse(format: format, data: data),
                      label: label, notice: complete ? nil : "Showing available initial text up to \(BodyText.size(StreamTranscript.bodyLimit)).", recoveredEnd: complete)
    }

    private func streamSummary(_ value: Loaded) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(value.label)
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .help(value.label)
                Spacer(minLength: 0)
                Text(value.updating ? "Updating…" : "\(value.transcript.records.count.formatted()) records")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize()
            }
            if value.transcript.records.isEmpty, value.transcript.partialTail == nil {
                Text("No complete records in this window")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
            }
            if let notice = value.notice {
                Text(notice)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
            }
            if value.transcript.missingPrefix {
                Text(format == .sse ? "Records start at a confirmed boundary. Earlier event IDs may be unknown." :
                        "Records start at a confirmed line boundary.")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
            }
            if value.transcript.omittedRecords > 0 {
                Text("\(value.transcript.omittedRecords.formatted()) earlier records omitted from this view.")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .hairline()
        .accessibilityIdentifier("response-stream-summary")
    }

    private func recordView(_ record: StreamTranscript.Record) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch record.kind {
            case .event:
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(FormattedPayload.visibleText(record.event ?? "message"), systemImage: "waveform.path")
                        .font(Theme.meta.weight(.semibold))
                        .foregroundStyle(Theme.blue)
                        .textSelection(.enabled)
                        .accessibilityLabel("Event: \(FormattedPayload.visibleText(record.event ?? "message"))")
                    if let id = record.eventID { metadata("ID", id.isEmpty ? "(empty)" : id) }
                    Spacer(minLength: 0)
                }
            case .fields:
                Text("SSE fields · no event dispatched")
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.secondary)
                if let name = record.event { metadata("Type", name) }
            case .comment:
                Text("SSE comment")
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.secondary)
            case .json:
                Text("JSON record")
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.blue)
            case .invalidJSON:
                Label("Invalid JSON line", systemImage: "exclamationmark.circle")
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.failure)
            case .jsonLimit:
                Text("JSON inspection limit reached")
                    .font(Theme.meta.weight(.medium))
                    .foregroundStyle(Theme.secondary)
            }
            if record.kind != .event, let id = record.eventID { metadata("ID", id.isEmpty ? "(empty)" : id) }
            if let retry = record.retry { metadata("Retry", retry + " ms") }
            ForEach(Array(record.comments.enumerated()), id: \.offset) { _, comment in metadata("Comment", comment) }
            if record.invalidUTF8 {
                Text("Invalid UTF-8 · replacement characters displayed")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.failure)
            }
            if let text = record.text { payload(text.isEmpty ? "(empty data)" : text) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hairline()
        .accessibilityElement(children: .contain)
    }

    private func metadata(_ label: String, _ value: String) -> some View {
        Text(label + "  " + FormattedPayload.visibleText(value))
            .font(Theme.meta)
            .foregroundStyle(Theme.secondary)
            .textSelection(.enabled)
    }

    private func payload(_ text: String) -> some View {
        Text(verbatim: FormattedPayload.visibleText(text, multiline: true))
            .font(Theme.mono)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func notice(_ text: String, failure: Bool = false) -> some View {
        Text(text)
            .font(Theme.meta)
            .foregroundStyle(failure ? Theme.failure : Theme.secondary)
            .textSelection(.enabled)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
