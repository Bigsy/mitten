import AppKit
import SwiftUI

enum Theme {
    // Surfaces. Chrome (toolbar, sidebar) sits one step behind the data surfaces.
    static let canvas = Color("TrafficCanvas")
    static let inspector = Color("InspectorSurface")
    static let chrome = Palette.chrome.color
    static let controlFill = Palette.controlFill.color
    static let controlHover = Palette.controlHover.color
    static let divider = Color("InspectorDivider")
    static let ink = Color("InspectorInk")
    static let secondary = Color("InspectorSecondary")
    static let tertiary = Palette.tertiary.color
    static let selectionMark = Color("TrafficSelectionMark")
    static let failure = Color("TrafficFailure")
    static let live = Color("CaptureLive")
    static let liveInk = Palette.liveInk.color
    static let onAccent = Palette.onAccent.color
    static let onSolid = Palette.onSolid.color
    static let field = Palette.field.color
    static let fieldEdge = Palette.fieldEdge.color
    /// Text on a focused table's selection, which AppKit fills with selectedContentBackgroundColor from the
    /// system accent. White or black, whichever contrasts more; one of them always reaches 4.58:1.
    static let onSelection = Color(nsColor: Native.onSelection)
    /// A badge's fill on that selection moves away from the ink, so the badge text keeps its contrast.
    static let selectionBadgeFill = Color(nsColor: Native.selectionBadgeFill)
    /// Paint the row contents with the system's selected content color. AppKit's highlight behind the row
    /// can composite it with the sidebar material, so ink needs a known fill under the text.
    static let sidebarSelectionFill = Color(nsColor: NSColor(name: nil) { appearance in
        NSColor(hex: sidebarSelectionFillRGB(in: appearance))
    })

    static let onSidebarSelection = Color(nsColor: NSColor(name: nil) { appearance in
        let increased = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
            .contains(appearance.bestMatch(from: ThemeColor.appearances))
        return sidebarSelectionInk(in: appearance, increasedContrast: increased)
    })
    /// The same without the default-blue exception, for Increase Contrast.
    static let onSidebarSelectionIncreased = Color(nsColor: NSColor(name: nil) { appearance in
        sidebarSelectionInk(in: appearance, increasedContrast: true)
    })

    private static func sidebarSelectionFillRGB(in appearance: NSAppearance) -> UInt32 {
        resolved(.selectedContentBackgroundColor, appearance)
    }

    private static func sidebarSelectionInk(in appearance: NSAppearance, increasedContrast: Bool) -> NSColor {
        NSColor(hex: sidebarSelectionInk(accent: resolved(.controlAccentColor, appearance),
                                          fill: sidebarSelectionFillRGB(in: appearance),
                                          increasedContrast: increasedContrast))
    }

    static func onSidebarSelection(_ contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? onSidebarSelectionIncreased : onSidebarSelection
    }

    static func selectionInk(on fill: UInt32) -> UInt32 {
        contrast(0xFFFFFF, fill) >= contrast(0x000000, fill) ? 0xFFFFFF : 0x000000
    }

    /// Identifies the default blue accent. The selected-content fill is resolved separately.
    static let defaultSidebarAccent: UInt32 = 0x007AFF

    /// Keep the owner-approved white ink for the default blue accent in standard contrast. Otherwise choose
    /// the higher-contrast ink against the selected-content fill.
    static func sidebarSelectionInk(accent: UInt32, fill: UInt32, increasedContrast: Bool) -> UInt32 {
        !increasedContrast && accent == defaultSidebarAccent ? 0xFFFFFF : selectionInk(on: fill)
    }

    private static func resolved(_ color: NSColor, _ appearance: NSAppearance) -> UInt32 {
        var hex: UInt32 = 0x0064E1
        appearance.performAsCurrentDrawingAppearance {
            if let c = color.usingColorSpace(.sRGB) {
                let channel = { (v: CGFloat) in UInt32((min(max(v, 0), 1) * 255).rounded()) }
                hex = channel(c.redComponent) << 16 | channel(c.greenComponent) << 8 | channel(c.blueComponent)
            }
        }
        return hex
    }

