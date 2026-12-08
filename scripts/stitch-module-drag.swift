// ImageIO fallback when ffmpeg is unavailable; no windows or screen capture.
import Foundation
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let theme = CommandLine.arguments[2]
let frames = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("frames-" + theme), includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
guard !frames.isEmpty,
      let output = CGImageDestinationCreateWithURL(directory.appendingPathComponent("drag-" + theme + ".gif") as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else {
    fatalError("Missing offscreen drag frames")
}
CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
for frame in frames {
    guard let source = CGImageSourceCreateWithURL(frame as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("Unreadable frame") }
    CGImageDestinationAddImage(output, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / 30]] as CFDictionary)
}
guard CGImageDestinationFinalize(output) else { fatalError("Could not encode drag GIF") }
