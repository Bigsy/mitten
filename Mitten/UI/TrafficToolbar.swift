import AppKit
import SwiftUI

struct TrafficToolbar: View {
    let capture: CaptureSession
    let options: WindowOptions
    let previewLive: Bool
    @Binding var previewPaused: Bool
    @Binding var filterFocusRequest: Int
    let canOpenFiles: Bool
    let savedFilters: SavedFilters
    let savedFiltersAvailable: Bool
    let canUseSavedFilters: () -> Bool
    let applySavedFilter: (String) -> Void
    let savedFilterTransferAvailable: Bool
    let transferSavedFilters: (SavedFilterTransfer.Action, @escaping () -> Void) -> Void
    let restoreTrafficWindow: () -> Bool
    let showsCaptureSetup: Bool
    let certificateSheetOpen: Bool
    let showCertificate: (TrafficWindow.CertificateSheet) -> Void
    let canConfigureCapture: () -> Bool
    let toggleSidebar: () -> Void
    let openCapture: () -> Void
    let saveCapture: () -> Void
    let exportHAR: (HARScope) -> Void
    let showProject: () -> Void
    @State private var filterHelp = false
    @State private var filterFocused = false
    @State private var savedFiltersContext: SavedFiltersContext?
    @State private var pendingFilterFocus: SavedFiltersContext?
    @State private var pendingTransfer: SavedFilterTransfer.Action?
    @FocusState private var savedFiltersFocused: Bool

    struct SavedFiltersContext: Identifiable, Equatable {
        let id = UUID()
        let window: UUID
        let presentation: String?
    }

    enum LayoutElement: Hashable {
        case status, cli, pause(paused: Bool, pending: Bool), setup, files, filter
    }

    struct LayoutAnchors: PreferenceKey {
        static var defaultValue: [LayoutElement: Anchor<CGRect>] { [:] }

        static func reduce(value: inout [LayoutElement: Anchor<CGRect>],
                           nextValue: () -> [LayoutElement: Anchor<CGRect>]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }

