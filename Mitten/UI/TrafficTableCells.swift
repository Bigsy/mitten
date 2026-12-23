import AppKit

/// One traffic cell, drawn directly. A busy table replaces several rows in every batch, and a hosted
/// SwiftUI view in each cell made each replacement cost milliseconds of window attachment and layout.
final class TrafficCell: NSTableCellView {
    private var content: TrafficCellContent?
    private var line = TrafficCellLine()
    private var helpTag: NSView.ToolTipTag?

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if content != nil, (oldValue == .emphasized) != (backgroundStyle == .emphasized) { prepare() }
        }
    }

    init() {
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    @discardableResult
    func setContent(_ content: TrafficCellContent) -> Bool {
        guard self.content != content else { return false }
        if case .header(let header) = content {
            let tooltip = "\(header.title) · \(header.value.spokenValue)"
            if !sameCellText(toolTip, tooltip) { toolTip = tooltip }
        } else if toolTip != nil {
            toolTip = nil
        }
        self.content = content
        prepare()
        return true
    }

    private func prepare() {
        line = content.map { TrafficCellLine($0, emphasized: backgroundStyle == .emphasized) } ?? TrafficCellLine()
        // The header column keeps the view's own tooltip. Other columns answer for the point under the pointer.
        let lazyHelp = toolTip == nil && line.hasHelp
        if lazyHelp, helpTag == nil {
            helpTag = addToolTip(NSRect(x: 0, y: 0, width: 100_000, height: 100_000), owner: self, userData: nil)
        } else if !lazyHelp, let tag = helpTag {
            removeToolTip(tag)
            helpTag = nil
        }
        TrafficCellClock.shared.set(self, ticking: line.elapsedSince != nil)
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        TrafficCellClock.shared.set(self, ticking: window != nil && line.elapsedSince != nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let scale = window?.backingScaleFactor ?? 2
        line.draw(in: bounds, scale: scale)
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        line.help(at: point, in: bounds) ?? ""
    }

    override func accessibilityChildren() -> [Any]? {
        line.spoken(in: bounds).map { item in
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityParent(self)
            element.setAccessibilityValue(item.text)
            element.setAccessibilityLabel(item.text)
            element.setAccessibilityFrameInParentSpace(NSRect(x: item.frame.minX, y: bounds.height - item.frame.maxY,
                                                              width: item.frame.width, height: item.frame.height))
            return element
        }
    }
}

enum TrafficCellContent: Equatable {
    case builtIn(BuiltInTrafficCellContent)
    case header(HeaderTrafficCellContent)
}

struct BuiltInTrafficCellContent: Equatable {
    let row: TrafficRow
    let column: TrafficTableSort.Column
    let selected: Bool
    let paused: PausePhase?
    let baseline: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.column == rhs.column, lhs.selected == rhs.selected, lhs.paused == rhs.paused,
              lhs.baseline == rhs.baseline else { return false }
        if lhs.row === rhs.row { return true }
        guard lhs.row == rhs.row else { return false }
        // A captured spelling can change while the row still compares equal under Unicode normalization.
        let a = lhs.row
        let b = rhs.row
        switch lhs.column {
        case .method: return sameCellText(a.method, b.method) && sameCellText(a.accessibilityName, b.accessibilityName)
        case .url: return sameCellText(a.host, b.host) && sameCellText(a.path, b.path) && sameCellText(a.hostKey, b.hostKey)
        case .app: return sameCellText(a.appName, b.appName) && sameCellText(a.appHelp, b.appHelp)
        case .status: return sameCellText(a.status, b.status)
        case .duration: return sameCellText(a.duration, b.duration)
        case .size: return sameCellText(a.size, b.size) && sameCellText(a.sizeHelp, b.sizeHelp)
        case .transport: return sameCellText(a.transport, b.transport)
        case .host: return sameCellText(a.host, b.host)
        case .path, .query: return sameCellText(a.path, b.path)
        case .statusText: return sameCellText(a.statusDescription, b.statusDescription)
        case .destination: return sameCellText(a.destination, b.destination)
        case .tools: return sameCellText(a.tools, b.tools)
        case .note: return sameCellText(a.note, b.note)
        case .arrival, .code, .date, .started, .finished, .requestBody, .responseBody, .header: return true
        }
    }
}

