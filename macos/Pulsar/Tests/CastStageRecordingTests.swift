import AppKit
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import XCTest
@testable import Pulsar

/// Offscreen render of the production stage geometry and faces, including 250ms
/// swaps. No window is presented on a display and no audio engine is started.
@MainActor final class CastStageRecordingTests: XCTestCase {
    func testTwoSpeakerSwapRecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Motion proof runs with scripts/ui-snapshots.sh")
        }
        _ = NSApplication.shared
        let destination = URL(fileURLWithPath: path).appendingPathComponent("visual")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let url = destination.appendingPathComponent("cast-two-speaker-swap.gif")
        let size = CGSize(width: 360, height: 320)
        let animation = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 120, nil))
        CGImageDestinationSetProperties(animation, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil); window.contentView = nil }
        let vm = DashboardViewModel()
        let host = NSHostingView(rootView: AnyView(Color.clear))
        window.contentView = host; window.orderBack(nil)
        for frame in 0..<120 {
            let time = Double(frame) / 30
            let from = time < 2 ? "pulsar" : "nova"
            let to = time < 1 ? "pulsar" : time < 2 ? "nova" : "sentinel"
            let start = time < 2 ? 1.0 : 2.0
            let progress = to == from ? 1 : CastStageGeometry.easeOut((time - start) / 0.25)
            host.rootView = AnyView(MotionFrame(from: from, to: to, progress: progress, time: time).frame(width: size.width, height: size.height))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            // Let SwiftUI install its actual face tree; no sleep in a shipping View.
            try await SafeSleep.sleep(.milliseconds(5))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let cg = try XCTUnwrap(bitmap.cgImage)
            CGImageDestinationAddImage(animation, cg, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / 30.0]] as CFDictionary)
            if [0, 34, 60, 90].contains(frame) {
                try bitmap.representation(using: .png, properties: [:])?.write(to: destination.appendingPathComponent("cast-swap-frame-\(frame).png"))
            }
        }
        XCTAssertTrue(CGImageDestinationFinalize(animation))
        XCTAssertFalse(window.isOnAnyScreen)
        XCTAssertEqual(vm.playback.recentLines.count, 0, "No actual speech was performed")
    }
}

/// Uses the shipping FaceView, cast, easing and fixed homes to sample motion
/// independently of display occlusion throttling in a transparent test window.
private struct MotionFrame: View {
    let from: String
    let to: String
    let progress: Double
    let time: Double
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color(nsColor: .windowBackgroundColor)
                ForEach(DroneRegistry.drones, id: \.category) { drone in
                    let a = CastStageGeometry.point(category: drone.category, stage: from, width: geometry.size.width - 24)
                    let b = CastStageGeometry.point(category: drone.category, stage: to, width: geometry.size.width - 24)
                    let s = CastStageGeometry.size(category: drone.category, stage: from)
                    let end = CastStageGeometry.size(category: drone.category, stage: to)
                    FaceView(category: drone.category, size: 120)
                        .scaleEffect((s + (end - s) * progress) / 120)
                        .shadow(color: drone.color.opacity(drone.category == to && time < 3 ? 0.5 : 0), radius: 8)
                        .position(x: 12 + a.x + (b.x - a.x) * progress, y: a.y + (b.y - a.y) * progress)
                }
                VStack(spacing: 3) {
                    Text(DroneRegistry.speaker(for: to).name).font(.system(size: 13, weight: .semibold))
                    Text(DroneRegistry.role(for: to)).font(.system(size: 11)).foregroundStyle(.secondary)
                }.frame(width: geometry.size.width).position(x: geometry.size.width / 2, y: 150)
                Text(time >= 3 ? "Idle · last speaker stays" : "Playback starts · speaker takes stage")
                    .font(.system(size: 11)).foregroundStyle(.secondary).frame(width: geometry.size.width)
                    .position(x: geometry.size.width / 2, y: 302)
            }
        }
    }
}
