import AppKit
import SwiftUI

struct TrafficSidebar: View {
    struct PickedHTTPS {
        let scope: TrafficScope
        let saved: Bool
        let active: Bool
    }

    let capture: CaptureSession
    private var store: FlowStore { capture.store }
    let pins: TrafficPins
    let focusRequest: Int
    var revealRequest: UUID? = nil
    var pickedHTTPS: PickedHTTPS? = nil
    let reviewHTTPS: (TrafficScope) -> Void
    var inspectHTTPS: ((TrafficScope) -> Void)? = nil
    var disableInspection: ((TrafficScope) -> Void)? = nil
    var inspectionDisabling = false
    var previewInspection = false
    /// Opens the localhost ports sheet. Nil hides the section.
    var watchPorts: (() -> Void)? = nil
    var watchFailed: (String) -> Void = { _ in }
    @FocusState private var focused: Bool
    @State private var pinnedExpanded = true
    @State private var appsExpanded = true
    @State private var localhostExpanded = true
    @State private var domainsExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                // Counts are read by each row's label, not here: a new count must not rebuild the list.
                let scopes = store.sidebarScopes
                let duplicates = duplicateTitles(scopes)
                List(selection: Binding<TrafficScope?>(get: { store.scope }, set: {
                    if let scope = $0, scope.kind != .app || capture.capturesApps { store.setScope(scope) }
                })) {
                    row(.all, duplicates: duplicates)
                        .padding(.top, 4)
                    Section(isExpanded: $pinnedExpanded) {
                        if pins.entries.isEmpty {
                            placeholder("Pin an app or domain")
                        }
                        ForEach(pins.entries.filter { $0.kind != .app || capture.capturesApps }) { scope in
                            row(current(scope, in: scopes), duplicates: duplicates)
                        }
                    } header: { header("Pinned") }
                    if capture.capturesApps {
                        Section(isExpanded: $appsExpanded) {
                            entries(scopes.apps, kind: .app, duplicates: duplicates)
                            CaptureSystemProcessesToggle(capture: capture)
                                .toggleStyle(.checkbox)
                                .font(Theme.control)
                                .padding(.leading, 5)
                                .selectionDisabled()
                                .listRowSeparator(.hidden)
                        } header: { header("Apps") }
                    }
                    if capture.capturesApps, let watchPorts {
                        Section(isExpanded: $localhostExpanded) {
                            ForEach(capture.savedWatchedPorts, id: \.self) { port in
                                WatchedPortRow(port: port, capture: capture, failed: watchFailed)
                                    .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                                    .selectionDisabled()
                                    .listRowSeparator(.hidden)
                            }
                            Button(action: watchPorts) { Label("Watch a Port…", systemImage: "plus") }
                                .buttonStyle(.plain)
                                .font(Theme.control).foregroundStyle(Theme.secondary)
                                .padding(.leading, 5)
                                .selectionDisabled()
                                .listRowSeparator(.hidden)
                                .help("Capture requests from any app to a server on this Mac")
                                .accessibilityIdentifier("watch-localhost-ports")
                        } header: { header("Localhost") }
                    }
                    if !hidesSection(scopes.domains, kind: .domain) {
                        Section(isExpanded: $domainsExpanded) {
                            entries(scopes.domains, kind: .domain, duplicates: duplicates)
                        } header: { header("Domains") }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 26)
                .focused($focused)
                .background { SidebarFocus(request: focusRequest).frame(width: 0, height: 0) }
                .onChange(of: focusRequest, initial: true) {
                    if focusRequest > 0 { focused = true }
                }
                .onChange(of: revealRequest, initial: true) {
                    if revealRequest != nil { revealSelection(in: scroll) }
                }
                .onChange(of: pins.entries) { previous, current in
                    let scope = store.scope
                    if previous.contains(scope) != current.contains(scope) {
                        revealSelection(in: scroll)
                    }
                }
                .accessibilityLabel("Traffic sidebar")
            }
            SidebarFooter(store: store)
        }
        .background(Theme.chrome)
    }

    private func revealSelection(in scroll: ScrollViewProxy) {
        let scope = store.scope
        if pins.contains(scope) {
            pinnedExpanded = true
        } else if scope.kind == .app {
            appsExpanded = true
        } else if scope.kind == .domain {
            domainsExpanded = true
        }
        // Let the section expand before scrolling to its row.
        DispatchQueue.main.async { scroll.scrollTo(scope.id) }
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(Theme.sectionHeader)
            .tracking(0.7)
            .foregroundStyle(Theme.tertiary)
            .padding(.top, 6)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(Theme.control).foregroundStyle(Theme.tertiary)
            .padding(.leading, 5)
            .selectionDisabled()
            .listRowSeparator(.hidden)
    }

    /// A fully pinned section adds nothing the Pinned section doesn't show. An empty one stays, with its placeholder.
    private func hidesSection(_ scopes: [TrafficScope], kind: TrafficScope.Kind) -> Bool {
        guard store.scope.kind != kind || pins.contains(store.scope) else { return false }
        return !scopes.isEmpty && scopes.allSatisfy { pins.contains($0) }
    }

    @ViewBuilder
    private func entries(_ entries: [TrafficScope], kind: TrafficScope.Kind, duplicates: Set<String>) -> some View {
        ForEach(entries.filter { !pins.contains($0) }) { row($0, duplicates: duplicates) }
        // An evicted selection remains available until the user chooses another scope.
        if store.scope.kind == kind && !pins.contains(store.scope) && !entries.contains(store.scope) {
            row(store.scope, duplicates: duplicates)
        }
        if entries.isEmpty && store.scope.kind != kind {
            placeholder("No captured \(kind == .app ? "apps" : "domains")")
        }
    }

    private func current(_ scope: TrafficScope, in scopes: FlowStore.SidebarScopes) -> TrafficScope {
        let list = scope.kind == .app ? scopes.apps : scopes.domains
        return list.first { $0 == scope } ?? scope
    }

    private func row(_ scope: TrafficScope, duplicates: Set<String>) -> some View {
        let picked = pickedHTTPS.flatMap { $0.scope == scope ? $0 : nil }
        let inspection = capture.savedHTTPSInspection(for: scope)
        let previewApproval = previewInspection && scope.kind == .app && scope.title == "Parcel"
        let canInspect = scope.canPin && scope != .mitten && (capture.liveGuideSession != nil || inspection != nil)
        let review = canInspect ? inspectHTTPS.map { action in { action(scope) } } : nil
        let disable = inspection == nil ? nil : disableInspection.map { action in { action(scope) } }
        let menu = SidebarRow.InspectionMenu(saved: inspection != nil || previewApproval,
                                            review: previewApproval ? {} : review,
                                            disable: previewApproval ? {} : disable,
                                            enabled: !inspectionDisabling)
        return SidebarRow(scope: scope, store: store, selected: scope == store.scope, focused: focused,
                   pinned: pins.contains(scope), duplicate: scope.kind == .app && duplicates.contains(scope.title),
                   httpsActive: previewApproval || inspection.map(capture.isHTTPSInspectionActive) == true ||
                       (picked?.active ?? (capture.isAppHTTPSActive(scope) || capture.isServiceHTTPSActive(scope))),
                   httpsSaved: inspection != nil ||
                       (picked?.saved ?? (capture.appGrant(for: scope) != nil || capture.serviceGrant(for: scope) != nil)),
                   inspectionMenu: menu,
                   togglePin: { pins.toggle(scope) })
            .id(scope.id)
            .tag(scope)
            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
            .listRowSeparator(.hidden)
            .help(scope == .mitten ? "Requests sent from Mitten and their replays" : scope.kind == .app ? "\(scope.title)\n\(scope.key)" : scope.kind == .domain ? "\(scope.title) · all ports" : "Show every retained request")
            .contextMenu {
                menu.items
                if scope.canPin {
                    Button(pins.contains(scope) ? "Unpin" : "Pin") { pins.toggle(scope) }
                }
                if scope.kind == .app && scope.key.hasPrefix("bundle:") {
                    Button("Development Capture Access…") {
                        reviewHTTPS(scope)
                    }
                    .disabled(capture.currentPolicy == nil && capture.appGrant(for: scope) == nil
                              && capture.developmentHTTPS.localhost?.contains(where: { $0.id == scope.key }) != true)
                }
                if scope.kind == .domain {
                    Button(capture.serviceGrant(for: scope) == nil ? "Enable Test Service HTTPS…" : "Review Service HTTPS…") {
                        reviewHTTPS(scope)
                    }
                    .disabled(capture.currentPolicy == nil && capture.serviceGrant(for: scope) == nil)
                }
            }
    }

    /// App titles that more than one listed app shares. Those rows add their key to tell them apart.
    private func duplicateTitles(_ scopes: FlowStore.SidebarScopes) -> Set<String> {
        var seen: [String: TrafficScope] = [:]
        var duplicates = Set<String>()
        for scope in scopes.apps + pins.entries + [store.scope] where scope.kind == .app {
            if let first = seen[scope.title] {
                if first != scope { duplicates.insert(scope.title) }
            } else {
                seen[scope.title] = scope
            }
        }
        return duplicates
    }
}

