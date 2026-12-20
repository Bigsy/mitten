import AppKit
import SwiftUI

struct MessagePane: View {
    enum Tab: String {
        case headers, body, raw, hex, image, formData, stream

        var title: String {
            switch self {
            case .headers: "Headers"
            case .body: "Body"
            case .raw: "Raw"
            case .hex: "Hex"
            case .image: "Image"
            case .formData: "Form Data"
            case .stream: "Stream"
            }
        }
    }

    let title: String
    var flowID = ""
    var side = StoredRecord.Side.response
    let message: MessageSnapshot
    let pending: Bool
    var showingContent = true
    var presentationID: String?
    var fieldSearchIsCurrent: () -> Bool = { true }
    var bodyIsCurrent: () -> Bool = { true }
    var diskBodyIsCurrent: (BodyRequest) -> Bool = { _ in true }
    var observeReadInvalidation: ((@escaping () -> Void) -> UUID)?
    var removeReadObserver: ((UUID) -> Void)?
    var compactHeader = false
    @Binding var preferredTab: Tab
    var showParcelClue = false
    var multipartType: MultipartForm.RequestType?
    var multipartCanWait = false
    var multipartIsCurrent: (MultipartPane.Job) -> Bool = { _ in true }
    /// This side's body is still arriving: its stream preview may grow.
    var arriving = false
    var completeBodies = CompleteBodies.none
    var bodies: BodySpool?
    var save: (() -> Void)?
    var saving = false
    var error: String?
    var searchMatch: String?
    var bodySearchTerms: [String] = []
    var traceValue: ((String) -> Void)?
    var traceDestination: ValueTraceDestination?
    var streamInspection = false
    var streamHistory: StreamHistory?
    var streamSelectionRevision: UUID?
    var streamReadIsCurrent: (BodyRequest) -> Bool = { _ in true }
    @State private var overrodeStreamDetails = false
    @State private var overrodeParcelClue = false
    @State private var dismissedSearch: SearchContext?
    @State private var dismissedTrace: UUID?
    @State private var rawMatch: (job: RawMatchJob, range: NSRange)?
    @State private var formatted: Formatted?
    /// The complete body, read from the spool only while the Body view shows.
    @State private var complete = BodyPane()
    @State private var storedText: (key: ReadKey, available: Bool)?
    /// The kept wire bytes, paged from the spool only while the Hex view shows.
    @State private var hex = HexPager()
    /// The decoded image, read only while the Image view shows.
    @State private var image = ImagePane()
    @State private var multipart = MultipartPane()
    @State private var copyProblem: String?
    @State private var findingField = false
    @State private var fieldName = ""
    @State private var submittedField: JSONFieldSearch.Name?
    @State private var fieldSearch = JSONFieldSearch()
    @State private var restoreFindFocus = 0
    @State private var readObserver: UUID?
    @FocusState private var fieldFocused: Bool

    private var tab: Tab {
        if let traceTab { return tabs.display(traceTab) }
        if searchTerm != nil, dismissedSearch != searchContext, tabs.raw { return .raw }
        if showParcelClue && !overrodeParcelClue { return .body }
        #if DEBUG
        if tabs.stream, !overrodeStreamDetails, PreviewFlags.launch.contains("--stream-details") { return .stream }
        #endif
        return tabs.display(preferredTab)
    }

    private var traceTab: Tab? {
        guard showingContent, let traceDestination, dismissedTrace != traceDestination.revision else { return nil }
        switch (side, traceDestination.location) {
        case (.request, .requestHeader), (.response, .responseHeader): return .headers
        case (.request, .requestBody), (.response, .responseBody): return .raw
        default: return nil
        }
    }

    private var searchContext: SearchContext {
        SearchContext(flow: flowID, presentation: presentationID, terms: bodySearchTerms)
    }

    private var searchTerm: String? {
        guard showingContent, let searchMatch, !searchMatch.isEmpty else { return nil }
        return searchMatch
    }

    /// The text request available to either text tab, independent of the selected tab.
    private var textReadKey: ReadKey {
        let readable = message.stored?.opaqueDelivery != true
        // Full-body search can prefer the verified stored text even when the preview looks whole.
        let request = (searchTerm != nil || traceTab == .raw) && readable ? BodyRequest(flowID: flowID, side: side, message: message)
            : BodyPane.request(flowID: flowID, side: side, message: message, showingBody: readable)
        return ReadKey(request: request, spool: bodies?.id)
    }

    private var readKey: ReadKey {
        showingText ? textReadKey : ReadKey(request: nil, spool: bodies?.id)
    }

