import AppKit
import SwiftUI

struct SelectablePayload: NSViewRepresentable {
    let payload: FormattedPayload
    let label: String
    var revision: UUID?
    var highlight: NSRange?
    var traceValue: ((String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        let text = PayloadTextView(usingTextLayoutManager: true)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = text
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.usesFindPanel = false
        text.textContainerInset = NSSize(width: 5, height: 6)
        text.textContainer?.widthTracksTextView = true
        text.isHorizontallyResizable = false
        text.setAccessibilityLabel(label)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? PayloadTextView else { return }
        text.setAccessibilityLabel(label)
        text.traceValue = traceValue
        let coordinator = context.coordinator
        let changed = revision == nil ? coordinator.previous != payload : coordinator.revision != revision
        if changed {
            text.showHighlight(nil)
            coordinator.revision = revision
            coordinator.previous = revision == nil ? payload : nil
            rebuild(text, in: scroll)
        }
        text.showHighlight(highlight)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? PayloadTextView)?.traceValue = nil
    }

    private func rebuild(_ text: PayloadTextView, in scroll: NSScrollView) {
        text.payload = payload
        let attributed = NSMutableAttributedString(string: payload.string, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor(named: "InspectorInk") ?? .labelColor,
        ])
        for token in payload.tokens {
            let color: NSColor
            switch token.kind {
            case .key: color = NSColor(named: "JSONKey") ?? .labelColor
            case .string: color = NSColor(named: "JSONString") ?? .labelColor
            case .literal: color = NSColor(named: "JSONLiteral") ?? .labelColor
            }
            attributed.addAttribute(.foregroundColor, value: color, range: NSRange(location: token.offset, length: token.length))
        }
        text.textStorage?.setAttributedString(attributed)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: .zero)
    }

    final class Coordinator {
        var previous: FormattedPayload?
        var revision: UUID?
    }
}

/// Copy and Trace This Value both use the selection without display-only paragraph separators.
private final class PayloadTextView: NSTextView {
    var payload: FormattedPayload? { didSet { payloadRevision = UUID() } }
    var traceValue: ((String) -> Void)?
    private var payloadRevision = UUID()
    private var highlightedRange: NSRange?
    private var renderedHighlight: NSTextRange?

    func showHighlight(_ range: NSRange?) {
        guard highlightedRange != range, let layout = textLayoutManager, let content = layout.textContentManager else { return }
        highlightedRange = range
        if let old = renderedHighlight { layout.removeRenderingAttribute(.backgroundColor, for: old) }
        renderedHighlight = nil
        guard let range,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length),
              let highlight = NSTextRange(location: start, end: end) else { return }
        renderedHighlight = highlight
        layout.addRenderingAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.35), for: highlight)
        // Scroll the key's opening quote into view even when the key spans several display paragraphs.
        scrollRangeToVisible(NSRange(location: range.location, length: 1))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let selection = traceSelection
        let standard = super.menu(for: event)
        guard let selection, selection == traceSelection, traceText(for: selection) != nil else { return standard }
        let menu = standard?.copy() as? NSMenu ?? NSMenu()
        let trace = NSMenuItem(title: "Trace This Value", action: #selector(traceSelectedValue(_:)), keyEquivalent: "")
        trace.target = self
        trace.representedObject = selection
        let index = menu.items.firstIndex { $0.action == #selector(copy(_:)) }.map { $0 + 1 } ?? 0
        menu.insertItem(trace, at: index)
        return menu
    }

    private struct TraceSelection: Equatable {
        let range: NSRange
        let revision: UUID
    }

    private var traceSelection: TraceSelection? {
        guard traceValue != nil, selectedRanges.count == 1 else { return nil }
        let range = selectedRange()
        // Bound the temporary substring before validation. This allows quotes and space around a 256-byte value.
        guard range.location != NSNotFound, (1...512).contains(range.length) else { return nil }
        return TraceSelection(range: range, revision: payloadRevision)
    }

    private func traceText(for selection: TraceSelection) -> String? {
        guard let payload, let length = textStorage?.length, NSMaxRange(selection.range) <= length else { return nil }
        let text = payload.original(in: selection.range)
        return ValueTraceInput.normalized(text) == nil ? nil : text
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(traceSelectedValue(_:)) else { return super.validateMenuItem(item) }
        guard let selection = item.representedObject as? TraceSelection else { return false }
        return selection == traceSelection
    }

    @objc private func traceSelectedValue(_ item: NSMenuItem) {
        guard let selection = item.representedObject as? TraceSelection, selection == traceSelection,
              let value = traceText(for: selection) else { return }
        traceValue?(value)
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let payload, !payload.breaks.isEmpty else { return super.writeSelection(to: pboard, types: types) }
        let text = selectedRanges.map { payload.original(in: $0.rangeValue) }.joined(separator: "\n")
        pboard.clearContents()
        return pboard.setString(text, forType: .string)
    }
}