/// The capture's summary and what retention removed. It reads the totals itself, so the list above is not
/// rebuilt when they change.
private struct SidebarFooter: View {
    let store: FlowStore

    var body: some View {
        let totals = store.totals
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(totals.summary)
                .lineLimit(1)
            if totals.evicted > 0 {
                Text("· \(totals.evicted.formatted()) older removed")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.control)
        .foregroundStyle(Theme.tertiary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .help(Self.retentionHelp(totals))
        .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 0.5) }
    }

    /// Retention bookkeeping lives here rather than across the traffic area: Mitten drops the oldest rows and
    /// previews to stay within its limits.
    private static func retentionHelp(_ totals: FlowStore.Totals) -> String {
        var parts: [String] = []
        if totals.evicted > 0 { parts.append("\(totals.evicted.formatted()) older rows removed") }
        if totals.released > 0 { parts.append("\(totals.released.formatted()) previews released") }
        return parts.isEmpty ? "" : parts.joined(separator: " · ") + " to stay within Mitten’s retention limits."
    }
}

extension TrafficScope {
    var displayTitle: String { self == .all ? "Apps" : title }
}

struct CaptureSystemProcessesToggle: View {
    let capture: CaptureSession

    var body: some View {
        Toggle(isOn: Binding(
            get: { capture.currentPolicy?.system == true },
            set: { show in Task { await capture.setShowSystemProcesses(show) } }
        )) {
            Text(capture.systemVisibilityPending && capture.phase == .live
                 ? "Capture System Processes…" : "Capture System Processes")
        }
        .disabled(!capture.capturesApps || capture.currentPolicy == nil || capture.systemVisibilityPending)
        .help("Capture new connections from macOS services during All Apps capture. Existing rows stay in the recording.")
        .accessibilityIdentifier("show-system-processes")
    }
}