    private var hexKey: ReadKey {
        ReadKey(request: HexPager.request(flowID: flowID, side: side, message: message, showing: tab == .hex),
                spool: bodies?.id)
    }

    private var imageKey: ReadKey {
        ReadKey(request: ImageLoader.request(flowID: flowID, side: side, message: message, showing: tab == .image),
                spool: bodies?.id)
    }

    /// The body's media type, as its reads see it: the headers, the stream preview, the stored record, the preview.
    private var mime: String { JSONFieldAvailability.mime(of: message) }

    private var streamFormat: StreamFormat? {
        guard streamInspection, side == .response else { return nil }
        return streamHistory?.format ?? StreamFormat.of(message)
    }

    private var tabs: Tabs {
        let key = textReadKey
        let revealedStoredText = (searchTerm != nil || traceTab == .raw) && key.request != nil
        let knownText = storedText?.key == key ? storedText?.available : nil
        return Tabs(mime: message.harBody == .text ? "text/plain" : mime, shown: shownBody, stored: message.stored,
                    spool: bodies != nil, formData: side == .request && multipartType?.matches == true,
                    storedText: knownText ?? (revealedStoredText ? true : nil), stream: streamFormat != nil)
    }

    private var multipartAvailability: MultipartForm.Availability? {
        guard showingContent, tab == .formData, let type = multipartType else { return nil }
        return type.availability(flowID: flowID, message: message, canWait: multipartCanWait, hasSpool: bodies != nil,
                                 storageUnavailable: completeBodies == .unavailable)
    }

    private var multipartJob: MultipartPane.Job? {
        guard case .ready(let input) = multipartAvailability, let spool = bodies?.id else { return nil }
        return MultipartPane.Job(presentation: presentationID, spool: spool, input: input)
    }

    private func select(_ tab: Tab) {
        overrodeStreamDetails = true
        if showParcelClue { overrodeParcelClue = true }
        if !bodySearchTerms.isEmpty || searchTerm != nil { dismissedSearch = searchContext }
        if traceTab != nil { dismissedTrace = traceDestination?.revision }
        preferredTab = tab
    }

    private var showingText: Bool { tab == .body || tab == .raw }

    /// The stream preview, while the body has nothing better to show: before the side's event, or when
    /// that event says only "unavailable" (the engine holds no streamed body).
    private var streaming: BodyPreview? {
        message.effectiveStreamPreview
    }

    /// A body that has a preview or a complete body to show.
    private var shownBody: BodyPreview? {
        message.retainedPreview ?? (message.stored.map { _ in BodyPreview(kind: .unavailable) })
    }

    /// The complete body, only while it is the one this view's read key asks for: a result for an
    /// earlier request is never shown, even before the read-change callback has run.
    private var currentText: BodyText? { complete.isShowing(readKey.request, in: readKey.spool) ? complete.text : nil }

    /// What the Body view formats: the complete body once read, otherwise the preview shown.
    private var formattingKey: FormattingKey {
        let showing = showingText
        let raw = tab == .raw
        return FormattingKey(body: showing ? shownBody : nil,
                             complete: showing && currentText != nil ? complete.revision : nil,
                             raw: raw, revealRaw: raw && (searchTerm != nil || traceTab == .raw), mime: mime)
    }

    /// The formatted text for what the view shows now. Only the hand-over from a preview to its complete
    /// body keeps the preview's text while the complete one formats; anything else waits for its own.
    private var visiblePayload: Formatted? {
        guard let formatted else { return nil }
        let key = formattingKey
        if formatted.key == key { return formatted }
        if key.complete != nil, formatted.key.complete == nil, formatted.key.body == key.body,
           formatted.key.raw == key.raw, formatted.key.revealRaw == key.revealRaw, formatted.key.mime == key.mime {
            return formatted
        }
        return nil
    }

    private var offersFieldSearch: Bool { showingContent && side == .response && tab == .body }

    private var fieldAvailability: JSONFieldAvailability {
        let state = complete.isShowing(readKey.request, in: readKey.spool) ? complete.state : .idle
        let reading = readKey.request != nil && readKey.spool != nil
        return JSONFieldAvailability.resolve(message: message, arriving: arriving, reading: reading, state: state)
    }

    private var fieldJob: JSONFieldSearch.Job? {
        guard offersFieldSearch, findingField, let submittedField, fieldAvailability == .whole,
              let formatted, formatted.key == formattingKey, formatted.jsonProblem == nil else { return nil }
        return JSONFieldSearch.Job(flow: flowID, presentation: presentationID, revision: formatted.revision, name: submittedField)
    }