    private var store: FlowStore { capture.store }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggleSidebar) { Image(systemName: "sidebar.left") }
                .buttonStyle(FlatIconButtonStyle())
                .help("Toggle Traffic Sidebar · ⌃⌘S")
                .accessibilityLabel("Toggle Traffic Sidebar")
            HStack(spacing: 6) {
                phaseBadge
                    // Reserve the width of Paused even when the filter has to shrink.
                    .frame(minWidth: 70, alignment: .leading)
                if let listener = capture.listener {
                    proxyIndicator(listener)
                }
            }
            .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.status: $0] }
            Spacer(minLength: 0)
            if let grant = capture.cliAccess {
                if grant.controlsCapture {
                    let title = grant.cliRevocationTitle(phase: capture.phase)
                    Button { grant.revoke() } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(title, systemImage: "terminal.fill").fixedSize()
                            Label(capture.phase == .idle ? "Revoke CLI" : "Stop CLI", systemImage: "terminal.fill").fixedSize()
                        }
                    }
                    .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.purple)))
                    .layoutPriority(2)
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.cli: $0] }
                    .accessibilityLabel(title)
                    .help("Revoke CLI access and stop any capture started with this grant.")
                } else {
                    let title = grant.clientSetupOrigin.map { "Revoke CLI Client Setup for \($0.url)" }
                        ?? "Stop CLI sharing for \(grant.runOrigin ?? grant.host)"
                    Button { grant.revoke() } label: {
                        Image(systemName: "terminal.fill").foregroundStyle(Theme.purple)
                    }
                    .buttonStyle(FlatIconButtonStyle())
                    .help(title)
                    .accessibilityLabel(title)
                }
            }
            captureButton
            if let details = capture.localProjectDetails {
                Button(action: showProject) {
                    Text(details.name).lineLimit(1).frame(maxWidth: 160)
                }
                .buttonStyle(FlatButtonStyle())
                .accessibilityLabel("Session Details")
                .accessibilityValue(details.name)
                .accessibilityIdentifier("local-project-details")
            } else if capture.capturesApps || capture.mode == .proxyListener, showsCaptureSetup {
                CaptureSetupButton(capture: capture, options: options, certificateSheetOpen: certificateSheetOpen,
                                   showCertificate: showCertificate, canConfigureCapture: canConfigureCapture)
                    .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.setup: $0] }
            }
            Menu {
                Button("Open Capture…", action: openCapture)
                    .disabled(!canOpenFiles)
                Button("Save Capture…", action: saveCapture)
                    .disabled(!store.hasRows || capture.fileBusy)
                Divider()
                HARMenuItems(store: store, export: exportHAR)
                    .disabled(!canOpenFiles)
            } label: { Image(systemName: "folder") }
                .menuStyle(.button)
                .buttonStyle(FlatIconButtonStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Open or save a capture, or export requests as HAR.")
                .accessibilityLabel("Capture files")
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.files: $0] }
            filterBox
                .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.filter: $0] }
        }
        .font(Theme.control.weight(.medium))
        .padding(.leading, 82)
        // The same inset as the scope bar below, so the filter box and New Request share a right edge.
        .padding(.trailing, 12)
        .frame(height: 40)
        .background { WindowDragGestureArea() }
        .background(Theme.chrome)
        .hairline()
    }

    private var live: Bool { capture.phase == .live || previewLive }
    private var paused: Bool { previewLive ? previewPaused : capture.currentPolicy?.paused == true }
    private var starting: Bool {
        switch options.startupPanelPreview {
        case .starting?, .extensionApproval?, .proxyApproval?: true
        default: capture.phase == .starting
        }
    }

    @ViewBuilder
    private var phaseBadge: some View {
        if live {
            if paused { PhaseLabel(title: "Paused") }
            else { PhaseLabel(title: "Live", live: true) }
        } else if capture.recoveringPolicy {
            PhaseLabel(title: "Reconnecting…")
        } else if starting {
            PhaseLabel(title: "Starting…")
        } else if capture.phase == .stopping {
            PhaseLabel(title: "Stopping…")
        } else if let file = store.openedFileName {
            PhaseLabel(title: "Offline").help(file)
        } else {
            PhaseLabel(title: "Off")
        }
    }

    private func proxyIndicator(_ listener: ProxyListenerConfiguration) -> some View {
        let mode = capture.capturesApps ? "Proxy listener alongside All Apps" : "Standalone proxy listener"
        let access = listener.requiresPassword ? "Password required." :
            "No password required. Any app on this Mac can connect, even while recording is paused."
        let detail = "127.0.0.1:\(listener.port). \(access)"
        return Image(systemName: listener.requiresPassword ? "network" : "lock.open.fill")
            .foregroundStyle(listener.requiresPassword ? Theme.secondary : Theme.orange)
            .frame(width: 16)
            .accessibilityLabel(mode)
            .accessibilityValue(detail)
            .help("\(mode) · \(detail)")
    }

    @ViewBuilder
    private var captureButton: some View {
        if !capture.capturesApps {
            Button(action: capture.stop) {
                Label(capture.phase == .starting ? "Cancel" : "Stop", systemImage: "stop.fill")
            }
            .buttonStyle(FlatButtonStyle())
            .disabled(capture.phase == .stopping)
            .accessibilityIdentifier("local-project-stop")
        } else if live {
            let pending = capture.pausePending
            Button {
                if previewLive { previewPaused.toggle() }
                else { Task { await capture.setPaused(!paused) } }
            } label: {
                Group {
                    if pending {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                            Text(capture.desiredPolicy?.paused == true ? "Pausing…" : "Resuming…")
                        }
                        .fixedSize()
                    } else {
                        Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
                    }
                }
                // Size the label inside the button so the entire hit area stays put.
                .frame(width: 86)
            }
            .buttonStyle(FlatButtonStyle())
            .disabled(pending)
            .help("Pause or resume adding requests · ⇧⌘R")
            .accessibilityIdentifier("pause-resume-capture")
            .anchorPreference(key: LayoutAnchors.self, value: .bounds) { [.pause(paused: paused, pending: pending): $0] }
        }
    }

    private var filterBox: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)
            TrafficFilter(text: Binding(get: { store.filter }, set: store.setFilter), focusRequest: filterFocusRequest,
                          focused: $filterFocused, dismissPopover: {
                Self.dismissFilterPopover(help: &filterHelp, savedFilters: &savedFiltersContext)
            })
            // Each trailing icon sits in the same 20-point square, so they space evenly.
            HStack(spacing: 0) {
                Button { filterHelp.toggle() } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Traffic filter syntax")
                .help(#"Filter example: header:content-type body:"delivery delayed""#)
                .popover(isPresented: $filterHelp) { FilterSyntaxHelp() }
                savedFiltersButton
                if !store.filter.isEmpty {
                    Button { store.setFilter(""); filterFocusRequest += 1 } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Filter")
                }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .frame(height: 24)
        .frame(minWidth: 170, idealWidth: 320, maxWidth: 320)
        .layoutPriority(1)
        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        // The ring goes around the whole box. AppKit's own would box the bare text inside it.
        .overlay {
            if filterFocused {
                RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        #if DEBUG
        .task {
            let arguments = PreviewFlags.launch
            guard options.preview else { return }
            try? await Task.sleep(for: .seconds(1))
            if arguments.contains("--filter-help") { filterHelp = true }
            if arguments.contains("--saved-filters") {
                savedFiltersContext = SavedFiltersContext(window: capture.windowGeneration, presentation: store.presentationID)
            }
        }
        #endif
    }

    private var savedFiltersButton: some View {
        Button {
            guard canUseSavedFilters() else { return }
            filterHelp = false
            savedFiltersContext = SavedFiltersContext(window: capture.windowGeneration, presentation: store.presentationID)
        } label: {
            Image(systemName: "bookmark")
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Theme.secondary)
        .focused($savedFiltersFocused)
        .overlay {
            if savedFiltersFocused {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .help("Saved Filters")
        .accessibilityLabel("Saved Filters")
        .accessibilityIdentifier("saved-filters")
        .disabled(!savedFiltersAvailable)
        .popover(item: $savedFiltersContext) { context in
            SavedFiltersPopover(library: savedFilters, store: store, canUse: {
                guard savedFiltersContext == context else { return false }
                guard canUseSavedFilters(), isCurrent(context) else {
                    savedFiltersContext = nil
                    return false
                }
                return true
            }, apply: { query in
                applySavedFilter(query)
                pendingFilterFocus = context
                savedFiltersContext = nil
            }, transferAvailable: savedFilterTransferAvailable, transfer: { action in
                pendingTransfer = action
                savedFiltersContext = nil
            }, dismiss: {
                if savedFiltersContext == context { savedFiltersContext = nil }
            })
        }
        .onChange(of: savedFiltersContext) { previous, current in
            guard let previous, current == nil else { return }
            let transfer = pendingTransfer
            pendingTransfer = nil
            // Make the focus request from the presenting view after SwiftUI ends the popover.
            DispatchQueue.main.async {
                guard savedFiltersContext == nil, isCurrent(previous), canUseSavedFilters(),
                      restoreTrafficWindow() else { return }
                if let transfer {
                    savedFiltersFocused = false
                    transferSavedFilters(transfer) { savedFiltersFocused = true }
                } else if pendingFilterFocus == previous {
                    pendingFilterFocus = nil
                    filterFocusRequest += 1
                }
            }
        }
        .onChange(of: store.presentationID) { savedFiltersContext = nil }
        .onChange(of: savedFiltersAvailable) { if !savedFiltersAvailable { savedFiltersContext = nil } }
        .onChange(of: filterFocusRequest) { savedFiltersContext = nil }
    }

    private func isCurrent(_ context: SavedFiltersContext) -> Bool {
        capture.windowGeneration == context.window && store.presentationID == context.presentation
    }

    /// Pointer-opened popovers can leave the filter editor as first responder.
    /// Dismiss through their presentation state, preserving the query and the editor's focus.
    static func dismissFilterPopover(help: inout Bool, savedFilters: inout SavedFiltersContext?) -> Bool {
        guard help || savedFilters != nil else { return false }
        help = false
        savedFilters = nil
        return true
    }
}

/// The filter syntax, as a short reference: the fields, two examples and the edge cases.
private struct FilterSyntaxHelp: View {
    private static let fields: [(name: String, detail: String)] = [
        ("app:", "The originating app or process, matching part of its name. app:Mitten matches composed requests and their replays."),
        ("host:", "Part of a host name, optionally followed by an exact port, e.g. host:localhost:3000."),
        ("port:", "The exact destination port, such as 3000."),
        ("method:", "The full method, such as POST."),
        ("status:", "A three-digit code or class, such as 422 or 4xx."),
        ("protocol:", "HTTP, HTTPS or WebSocket. All clears this group."),
        ("type:", "Request or response type, such as JSON. Click the selected type again to clear it."),
        ("system:", "Use system:hide to hide traffic from macOS services without changing capture."),
        ("header:", "Header names and values in requests and responses."),
        ("body:", "Retained text previews of requests and responses."),
        ("fullbody:", "Search stored text up to 4 MiB per side. Select a match to see it in Raw."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeader("Traffic Filters")
            VStack(alignment: .leading, spacing: 14) {
                Text("Separate terms with spaces. Filters combine and ignore case. The last protocol and type win.")
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Fields")
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                        ForEach(Self.fields, id: \.name) { field in
                            GridRow {
                                Text(verbatim: field.name).font(Theme.mono.weight(.semibold)).foregroundStyle(Theme.ink)
                                Text(field.detail).foregroundStyle(Theme.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Examples")
                    example("host:localhost method:POST status:4xx")
                    example(#"app:"Parcel Helper" fullbody:"delivery delayed""#)
                }
                VStack(alignment: .leading, spacing: 5) {
                    SheetNote("Quote names with spaces. An open quote includes the remaining text.")
                    SheetNote("Empty fields such as host: are ignored, and unknown fields are searched as text. Incomplete or invalid status and port values match no requests.")
                    SheetNote("Headers and previews can be truncated. A body match can disappear when its preview changes or is released.")
                }
            }
            .padding(14)
        }
        .font(Theme.control)
        .frame(width: 380, alignment: .leading)
        .background(Theme.canvas)
    }

    private func example(_ text: String) -> some View {
        Text(verbatim: text).font(Theme.mono).foregroundStyle(Theme.ink).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.controlFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

struct TrafficFilter: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    /// True while the field has keyboard focus, so the filter box can draw the ring around all of itself.
    @Binding var focused: Bool
    /// The presenting toolbar owns its popovers. Consume Escape there before clearing the field.
    let dismissPopover: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(filter: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FilterField()
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.focusChanged = { [weak coordinator = context.coordinator] in coordinator?.focusChanged($0) }
        field.font = NSFont.systemFont(ofSize: 12)
        field.placeholderString = "Filter, e.g. host:localhost"
        field.toolTip = "host:localhost method:POST status:4xx · app:\"Parcel Helper\""
        field.setAccessibilityLabel("Filter traffic")
        field.setAccessibilityIdentifier("traffic-filter")
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.change(_:))
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.filter = self
        if coordinator.lastText != text {
            coordinator.lastText = text
            if field.stringValue != text { field.stringValue = text }
            // A first responder has its own AppKit editor buffer. Synchronize programmatic changes only.
            if let editor = field.currentEditor(), editor.string != text { editor.string = text }
        }
        guard coordinator.lastFocusRequest != focusRequest else { return }
        coordinator.lastFocusRequest = focusRequest
        DispatchQueue.main.async { [weak field] in
            guard let field else { return }
            field.window?.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var filter: TrafficFilter
        var lastFocusRequest = 0
        var lastText = ""

        init(filter: TrafficFilter) { self.filter = filter }

        @objc func change(_ field: NSTextField) {
            // Ignore events from the outgoing editor while a programmatic edit is awaiting a view update.
            guard filter.text == lastText else { return }
            let value = field.currentEditor()?.string ?? field.stringValue
            guard value != lastText else { return }
            lastText = value
            filter.text = value
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { change(field) }
        }

        func focusChanged(_ focused: Bool) {
            if filter.focused != focused { filter.focused = focused }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if filter.dismissPopover() { return true }
            filter.text = ""
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}

/// Reports keyboard focus: the field is being edited and its window is key, as for AppKit's own focus ring.
private final class FilterField: NSTextField {
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { reportFocus() }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        reportFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func keyChanged(_ notification: Notification) { reportFocus() }

    /// Return ends editing and then selects the text again, so read the state once AppKit has settled.
    private func reportFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            focusChanged?(currentEditor() != nil && window?.isKeyWindow == true)
        }
    }
}

/// Capture state as a dot and small caps with no fill, so that in the toolbar only buttons look pressable.
/// Live is amber with a softly pulsing dot; every other state is neutral. Reduce Motion keeps the dot still.
private struct PhaseLabel: View {
    let title: String
    var live = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                if live && !reduceMotion {
                    LivePulse().frame(width: 12, height: 12)
                }
                Circle().fill(live ? Theme.live : Theme.tertiary).frame(width: 6, height: 6)
            }
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(live ? Theme.liveInk : Theme.secondary)
        }
        .padding(.horizontal, 2)
        .frame(height: 24)
        .fixedSize()
        .accessibilityElement(children: live ? .combine : .ignore)
        .accessibilityLabel(title)
    }
}

/// The halo around the live dot: it grows from half size and fades, every 1.6 seconds.
/// Core Animation runs it in the render server. A repeating SwiftUI animation would instead
/// render the whole window on the main thread for every display frame while capture is live.
private struct LivePulse: NSViewRepresentable {
    func makeNSView(context: Context) -> Halo { Halo() }
    func updateNSView(_ view: Halo, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Halo, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 12, height: 12))
    }

    final class Halo: NSView {
        private let halo = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(halo)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            halo.frame = bounds
            halo.cornerRadius = min(bounds.width, bounds.height) / 2
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            halo.removeAllAnimations()
            guard window != nil else { return }
            tint()
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.5
            grow.toValue = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let pulse = CAAnimationGroup()
            pulse.animations = [grow, fade]
            pulse.duration = 1.6
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            halo.opacity = 0
            halo.add(pulse, forKey: "pulse")
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            tint()
        }

        private func tint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                halo.backgroundColor = Theme.Native.live.withAlphaComponent(0.35).cgColor
            }
        }
    }
}
