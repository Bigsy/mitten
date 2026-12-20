import AppKit
import SwiftUI

/// A rounded square with the app's initial, tinted by name. Used when no icon is available.
struct AppMonogram: View {
    let name: String
    var size: CGFloat = 16
    /// Set by a caller that draws its own selection, such as the sidebar.
    var ink: Color? = nil
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let onSelection = ink != nil || prominence == .increased
        let hue = ink ?? (onSelection ? Theme.onSelection : Theme.appHue(for: name))
        let chip = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Text(name.first.map { String($0).uppercased() } ?? "?")
            .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
            .foregroundStyle(hue)
            .frame(width: size, height: size)
            // On a selection the initial sits straight on the accent, like the title beside it: a tint of the ink
            // would pull the accent towards the ink and lower the initial's contrast. An outline keeps the chip.
            .background(onSelection ? Color.clear : hue.opacity(0.18), in: chip)
            .overlay { if onSelection { chip.strokeBorder(hue.opacity(0.45), lineWidth: 1) } }
            .accessibilityHidden(true)
    }
}

struct StatusBadge: View {
    let text: String
    let code: Int?
    let error: Bool
    let pending: Bool
    var mocked = false
    /// The table's selected row. The inspector header never sets it.
    var selected = false
    @Environment(\.backgroundProminence) private var prominence

    /// One spoken label for the whole badge, so VoiceOver never reads the ellipsis symbol.
    static func accessibilityLabel(text: String, pending: Bool, mocked: Bool) -> String {
        (pending ? "Pending" : text) + (mocked ? ", mocked" : "")
    }

    var body: some View {
        let onAccent = prominence == .increased
        let hue = Theme.status(code: code, error: error)
        HStack(spacing: 4) {
            if pending {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .bold))
                    .selectionInk(Theme.tertiary, selected: selected)
            } else {
                Text(text)
                    .font(Theme.meta.weight(.semibold))
                    // Interrupted is wider than the Status column; let it shrink a little rather than truncate.
                    .minimumScaleFactor(0.85)
                    .selectionInk(hue, selected: selected)
                    .padding(.horizontal, 5)
                    .frame(height: 17)
                    // On the accent a tint towards the ink would lower its contrast, so tint away from it.
                    .background(onAccent ? Theme.selectionBadgeFill : hue.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            if mocked {
                Text("MOCK")
                    .font(.system(size: 8.5, weight: .bold))
                    .tracking(0.4)
                    .selectionInk(Theme.purple, selected: selected)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(Self.accessibilityLabel(text: text, pending: pending, mocked: mocked))
    }
}

/// The toolbar body runs on every retained-count change during capture, so the target's icon is looked up once.
@MainActor
enum AppIcons {
    private static var icons: [URL: NSImage] = [:]
    private enum Lookup { case available(NSImage), unavailable }
    private struct BundleKey: Hashable { let id: String; let path: String? }
    private static var bundleIcons: [BundleKey: Lookup] = [:]

    static func icon(for bundle: URL) -> NSImage {
        if let icon = icons[bundle] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: bundle.path)
        icons[bundle] = icon
        return icon
    }

    static func installedBundleIcon(id: String, capturedPath: String?) -> NSImage? {
        let key = BundleKey(id: id, path: capturedPath)
        if let cached = bundleIcons[key] {
            if case .available(let image) = cached { return image }
            return nil
        }
        // Use the recorded bundle for portable or unregistered apps. Saved captures can refer to a
        // moved or replaced bundle, so check the identity before asking Launch Services for it.
        let captured = capturedPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .flatMap { Bundle(url: $0)?.bundleIdentifier == id ? $0 : nil }
        let image = (captured ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)).map(icon(for:))
        bundleIcons[key] = image.map(Lookup.available) ?? .unavailable
        return image
    }
}

struct AppIdentityIcon: View {
    let source: AppIconSource
    let name: String
    let size: CGFloat
    var ink: Color? = nil
    @State private var bundle: (source: AppIconSource, image: NSImage?)?

    var body: some View {
        Group {
            switch source {
            case .bundle:
                if bundle?.source == source, let image = bundle?.image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    AppMonogram(name: name, size: size, ink: ink)
                }
            case .terminal:
                Image(systemName: "terminal")
                    .font(.system(size: size * 0.85, weight: .medium))
                    .foregroundStyle(ink ?? Theme.secondary)
            case .mitten:
                Image("KittenTemplate").resizable().renderingMode(.template).scaledToFit()
                    .foregroundStyle(ink ?? Theme.live)
                    .padding(1)
            case .fallback:
                AppMonogram(name: name, size: size, ink: ink)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: source) {
            guard case .bundle(let id, let path) = source else { return }
            bundle = (source, AppIcons.installedBundleIcon(id: id, capturedPath: path))
        }
    }
}
