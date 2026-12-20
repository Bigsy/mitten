import AppKit
import SwiftUI

/// This mode can appear after the request pane is mounted. Its native button joins the window's key loop.
struct MultipartModeButton: View {
    let selected: Bool
    let horizontalPadding: CGFloat
    let action: () -> Void

    var body: some View {
        NativeButton(selected: selected, action: action)
            .frame(width: horizontalPadding * 2 + 60, height: 20)
            .background(selected ? Theme.canvas : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private struct NativeButton: NSViewRepresentable {
        let selected: Bool
        let action: () -> Void
        @Environment(\.isEnabled) private var enabled

        func makeNSView(context: Context) -> ModeButton {
            let button = ModeButton()
            button.isBordered = false
            button.focusRingType = .exterior
            button.target = button
            button.action = #selector(ModeButton.activate)
            button.setAccessibilityLabel("Request form data")
            return button
        }

        func updateNSView(_ button: ModeButton, context: Context) {
            button.open = action
            button.isEnabled = enabled
            button.setAccessibilitySelected(selected)
            button.attributedTitle = NSAttributedString(string: "Form Data", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .regular),
                .foregroundColor: selected ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ])
        }
    }

    private final class ModeButton: KeyLoopButton {
        var open: (() -> Void)?

        @objc func activate() { open?() }
    }
}

struct MultipartPartsView: View {
    let parts: [MultipartPart]
    @State private var selection: Int?
    private let columns = ["Field", "Filename", "Declared content type", "Bytes"]

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 450
            let available = geometry.size.width - 48
            let widths = [0.20, 0.24, 0.36, 0.20].map { $0 * available }
            VStack(spacing: 0) {
                if wide {
                    cells(columns, widths: widths)
                        .font(Theme.control.weight(.semibold))
                        .padding(.leading, 20)
                        .padding(.trailing, 12)
                        .padding(.vertical, 6)
                        .hairline()
                        .accessibilityHidden(true)
                }
                List(selection: $selection) {
                    ForEach(parts.indices, id: \.self) { index in
                        let values = labels(for: parts[index])
                        Group {
                            if wide {
                                cells(values, widths: widths)
                            } else {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .top, spacing: 8) {
                                        labeled(0, values)
                                        labeled(1, values)
                                    }
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(columns[2]).foregroundStyle(Theme.secondary)
                                            Text(verbatim: values[2]).font(Theme.mono)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        labeled(3, values).fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(zip(columns, values).map { "\($0.0): \($0.1)" }.joined(separator: ", "))
                        .tag(index)
                    }
                }
                .font(Theme.control)
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .accessibilityLabel("Request form parts")
                .accessibilityIdentifier("request-form-parts")
            }
        }
    }

    private func labeled(_ index: Int, _ values: [String]) -> some View {
        let label = Text(columns[index]).foregroundStyle(Theme.secondary)
        let value = Text(verbatim: values[index]).font(Theme.mono)
        return Text("\(label)  \(value)")
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labels(for part: MultipartPart) -> [String] {
        let filename = part.filename.map { $0.isEmpty ? "Empty filename" : $0 } ?? "Absent"
        let contentType = (part.contentType ?? "Unspecified") + (part.nested ? " · Opaque multipart" : "")
        let bytes = part.bytes.formatted() + (part.transferEncoded ? " encoded bytes" : "")
        return [part.field.isEmpty ? "Empty field name" : part.field, filename, contentType, bytes]
    }

    private func cells(_ values: [String], widths: [CGFloat]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(values.indices, id: \.self) { index in
                Text(verbatim: values[index])
                    .frame(width: widths[index], alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
