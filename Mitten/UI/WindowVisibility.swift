import AppKit
import SwiftUI

/// Reports whether any part of its window can be seen. It cannot while the window is minimised, on another Space or
/// covered by other windows, or while Mitten is hidden. Work that only changes what the window shows can wait until
/// it can be seen again.
///
/// A window that has never been on screen, such as one built off screen for a test, counts as visible.
struct WindowVisibilityReader: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var shown = false
        private var reported = true

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification,
                                                          object: window)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            shown = false
            guard let window else { return report(true) }
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
            occlusionChanged()
        }

        @objc private func occlusionChanged() {
            guard let window else { return report(true) }
            if window.isVisible || window.isMiniaturized { shown = true }
            report(!shown || window.occlusionState.contains(.visible))
        }

        private func report(_ visible: Bool) {
            guard visible != reported else { return }
            reported = visible
            // AppKit can move the view while SwiftUI updates, and state must not change during an update.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reported == visible else { return }
                self.changed(visible)
            }
        }
    }
}