struct HeaderTrafficCellContent: Equatable {
    let title: String
    let value: TrafficHeaderCellValue
    let selected: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.value == rhs.value && lhs.selected == rhs.selected
            && sameCellText(lhs.value.text, rhs.value.text) && sameCellText(lhs.value.spokenValue, rhs.value.spokenValue)
    }
}

private func sameCellText(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    return lhs.utf8.elementsEqual(rhs.utf8)
}

/// Redraws the duration of open tunnels once a second while their cells are in a window.
@MainActor
private final class TrafficCellClock {
    static let shared = TrafficCellClock()
    private let cells = NSHashTable<TrafficCell>.weakObjects()
    private var timer: Timer?

    func set(_ cell: TrafficCell, ticking: Bool) {
        if ticking { cells.add(cell) } else { cells.remove(cell) }
        if cells.count > 0, timer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if cells.count == 0 {
            timer?.invalidate()
            timer = nil
        }
    }

    private func tick() {
        let live = cells.allObjects
        if live.isEmpty {
            timer?.invalidate()
            timer = nil
        }
        for cell in live { cell.needsDisplay = true }
    }
}

/// A cell's content as a row of pieces, laid out like a one-line stack: fixed pieces keep their width and
/// the one flexible piece truncates.
@MainActor
private struct TrafficCellLine {
    struct Piece {
        enum Kind {
            case text(NSAttributedString)
            /// A tunnel still open: its duration is read from the clock when drawn.
            case elapsed(since: Double, attributes: [NSAttributedString.Key: Any])
            case badge(NSAttributedString, hue: NSColor, emphasized: Bool)
            case symbol(NSImage?, color: NSColor)
            case icon(AppIconSource, name: String, emphasized: Bool)
            case chip(NSImage?, NSAttributedString, color: NSColor)
        }

        let kind: Kind
        /// A flexible piece with no measured width takes all the room the fixed pieces leave.
        var size: CGSize
        var flexible = false
        var help: String?
        var spoken: String?
    }

    private static let iconSize: CGFloat = 15
    private static let badgeHeight: CGFloat = 17
    private static let unmeasured = CGFloat.greatestFiniteMagnitude

