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
