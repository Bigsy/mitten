import AppKit
import SwiftUI

/// The sheets people can resize. Each opens at a size based on its window until someone drags it, then
/// at the size they last gave it.
enum ResizableSheet: String, CaseIterable {
    case request, mock, mapRemote, rewrite, simulation, conditions, webSocketMessage, pausedTraffic
    case graphQL, comparison, rewriteComparison, savedRules, ruleGroups, report, note

    /// The smallest size that keeps the form usable. A sheet only goes below it to fit on the screen.
    var minimum: CGSize {
        switch self {
        case .request: CGSize(width: 660, height: 580)
        case .mock: CGSize(width: 620, height: 580)
        case .mapRemote: CGSize(width: 620, height: 510)
        case .rewrite: CGSize(width: 620, height: 505)
        case .simulation: CGSize(width: 610, height: 480)
        case .conditions: CGSize(width: 674, height: 404)
        case .webSocketMessage: CGSize(width: 540, height: 385)
        case .pausedTraffic: CGSize(width: 575, height: 540)
        case .graphQL: CGSize(width: 570, height: 440)
        case .comparison: CGSize(width: 620, height: 360)
        case .rewriteComparison: CGSize(width: 640, height: 400)
        case .savedRules: CGSize(width: 620, height: 320)
        case .ruleGroups: CGSize(width: 620, height: 360)
        case .report: CGSize(width: 620, height: 420)
        case .note: CGSize(width: 420, height: 282)
        }
    }

    /// The size it opens at over a window with room for it.
    var preferred: CGSize {
        switch self {
        case .request: CGSize(width: 960, height: 820)
        case .mock: CGSize(width: 900, height: 820)
        case .mapRemote: CGSize(width: 760, height: 580)
        case .rewrite: CGSize(width: 860, height: 820)
        case .simulation: CGSize(width: 760, height: 560)
        case .conditions: CGSize(width: 860, height: 520)
        case .webSocketMessage: CGSize(width: 760, height: 560)
        case .pausedTraffic: CGSize(width: 860, height: 720)
        case .graphQL: CGSize(width: 900, height: 760)
        case .comparison: CGSize(width: 1_000, height: 700)
        case .rewriteComparison: CGSize(width: 900, height: 520)
        case .savedRules: CGSize(width: 1_000, height: 700)
        case .ruleGroups: CGSize(width: 840, height: 640)
        case .report: CGSize(width: 940, height: 630)
        case .note: CGSize(width: 520, height: 340)
        }
    }

    func minimum(on screen: CGSize?) -> CGSize {
        guard let screen else { return minimum }
        return CGSize(width: min(minimum.width, screen.width), height: min(minimum.height, screen.height))
    }

    /// The size to open at. A remembered size may be larger than the window, but not than the screen.
    func openingSize(over parent: CGSize?, on screen: CGSize?, remembered: CGSize?) -> CGSize {
        var size = remembered ?? preferred
        if remembered == nil, let parent {
            size = CGSize(width: min(size.width, parent.width - 72), height: min(size.height, parent.height - 64))
        }
        if let screen { size = CGSize(width: min(size.width, screen.width), height: min(size.height, screen.height)) }
        let least = minimum(on: screen)
        return CGSize(width: max(size.width, least.width), height: max(size.height, least.height))
    }

    private var defaultsKey: String { "sheetSize." + rawValue }

    func rememberedSize(in defaults: UserDefaults) -> CGSize? {
        guard let sides = defaults.array(forKey: defaultsKey) as? [Double], sides.count == 2,
              sides.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        return CGSize(width: sides[0], height: sides[1])
    }

    func remember(_ size: CGSize, in defaults: UserDefaults) {
        defaults.set([Double(size.width), Double(size.height)], forKey: defaultsKey)
    }
}

/// The window sheets open over, and where their sizes are remembered. The window is measured when a sheet
/// opens, so resizing it doesn't have to update every view that can present one.
struct SheetParent: Equatable {
    weak var window: NSWindow?
    /// Stands in for a window that isn't known yet.
    var fallback: CGSize?
    /// Nil in previews, which leave the app's own sizes alone.
    var defaults: UserDefaults?

    static func == (a: Self, b: Self) -> Bool {
        a.window === b.window && a.fallback == b.fallback && a.defaults === b.defaults
    }

    @MainActor var size: CGSize? {
        guard let window else { return fallback }
        let size = window.contentLayoutRect.size
        guard let screen else { return size }
        return CGSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
    }

    @MainActor private var screen: CGSize? { window?.screen?.visibleFrame.size }

    @MainActor func minimumSize(for sheet: ResizableSheet) -> CGSize { sheet.minimum(on: screen) }

    @MainActor func openingSize(for sheet: ResizableSheet) -> CGSize {
        sheet.openingSize(over: size, on: screen,
                          remembered: defaults.flatMap(sheet.rememberedSize))
    }

    func remember(_ size: CGSize, for sheet: ResizableSheet) {
        if let defaults { sheet.remember(size, in: defaults) }
    }
}

extension EnvironmentValues {
    @Entry var sheetParent = SheetParent()
}

extension View {
    /// Lets people resize this sheet and opens it at their last size. Put it on the sheet's outermost view:
    /// SwiftUI sizes the window when the sheet opens, and won't grow it when a view with a fixed frame is
    /// swapped for one with this. With `fittedWidth`, the sheet takes that width and its content's height
    /// instead, but no less than the minimum, for a list with nothing in it yet.
    func resizableSheet(_ sheet: ResizableSheet, fittedWidth: CGFloat? = nil) -> some View {
        modifier(ResizableSheetFrame(sheet: sheet, fittedWidth: fittedWidth))
    }
}

private struct ResizableSheetFrame: ViewModifier {
    let sheet: ResizableSheet
    let fittedWidth: CGFloat?
    @Environment(\.sheetParent) private var parent
    // Fixed once open. A new ideal size would resize the sheet under the pointer.
    @State private var opened: CGSize?

    func body(content: Content) -> some View {
        let size = opened ?? parent.openingSize(for: sheet)
        let least = parent.minimumSize(for: sheet)
        let fitted = fittedWidth != nil
        content
            .frame(minWidth: fittedWidth ?? least.width,
                   idealWidth: fittedWidth ?? size.width,
                   maxWidth: fittedWidth ?? .infinity,
                   minHeight: least.height,
                   idealHeight: fitted ? nil : size.height,
                   maxHeight: fitted ? nil : .infinity)
            .presentationSizing(.fitted)
            .background {
                LiveResizeReader { if !fitted { parent.remember($0, for: sheet) } }.frame(width: 0, height: 0)
            }
            .onAppear { opened = size }
    }
}

/// Reports the content size each time someone finishes dragging the window's edge. Layout changes don't count.
private struct LiveResizeReader: NSViewRepresentable {
    let ended: (CGSize) -> Void

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) { view.ended = ended }

    final class Reader: NSView {
        var ended: ((CGSize) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: nil)
            guard let window else { return }
            center.addObserver(self, selector: #selector(resized), name: NSWindow.didEndLiveResizeNotification, object: window)
        }

        @objc private func resized() {
            if let size = window?.contentView?.frame.size { ended?(size) }
        }
    }
}
