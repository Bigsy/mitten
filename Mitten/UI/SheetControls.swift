import SwiftUI

extension View {
    /// A recessed, rounded surface for multi-line editors in sheets.
    func flatField() -> some View {
        background(Theme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .pixelBorder(Theme.fieldEdge, cornerRadius: 8)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// Code-like payloads must never acquire smart quotes, dashes or text replacements.
struct ReplayTextEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        editor.isRichText = false
        editor.smartInsertDeleteEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.textContainerInset = NSSize(width: 6, height: 7)
        editor.drawsBackground = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        editor.setAccessibilityLabel(label)
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let editor = scroll.documentView as! NSTextView
        editor.isEditable = context.environment.isEnabled
        if editor.string != text { editor.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ReplayTextEditor
        init(_ parent: ReplayTextEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.text = editor.string
        }
    }
}

// MARK: - Sheet and popover parts

extension View {
    /// A single-line field on the same recessed surface as the multi-line editors in `flatField()`.
    func lineField(mono: Bool = true) -> some View {
        textFieldStyle(.plain)
            .font(mono ? Theme.mono : Theme.control)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .pixelBorder(Theme.fieldEdge, cornerRadius: 6)
    }
}

/// A small-caps label over a field or group, with an optional plain hint after it.
struct FieldLabel: View {
    let title: String
    var hint: String?

    init(_ title: String, hint: String? = nil) {
        self.title = title
        self.hint = hint
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title.uppercased()).font(Theme.sectionHeader).tracking(0.7)
            if let hint { Text(hint).font(.system(size: 11)) }
        }
        .foregroundStyle(Theme.tertiary)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A short note under a field or at the end of a sheet. The icon says what kind of note it is.
struct SheetNote: View {
    let text: String
    var systemImage: String
    var tint: Color

    init(_ text: String, systemImage: String = "info.circle", tint: Color = Theme.secondary) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
    }

    /// A problem the user has to fix before the sheet can save.
    static func problem(_ text: String) -> SheetNote {
        SheetNote(text, systemImage: "exclamationmark.circle.fill", tint: Theme.failure)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage).font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(.system(size: 11))
        .foregroundStyle(tint)
    }
}

/// A quiet placeholder for a sheet or popover with nothing to show yet.
struct SheetEmptyState: View {
    let systemImage: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.tertiary)
                .padding(.bottom, 2)
            Text(title).font(Theme.control.weight(.semibold)).foregroundStyle(Theme.ink)
            Text(message)
                .font(Theme.control).foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 48).padding(.top, 22).padding(.bottom, 26)
        .accessibilityElement(children: .combine)
    }
}

/// The frame of Mitten's editing sheets: a title bar, the content, then a footer bar holding the actions.
struct SheetScaffold<Accessory: View, Content: View, Footer: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: title, subtitle: subtitle) { accessory }
            content
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            SheetFooter { footer }
        }
        .font(Theme.control)
        .background(Theme.canvas)
    }
}

/// A sheet's title bar. Use it on its own only when the content can't sit in a `SheetScaffold`.
struct SheetHeader<Accessory: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle {
                        Text(subtitle).font(Theme.control).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                accessory
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
            SheetRule()
        }
    }
}

/// A sheet's actions. The way out and then the main action go at the trailing end, anything else at the
/// leading end. The main action is purple for rules and paused traffic, amber when it starts a capture and
/// blue otherwise. Done is never coloured.
struct SheetFooter<Actions: View>: View {
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            SheetRule()
            HStack(spacing: 8) { actions }
                .padding(.horizontal, 20).padding(.vertical, 12)
        }
    }
}

extension SheetScaffold where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(title: title, subtitle: subtitle, accessory: { EmptyView() }, content: content, footer: footer)
    }
}

/// A line across a sheet or popover, one device pixel high.
struct SheetRule: View {
    @Environment(\.pixelLength) private var pixel

    var body: some View { Rectangle().fill(Theme.divider).frame(height: pixel).accessibilityHidden(true) }
}

/// The title row of a popover, above a hairline.
struct PopoverHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            SheetRule()
        }
    }
}

extension PopoverHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title: title, trailing: { EmptyView() })
    }
}

/// A read-only URL coloured as the traffic table and inspector show it.
struct HighlightedURL: View {
    let url: String
    var lineLimit: Int? = 1
    var font: Font = Theme.mono

    var body: some View {
        Text(URLStyle.attributed(url: url)).font(font).foregroundStyle(Theme.ink)
            .lineLimit(lineLimit).truncationMode(.middle)
    }
}