    /// Right-aligned figures draw in the whole cell, so they need no measuring either.
    private static let trailingParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = .right
        return style
    }()

    private static var lineHeights: [NSFont: CGFloat] = [:]

    /// One line of `font`, as string drawing measures it. Measuring every cell's text costs more than drawing it.
    private static func lineHeight(_ font: NSFont) -> CGFloat {
        if let cached = lineHeights[font] { return cached }
        let height = ceil(NSAttributedString(string: "Ag", attributes: [.font: font]).size().height)
        lineHeights[font] = height
        return height
    }

    private static var badgeWidths: [String: CGFloat] = [:]

    /// Status badges repeat a handful of strings, so their widths are measured once.
    private static func badgeWidth(_ label: NSAttributedString) -> CGFloat {
        if let cached = badgeWidths[label.string] { return cached }
        let width = ceil(label.size().width) + 10
        if badgeWidths.count >= 256 { badgeWidths.removeAll(keepingCapacity: true) }
        badgeWidths[label.string] = width
        return width
    }

    var pieces: [Piece] = []
    var spacing: CGFloat = 0
    var leading: CGFloat = 0
    var mark = false
    var help: String?
    var elapsedSince: Double?

    var hasHelp: Bool { help != nil || pieces.contains { $0.help != nil } }

    init() {}

    init(_ content: TrafficCellContent, emphasized: Bool) {
        switch content {
        case .builtIn(let value): self.init(value, emphasized: emphasized)
        case .header(let value): self.init(value, emphasized: emphasized)
        }
    }

    /// Text on the selected row gives way to the selection's ink, as SelectionInk does for SwiftUI text.
    private static func ink(_ color: NSColor, selected: Bool, emphasized: Bool) -> NSColor {
        emphasized ? Theme.Native.onSelection : selected ? Theme.Native.ink : color
    }

    private static func text(_ string: String, font: NSFont, color: NSColor, kern: CGFloat? = nil,
                             trailing: Bool = false) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: trailing ? trailingParagraph : URLStyle.rowParagraph]
        if let kern { attributes[.kern] = kern }
        return NSAttributedString(string: string, attributes: attributes)
    }

    /// A line of text. Pass `measured` when another piece follows it, or when it must keep its width.
    private static func textPiece(_ string: NSAttributedString, font: NSFont, measured: Bool = false, flexible: Bool = true,
                                  help: String? = nil, spoken: String? = nil) -> Piece {
        let width = measured ? ceil(string.size().width) : unmeasured
        return Piece(kind: .text(string), size: CGSize(width: width, height: lineHeight(font)),
                     flexible: flexible, help: help, spoken: spoken ?? string.string)
    }

    private static var symbols: [String: NSImage] = [:]

    private static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)/\(size)/\(weight.rawValue)"
        if let cached = symbols[key] { return cached }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
        if let image { symbols[key] = image }
        return image
    }

    private static func symbolPiece(_ name: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor,
                                    help: String? = nil, spoken: String? = nil) -> Piece {
        let image = symbol(name, size: size, weight: weight)
        return Piece(kind: .symbol(image, color: color), size: image?.size ?? .zero, help: help, spoken: spoken)
    }

    private init(_ content: BuiltInTrafficCellContent, emphasized: Bool) {
        let row = content.row
        let selected = content.selected
        func ink(_ color: NSColor) -> NSColor { Self.ink(color, selected: selected, emphasized: emphasized) }
        func figure(_ string: String, _ color: NSColor, help: String? = nil) {
            pieces = [Self.textPiece(Self.text(string, font: Theme.Native.meta, color: ink(color), trailing: true),
                                     font: Theme.Native.meta)]
            self.help = help
        }
        switch content.column {
        case .arrival:
            let number = row.arrival.formatted()
            pieces = [Self.textPiece(Self.text(number, font: Theme.Native.figures, color: Theme.Native.ink),
                                     font: Theme.Native.figures)]
            help = number
        case .method:
            leading = 5
            mark = selected && !emphasized
            let spoken = row.accessibilityName + (content.baseline ? ", Comparison baseline" : "")
                + (content.paused.map { ", paused \($0.rawValue)" } ?? "")
            pieces = [Self.textPiece(Self.text(row.method, font: Theme.Native.metaBold,
                                               color: ink(Theme.methodHue(row.method).native)),
                                     font: Theme.Native.metaBold, spoken: spoken)]
        case .url:
            spacing = 5
            if content.baseline {
                pieces.append(Self.symbolPiece("bookmark.fill", color: ink(Theme.Native.blue), help: "Comparison baseline"))
            }
            if let simulation = row.simulationDetail {
                pieces.append(Self.symbolPiece(RuleDecision.simulationSymbol, color: ink(Theme.Native.orange),
                                               help: simulation, spoken: simulation))
            }
            let shown = URLStyle.rowInput(host: row.host, path: row.path[...])
            let url = emphasized || selected
                ? URLStyle.plainRowText(host: shown.host, path: shown.path, color: ink(Theme.Native.ink))
                : URLStyle.row(host: shown.host, path: shown.path, hueKey: row.hostKey)
            pieces.append(Self.textPiece(url, font: Theme.Native.mono, measured: row.ruleDecision != nil))
            if let decision = row.ruleDecision {
                let color = ink(Theme.Native.purple)
                let label = Self.text(decision.shortID, font: Theme.Native.meta, color: color)
                let image = Self.symbol(decision.symbol, size: 11)
                let size = label.size()
                let width = (image?.size.width ?? 0) + 3 + ceil(size.width) + 8
                pieces.append(Piece(kind: .chip(image, label, color: color),
                                    size: CGSize(width: width, height: ceil(size.height) + 4),
                                    help: "\(decision.summary) · \(decision.id.uuidString)",
                                    spoken: "Rule \(decision.summary), full ID \(decision.id.uuidString)"))
            }
        case .app:
            spacing = 6
            help = row.appHelp
            pieces = [Piece(kind: .icon(row.appIcon, name: row.appName, emphasized: emphasized),
                            size: CGSize(width: Self.iconSize, height: Self.iconSize)),
                      Self.textPiece(Self.text(row.appName, font: Theme.Native.control, color: ink(Theme.Native.secondary)),
                                     font: Theme.Native.control)]
        case .status:
            spacing = 4
            if let paused = content.paused {
                let title = paused == .request ? "Paused request" : "Paused response"
                pieces = [Self.symbolPiece("pause.circle.fill", color: ink(Theme.Native.purple), help: title, spoken: title)]
            } else {
                let shown = row.statusCode.map(String.init) ?? row.status
                let spoken = StatusBadge.accessibilityLabel(text: shown, pending: row.pending, mocked: row.mocked)
                if row.pending {
                    pieces = [Self.symbolPiece("ellipsis", size: 11, weight: .bold, color: ink(Theme.Native.tertiary), spoken: spoken)]
                } else {
                    let hue = Theme.statusHue(code: row.statusCode, error: row.errored).native
                    let label = Self.text(shown, font: Theme.Native.metaSemibold, color: ink(hue))
                    pieces = [Piece(kind: .badge(label, hue: hue, emphasized: emphasized),
                                    size: CGSize(width: Self.badgeWidth(label), height: Self.badgeHeight),
                                    flexible: true, spoken: spoken)]
                }
                if row.mocked {
                    let font = NSFont.systemFont(ofSize: 8.5, weight: .bold)
                    let mock = Self.text("MOCK", font: font, color: ink(Theme.Native.purple), kern: 0.4)
                    pieces.append(Self.textPiece(mock, font: font, measured: true, flexible: false))
                    pieces[pieces.count - 1].spoken = nil
                }
            }
        case .duration:
            if let start = row.openTunnelStarted {
                elapsedSince = start
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: Theme.Native.meta, .foregroundColor: ink(Theme.durationHue(milliseconds: nil).native),
                    .paragraphStyle: Self.trailingParagraph]
                pieces = [Piece(kind: .elapsed(since: start, attributes: attributes),
                                size: CGSize(width: Self.unmeasured, height: Self.lineHeight(Theme.Native.meta)), flexible: true)]
            } else {
                figure(row.duration, Theme.durationHue(milliseconds: row.milliseconds).native)
            }
        case .size:
            figure(row.size, Theme.Native.secondary, help: row.sizeHelp)
        case .requestBody, .responseBody:
            let bytes = content.column == .requestBody ? row.requestBytes : row.responseBytes
            figure(bytes.map(TrafficRow.byteCount) ?? "—", Theme.Native.secondary,
                   help: bytes.map { "\($0.formatted()) bytes" } ?? "Body size unavailable")
        case .transport, .host, .path, .query, .code, .statusText, .date, .started, .finished, .destination, .tools, .note:
            let value = content.column.text(for: row)
            pieces = [Self.textPiece(Self.text(value ?? "—", font: Theme.Native.control, color: Theme.Native.ink),
                                     font: Theme.Native.control)]
            help = value
        case .header:
            break
        }
    }

    private init(_ content: HeaderTrafficCellContent, emphasized: Bool) {
        func ink(_ color: NSColor) -> NSColor { Self.ink(color, selected: content.selected, emphasized: emphasized) }
        spacing = 5
        let indicators = (content.value.repeats > 0 ? ["+\(content.value.repeats)"] : [])
            + (content.value.partial && content.value.hasMatch ? ["Partial"] : [])
        pieces = [Self.textPiece(Self.text(content.value.text, font: Theme.Native.mono, color: ink(Theme.Native.ink)),
                                 font: Theme.Native.mono, measured: !indicators.isEmpty,
                                 spoken: "\(content.title) · \(content.value.spokenValue)")]
        for label in indicators {
            var piece = Self.textPiece(Self.text(label, font: Theme.Native.meta, color: ink(Theme.Native.secondary)),
                                       font: Theme.Native.meta, measured: true, flexible: false)
            piece.spoken = nil
            pieces.append(piece)
        }
    }

    private func elapsedText(_ piece: Piece) -> NSAttributedString? {
        guard case .elapsed(let start, let attributes) = piece.kind else { return nil }
        return NSAttributedString(string: TunnelInspector.duration(started: start, ended: Date().timeIntervalSince1970),
                                  attributes: attributes)
    }

    /// Each piece's rectangle in a flipped cell, centred vertically and snapped to pixels.
    private func frames(in bounds: NSRect, scale: CGFloat) -> [NSRect] {
        var sizes = pieces.map(\.size)
        let gaps = spacing * CGFloat(max(0, pieces.count - 1))
        let fixed = zip(pieces, sizes).reduce(CGFloat(0)) { $0 + ($1.0.flexible ? 0 : $1.1.width) }
        var room = max(0, bounds.width - leading - gaps - fixed)
        for index in pieces.indices where pieces[index].flexible {
            sizes[index].width = min(sizes[index].width, room)
            room -= sizes[index].width
        }
        var x = leading
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        return sizes.map { size in
            defer { x += size.width + spacing }
            return NSRect(x: snap(x), y: snap((bounds.height - size.height) / 2), width: size.width, height: size.height)
        }
    }

    func draw(in bounds: NSRect, scale: CGFloat) {
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        if mark {
            Theme.Native.selectionMark.setFill()
            NSBezierPath(roundedRect: NSRect(x: leading - 4, y: (bounds.height - 15) / 2, width: 2, height: 15),
                         xRadius: 1, yRadius: 1).fill()
        }
        for (piece, frame) in zip(pieces, frames(in: bounds, scale: scale)) where frame.width > 0 {
            switch piece.kind {
            case .text(let text):
                text.draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            case .elapsed:
                elapsedText(piece)?.draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            case .badge(let label, let hue, let emphasized):
                (emphasized ? Theme.Native.selectionBadgeFill : hue.withAlphaComponent(0.14)).setFill()
                NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
                // Interrupted is wider than the Status column; let it shrink a little rather than truncate.
                var shown = label
                let natural = piece.size.width - 10
                let room = max(0, frame.width - 10)
                if room < natural, natural > 0, let font = label.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
                    let scaled = NSMutableAttributedString(attributedString: label)
                    let size = font.pointSize * max(0.85, room / natural)
                    scaled.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: size, weight: .semibold),
                                        range: NSRange(location: 0, length: scaled.length))
                    shown = scaled
                }
                let height = ceil(shown.size().height)
                shown.draw(with: NSRect(x: frame.minX + 5, y: snap(bounds.midY - height / 2), width: room, height: height),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            case .symbol(let image, let color):
                if let image { Self.tinted(image, color: color, in: frame, scale: scale) }
            case .icon(let source, let name, let emphasized):
                let key = Self.iconKey(source, name: name, emphasized: emphasized, scale: scale)
                let size = frame.size
                if let art = Self.bitmap(key, size: size, scale: scale, draw: {
                    Self.drawIcon(source, name: name, emphasized: emphasized, in: NSRect(origin: .zero, size: size), scale: scale)
                }) {
                    Self.blit(art, in: frame)
                }
            case .chip(let image, let label, let color):
                color.withAlphaComponent(0.2).setFill()
                NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
                var x = frame.minX + 4
                if let image {
                    Self.tinted(image, color: color, in: NSRect(x: x, y: snap(bounds.midY - image.size.height / 2),
                                                                width: image.size.width, height: image.size.height), scale: scale)
                    x += image.size.width + 3
                }
                let height = ceil(label.size().height)
                label.draw(with: NSRect(x: x, y: snap(bounds.midY - height / 2), width: frame.maxX - 4 - x, height: height),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }
    }

    private static var bitmaps: [String: CGImage] = [:]

    /// Small art rendered once for a colour and scale. Tinting a template or scaling an app icon afresh
    /// for every cell costs more than the rest of the row. `draw` works in an unflipped space of `size` points.
    private static func bitmap(_ key: String, size: CGSize, scale: CGFloat, draw: () -> Void) -> CGImage? {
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
    private static func blit(_ image: CGImage, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    /// A dynamic colour as it resolves in the appearance being drawn, to key cached art.
    private static func resolved(_ color: NSColor) -> UInt32 {
        guard let color = color.usingColorSpace(.sRGB) else { return 0 }
        func channel(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return channel(color.redComponent) << 24 | channel(color.greenComponent) << 16
            | channel(color.blueComponent) << 8 | channel(color.alphaComponent)
    }

    private static func tinted(_ image: NSImage, color: NSColor, in rect: NSRect, scale: CGFloat) {
        let key = "symbol|\(ObjectIdentifier(image).hashValue)|\(resolved(color))|\(scale)"
        let size = rect.size
        if let art = bitmap(key, size: size, scale: scale, draw: { fill(image, in: NSRect(origin: .zero, size: size), with: color) }) {
            blit(art, in: rect)
        }
    }

    /// Paints a template image in one colour, in an unflipped context.
    private static func fill(_ image: NSImage, in rect: NSRect, with color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var proposed = rect
        guard let mask = image.cgImage(forProposedRect: &proposed, context: NSGraphicsContext.current, hints: nil) else { return }
        context.saveGState()
        context.clip(to: rect, mask: mask)
        context.setFillColor(color.cgColor)
        context.fill(rect)
        context.restoreGState()
    }

    private static func iconKey(_ source: AppIconSource, name: String, emphasized: Bool, scale: CGFloat) -> String {
        let ink = emphasized ? resolved(Theme.Native.onSelection) : 0
        switch source {
        case .bundle(let id, let path):
            // An app that is not installed falls back to its monogram, which depends on the name.
            return "bundle|\(id)|\(path ?? "")|\(name)|\(ink)|\(scale)"
        case .terminal: return "terminal|\(ink == 0 ? resolved(Theme.Native.secondary) : ink)|\(scale)"
        case .mitten: return "mitten|\(ink == 0 ? resolved(Theme.Native.live) : ink)|\(scale)"
        case .fallback:
            let hue = Theme.appHueName(for: name)
            return "monogram|\(name.first.map(String.init) ?? "")|\(hue)|\(ink == 0 ? resolved(hue.native) : ink)|\(scale)"
        }
    }

    /// Draws an app's icon in an unflipped context.
    private static func drawIcon(_ source: AppIconSource, name: String, emphasized: Bool, in rect: NSRect, scale: CGFloat) {
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let ink = emphasized ? Theme.Native.onSelection : nil
        switch source {
        case .bundle(let id, let path):
            if let image = AppIcons.installedBundleIcon(id: id, capturedPath: path) {
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                           hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)])
            } else {
                drawMonogram(name, ink: ink, in: rect)
            }
        case .terminal:
            if let image = symbol("terminal", size: rect.width * 0.85, weight: .medium) {
                let size = image.size
                fill(image, in: NSRect(x: snap(rect.midX - size.width / 2), y: snap(rect.midY - size.height / 2),
                                       width: size.width, height: size.height), with: ink ?? Theme.Native.secondary)
            }
        case .mitten:
            if let image = NSImage(named: "KittenTemplate") { fill(image, in: rect.insetBy(dx: 1, dy: 1), with: ink ?? Theme.Native.live) }
        case .fallback:
            drawMonogram(name, ink: ink, in: rect)
        }
    }

    /// AppMonogram, drawn: the app's initial on a tinted chip, or outlined on a selection.
    private static func drawMonogram(_ name: String, ink: NSColor?, in rect: NSRect) {
        let hue = ink ?? Theme.appHueName(for: name).native
        let radius = rect.width * 0.28
        if ink == nil {
            hue.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        } else {
            hue.withAlphaComponent(0.45).setStroke()
            let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            border.lineWidth = 1
            border.stroke()
        }
        let base = NSFont.systemFont(ofSize: rect.width * 0.62, weight: .bold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
        let letter = NSAttributedString(string: name.first.map { String($0).uppercased() } ?? "?",
                                        attributes: [.font: font, .foregroundColor: hue])
        let size = letter.size()
        letter.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    func help(at point: NSPoint, in bounds: NSRect) -> String? {
        for (piece, frame) in zip(pieces, frames(in: bounds, scale: 1)) {
            if let help = piece.help, frame.insetBy(dx: -2, dy: -4).contains(point) { return help }
        }
        return help
    }

    func spoken(in bounds: NSRect) -> [(text: String, frame: NSRect)] {
        zip(pieces, frames(in: bounds, scale: 1)).compactMap { piece, frame in
            if let text = elapsedText(piece) { return (text.string, frame) }
            return piece.spoken.map { ($0, frame) }
        }
    }
}
