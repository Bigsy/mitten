import AppKit

struct PickedApp: Equatable, Sendable {
    let window: CGWindowID
    let process: ProcessIdentity
    let target: TargetLabel

    var scope: TrafficScope { .app(target) }

    func isCurrent() -> Bool {
        guard PickerWindowInfo.find(window, onScreen: false)?.owner == process.id,
              let current = ProcessCatalog.identity(process.id),
              process.isSameProcess(as: current),
              let path = AppIdentity.canonical(current.path), path == target.path else { return false }
        return AppIdentity.resolve(path: path).identity == target.appIdentity
    }
}

private struct PickerWindowInfo {
    let owner: pid_t
    let bounds: CGRect

    static func find(_ id: CGWindowID, onScreen: Bool = true) -> Self? {
        guard let windows = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements],
                                                      id) as? [[String: Any]],
              let match = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }),
              !onScreen || match[kCGWindowIsOnscreen as String] as? Bool == true,
              let layer = match[kCGWindowLayer as String] as? CGWindowLevel, isAppWindowLayer(layer),
              let owner = match[kCGWindowOwnerPID as String] as? pid_t, owner != getpid(),
              let value = match[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: value), !bounds.isEmpty else { return nil }
        return Self(owner: owner, bounds: bounds)
    }

    static func isAppWindowLayer(_ layer: CGWindowLevel) -> Bool {
        // Include floating, modal and utility windows. Desktop and menu layers are system chrome.
        layer >= CGWindowLevelForKey(.normalWindow) && layer < CGWindowLevelForKey(.mainMenuWindow)
    }
}

@MainActor
final class WindowAppPicker: NSObject, NSWindowDelegate {
    private struct Hit {
        let app: PickedApp
        let frame: CGRect
    }

    private var panels: [PickerPanel] = []
    private var refresh: Timer?
    private var highlighted: PickedApp?
    private var pressed: PickedApp?
    private var completion: ((PickedApp) -> Void)?

    func begin(_ completion: @escaping (PickedApp) -> Void) {
        guard panels.isEmpty, let primary = NSScreen.screens.first else { return }
        // Make one panel key for Escape. The other panels intercept clicks without taking key focus.
        let screens = NSScreen.screens
        let keyScreen = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? primary
        panels = screens.map { PickerPanel(screen: $0, keyboard: $0 == keyScreen, picker: self) }
        let key = panels.first { $0.canBecomeKey }
        self.completion = completion
        for panel in panels { panel.orderFrontRegardless() }
        key?.makeKey()
        guard key?.isKeyWindow == true else { cancel(); return }
        key?.makeFirstResponder(key?.contentView)
        key?.delegate = self

        NSCursor.crosshair.push()
        refresh = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHighlight(at: NSEvent.mouseLocation) }
        }
        updateHighlight(at: NSEvent.mouseLocation)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(environmentChanged),
                                                               name: name, object: nil)
        }
        for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.didHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged),
                                                   name: name, object: nil)
        }
    }

    func cancel() {
        guard !panels.isEmpty else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        if let refresh {
            refresh.invalidate()
            NSCursor.pop()
        }
        refresh = nil
        highlighted = nil
        pressed = nil
        completion = nil
        let closing = panels
        panels.removeAll()
        for panel in closing {
            panel.delegate = nil
            panel.orderOut(nil)
        }
    }

    @objc private func environmentChanged() { cancel() }
    func windowDidResignKey(_ notification: Notification) { cancel() }

    fileprivate func updateHighlight(at point: CGPoint) {
        display(hit(at: point))
    }

    private func display(_ hit: Hit?) {
        highlighted = hit?.app
        for panel in panels {
            let surface = panel.contentView as? PickerSurface
            surface?.highlight = hit.map { panel.convertFromScreen($0.frame) }
        }
    }

    fileprivate func press(at point: CGPoint) {
        let hit = hit(at: point)
        pressed = hit?.app == highlighted ? hit?.app : nil
        display(hit)
    }

    fileprivate func release(at point: CGPoint) {
        defer { pressed = nil }
        guard let pressed, let app = hit(at: point)?.app, pressed == app else { return }
        let deliver = completion
        cancel()
        deliver?(app)
    }

    private func hit(at point: CGPoint) -> Hit? {
        guard let panel = panels.first(where: { $0.frame.contains(point) }),
              let primary = NSScreen.screens.first,
              let id = CGWindowID(exactly: NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: panel.windowNumber)),
              let window = PickerWindowInfo.find(id),
              let running = NSRunningApplication(processIdentifier: window.owner), !running.isTerminated,
              let process = ProcessCatalog.identity(window.owner),
              let path = AppIdentity.canonical(process.path) else { return nil }
        let app = AppIdentity.resolve(path: path)
        // System chrome can have a WindowServer entry. A visible ineligible hit ends the search.
        guard running.activationPolicy == .regular || (app.bundleURL != nil && !app.system) else { return nil }
        let target = TargetLabel(name: app.name, pid: process.id, appIdentity: app.identity, path: app.path, system: app.system)
        let frame = Self.appKitFrame(for: window.bounds, primaryFrame: primary.frame)
        return Hit(app: PickedApp(window: id, process: process, target: target), frame: frame)
    }

    static func appKitFrame(for quartz: CGRect, primaryFrame: CGRect) -> CGRect {
        CGRect(x: quartz.minX + primaryFrame.minX, y: primaryFrame.maxY - quartz.maxY,
               width: quartz.width, height: quartz.height)
    }
}

private final class PickerPanel: NSPanel {
    private let keyboard: Bool
    override var canBecomeKey: Bool { keyboard }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen, keyboard: Bool, picker: WindowAppPicker) {
        self.keyboard = keyboard
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        acceptsMouseMovedEvents = true
        let surface = PickerSurface(frame: CGRect(origin: .zero, size: screen.frame.size))
        surface.picker = picker
        contentView = surface
        initialFirstResponder = surface
    }
}

private final class PickerSurface: NSView {
    weak var picker: WindowAppPicker?
    var highlight: CGRect? {
        didSet { if oldValue != highlight { needsDisplay = true } }
    }
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved, .cursorUpdate],
                                  owner: self)
        tracking = area
        addTrackingArea(area)
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { picker?.updateHighlight(at: NSEvent.mouseLocation) }
    override func mouseDown(with event: NSEvent) {
        if let window { picker?.press(at: window.convertPoint(toScreen: event.locationInWindow)) }
    }
    override func mouseUp(with event: NSEvent) {
        if let window { picker?.release(at: window.convertPoint(toScreen: event.locationInWindow)) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { picker?.cancel() } // Escape
    }

    override func draw(_ dirtyRect: NSRect) {
        // The low-opacity fill makes the entire panel mouse-opaque.
        NSColor.black.withAlphaComponent(0.04).setFill()
        bounds.fill()
        if let highlight {
            let outline = NSBezierPath(rect: highlight.insetBy(dx: 2, dy: 2))
            NSColor.white.setStroke()
            outline.lineWidth = 5
            outline.stroke()
            NSColor.systemBlue.setStroke()
            outline.lineWidth = 3
            outline.stroke()
        }
    }
}
