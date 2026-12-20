import CoreGraphics
import Foundation
import ImageIO
import Observation

/// An image body, decoded for the Image view: a thumbnail of at most 4096 px on its long side, and what the
/// image says about itself.
struct ImagePreview: Equatable, @unchecked Sendable {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
    /// "PNG", "JPEG", "GIF", "WebP", "HEIC", "HEIF", "TIFF" or "BMP".
    let format: String
    let frames: Int
    /// Decoded bytes.
    let bytes: Int

    var pixelCompletenessNotice: String? {
        switch format {
        case "GIF", "WebP", "TIFF": "Pixel completeness unverified"
        default: nil
        }
    }

    /// "PNG · 1200 × 800 pixels · 48 KiB", with the frame count of an animation.
    var summary: String {
        var parts = [format, "\(pixelWidth.formatted()) × \(pixelHeight.formatted()) pixels", BodyText.size(bytes)]
        if frames > 1 { parts.append("first of \(frames.formatted()) frames") }
        if max(image.width, image.height) < max(pixelWidth, pixelHeight) {
            parts.append("shown at \(image.width.formatted()) × \(image.height.formatted())")
        }
        return parts.joined(separator: " · ")
    }

    func accessibilityLabel(_ title: String) -> String {
        var label = "\(title) image, \(format), \(pixelWidth) by \(pixelHeight) pixels"
        if frames > 1 { label += ", first of \(frames) frames" }
        if let pixelCompletenessNotice { label += ". \(pixelCompletenessNotice)" }
        return label
    }

    static func == (a: Self, b: Self) -> Bool {
        a.image === b.image && a.pixelWidth == b.pixelWidth && a.pixelHeight == b.pixelHeight && a.format == b.format
            && a.frames == b.frames && a.bytes == b.bytes
    }
}

/// Reads image bodies for the Image view: the
/// decoded bytes of a body stored complete, at most 64 MiB of them through the decoder's capped steps, then an
/// ImageIO thumbnail. Never on the main thread.
enum ImageLoader {
    static let decodedLimit = 64 << 20
    static let thumbnailLimit = 4096
    /// ImageIO downsamples while it decodes, but its time still grows with the pixels: a 900 megapixel PNG
    /// of 2.6 MB takes about five seconds. Larger images are described, not drawn.
    static let pixelLimit = 100_000_000

    /// The formats the view draws, by ImageIO's type identifier.
    static let formats: [String: String] = [
        "public.png": "PNG", "public.jpeg": "JPEG", "com.compuserve.gif": "GIF", "org.webmproject.webp": "WebP",
        "public.heic": "HEIC", "public.heif": "HEIF", "public.tiff": "TIFF", "com.microsoft.bmp": "BMP",
    ]
    static let formatList = "PNG, JPEG, GIF, WebP, HEIC, TIFF and BMP"

    enum Problem: LocalizedError, Equatable {
        /// Only part of the body was kept.
        case incomplete
        case tooLarge
        case notDecoded(String)
        case notImage(String)
        case unsupported(String)
        case truncated(String)
        case damaged(String)
        case tooManyPixels(Int, Int)
        case tooComplex(String)

        var errorDescription: String? {
            switch self {
            case .incomplete: "The Image view needs the whole body, and only part of it was kept"
            case .tooLarge: "Not shown: the decoded image is larger than \(BodyText.size(ImageLoader.decodedLimit))"
            case .notDecoded(let reason): "Not shown: \(reason.prefix(1).lowercased() + reason.dropFirst())"
            case .notImage(let mime):
                mime.isEmpty ? "Not shown: the body is not an image Mitten can read"
                    : "Not shown: the body is not an image, though its Content-Type is \(mime.prefix(60))"
            case .unsupported(let type): "Not shown: \(type.prefix(60)) images are not previewed. Mitten previews \(ImageLoader.formatList)"
            case .truncated(let format): "Not shown: the \(format) data ends early"
            case .damaged(let format): "Not shown: the \(format) data is damaged"
            case .tooComplex(let format): "Not shown: the \(format) file has more structure than Mitten checks"
            case .tooManyPixels(let width, let height):
                "Not shown: \(width.formatted()) × \(height.formatted()) pixels is more than the \(ImageLoader.pixelLimit / 1_000_000) megapixels Mitten previews"
            }
        }
    }

