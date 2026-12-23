import AppKit
import SwiftUI

/// Flat, filled controls with small corners. No borders, no glass.
struct FlatButtonStyle: ButtonStyle {
    enum Kind { case neutral, primary, tinted(Color), solid(Color), danger, quiet }
    var kind: Kind = .neutral
    var height: CGFloat = 24
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        // A destructive button without its own kind reads as one.
        let colors = configuration.role == .destructive && isNeutral ? Self.palette(for: .danger) : Self.palette(for: kind)
        let hovered = hovering && enabled
        let pressed = configuration.isPressed && enabled
        let increased = contrast == .increased
        configuration.label
            .labelStyle(FlatLabelStyle())
            .font(Theme.control.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(height: height)
            .foregroundStyle(colors.foreground)
            // Increase Contrast keeps the resting fill, because the lighter hover fills would weaken the label.
            .background((hovered || pressed) && !increased ? colors.hover : colors.background,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            // Increase Contrast: tinted fills alone don't mark a control's edge, so add a hairline as AppKit does.
            // A tinted control keeps its fill on hover, because a deeper tint would take its text below 4.5:1,
            // and shows a hairline in its own colour instead. A press strengthens the edge.
            .overlay {
                if increased || pressed || (hovered && colors.edgeOnHover) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(colors.foreground.opacity(increased || pressed ? 0.6 : 0.45),
                                      lineWidth: increased && pressed ? 2 : 1)
                }
            }
            // The label keeps full opacity when pressed, so it keeps its contrast. Disabled controls may dim.
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var isNeutral: Bool {
        if case .neutral = kind { true } else { false }
    }

    private static func palette(for kind: Kind) -> (foreground: Color, background: Color, hover: Color, edgeOnHover: Bool) {
        switch kind {
        case .neutral: (Theme.ink, Theme.controlFill, Theme.controlHover, false)
        case .primary: (Theme.onAccent, Theme.live, Theme.live.opacity(0.88), false)
        case .tinted(let color): (color, color.opacity(0.14), color.opacity(0.14), true)
        case .solid(let color): (Theme.onSolid, color, color.opacity(0.88), false)
        case .danger: (Theme.red, Theme.red.opacity(0.14), Theme.red.opacity(0.14), true)
        case .quiet: (Theme.secondary, .clear, Theme.controlFill, false)
        }
    }
}

struct FlatLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11, weight: .semibold))
            configuration.title
        }
    }
}

/// Adds a key-view stop for an action installed after the window's key loop is built.
struct ButtonKeyboardFocus: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let action: () -> Void

    func body(content: Content) -> some View {
        content.focusable(interactions: .activate)
            .onKeyPress(.space) {
                guard enabled else { return .ignored }
                action()
                return .handled
            }
    }
}

/// Square icon-only button that shows its surface on hover.
struct FlatIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.secondary)
            .frame(width: 26, height: 24)
            .background(enabled && configuration.isPressed ? Theme.controlHover
                            : enabled && hovering ? Theme.controlFill : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// Segmented tabs: a recessed track with the selected item raised onto the data surface.
struct InspectorTabStyle: ButtonStyle {
    let selected: Bool
    var horizontalPadding: CGFloat = 9
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !selected
        configuration.label
            .font(Theme.control.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Theme.ink : Theme.secondary)
            .padding(.horizontal, horizontalPadding)
            .frame(height: 20)
            // A press shows on the fill (an edge under Increase Contrast), never by fading the label.
            .background(selected ? Theme.canvas : pressed && contrast != .increased ? Theme.controlHover : .clear,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                if pressed && contrast == .increased {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
    }
}

struct SegmentTrack<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(2)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1)
                }
            }
    }
}

/// One value in a flat picker.
struct FlatChoice<Value: Hashable> {
    let title: String
    let value: Value

    init(_ title: String, _ value: Value) {
        self.title = title
        self.value = value
    }
}

/// Picks one of a few values. It looks like the inspector's tabs, so sheets need no native segmented control.
struct FlatSegments<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let choices: [FlatChoice<Value>]
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Value?

    init(_ label: String, selection: Binding<Value>, _ choices: [FlatChoice<Value>]) {
        self.label = label
        _selection = selection
        self.choices = choices
    }

    /// What an arrow key selects: the choice beside the selected one, or nil at either end. Tab can leave focus
    /// on another segment, so that one only counts when nothing on offer is selected.
    static func arrowTarget(from selection: Value, focused: Value, by step: Int, in choices: [FlatChoice<Value>]) -> Value? {
        guard let index = choices.firstIndex(where: { $0.value == selection }) else { return focused }
        return choices.indices.contains(index + step) ? choices[index + step].value : nil
    }

    var body: some View {
        SegmentTrack {
            ForEach(choices, id: \.value) { choice in
                let selected = choice.value == selection
                Button(choice.title) { if !selected { selection = choice.value } }
                    .buttonStyle(InspectorTabStyle(selected: selected))
                    .focused($focused, equals: choice.value)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        // As in a native segmented control, the arrow keys move the selection and focus goes with it.
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard enabled, let focused else { return .ignored }
            let next = Self.arrowTarget(from: selection, focused: focused, by: press.key == .leftArrow ? -1 : 1, in: choices)
            if let next { selection = next }
            self.focused = next ?? selection
            return .handled
        }
        .fixedSize()
        .opacity(enabled ? 1 : 0.45)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// Picks from a longer list: a flat button that shows the current value and opens a menu.
struct FlatMenuPicker<Value: Hashable, Choices: View>: View {
    let label: String
    /// The current value, as the button shows it.
    let title: String
    @Binding var selection: Value
    var height: CGFloat = 24
    /// Fills the space it is given instead of fitting its title.
    var fills = false
    @ViewBuilder let choices: Choices

    var body: some View {
        Menu {
            Picker(label, selection: $selection) { choices }
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            FlatMenuLabel(title: title, systemImage: "chevron.up.chevron.down", fills: fills)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(FlatButtonStyle(height: height))
        // Keeps its natural width where there is room, and shortens a long title where there isn't.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(label)
        .accessibilityValue(title)
    }
}

/// The menu rows for a list of choices.
struct FlatChoiceRows<Value: Hashable>: View {
    let choices: [FlatChoice<Value>]
    var body: some View { ForEach(choices, id: \.value) { Text(verbatim: $0.title).tag($0.value) } }
}

extension FlatMenuPicker where Choices == FlatChoiceRows<Value> {
    init(_ label: String, selection: Binding<Value>, height: CGFloat = 24, fills: Bool = false, _ choices: [FlatChoice<Value>]) {
        self.init(label: label, title: choices.first { $0.value == selection.wrappedValue }?.title ?? "",
                  selection: selection, height: height, fills: fills) {
            FlatChoiceRows(choices: choices)
        }
    }
}

/// The title and arrow of a flat menu button.
struct FlatMenuLabel: View {
    let title: String
    var systemImage = "chevron.down"
    var fills = false

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            if fills { Spacer(minLength: 0) }
            Image(systemName: systemImage).font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.secondary).accessibilityHidden(true)
        }
    }
}

/// A flat button that stays tinted while it is on.
struct FlatToggleStyle: ToggleStyle {
    var height: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(FlatButtonStyle(kind: configuration.isOn ? .tinted(Theme.blue) : .neutral, height: height))
    }
}
