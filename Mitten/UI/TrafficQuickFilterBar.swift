import SwiftUI

struct FullBodySearchBar: View {
    let store: FlowStore

    var body: some View {
        let limits = store.bodySearchCoverage.summary
        // Keep the controls stable while new live batches are checked in the background.
        let status = store.awaitingContentResults ? "Searching bodies…" : "Full-body search"
        HStack(spacing: 8) {
            Label(status, systemImage: "text.magnifyingglass")
                .fontWeight(.medium)
            if !limits.isEmpty {
                Text(limits).foregroundStyle(Theme.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
            Button(store.awaitingContentResults ? "Cancel" : "End Search") { store.endBodySearch() }
                .controlSize(.small)
                .fixedSize()
                .help("Remove fullbody: terms and keep the other filters")
                .accessibilityIdentifier("end-full-body-search")
        }
        .font(Theme.control)
        .foregroundStyle(Theme.ink)
        .bannerStrip(horizontal: 12, vertical: 4, background: Theme.chrome)
        .help("Searches up to 4 MiB of decoded text per side. Partial bodies include previews and cut-off text. Unavailable bodies are missing or unreadable. Skipped bodies include binary data.")
    }
}

struct TrafficQuickFilterBar: View {
    let store: FlowStore

    var body: some View {
        GeometryReader { pane in
            let compact = pane.size.width < 780
            HStack(spacing: 1) {
                protocolButton(nil)
                ForEach(TrafficProtocolFilter.allCases, id: \.self) { protocolButton($0) }
                separator
                // Mount just one menu. Measure the space left between the two fixed groups.
                GeometryReader { space in
                    let width = space.size.width
                    let allFit = width >= (compact ? 374 : 420)
                    let sixFit = width >= (compact ? 312 : 340)
                    contentButtons(visible: allFit ? TrafficContentFilter.allCases.count : sixFit ? 6 : 4)
                }
                .frame(height: 20)
                separator
                systemButton(compact: compact)
            }
            .controlSize(compact ? .mini : .small)
            .padding(.horizontal, 7)
            .frame(height: 30)
        }
        .frame(height: 30)
        .background(Theme.chrome)
        .hairline()
    }

    private var separator: some View {
        Rectangle().fill(Theme.divider).frame(width: 1, height: 16).padding(.horizontal, 5)
    }

    private func systemButton(compact: Bool) -> some View {
        let selected = store.query.hidesSystemTraffic
        return Button(compact ? "Hide System" : "Hide System Traffic") {
            store.setHideSystemTraffic(!store.query.hidesSystemTraffic)
        }
        .buttonStyle(QuickFilterStyle(selected: selected))
        .accessibilityLabel("Hide System Traffic")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("hide-system-traffic")
        .help(selected ? "Show traffic from macOS services again" : "Hide rows identified as macOS services. Unknown sources stay visible.")
    }

    private func protocolButton(_ choice: TrafficProtocolFilter?) -> some View {
        let label = choice?.rawValue ?? "All"
        let selected = store.query.protocolFilter == choice
        return Button(label) { store.selectProtocolFilter(choice) }
            .buttonStyle(QuickFilterStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("protocol-filter-" + label.lowercased())
            .help(choice == nil ? "Show all protocols and keep the other filters" : "Show \(label) requests")
    }

    private func contentButtons(visible: Int) -> some View {
        let types = TrafficContentFilter.allCases
        let hidden = types.dropFirst(visible)
        let active = store.query.contentFilter
        return HStack(spacing: 1) {
            ForEach(types.prefix(visible), id: \.self) { type in
                let selected = type == active
                Button(type.rawValue) { store.toggleContentFilter(type) }
                    .buttonStyle(QuickFilterStyle(selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("type-filter-" + type.rawValue.lowercased())
                    .help(selected ? "Clear the \(type.rawValue) filter" : "Show \(type.rawValue) traffic")
            }
            if !hidden.isEmpty {
                let selection = active.flatMap { hidden.contains($0) ? $0 : nil }
                Menu {
                    ForEach(hidden, id: \.self) { type in
                        Toggle(type.rawValue, isOn: Binding(get: { store.query.contentFilter == type },
                                                            set: { _ in store.toggleContentFilter(type) }))
                    }
                } label: {
                    HStack(spacing: 4) {
                        // Reserve the width of Document even when the menu shows a shorter label.
                        Text(selection?.rawValue ?? "More").frame(width: 62)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(QuickFilterStyle(selected: selection != nil))
                .accessibilityLabel(selection?.rawValue ?? "More content types")
                .accessibilityIdentifier("more-type-filters")
                .help("More content types")
            }
        }
        .fixedSize()
    }
}

private struct QuickFilterStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false
    @Environment(\.controlSize) private var controlSize
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(selected ? Theme.ink : Theme.secondary)
            .padding(.horizontal, controlSize == .mini ? 4 : 6)
            .frame(height: 20)
            .fixedSize()
            .background(selected || configuration.isPressed ? Theme.controlHover : hovering ? Theme.controlFill : .clear,
                        in: shape)
            .overlay {
                if selected && contrast == .increased { shape.strokeBorder(Theme.ink, lineWidth: 1) }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
