import AppKit

/// Small art and measurements shared by the table cells that draw themselves. Each is made once and reused,
/// because measuring text or tinting a symbol for every cell costs more than drawing the rest of it.
@MainActor
enum CellArt {
    private static var symbols: [String: NSImage] = [:]

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)/\(size)/\(weight.rawValue)"
        if let cached = symbols[key] { return cached }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
        if let image { symbols[key] = image }
        return image
    }

    private static var lineHeights: [NSFont: CGFloat] = [:]

    /// One line of `font`, as string drawing measures it. Measuring every cell's text costs more than drawing it.
    static func lineHeight(_ font: NSFont) -> CGFloat {
        if let cached = lineHeights[font] { return cached }
        let height = ceil(NSAttributedString(string: "Ag", attributes: [.font: font]).size().height)
        lineHeights[font] = height
        return height
    }

    private static var bitmaps: [String: CGImage] = [:]

    /// Small art rendered once for a colour and scale. Tinting a template or scaling an app icon afresh
    /// for every cell costs more than the rest of the row. `draw` works in an unflipped space of `size` points.
    static func bitmap(_ key: String, size: CGSize, scale: CGFloat, draw: () -> Void) -> CGImage? {
        if let cached = bitmaps[key] { return cached }
        guard size.width > 0, size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int((size.width * scale).rounded(.up)),
                                      height: Int((size.height * scale).rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        if bitmaps.count >= 256 { bitmaps.removeAll(keepingCapacity: true) }
        bitmaps[key] = image
        return image
    }

    /// Draws a cached bitmap upright in the flipped cell.
    static func blit(_ image: CGImage, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    /// A dynamic colour as it resolves in the appearance being drawn, to key cached art.
    static func resolved(_ color: NSColor) -> UInt32 {
        guard let color = color.usingColorSpace(.sRGB) else { return 0 }
        func channel(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return channel(color.redComponent) << 24 | channel(color.greenComponent) << 16
            | channel(color.blueComponent) << 8 | channel(color.alphaComponent)
    }

    static func tinted(_ image: NSImage, color: NSColor, in rect: NSRect, scale: CGFloat) {
        let key = "symbol|\(ObjectIdentifier(image).hashValue)|\(resolved(color))|\(scale)"
        let size = rect.size
        if let art = bitmap(key, size: size, scale: scale, draw: { fill(image, in: NSRect(origin: .zero, size: size), with: color) }) {
            blit(art, in: rect)
        }
    }

    /// Paints a template image in one colour, in an unflipped context.
    static func fill(_ image: NSImage, in rect: NSRect, with color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var proposed = rect
        guard let mask = image.cgImage(forProposedRect: &proposed, context: NSGraphicsContext.current, hints: nil) else { return }
        context.saveGState()
        context.clip(to: rect, mask: mask)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.restoreGState()
    }
}
