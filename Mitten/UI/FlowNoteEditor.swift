import AppKit
import SwiftUI

struct FlowNoteLine {
    let note: String?
    let enabled: Bool
    let open: (NSButton) -> Void

    var button: some View {
        Opener(title: note == nil ? "Add Note…" : "Edit Note…", enabled: enabled, open: open)
            .fixedSize()
    }

    @ViewBuilder var summary: some View {
        if let note {
            Text(verbatim: String(note.prefix { !$0.isNewline }))
                .lineLimit(1)
                .foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("flow-note-summary")
        }
    }

    func row(@ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 8) {
            button
            actions()
            summary
            Spacer(minLength: 0)
        }
        .font(Theme.control)
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        .background(Theme.chrome)
    }

    private struct Opener: NSViewRepresentable {
        let title: String
        let enabled: Bool
        let open: (NSButton) -> Void

        func makeNSView(context: Context) -> NoteButton {
            let button = NoteButton()
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.focusRingType = .exterior
            button.target = button
            button.action = #selector(NoteButton.activate)
            button.setAccessibilityIdentifier("flow-note-button")
            return button
        }

        func updateNSView(_ button: NoteButton, context: Context) {
            if button.title != title { button.title = title }
            button.isEnabled = enabled
            button.open = open
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NoteButton, context: Context) -> CGSize? {
            nsView.intrinsicContentSize
        }
    }

    private final class NoteButton: KeyLoopButton {
        var open: ((NSButton) -> Void)?
        @objc func activate() { open?(self) }
    }
}