    /// WCAG 2 contrast ratio between two sRGB colours.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            let linear = [16, 8, 0].map { shift -> Double in
                let v = Double((hex >> UInt32(shift)) & 0xFF) / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    // Meaning. See Palette for the contrast each value keeps.
    static let blue = Palette.blue.color
    static let green = Palette.green.color
    static let orange = Palette.orange.color
    static let red = Palette.red.color
    static let teal = Palette.teal.color
    static let purple = Palette.purple.color
    static let pink = Palette.pink.color
    static let yellow = Palette.yellow.color
    static let cyan = Palette.cyan.color
    static let indigo = Palette.indigo.color
    static let jsonKey = Color("JSONKey")
    static let jsonString = Color("JSONString")
    static let jsonLiteral = Color("JSONLiteral")

    static let mono = Font.system(size: 12, design: .monospaced)
    static let meta = Font.system(size: 11, design: .monospaced)
    static let control = Font.system(size: 12)
    static let sectionHeader = Font.system(size: 10, weight: .semibold)

    /// A meaning colour by name, so SwiftUI views and views that draw themselves choose the same one.
    enum Hue {
        case blue, green, orange, red, teal, purple, pink, yellow, cyan, indigo, secondary, tertiary

        var color: Color {
            switch self {
            case .blue: Theme.blue
            case .green: Theme.green
            case .orange: Theme.orange
            case .red: Theme.red
            case .teal: Theme.teal
            case .purple: Theme.purple
            case .pink: Theme.pink
            case .yellow: Theme.yellow
            case .cyan: Theme.cyan
            case .indigo: Theme.indigo
            case .secondary: Theme.secondary
            case .tertiary: Theme.tertiary
            }
        }

        var native: NSColor {
            switch self {
            case .blue: Native.blue
            case .green: Native.green
            case .orange: Native.orange
            case .red: Native.red
            case .teal: Native.teal
            case .purple: Native.purple
            case .pink: Native.pink
            case .yellow: Native.yellow
            case .cyan: Native.cyan
            case .indigo: Native.indigo
            case .secondary: Native.secondary
            case .tertiary: Native.tertiary
            }
        }
    }

    static func methodHue(_ method: String) -> Hue {
        switch method.uppercased() {
        case "GET": .blue
        case "POST": .green
        case "PUT": .orange
        case "PATCH": .purple
        case "DELETE": .red
        default: .secondary
        }
    }

    static func method(_ method: String) -> Color { methodHue(method).color }

    static func statusHue(code: Int?, error: Bool) -> Hue {
        if error { return .red }
        guard let code else { return .tertiary }
        switch code {
        case 200..<300: return .green
        case 300..<400: return .cyan
        case 400..<500: return .orange
        case 500..<600: return .red
        default: return .secondary
        }
    }

    static func status(code: Int?, error: Bool) -> Color { statusHue(code: code, error: error).color }

    static func durationHue(milliseconds: Double?) -> Hue {
        guard let milliseconds else { return .tertiary }
        // Classify the value as displayed: whole milliseconds, rounded the way the number formatter rounds.
        let shown = milliseconds.rounded(.toNearestOrEven)
        if shown >= 3000 { return .red }
        if shown >= 1000 { return .orange }
        return .secondary
    }

    static func duration(milliseconds: Double?) -> Color { durationHue(milliseconds: milliseconds).color }

    // Status and method colours stay out of the host set so a host never reads as an outcome.
    // Teal is reserved for loopback, so local traffic stands out from remote hosts.
    private static let hostHues: [Hue] = [.pink, .indigo, .purple, .cyan, .yellow]
    private static let appHues: [Hue] = [.blue, .pink, .cyan, .teal, .yellow, .purple, .orange]