    /// Media types the Image view is offered for. SVG is text.
    static func isImage(_ mime: String) -> Bool {
        mime.hasPrefix("image/") && !mime.hasSuffix("+xml") && mime != "image/svg"
    }

    /// What a pane decodes: a body kept on disk, while its Image view shows. A kept prefix is not read.
    static func request(flowID: String, side: StoredRecord.Side, message: MessageSnapshot, showing: Bool) -> BodyRequest? {
        guard showing, let request = BodyRequest(flowID: flowID, side: side, message: message), request.stored.complete else {
            return nil
        }
        return request
    }

    static func load(_ request: BodyRequest, from spool: BodySpool) throws -> ImagePreview {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard request.stored.complete else { throw Problem.incomplete }
        return try load(request, source: BodyLoader.open(request, in: spool))
    }

    /// Runs `load` in a detached task, cancelled with the calling task.
    static func loadDetached(_ request: BodyRequest, _ spool: BodySpool) async throws -> ImagePreview {
        try await offMain { try load(request, from: spool) }
    }

    static func load(_ request: BodyRequest, source: any WireSource, decodedLimit: Int = decodedLimit) throws -> ImagePreview {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard request.stored.complete else { throw Problem.incomplete }
        var data = Data()
        let outcome: BodyDecoder.Outcome
        do {
            outcome = try BodyDecoder.decode(encoding: request.stored.encoding, cap: decodedLimit,
                                             read: BodyLoader.reads(source), write: { data.append($0) })
        } catch let failure as BodyDecoder.Failure {
            throw Problem.notDecoded(failure.label)
        } catch is BodyReader.Failure {
            throw BodyLoader.Problem.damaged
        }
        switch outcome.end {
        case .capped, .exhausted: throw Problem.tooLarge
        case .truncated, .complete: break
        }
        // A body kept whole must decode to its end.
        if let coding = outcome.unfinished { throw Problem.notDecoded(BodyDecoder.Failure.incomplete(coding).label) }
        try Task.checkCancellation()
        return try image(from: data, mime: request.mediaType.mime)
    }

    private static func check(_ integrity: ImageIntegrity, _ format: String) throws {
        switch integrity {
        case .whole: return
        case .truncated: throw Problem.truncated(format)
        case .damaged: throw Problem.damaged(format)
        case .tooComplex: throw Problem.tooComplex(format)
        }
    }

    /// Decodes one image from its bytes: checks the format, its end and its pixel count, then draws a thumbnail.
    static func image(from data: Data, mime: String = "") throws -> ImagePreview {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String? else {
            throw Problem.notImage(mime)
        }
        guard let format = formats[type] else {
            throw Problem.unsupported(type.split(separator: ".").last.map { String($0).uppercased() } ?? type)
        }
        try check(ImageIntegrity.container(data, type: type), format)
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            throw Problem.damaged(format)
        }
        guard width <= pixelLimit / height else {
            throw Problem.tooManyPixels(width, height)
        }
        try check(ImageIntegrity.raster(data, type: type), format)
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: min(thumbnailLimit, max(width, height)),
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Decoded now, here, so drawing on the main thread never decodes.
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Problem.damaged(format)
        }
        try Task.checkCancellation()
        return ImagePreview(image: image, pixelWidth: width, pixelHeight: height, format: format,
                            frames: CGImageSourceGetCount(source), bytes: data.count)
    }
}

/// The selected pane's image (`LoadedPane` with the image loader).
typealias ImagePane = LoadedPane<ImagePreview>

extension LoadedPane where Value == ImagePreview {
    convenience init() {
        self.init(loader: { try await ImageLoader.loadDetached($0, $1) })
    }

    var preview: ImagePreview? { value }
}