struct SidebarRow: View {
    struct InspectionMenu {
        let saved: Bool
        let review: (() -> Void)?
        let disable: (() -> Void)?
        let enabled: Bool

        @ViewBuilder var items: some View {
            if let disable {
                Button("Disable HTTPS Inspection", action: disable).disabled(!enabled)
            }
            if let review {
                Button(saved ? "Review HTTPS Inspection…" : "Inspect HTTPS…", action: review).disabled(!enabled)
            }
        }
    }

    let scope: TrafficScope
    /// Read by the count label alone, so a new count redraws the label and not the row or the list.
    let store: FlowStore
    let selected: Bool
    let focused: Bool
    let pinned: Bool
    let duplicate: Bool
    var httpsActive = false
    var httpsSaved = false
    var inspectionMenu: InspectionMenu? = nil
    let togglePin: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.appearsActive) private var appearsActive
    @State private var hovering = false

    /// The list draws the accent behind a selected row only while the sidebar has focus in an active window, and the
    /// row pairs its fill and inks with it. Otherwise the list draws its own grey plate, and the row adds no fill:
    /// a second, differently inset fill showed as a border inside the plate. Its text is ink there, because the selection
    /// mark and secondary fall below 4.5:1 on the dark plate.
    static func onAccent(selected: Bool, focused: Bool, windowActive: Bool) -> Bool {
        selected && focused && windowActive
    }

    private var active: Bool { Self.onAccent(selected: selected, focused: focused, windowActive: appearsActive) }

    var body: some View {
        HStack(spacing: 8) {
            icon.frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(scope.displayTitle).lineLimit(1).truncationMode(.middle)
                    .fontWeight(selected ? .medium : .regular)
                if duplicate {
                    Text(scope.key).font(.system(size: 9)).foregroundStyle(ink(Theme.tertiary))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if httpsSaved || httpsActive {
                if let inspectionMenu, inspectionMenu.saved, inspectionMenu.review != nil || inspectionMenu.disable != nil {
                    Menu {
                        inspectionMenu.items
                    } label: {
                        inspectionLock.frame(width: 18, height: 20)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(httpsActive ? "HTTPS inspection enabled" : "HTTPS inspection approval saved")
                    .accessibilityLabel("HTTPS inspection for \(scope.displayTitle)")
                } else {
                    inspectionLock.accessibilityLabel(httpsActive ? "HTTPS enabled" : "HTTPS grant waiting")
                }
            }
            ZStack(alignment: .trailing) {
                SidebarCount(store: store, scope: scope)
                    .font(Theme.meta.monospacedDigit())
                    .foregroundStyle(ink(Theme.tertiary))
                    .opacity(hovering && scope.canPin ? 0 : 1)
                if scope.canPin {
                    Button(action: togglePin) {
                        Image(systemName: pinned ? "pin.slash" : "pin")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ink(Theme.selectionMark))
                            .frame(width: 18, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .opacity(hovering ? 1 : 0)
                    .accessibilityLabel("\(pinned ? "Unpin" : "Pin") \(scope.title)")
                    .help("\(pinned ? "Unpin" : "Pin") \(scope.title) · ⌥⌘P for selected scope")
                }
            }
        }
        .font(Theme.control)
        .foregroundStyle(ink(Theme.ink.opacity(0.88)))
        .padding(.horizontal, 6)
        .frame(minHeight: 24)
        .background(active ? Theme.sidebarSelectionFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // The pin button only shows on hover, so VoiceOver gets the row as one element with a Pin action.
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            if let inspectionMenu { inspectionMenu.items }
            if scope.canPin {
                Button("\(pinned ? "Unpin" : "Pin") \(scope.title)", action: togglePin)
            }
        }
    }

    /// The active row sits on the sidebar's selection fill; a selected row in an unfocused sidebar gives its colours
    /// way to ink.
    private func ink(_ color: Color) -> Color {
        active ? Theme.onSidebarSelection(contrast) : selected ? Theme.ink : color
    }

    private var inspectionLock: some View {
        Image(systemName: httpsActive ? "lock.open" : "lock")
            .font(.system(size: 10))
            .foregroundStyle(active ? Theme.onSidebarSelection(contrast) : Theme.secondary)
    }

    @ViewBuilder
    private var icon: some View {
        switch scope.kind {
        case .all:
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? Theme.onSidebarSelection(contrast) : selected ? Theme.selectionMark : Theme.secondary)
                .accessibilityHidden(true)
        case .app:
            AppIdentityIcon(source: scope.appIcon, name: scope.title, size: 16,
                            ink: active ? Theme.onSidebarSelection(contrast) : nil)
        case .domain:
            Circle()
                .fill(Theme.hue(for: scope.title))
                .frame(width: 7, height: 7)
                .padding(3)
                .background(Theme.hue(for: scope.title).opacity(0.16), in: Circle())
        }
    }
}

/// A scope's request count, from the totals published a few times a second.
private struct SidebarCount: View {
    let store: FlowStore
    let scope: TrafficScope

    var body: some View {
        Text((scope == .all ? store.totals.retained : store.scopeTallies[scope] ?? 0).formatted())
    }
}

// A newly expanded List is not yet attached when SwiftUI applies initial focus.
// Deliver the command once its native table has joined the window instead.
private struct SidebarFocus: NSViewRepresentable {
    let request: Int
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.request = request
        view.focusIfNeeded()
    }

    final class Probe: NSView {
        var request = 0
        private var completed = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusIfNeeded()
        }

        func focusIfNeeded() {
            if request == 0 { completed = 0; return }
            guard request != completed else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.request > 0, self.request != self.completed, let window = self.window else { return }
                var parent = self.superview
                while let view = parent {
                    if let table = self.sidebar(in: view), window.makeFirstResponder(table) {
                        self.completed = self.request
                        return
                    }
                    parent = view.superview
                }
            }
        }

        private func sidebar(in view: NSView) -> NSTableView? {
            view.firstDescendant(NSTableView.self, excluding: self) { $0.numberOfColumns == 1 }
        }
    }
}