    /// A stable colour per host, so the same origin reads the same in the table, inspector and sidebar.
    /// Pass the domain scope key where there is one; any other spelling is reduced to the same key.
    static func hue(for host: String) -> Color {
        hostHue(index: hostHueIndex(for: host))
    }

    /// A small stand-in for a host's colour: -1 for loopback teal, otherwise an index into the host hues.
    /// Only the first 1,024 scalars count, so an unparseable multi-kilobyte authority hashes cheaply.
    static func hostHueIndex(for host: String) -> Int {
        let scalars = host.unicodeScalars
        let end = scalars.index(scalars.startIndex, offsetBy: 1_024, limitedBy: scalars.endIndex) ?? scalars.endIndex
        let name = hostKey(end == scalars.endIndex ? host : String(String.UnicodeScalarView(scalars[..<end])))
        if isLoopback(name) { return -1 }
        return Int(stableHash(name) % UInt32(hostHues.count))
    }

    static func hostHue(index: Int) -> Color { hostHueName(index: index).color }

    static func hostHueName(index: Int) -> Hue {
        hostHues.indices.contains(index) ? hostHues[index] : .teal
    }

    /// The sidebar's domain key for a URL authority's host: no user info, brackets, port or trailing dot.
    static func hostKey(_ authority: String) -> String {
        var name = Substring(authority.lowercased())
        if let at = name.lastIndex(of: "@") { name = name[name.index(after: at)...] }
        if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
            name = name[name.index(after: name.startIndex)..<close]
        } else if let colon = name.lastIndex(of: ":"), name.firstIndex(of: ":") == colon {
            name = name[..<colon]
        }
        if name.hasSuffix(".") { name = name.dropLast() }
        if name.contains(":"), let key = AppIdentity.domainKey(String(name)) {
            return String(key.dropFirst().dropLast())
        }
        return String(name)
    }

    /// localhost names, 127.0.0.0/8 and ::1 in any spelling, with or without brackets.
    static func isLoopback(_ host: String) -> Bool {
        // inet_pton stops at a NUL, so "127.0.0.1\0.example" would otherwise parse as loopback.
        guard !host.contains("\0") else { return false }
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        if name.hasPrefix("[") && name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        var v4 = in_addr()
        if inet_pton(AF_INET, name, &v4) == 1 { return withUnsafeBytes(of: v4) { $0[0] == 127 } }
        var v6 = in6_addr()
        guard name.contains(":"), inet_pton(AF_INET6, name, &v6) == 1 else { return false }
        return withUnsafeBytes(of: v6) { bytes in
            let loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF && bytes[12] == 127
            return loopback || mapped
        }
    }

    static func appHue(for name: String) -> Color { appHueName(for: name).color }

    static func appHueName(for name: String) -> Hue {
        appHues[Int(stableHash(name.lowercased()) % UInt32(appHues.count))]
    }

    /// FNV-1a. Swift's Hasher is seeded per launch, so it can't give a colour that stays put.
    private static func stableHash(_ value: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return hash
    }
}

extension Theme {
    /// The AppKit colours and fonts behind the SwiftUI ones, for views that draw themselves.
    enum Native {
        static let ink = NSColor(named: "InspectorInk") ?? .labelColor
        static let secondary = NSColor(named: "InspectorSecondary") ?? .secondaryLabelColor
        static let tertiary = Palette.tertiary.nsColor
        static let selectionMark = NSColor(named: "TrafficSelectionMark") ?? .controlAccentColor
        static let live = NSColor(named: "CaptureLive") ?? .systemOrange
        static let jsonKey = NSColor(named: "JSONKey") ?? .labelColor
        static let jsonString = NSColor(named: "JSONString") ?? .labelColor
        static let jsonLiteral = NSColor(named: "JSONLiteral") ?? .labelColor
        static let onSelection = NSColor(name: nil) { appearance in
            NSColor(hex: Theme.selectionInk(on: Theme.resolved(.selectedContentBackgroundColor, appearance)))
        }
        static let selectionBadgeFill = NSColor(name: nil) { appearance in
            Theme.selectionInk(on: Theme.resolved(.selectedContentBackgroundColor, appearance)) == 0xFFFFFF
                ? NSColor.black.withAlphaComponent(0.15) : NSColor.white.withAlphaComponent(0.3)
        }
        static let blue = Palette.blue.nsColor
        static let green = Palette.green.nsColor
        static let orange = Palette.orange.nsColor
        static let red = Palette.red.nsColor
        static let teal = Palette.teal.nsColor
        static let purple = Palette.purple.nsColor
        static let pink = Palette.pink.nsColor
        static let yellow = Palette.yellow.nsColor
        static let cyan = Palette.cyan.nsColor
        static let indigo = Palette.indigo.nsColor

