import AppKit
import Combine
import ImageIO

/// All face/frame consumers share a single decoded thumbnail per resource.
/// Largest face is the 120pt Agent Bar portrait: 240px at 2x, never a 1024px decode.
@MainActor
final class SharedFaceImageCache: ObservableObject {
    static let shared = SharedFaceImageCache()
    static let maximumPixels = 240
    private var images = BoundedCache<String, NSImage>(capacity: 80)
    @Published private(set) var generation = 0
    var count: Int { images.count }
    func image(named name: String) -> NSImage? {
        if let image = images[name] { return image }
        guard let url = PulsarResources.url(forResource: name, withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixels,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        images[name] = image
        return image
    }
    func clear() { images.removeAll(); generation &+= 1 }
}
