import AppKit
import ImageIO
import UniformTypeIdentifiers

/// One image attached to a CLI chat message, already in a form Claude accepts.
struct ChatImage: Identifiable, Equatable {
    let id: String
    /// image/png, image/jpeg, image/gif or image/webp.
    let mediaType: String
    let data: Data
    let pixelSize: CGSize
    /// A small copy for the composer strip and the sent bubble.
    let thumbnail: NSImage
    static func == (a: ChatImage, b: ChatImage) -> Bool { a.id == b.id }
}

/// Paste, drop and picker all end here. Claude takes PNG, JPEG, GIF and WebP; anything else
/// that ImageIO reads (TIFF screenshots, HEIC photos) becomes PNG. Large images are scaled
/// down so the longest side is at most 2000 px and the base64 form fits in 5 MB.
enum ChatImageAttach {
    static let maxCount = 10
    static let maxSide = 2_000
    /// Raw bytes whose base64 form is at most 5 MB.
    static let maxBytes = 5 * 1_024 * 1_024 / 4 * 3
    static let accepted = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    /// What the picker offers.
    static let pickerTypes: [UTType] = [.png, .jpeg, .gif, .webP, .tiff, .heic, .heif, .bmp]
    /// Pasteboard image types, most faithful first.
    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.png, .tiff,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier), NSPasteboard.PasteboardType(UTType.webP.identifier)]

    /// The media type from the file's own bytes, never its name.
    static func mediaType(of data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) { return "image/webp" }
        return nil
    }

    /// Nil when the bytes are not an image ImageIO can read.
    static func prepare(_ data: Data) -> ChatImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let longest = max(width, height)
        if let type = mediaType(of: data), longest <= maxSide, data.count <= maxBytes {
            return make(data, type: type, size: CGSize(width: width, height: height), source: source)
        }
        // Convert or shrink: PNG first, JPEG when a PNG of that size is still too large.
        // Small images convert at their own size; each further try is a quarter smaller.
        var side = min(longest, maxSide)
        while true {
            guard let image = scaled(source, side: side) else { return nil }
            let size = CGSize(width: image.width, height: image.height)
            if let png = encode(image, as: .png), png.count <= maxBytes { return make(png, type: "image/png", size: size, source: source) }
            if let jpeg = encode(image, as: .jpeg, quality: 0.85), jpeg.count <= maxBytes { return make(jpeg, type: "image/jpeg", size: size, source: source) }
            guard side > 64 else { return nil }
            side = max(64, side * 3 / 4)
        }
    }

    static func load(_ urls: [URL]) -> [ChatImage] {
        urls.prefix(maxCount).compactMap { url in
            guard url.isFileURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return prepare(data)
        }
    }

    /// Image files first (Finder copies a file with its icon as TIFF), then image data.
    /// Empty when the pasteboard holds text, so ordinary paste keeps working.
    static func images(from pasteboard: NSPasteboard) -> [ChatImage] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier]]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            return load(urls)
        }
        guard pasteboard.string(forType: .string) == nil else { return [] }
        for type in pasteboardTypes {
            if let data = pasteboard.data(forType: type), let image = prepare(data) { return [image] }
        }
        return []
    }

    private static func scaled(_ source: CGImageSource, side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
    }
    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
    private static func make(_ data: Data, type: String, size: CGSize, source: CGImageSource) -> ChatImage {
        let thumb = scaled(source, side: 160).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) } ?? NSImage()
        return ChatImage(id: UUID().uuidString, mediaType: type, data: data, pixelSize: size, thumbnail: thumb)
    }
}