        static let control = NSFont.systemFont(ofSize: 12)
        static let figures = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        static let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        static let monoSemibold = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        static let meta = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        static let metaSemibold = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        static let metaBold = NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)
    }

    /// Code-defined colours. In light and dark mode a meaning hue keeps text at WCAG AA (4.5:1) on table rows,
    /// alternate rows, chrome and its own 14% badge or button fill. Increase Contrast values reach 7:1 on the
    /// same surfaces. ThemeTests checks both.
    enum Palette {
        static let chrome = ThemeColor(light: 0xF1EFEA, dark: 0x131417)
        static let controlFill = ThemeColor(light: 0xE6E3DC, dark: 0x25272C, highContrastLight: 0xD9D5CC, highContrastDark: 0x34373D)
        static let controlHover = ThemeColor(light: 0xDCD8D0, dark: 0x2E3137, highContrastLight: 0xCCC7BC, highContrastDark: 0x41444B)
        static let field = ThemeColor(light: 0xF0EEE8, dark: 0x202227)
        /// A field's outline. Its fill is close to the surface behind it, so the outline shows where to type.
        static let fieldEdge = ThemeColor(light: 0xD2CEC4, dark: 0x3B3E45, highContrastLight: 0x777E87, highContrastDark: 0x8D939A)
        /// Quiet text that still carries information: section headers, counts, ports, hints.
        static let tertiary = ThemeColor(light: 0x676C74, dark: 0x8C9199, highContrastLight: 0x4B4F55, highContrastDark: 0xB3B6BB)
        /// Amber as text: the toolbar's LIVE label on chrome, and on a CaptureLive tint such as the Sent from Mitten tag.
        static let liveInk = ThemeColor(light: 0x955500, dark: 0xF5B451, highContrastLight: 0x623800, highContrastDark: 0xF5B451)
        /// Text on a solid CaptureLive fill. Increase Contrast darkens that fill in light mode, so the text turns white.
        static let onAccent = ThemeColor(light: 0x221503, dark: 0x1B1204, highContrastLight: 0xFFFFFF, highContrastDark: 0x1B1204)
        static let onSolid = ThemeColor(light: 0xFFFFFF, dark: 0x0D1320)

        static let blue = ThemeColor(light: 0x2159C1, dark: 0x7AA7FF, highContrastLight: 0x163C83, highContrastDark: 0xC6DAFF)
        static let green = ThemeColor(light: 0x146D34, dark: 0x5FD38D, highContrastLight: 0x0D4923, highContrastDark: 0xA3E6BD)
        static let orange = ThemeColor(light: 0x964908, dark: 0xF6A057, highContrastLight: 0x673205, highContrastDark: 0xFBD0AC)
        static let red = ThemeColor(light: 0xB22525, dark: 0xFF7A7A, highContrastLight: 0x7A1919, highContrastDark: 0xFFCCCC)
        static let teal = ThemeColor(light: 0x0A6962, dark: 0x4FD1C5, highContrastLight: 0x074844, highContrastDark: 0x9AE5DE)
        static let purple = ThemeColor(light: 0x712EE4, dark: 0xB99AF8, highContrastLight: 0x4C16A9, highContrastDark: 0xE1D3FC)
        static let pink = ThemeColor(light: 0xAD2462, dark: 0xF58CB8, highContrastLight: 0x761943, highContrastDark: 0xFBCBDF)
        static let yellow = ThemeColor(light: 0x7E5700, dark: 0xE9C46A, highContrastLight: 0x553B00, highContrastDark: 0xF0D696)
        static let cyan = ThemeColor(light: 0x0A6781, dark: 0x67D4EF, highContrastLight: 0x074556, highContrastDark: 0x9BE3F4)
        static let indigo = ThemeColor(light: 0x4B46D8, dark: 0x9CA6FF, highContrastLight: 0x2A25B1, highContrastDark: 0xD2D6FF)

        /// Hues drawn as text on rows and on their own tinted fills (methods, status badges, hosts, monograms, tags).
        static let meaning: [(name: String, color: ThemeColor)] = [
            ("blue", blue), ("green", green), ("orange", orange), ("red", red), ("teal", teal),
            ("purple", purple), ("pink", pink), ("yellow", yellow), ("cyan", cyan), ("indigo", indigo),
        ]
    }
}

