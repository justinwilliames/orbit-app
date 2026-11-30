import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Pulsar

@MainActor
private final class MemoryPhotoStorage: UserPhotoStorage {
    var data: Data?
    var removals = 0
    func read() -> Data? { data }
    func write(_ data: Data) throws { self.data = data }
    func remove() throws { data = nil; removals += 1 }
}

final class UserPhotoTests: XCTestCase {
    @MainActor
    private func fixture(width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width,
            pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        // Red borders and a green centre make a centred crop observable.
        let red = NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)
        let green = NSColor(deviceRed: 0, green: 1, blue: 0, alpha: 1)
        for y in 0..<height {
            for x in 0..<width {
                rep.setColor(x < (width - height) / 2 || x >= (width + height) / 2 ? red : green,
                             atX: x, y: y)
            }
        }
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    @MainActor
    func testResizeCompressAndCentreCropProducesBoundedJPEG() throws {
        let jpeg = try UserPhoto.jpeg(data: fixture(width: 1600, height: 800))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xff, 0xd8])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 512)
        XCTAssertEqual(image.height, 512)
        let rep = NSBitmapImageRep(cgImage: image)
        for point in [(8, 256), (256, 256), (503, 256)] {
            let color = try XCTUnwrap(rep.colorAt(x: point.0, y: point.1)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(color.greenComponent, 0.8)
            XCTAssertLessThan(color.redComponent, 0.2)
        }
    }

    @MainActor
    func testSmallImageIsNotUpscaled() throws {
        let jpeg = try UserPhoto.jpeg(data: fixture(width: 80, height: 40))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: jpeg))
        XCTAssertEqual(rep.pixelsWide, 40)
        XCTAssertEqual(rep.pixelsHigh, 40)
    }

    @MainActor
    func testRemoveDeletesStoredPhotoAndFallsBack() throws {
        let storage = MemoryPhotoStorage()
        let photo = UserPhoto(storage: storage)
        try photo.setPhoto(data: fixture(width: 80, height: 40))
        XCTAssertNotNil(storage.data)
        XCTAssertNotNil(photo.image)
        try photo.remove()
        XCTAssertEqual(storage.removals, 1)
        XCTAssertNil(storage.data)
        XCTAssertNil(photo.image)
        XCTAssertNil(UserPhoto(storage: storage).image)
        try photo.remove()
        XCTAssertNil(photo.image)
    }

    @MainActor
    func testMissingOrUnreadableFileFallsBackAndReloadReflectsChanges() throws {
        let storage = MemoryPhotoStorage()
        let photo = UserPhoto(storage: storage)
        XCTAssertNil(photo.image)
        storage.data = try UserPhoto.jpeg(data: fixture(width: 80, height: 40))
        photo.reload()
        XCTAssertNotNil(photo.image)
        storage.data = Data("invalid".utf8)
        photo.reload()
        XCTAssertNil(photo.image)
        storage.data = nil
        photo.reload()
        XCTAssertNil(photo.image)
    }

    @MainActor
    func testInvalidImportPreservesExistingPhoto() throws {
        let storage = MemoryPhotoStorage()
        let photo = UserPhoto(storage: storage)
        try photo.setPhoto(data: fixture(width: 80, height: 40))
        let previous = storage.data
        XCTAssertThrowsError(try photo.setPhoto(data: Data("not an image".utf8)))
        XCTAssertEqual(storage.data, previous)
        XCTAssertNotNil(photo.image)
    }

    @MainActor
    func testLiveDestinationIsOnlyPulsarApplicationSupport() {
        XCTAssertEqual(LocalUserPhotoStorage.url,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Pulsar/user-photo.jpg"))
    }
}