/// A plain-text AppKit editor with a key-view loop owned by the sheet.
@MainActor
final class FlowNoteEditor: NSObject, NSTextViewDelegate {
    let window: NSWindow
    private let field = NoteTextView()
    private let cancelButton = SheetButton(title: "Cancel", target: nil, action: nil)
    private let applyButton = SheetButton(title: "Apply", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let apply: (String) throws -> Void
    private let parent: SheetParent
    private var current = true

    init(text: String, parent: SheetParent, apply: @escaping (String) throws -> Void) {
        self.apply = apply
        self.parent = parent
        window = NSWindow(contentRect: NSRect(origin: .zero, size: parent.openingSize(for: .note)),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.contentMinSize = parent.minimumSize(for: .note)
        NotificationCenter.default.addObserver(self, selector: #selector(resized),
                                               name: NSWindow.didEndLiveResizeNotification, object: window)
        window.title = "Flow Note"
        window.backgroundColor = NSColor(named: "TrafficCanvas")
        let title = NSTextField(labelWithString: "Flow Note")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = NSColor(named: "InspectorInk")
        let help = NSTextField(labelWithString: "Use File → Save Capture to keep this note.")
        help.font = .systemFont(ofSize: 11)
        help.textColor = NSColor(named: "InspectorSecondary")
        status.font = .systemFont(ofSize: 11)
        status.textColor = NSColor(named: "TrafficFailure")
        status.setAccessibilityIdentifier("flow-note-error")

        let editor = makeTextArea(text: text, title: title)
        let details = NSStackView(views: [editor, help, status])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8

        cancelButton.makeFlat()
        applyButton.makeFlat(solid: Theme.Palette.blue.nsColor)
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        applyButton.target = self
        applyButton.action = #selector(submit)
        applyButton.keyEquivalent = "\r"
        applyButton.keyEquivalentModifierMask = .command
        let controls = NSStackView(views: [cancelButton, applyButton])
        controls.orientation = .horizontal
        controls.spacing = 8

        // The note takes the height the other rows don't need.
        editor.setContentHuggingPriority(.init(1), for: .vertical)
        for row in [help, status] { row.setContentHuggingPriority(.required, for: .vertical) }
        let content = NSView()
        window.contentView = content
        let (top, bottom) = (Hairline(), Hairline())
        for view in [title, top, details, bottom, controls] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            details.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            details.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            // The same measurements as `SheetScaffold`.
            title.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            top.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            details.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 16),
            bottom.topAnchor.constraint(equalTo: details.bottomAnchor, constant: 16),
            controls.topAnchor.constraint(equalTo: bottom.bottomAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            editor.widthAnchor.constraint(equalTo: details.widthAnchor),
            editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            status.widthAnchor.constraint(equalTo: details.widthAnchor),
            controls.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window.autorecalculatesKeyViewLoop = false
        window.initialFirstResponder = field
        field.nextKeyView = cancelButton
        cancelButton.nextKeyView = applyButton
        applyButton.nextKeyView = field
    }

    private func makeTextArea(text: String, title: NSTextField) -> NSView {
        field.isRichText = false
        field.importsGraphics = false
        field.allowsUndo = true
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.textContainerInset = NSSize(width: 6, height: 7)
        field.drawsBackground = false
        field.isVerticallyResizable = true
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.textContainer?.containerSize = NSSize(width: 380, height: CGFloat.greatestFiniteMagnitude)
        field.frame.size = NSSize(width: 380, height: 140)
        field.string = text
        field.delegate = self
        field.setAccessibilityLabel("Flow note")
        field.setAccessibilityTitleUIElement(title)
        field.setAccessibilityIdentifier("flow-note-field")
        let scroll = NSScrollView()
        scroll.documentView = field
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // The same recessed surface as `flatField()` in the SwiftUI sheets.
        let surface = FieldBox()
        surface.boxType = .custom
        surface.titlePosition = .noTitle
        surface.cornerRadius = 8
        surface.borderColor = Theme.Palette.fieldEdge.nsColor
        surface.fillColor = Theme.Palette.field.nsColor
        surface.contentViewMargins = .zero
        surface.contentView = scroll
        return surface
    }

    func invalidate() {
        guard current else { return }
        current = false
        field.string = ""
        field.isEditable = false
        field.isSelectable = false
        field.undoManager?.removeAllActions()
        applyButton.isEnabled = false
        cancelButton.title = "Close"
        cancelButton.makeFlat()
        window.makeFirstResponder(cancelButton)
        showProblem(.expired)
    }

    func textDidChange(_ notification: Notification) {
        if current { status.stringValue = "" }
    }

    @objc private func resized() {
        if let size = window.contentView?.frame.size { parent.remember(size, for: .note) }
    }

    @objc private func submit() {
        guard current else { return }
        do {
            try apply(field.string)
            window.sheetParent?.endSheet(window, returnCode: .OK)
        } catch FlowStore.NoteError.expired {
            invalidate()
        } catch {
            window.makeFirstResponder(field)
            showProblem(.tooLong)
        }
    }

    @objc private func cancel() {
        window.sheetParent?.endSheet(window, returnCode: .cancel)
    }

    private func showProblem(_ problem: FlowStore.NoteError) {
        let message = problem.localizedDescription
        status.stringValue = message
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// The AppKit counterpart of `SheetRule`.
    private final class Hairline: NSView {
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: 1 / (window?.backingScaleFactor ?? 1))
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            invalidateIntrinsicContentSize()
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor(named: "InspectorDivider")?.setFill()
            bounds.fill()
        }
    }

    /// A box whose outline is one device pixel wide.
    private final class FieldBox: NSBox {
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            borderWidth = 1 / (window?.backingScaleFactor ?? 1)
        }
    }

    private final class NoteTextView: NSTextView {
        override func insertTab(_ sender: Any?) { window?.selectNextKeyView(self) }
        override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(self) }
    }

    /// Flat, filled, with small corners: the AppKit counterpart of `FlatButtonStyle`.
    private final class SheetButton: NSButton {
        private var fill = Theme.Palette.controlFill.nsColor
        private var pressedFill = Theme.Palette.controlHover.nsColor
        private var titleColor = NSColor(named: "InspectorInk") ?? .labelColor

        override var acceptsFirstResponder: Bool { true }
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
        override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.45 } }
        override var focusRingMaskBounds: NSRect { bounds }

        override var intrinsicContentSize: NSSize {
            NSSize(width: ceil(super.intrinsicContentSize.width) + 18, height: 28)
        }

        /// Restyles the current title. Call again after changing the title.
        func makeFlat(solid: NSColor? = nil) {
            isBordered = false
            focusRingType = .default
            if let solid {
                fill = solid
                pressedFill = solid
                titleColor = Theme.Palette.onSolid.nsColor
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: titleColor,
                .paragraphStyle: paragraph,
            ])
            invalidateIntrinsicContentSize()
        }

        override func draw(_ dirtyRect: NSRect) {
            (isHighlighted ? pressedFill : fill).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            super.draw(dirtyRect)
        }

        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }
}