/// One colour in each appearance. Increase Contrast selects the high-contrast pair, as asset catalogs do.
struct ThemeColor: Equatable, Sendable {
    let light: UInt32
    let dark: UInt32
    let highContrastLight: UInt32
    let highContrastDark: UInt32

    init(light: UInt32, dark: UInt32, highContrastLight: UInt32? = nil, highContrastDark: UInt32? = nil) {
        self.light = light
        self.dark = dark
        self.highContrastLight = highContrastLight ?? light
        self.highContrastDark = highContrastDark ?? dark
    }

    static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    func hex(matching name: NSAppearance.Name?) -> UInt32 {
        switch name {
        case .darkAqua?: dark
        case .accessibilityHighContrastAqua?: highContrastLight
        case .accessibilityHighContrastDarkAqua?: highContrastDark
        default: light
        }
    }

    var nsColor: NSColor {
        let value = self
        return NSColor(name: nil) { appearance in
            NSColor(hex: value.hex(matching: appearance.bestMatch(from: Self.appearances)))
        }
    }

    var color: Color { Color(nsColor: nsColor) }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension View {
    func hairline(_ edge: VerticalAlignment = .bottom) -> some View {
        overlay(alignment: Alignment(horizontal: .center, vertical: edge)) { SheetRule().allowsHitTesting(false) }
    }

    /// An outline one device pixel wide. Half a point would vanish, or blur, on a display that isn't Retina.
    func pixelBorder(_ color: Color = Theme.divider, cornerRadius: CGFloat) -> some View {
        modifier(PixelBorder(color: color, cornerRadius: cornerRadius))
    }

    /// Text on a table's selected row. A focused table's selection is the accent colour, so colours give way to
    /// the selection ink. An unfocused table's grey selection is too light for coloured text, so the selected row's
    /// colours give way to ink. Reads the row's background prominence from the environment.
    func selectionInk(_ color: Color, selected: Bool) -> some View {
        modifier(SelectionInk(color: color, selected: selected))
    }

    /// A full-width strip in the window's stack: padded, on `background` (none when nil), with a hairline below.
    func bannerStrip(horizontal: CGFloat = 15, vertical: CGFloat = 7, background: Color? = Theme.inspector) -> some View {
        padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .background(background ?? .clear)
            .hairline()
    }
}

private struct SelectionInk: ViewModifier {
    let color: Color
    let selected: Bool
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        content.foregroundStyle(prominence == .increased ? Theme.onSelection : selected ? Theme.ink : color)
    }
}

struct WindowDragGestureArea: View {
    var body: some View {
        Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
    }
}

private struct PixelBorder: ViewModifier {
    let color: Color
    let cornerRadius: CGFloat
    @Environment(\.pixelLength) private var pixel

    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(color, lineWidth: pixel)
                .allowsHitTesting(false)
        }
    }
}
