import SwiftUI

/// The Image view: the decoded thumbnail, fitted to the pane and never drawn larger than its pixels, on a quiet
/// checkerboard so transparency shows.
struct ImageBodyView: View {
    let preview: ImagePreview
    /// "Response": the accessibility label reads "Response image, PNG, 1200 by 800 pixels".
    let title: String

    var body: some View {
        GeometryReader { geometry in
            let available = CGSize(width: max(1, geometry.size.width - 20), height: max(1, geometry.size.height - 20))
            let natural = CGSize(width: CGFloat(preview.image.width), height: CGFloat(preview.image.height))
            let scale = min(1, available.width / natural.width, available.height / natural.height)
            Image(decorative: preview.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: natural.width * scale, height: natural.height * scale)
                .background(Checkerboard())
                .overlay { Rectangle().strokeBorder(Theme.divider, lineWidth: 0.5) }
                .accessibilityElement()
                .accessibilityLabel(preview.accessibilityLabel(title))
                .accessibilityAddTraits(.isImage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Eight-point squares in two close greys.
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let side: CGFloat = 8
            for row in 0..<Int(ceil(size.height / side)) {
                for column in 0..<Int(ceil(size.width / side)) where (row + column) % 2 == 1 {
                    context.fill(Path(CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)),
                                 with: .color(Theme.controlFill.opacity(0.6)))
                }
            }
        }
        .background(Theme.inspector)
    }
}