    private var fieldMatch: JSONFieldSearch.Selection? { fieldSearch.selection(for: fieldJob) }

    private var rawMatchJob: RawMatchJob? {
        guard let term = searchTerm, let formatted, formatted.rawSearchInput != nil,
              formatted.key == formattingKey else { return nil }
        let key = readKey
        if let request = key.request, let spool = key.spool {
            guard complete.isShowing(request, in: spool), complete.state != .loading else { return nil }
        }
        return RawMatchJob(context: searchContext, term: term, revision: formatted.revision)
    }

    private var highlight: NSRange? {
        if let rawMatch, rawMatch.job == rawMatchJob { return rawMatch.range }
        return fieldMatch?.match?.range
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let tab = self.tab
            let tabs = self.tabs
            if showParcelClue {
                Label("Packing slip · requested quantity", systemImage: "shippingbox")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.16))
            }
            let tabPadding: CGFloat = compactHeader ? 5 : 9
            Group {
                if compactHeader && tabs.stream {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            paneTitle
                            Spacer(minLength: 4)
                            headerActions(tab: tab)
                        }
                        tabTrack(tabs: tabs, tab: tab, padding: tabPadding)
                    }
                } else {
                    HStack(spacing: compactHeader ? 4 : 8) {
                        paneTitle
                        tabTrack(tabs: tabs, tab: tab, padding: tabPadding)
                        Spacer(minLength: 4)
                        headerActions(tab: tab)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .hairline()

            if offersFieldSearch && findingField { fieldBar }

            if tab == .headers {
                if let headers = message.headers, !headers.isEmpty || message.trailers?.isEmpty == false {
                    SelectablePayload(payload: Self.headerPayload(headers, truncated: message.headersTruncated == true,
                                                                  trailers: message.trailers ?? [],
                                                                  trailersTruncated: message.trailersTruncated == true),
                                      label: message.trailers?.isEmpty == false ? "\(title) headers and trailers" : "\(title) headers",
                                      traceValue: traceValue)
                } else {
                    note(error ?? (pending ? "\(title) headers pending" : "No \(title.lowercased()) headers"))
                }
            } else if tab == .stream, let format = streamFormat {
                ResponseStreamInspector(format: format, history: streamHistory, message: message, flowID: flowID,
                                        pending: pending, error: error, spool: bodies,
                                        diskBodyIsCurrent: streamReadIsCurrent)
                    .id("\(presentationID ?? "")/\(flowID)/\(format.rawValue)/\(streamSelectionRevision?.uuidString ?? "")")
            } else if tab == .formData {
                multipartContent
            } else if let error, message.harBody == nil,
                      shownBody == nil || (shownBody?.kind == .unavailable && message.stored?.onDisk != true) {
                SelectablePayload(payload: FormattedPayload(string: FormattedPayload.visibleText(error)), label: "Response error")
            } else if let body = shownBody, tab == .hex {
                hexContent(body)
            } else if let body = shownBody, tab == .image {
                imageContent(body)
            } else if let body = shownBody {
                lineViews(labels(for: body))
                if let visible = visiblePayload {
                    SelectablePayload(payload: visible.payload, label: "\(title) body", revision: visible.revision,
                                      highlight: highlight, traceValue: traceValue)
                } else {
                    Spacer(minLength: 0)
                }
            } else {
                if let error { lineViews([Line(text: error, failure: true)]) }
                note(message.harBody?.note ?? (pending ? "\(title) body pending" : "Body preview unavailable"))
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: readKey, initial: true) { _, key in
            complete.show(key.request, in: bodies, isCurrent: { key.request.map(diskBodyIsCurrent) ?? true })
        }
        .onChange(of: complete.revision) {
            // Keep the result for this request if falling back to Headers stops the read.
            let key = textReadKey
            guard let request = key.request, complete.isShowing(request, in: key.spool) else { return }
            if case .loaded(let text) = complete.state { storedText = (key, text.text != nil) }
        }
        .onChange(of: hexKey, initial: true) { _, key in
            hex.show(key.request, in: bodies, isCurrent: { key.request.map(diskBodyIsCurrent) ?? true })
        }
        .onChange(of: imageKey, initial: true) { _, key in
            image.show(key.request, in: bodies, isCurrent: { key.request.map(diskBodyIsCurrent) ?? true })
        }
        .onChange(of: bodyIsCurrent()) { _, current in
            if !current { stopReads() }
        }
        .onChange(of: multipartJob, initial: true) { _, job in
            multipart.show(job, in: bodies, isCurrent: { job.map(multipartIsCurrent) ?? false })
        }
        .onChange(of: flowID) {
            copyProblem = nil
        }
        .onChange(of: searchContext) { dismissedSearch = nil }
        .onChange(of: showParcelClue) { if !showParcelClue { overrodeParcelClue = false } }
        .onChange(of: hex.revision) { copyProblem = nil }
        .onChange(of: offersFieldSearch) { if !offersFieldSearch { closeFieldSearch(restoreFocus: false) } }
        .onChange(of: fieldJob, initial: true) { _, job in
            showFieldSearch(job)
        }
        .onAppear {
            if readObserver == nil { readObserver = observeReadInvalidation? { stopReads() } }
        }
        .onDisappear {
            if let readObserver { removeReadObserver?(readObserver) }
            readObserver = nil
            stopReads()
        }
        .task(id: formattingKey) {
            let key = formattingKey
            guard showingText else {
                formatted = nil
                return
            }
            let loaded = key.complete != nil ? currentText : nil
            let snapshot = message
            let result: Formatted? = await offMain {
                let usesSearchPreview = key.revealRaw && loaded.map { FullBodySearch.prefersPreview(for: snapshot, over: $0) } == true
                let text: String
                let whole: Bool
                if let loaded, !usesSearchPreview {
                    guard let decoded = loaded.text else { return nil }
                    text = decoded
                    whole = loaded.isWhole
                } else {
                    guard let body = key.body, body.kind == .text else { return nil }
                    text = body.text ?? ""
                    whole = body.truncated != true
                }
                let result = FormattedPayload.inspect(text: text, whole: whole, raw: key.raw, mime: key.mime)
                return Formatted(key: key, payload: result.payload.forDisplay(), jsonProblem: result.jsonProblem,
                                 rawSearchInput: key.revealRaw ? text : nil, usesSearchPreview: usesSearchPreview)
            }
            if !Task.isCancelled, bodyIsCurrent() {
                formatted = result
            }
        }
        .task(id: rawMatchJob) {
            guard !Task.isCancelled else { return }
            guard let job = rawMatchJob, let formatted, let text = formatted.rawSearchInput else {
                rawMatch = nil
                return
            }
            let payload = formatted.payload
            let range = await offMain { payload.firstRawMatch(of: job.term, in: text) }
            if !Task.isCancelled, bodyIsCurrent() {
                rawMatch = range.map { (job, $0) }
            }
        }
    }

    private var paneTitle: some View {
        Text(title)
            .font(Theme.control.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(title)
    }

    private func tabTrack(tabs: Tabs, tab: Tab, padding: CGFloat) -> some View {
        SegmentTrack {
            modeButton(.headers, selected: tab, label: "\(title) Headers", padding: padding)
            modeButton(.body, selected: tab, label: "\(title) Body", padding: padding)
            if tabs.raw {
                modeButton(.raw, selected: tab, label: "Raw \(title.lowercased()) body", padding: padding)
            }
            if tabs.hex {
                modeButton(.hex, selected: tab, label: "Hex view of the \(title.lowercased()) body", padding: padding)
            }
            if tabs.formData {
                MultipartModeButton(selected: tab == .formData, horizontalPadding: padding) { select(.formData) }
            }
            if tabs.image {
                modeButton(.image, selected: tab, label: "Image view of the \(title.lowercased()) body", padding: padding)
            }
            if tabs.stream {
                modeButton(.stream, selected: tab, label: "Response stream", padding: padding)
                    .accessibilityIdentifier("response-stream-tab")
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func headerActions(tab: Tab) -> some View {
        if tab != .headers, tab != .stream, let mime = message.body?.mime {
            // A tag cut to a few letters says nothing; it gives way whole when the pane is narrow.
            ViewThatFits(in: .horizontal) {
                Text(mime)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Theme.controlFill.opacity(0.7), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .fixedSize()
                    .help(mime)
                Color.clear.frame(width: 0, height: 18)
            }
            .layoutPriority(-1)
        }
        if tab != .headers, tab != .stream, let save, message.stored?.onDisk == true {
            Button(action: save) { Image(systemName: "square.and.arrow.down") }
                .buttonStyle(FlatIconButtonStyle())
                .disabled(saving)
                .help(saving ? "Another body is being saved" : "Save Body…")
                .accessibilityLabel("Save \(title.lowercased()) body")
        }
        if offersFieldSearch {
            FindFieldOpener(focusRequest: restoreFindFocus, open: openFieldSearch)
                .frame(width: 26, height: 24)
        }
    }

    private func stopReads() {
        fieldSearch.show(nil)
        complete.show(nil, in: nil)
        hex.show(nil, in: nil)
        image.show(nil, in: nil)
        multipart.show(nil, in: nil)
        formatted = nil
        rawMatch = nil
    }

    @ViewBuilder
    private var multipartContent: some View {
        if let availability = multipartAvailability {
            let state = multipart.result(for: multipartJob)
            let status = availability.status ?? {
                switch state {
                case .loading: "Reading request form data…"
                case .failed(let reason): reason
                case .loaded(let parts): parts.count == 1 ? "1 form part" : "\(parts.count.formatted()) form parts"
                }
            }()
            Group {
                if case .loaded(let parts) = state, availability.status == nil {
                    MultipartPartsView(parts: parts)
                } else {
                    note(status)
                        .accessibilityIdentifier("request-form-data-status")
                }
            }
            .onChange(of: status, initial: true) {
                AccessibilityNotification.Announcement(status).post()
            }
        }
    }

    private var fieldBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                TextField("Field name", text: $fieldName)
                    .font(Theme.control)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .accessibilityLabel("Field name")
                    .accessibilityIdentifier("json-field-name")
                    .onSubmit { submitField(backward: NSApp.currentEvent?.modifierFlags.contains(.shift) == true) }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.subtracting(.shift).isEmpty else { return .ignored }
                        submitField(backward: press.modifiers.contains(.shift))
                        return .handled
                    }
                fieldButton("Previous", icon: "chevron.up") { fieldSearch.step(-1, for: fieldJob) }
                    .disabled((fieldMatch?.shown ?? 0) < 2)
                fieldButton("Next", icon: "chevron.down") { fieldSearch.step(1, for: fieldJob) }
                    .disabled((fieldMatch?.shown ?? 0) < 2)
                fieldButton("Close Find JSON Field", icon: "xmark") { closeFieldSearch(restoreFocus: true) }
            }
            if let selection = fieldMatch, let match = selection.match {
                HStack(spacing: 6) {
                    let path = match.path
                    Text(verbatim: path)
                        .font(Theme.mono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                        .accessibilityLabel("JSON field path")
                        .accessibilityValue(Text(verbatim: path))
                        .accessibilityIdentifier("json-field-path")
                    Spacer(minLength: 2)
                    let position = selection.index + 1
                    let limited = selection.count > selection.shown
                    let total = selection.count.formatted()
                    let count = limited ? "\(position) / first \(selection.shown) of \(total)" : "Match \(position) of \(total)"
                    let explanation = limited
                        ? "Match \(position) of the first \(selection.shown). \(total) matches total. Line \(match.line)."
                        : "\(count) · Line \(match.line)"
                    fieldStatusText("\(count) · Line \(match.line)")
                        .fixedSize()
                        .help(explanation)
                        .accessibilityLabel(explanation)
                }
            } else if let status = fieldStatus {
                fieldStatusText(status).lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .onAppear {
            DispatchQueue.main.async {
                guard findingField, offersFieldSearch else { return }
                fieldFocused = true
            }
        }
        .onExitCommand { closeFieldSearch(restoreFocus: true) }
        .hairline()
    }

    private func fieldStatusText(_ status: String) -> some View {
        Text(status)
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .accessibilityIdentifier("json-field-status")
    }

    private func fieldButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(FlatIconButtonStyle())
            .modifier(ButtonKeyboardFocus(action: action))
            .help(title)
            .accessibilityLabel(title)
    }

    private var fieldStatus: String? {
        let availability = fieldAvailability
        guard availability == .whole else { return availability.label }
        if mime == "application/edn" { return "JSON formatting is unavailable for EDN bodies" }
        guard let formatted, formatted.key == formattingKey else { return "Formatting the JSON body…" }
        if let problem = formatted.jsonProblem {
            return problem == .limit ? "JSON exceeds the inspector’s size or depth limit" : "The body is not valid JSON"
        }
        guard submittedField != nil else { return nil }
        if fieldMatch != nil { return "No matching field" }
        return fieldSearch.wasRejected(fieldJob) ? "Press Return to search the current body" : "Finding JSON field…"
    }

    private func openFieldSearch() {
        if findingField { fieldFocused = true }
        else { findingField = true }
    }

    private func closeFieldSearch(restoreFocus: Bool) {
        findingField = false
        fieldName = ""
        submittedField = nil
        fieldSearch.show(nil)
        fieldFocused = false
        if restoreFocus { restoreFindFocus += 1 }
    }

    private func submitField(backward: Bool) {
        let name = JSONFieldSearch.Name(value: fieldName)
        if name == submittedField {
            let job = fieldJob
            if fieldSearch.wasRejected(job) { showFieldSearch(job) }
            else { fieldSearch.step(backward ? -1 : 1, for: job) }
        } else {
            submittedField = name
        }
    }

    private func showFieldSearch(_ job: JSONFieldSearch.Job?) {
        fieldSearch.show(job, text: currentText?.text ?? shownBody?.text,
                         displayBreaks: formatted?.payload.breaks ?? [], isCurrent: fieldSearchIsCurrent)
    }

    private struct Line {
        let text: String
        var quiet = false
        var failure = false
        var accessibility: String? = nil
    }

    private func lineViews(_ lines: [Line]) -> some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            Text(line.text)
                .font(Theme.control)
                .foregroundStyle(line.failure ? Theme.failure : line.quiet ? Theme.tertiary : Theme.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .padding(.horizontal, 10)
                .padding(.top, index == 0 ? 5 : 3)
                .accessibilityLabel(line.accessibility.map { "\(title) \($0)" } ?? line.text)
        }
    }

    /// The Hex view: what was kept, then the table of its wire bytes, paged from the spool.
    @ViewBuilder
    private func hexContent(_ body: BodyPreview) -> some View {
        let current = hexKey.request != nil && hex.request == hexKey.request
        lineViews(hexLabels(for: body, current: current))
        if current, hex.rowCount > 0 {
            HexBodyView(pager: hex, rows: hex.rowCount, revision: hex.revision,
                        label: message.harBody == nil ? "\(title) body bytes" : "\(title) HAR representation bytes",
                        copyProblem: { copyProblem = $0 })
                .padding(.top, 4)
        } else {
            Spacer(minLength: 0)
        }
    }

    private func hexLabels(for body: BodyPreview, current: Bool) -> [Line] {
        var lines = keptLabels(for: body)
        guard hexKey.request != nil else {
            lines.append(Line(text: missing("Hex view"), quiet: true))
            return lines
        }
        if message.stored?.urlSessionDelivered != true, let encoding = message.stored?.encoding {
            lines.append(Line(text: "Wire bytes as captured, before \(encoding) decoding", quiet: true))
        }
        if ImageLoader.isImage(mime), !tabs.image {
            lines.append(Line(text: "No Image view: it needs the whole body", quiet: true))
        }
        switch current ? hex.phase : .opening {
        case .idle, .opening: lines.append(Line(text: readingBody, quiet: true))
        case .failed(let problem): lines.append(Line(text: problem, quiet: true))
        case .ready(let length): if length == 0 { lines.append(Line(text: "Empty body", quiet: true)) }
        }
        if current, let page = hex.damagedPage {
            let offset = HexLayout.offset(page * HexLayout.pageBytes)
            lines.append(Line(text: "The page at offset \(offset) failed verification and was hidden",
                              failure: true))
        }
        if current, let page = hex.unreadablePage {
            let offset = HexLayout.offset(page * HexLayout.pageBytes)
            lines.append(Line(text: "The page at offset \(offset) could not be read",
                              failure: true))
        }
        if let copyProblem { lines.append(Line(text: copyProblem, quiet: true)) }
        return lines
    }

    /// The Image view: what was kept, the image's format and size, then the image, decoded off the main thread.
    @ViewBuilder
    private func imageContent(_ body: BodyPreview) -> some View {
        let state = imageKey.request != nil && image.request == imageKey.request ? image.state : .idle
        lineViews(imageLabels(for: body, state: state))
        if case .loaded(let preview) = state {
            ImageBodyView(preview: preview, title: title)
        } else {
            Spacer(minLength: 0)
        }
    }

    private func imageLabels(for body: BodyPreview, state: ImagePane.State) -> [Line] {
        var lines = keptLabels(for: body)
        guard imageKey.request != nil else {
            lines.append(Line(text: missing("Image view"), quiet: true))
            return lines
        }
        switch state {
        case .idle, .loading: lines.append(Line(text: "Decoding the image…", quiet: true))
        case .loaded(let preview):
            lines.append(Line(text: preview.summary, accessibility: "image: \(preview.summary)"))
            if let notice = preview.pixelCompletenessNotice {
                lines.append(Line(text: notice))
            }
        case .failed(let problem):
            lines.append(Line(text: problem, accessibility: "image: \(problem)"))
            lines.append(Line(text: save == nil ? "The Hex view still shows its bytes" : "The Hex view and Save Body… still show its bytes",
                              quiet: true))
        }
        return lines
    }

    /// The error, then what the engine kept of the complete body, as the text view says it.
    private func keptLabels(for body: BodyPreview) -> [Line] {
        errorLines + storageLabels(for: body)
    }

    /// The exchange's error, first in the Body view's labels.
    private var errorLines: [Line] {
        error.map { [Line(text: $0, failure: true, accessibility: "error: \($0)")] } ?? []
    }

    /// One tab or view switch in the pane header.
    private func modeButton(_ item: Tab, selected: Tab, label: String, padding: CGFloat) -> some View {
        Button(item.title) { select(item) }
            .buttonStyle(InspectorTabStyle(selected: selected == item, horizontalPadding: padding))
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected == item ? .isSelected : [])
    }

    /// Binary by its media type, or by the preview's kind when there is none.
    private static func isBinary(mime: String, kind: BodyPreview.Kind?) -> Bool {
        mime.isEmpty ? kind == .binary : !BodyLoader.isText(mime)
    }

    private var readingBody: String {
        message.harBody == nil ? "Reading the complete body…" : "Reading the HAR representation…"
    }

    private func storageLabels(for body: BodyPreview) -> [Line] {
        if let harBody = message.harBody {
            var lines = [Line(text: harBody.note)]
            if (harBody == .text || harBody == .base64) && (message.stored?.onDisk != true || bodies == nil) {
                lines.append(Line(text: "Only the retained preview is available in this capture.", quiet: true))
            }
            return lines
        }
        var lines: [Line] = []
        if let note = completeBodies.note(for: message.stored, body: body) {
            lines.append(Line(text: note, quiet: message.stored?.complete != true, accessibility: "complete body: \(note)"))
        }
        if let delivery = message.stored?.deliveryNote { lines.append(Line(text: delivery, quiet: true)) }
        return lines
    }

    struct Tabs {
        let raw: Bool
        let hex: Bool
        let image: Bool
        let formData: Bool
        let stream: Bool

        init(mime: String, shown: BodyPreview?, stored: StoredBody?, spool: Bool, formData: Bool = false,
             storedText: Bool? = nil, stream: Bool = false) {
            self.formData = formData
            self.stream = stream
            hex = spool && stored?.onDisk == true
            let readable = hex && stored?.opaqueDelivery != true
            image = !formData && readable && stored?.complete == true && ImageLoader.isImage(mime)
            // Without a preview, a stored body with a text or unspecified type may still decode as text.
            let mightBeText = shown?.kind != .binary && shown?.kind != .empty && BodyLoader.isText(mime)
            raw = shown?.kind == .text || (readable && (storedText ?? mightBeText))
        }

        func display(_ preferred: Tab) -> Tab {
            switch preferred {
            case .headers, .body: preferred
            case .raw: raw ? preferred : .headers
            case .hex: hex ? preferred : .headers
            case .image: image ? preferred : .headers
            case .formData: formData ? preferred : .headers
            case .stream: stream ? preferred : .headers
            }
        }
    }

    /// Why there is no Hex or Image view (`views` names them): only a preview of the body is here.
    private func missing(_ views: String) -> String {
        let need = views.hasSuffix("views") ? "they need" : "it needs"
        if message.harBody != nil { return "No \(views): \(need) the stored HAR representation" }
        if let stored = message.stored {
            if !stored.onDisk { return "No \(views): \(need) the complete body" }
            if bodies == nil { return "No \(views): complete bodies are unavailable for this capture" }
            return "No \(views): \(need) the whole body"
        }
        if arriving { return "No \(views) yet: the body is still arriving" }
        switch completeBodies {
        case .none: return "No \(views): this capture keeps no complete bodies"
        case .unavailable: return "No \(views): \(need) the complete body"
        case .kept: return "No \(views): no complete body was kept for this message"
        }
    }

    /// What the Body view says about the body: the complete body's state once it is read, otherwise the
    /// preview's; a body still arriving; what the engine kept; why the complete body is not shown.
    private func labels(for body: BodyPreview) -> [Line] {
        // A transfer cut short keeps what arrived: the error goes above it.
        var lines = errorLines
        let stream = streaming != nil
        let state = complete.request == readKey.request ? complete.state : .idle
        switch state {
        case .loaded(let text):
            if let visible = visiblePayload, visible.key.revealRaw, visible.key.complete == nil || visible.usesSearchPreview {
                lines.append(Line(text: "Showing the retained text preview", quiet: true))
            } else {
                if text.content == .binary {
                    lines.append(Line(text: "Binary body · " + BodyText.size(text.total ?? text.shown)
                                      + (save == nil ? "" : ". Save Body… keeps it.")))
                }
                if let label = text.label { lines.append(Line(text: label)) }
            }
        case .loading:
            if !stream, let label = body.kind == .unavailable ? nil : body.label { lines.append(Line(text: label)) }
            lines.append(Line(text: readingBody, quiet: true))
        case .idle, .failed:
            if !stream, message.harBody != .empty, message.harBody != .unsupported, let label = body.label {
                lines.append(Line(text: label))
            }
        }
        if stream, currentText == nil {
            // A count only for text on screen; a binary stream says so instead.
            let shown = body.kind == .text ? BodyText.size(body.size) : nil
            let kind = body.kind == .binary ? " · binary" : ""
            if arriving {
                lines.append(Line(text: shown.map { "Still arriving · showing its first \($0)" } ?? "Still arriving" + kind, quiet: true))
            } else if let shown {
                lines.append(Line(text: "Preview of its first \(shown)", quiet: true))
            } else if body.kind == .binary {
                lines.append(Line(text: "Binary body", quiet: true))
            }
        }
        lines += storageLabels(for: body)
        if case .failed(let problem) = state { lines.append(Line(text: problem, quiet: true)) }
        // A binary or image body that is only a preview: why there is no Hex or Image view.
        let binary = Self.isBinary(mime: mime, kind: body.kind)
        if !tabs.hex, binary, body.kind != .empty, message.harBody != .text, message.harBody != .unsupported {
            lines.append(Line(text: missing(ImageLoader.isImage(mime) ? "Hex and Image views" : "Hex view"), quiet: true))
        }
        return lines
    }

    /// Header names take the key colour so names and values separate at a glance.
    static func headerPayload(_ headers: [Header], truncated: Bool, trailers: [Header] = [],
                              trailersTruncated: Bool = false) -> FormattedPayload {
        var text = ""
        var tokens: [FormattedPayload.Token] = []
        func append(_ fields: [Header]) {
            for (index, header) in fields.enumerated() {
                if index > 0 { text += "\n" }
                let name = FormattedPayload.visibleText(header.name)
                if tokens.count < 8_192 {
                    tokens.append(.init(kind: .key, offset: text.utf16.count, length: name.utf16.count))
                }
                text += name + ": " + FormattedPayload.visibleText(header.value)
            }
        }
        append(headers)
        if truncated { text += "\n\nHeaders truncated" }
        // Trailers follow the body on the wire, so they follow the headers here, under their own heading.
        if !trailers.isEmpty {
            text += text.isEmpty ? "Trailers\n" : "\n\nTrailers\n"
            append(trailers)
            if trailersTruncated { text += "\n\nTrailers truncated" }
        }
        return FormattedPayload(string: text, tokens: tokens)
    }

    private struct ReadKey: Equatable {
        let request: BodyRequest?
        let spool: String?
    }

    private struct FormattingKey: Equatable, Sendable {
        let body: BodyPreview?
        /// The complete body's revision, once it is read.
        let complete: Int?
        let raw: Bool
        let revealRaw: Bool
        let mime: String
    }

    private struct SearchContext: Equatable, Sendable {
        let flow: String
        let presentation: String?
        let terms: [String]
    }

    private struct RawMatchJob: Equatable, Sendable {
        let context: SearchContext
        let term: String
        let revision: UUID
    }

    private struct Formatted: Sendable {
        let key: FormattingKey
        let payload: FormattedPayload
        let jsonProblem: JSONFormatter.Problem?
        let rawSearchInput: String?
        let usesSearchPreview: Bool
        let revision = UUID()
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(Theme.control)
            .foregroundStyle(Theme.secondary)
            .textSelection(.enabled)
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct FindFieldOpener: NSViewRepresentable {
    let focusRequest: Int
    let open: () -> Void

    func makeNSView(context: Context) -> OpenerButton {
        let button = OpenerButton()
        button.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.focusRingType = .exterior
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = "Find JSON Field"
        button.setAccessibilityLabel("Find JSON Field")
        button.setAccessibilityIdentifier("find-json-field")
        button.target = button
        button.action = #selector(OpenerButton.openFindBar)
        button.focusRequest = focusRequest
        return button
    }

    func updateNSView(_ button: OpenerButton, context: Context) {
        button.open = open
        guard button.focusRequest != focusRequest else { return }
        button.focusRequest = focusRequest
        // End the field editor after SwiftUI removes the find bar, then focus the surviving button.
        DispatchQueue.main.async { [weak button] in
            guard let button, !button.isHiddenOrHasHiddenAncestor,
                  button.focusRequest == focusRequest else { return }
            button.window?.makeFirstResponder(button)
        }
    }

    final class OpenerButton: KeyLoopButton {
        var focusRequest = 0
        var open: (() -> Void)?

        @objc func openFindBar() { open?() }
    }
}
