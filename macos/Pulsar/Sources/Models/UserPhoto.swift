import AppKit
import Combine
import Contacts
import ImageIO
import OpenDirectory
import UniformTypeIdentifiers

/// The live store has exactly one destination. Tests use an in-memory store so
/// they never replace the user's picture or persist a second copy elsewhere.
@MainActor
protocol UserPhotoStorage {
    func read() -> Data?
    func write(_ data: Data) throws
    func remove() throws
}

@MainActor
struct LocalUserPhotoStorage: UserPhotoStorage {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pulsar/user-photo.jpg")
    }

    func read() -> Data? { UISnapshotMode.enabled ? nil : (try? Data(contentsOf: Self.url)) }
    func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
        // No staging file or backup: the photo is only ever written at this URL.
        try data.write(to: Self.url)
    }
    func remove() throws {
        do { try FileManager.default.removeItem(at: Self.url) }
        catch CocoaError.fileNoSuchFile { }
    }
}

@MainActor
final class UserPhoto: ObservableObject {
    static let shared = UserPhoto(storage: LocalUserPhotoStorage())
    @Published private(set) var image: NSImage?
    private let storage: any UserPhotoStorage

    init(storage: any UserPhotoStorage) {
        self.storage = storage
        reload()
    }

    func reload() { image = storage.read().flatMap(NSImage.init(data:)) }

    func setPhoto(data: Data) throws {
        let before = image != nil
        try storage.write(Self.jpeg(data: data))
        reload()
        LocalEvents.shared.record("settings.change", surface: "settings", target: "user.photo", props: ["before": before, "after": image != nil])
    }

    func remove() throws {
        let before = image != nil
        try storage.remove()
        reload()
        LocalEvents.shared.record("settings.change", surface: "settings", target: "user.photo", props: ["before": before, "after": image != nil])
    }

    /// Decode orientation, centre-crop, and render onto an opaque square. ImageIO
    /// bounds decoding memory even for large camera images; metadata is not copied.
    static func jpeg(data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { throw PhotoError.invalidImage }
        let scale = min(1, 512 / min(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, ceil(max(width, height) * scale))
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PhotoError.invalidImage
        }
        let side = min(decoded.width, decoded.height)
        guard let cropped = decoded.cropping(to: CGRect(x: (decoded.width - side) / 2,
                                                        y: (decoded.height - side) / 2,
                                                        width: side, height: side)),
              let context = CGContext(data: nil, width: min(side, 512), height: min(side, 512),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw PhotoError.invalidImage
        }
        let bounds = CGRect(x: 0, y: 0, width: context.width, height: context.height)
        context.setFillColor(DesignTokens.nativeColour(.onPrimary).cgColor)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(cropped, in: bounds)
        let output = NSMutableData()
        guard let square = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PhotoError.invalidImage
        }
        CGImageDestinationAddImage(destination, square,
                                  [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw PhotoError.invalidImage }
        return output as Data
    }

    /// Never asks for Contacts access. OpenDirectory's local record needs no new
    /// entitlement or permission dialog; absent/unsupported attributes are ignored.
    static func macOSAccountPicture() -> Data? {
        guard !UISnapshotMode.enabled else { return nil }
        if CNContactStore.authorizationStatus(for: .contacts) == .authorized,
           let me = try? CNContactStore().unifiedMeContactWithKeys(toFetch: [CNContactImageDataKey as CNKeyDescriptor]),
           let data = me.imageData, NSImage(data: data) != nil {
            return data
        }
        guard let node = try? ODNode(session: ODSession.default(), type: UInt32(kODNodeTypeLocalNodes)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(),
                                            attributes: [kODAttributeTypeJPEGPhoto]),
              let values = try? record.values(forAttribute: kODAttributeTypeJPEGPhoto) else { return nil }
        return values.compactMap { $0 as? Data }.first { NSImage(data: $0) != nil }
    }

    enum PhotoError: LocalizedError {
        case invalidImage
        var errorDescription: String? { "Choose a readable image file." }
    }
}
