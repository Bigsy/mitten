import AppKit

/// An AppKit button inside a SwiftUI pane that joins the window's Tab loop: it accepts first responder and is a
/// key view while it is enabled and visible.
class KeyLoopButton: NSButton {
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

extension NSView {
    /// The first view of type `T` that passes `test`, depth first, this view before its subviews.
    /// The subtree under `excluding` is not searched.
    func firstDescendant<T: NSView>(_ type: T.Type, excluding: NSView? = nil, where test: (T) -> Bool = { _ in true }) -> T? {
        if let view = self as? T, test(view) { return view }
        for child in subviews where child !== excluding {
            if let found = child.firstDescendant(type, excluding: excluding, where: test) { return found }
        }
        return nil
    }
}
