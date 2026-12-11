import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class CastColourTests: XCTestCase {
    private var package: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private func source(_ path: String) throws -> String {
        try String(contentsOf: package.appendingPathComponent("Sources/" + path), encoding: .utf8)
    }

    func testEveryThemeKeepsCastJSONHue() throws {
        // Shared view dependencies must use the snapshot harness's memory defaults.
        try XCTSkipUnless(UISnapshotMode.enabled, "Run with PULSAR_UI_SNAPSHOTS=.build")
        let defaults = try XCTUnwrap(TestDefaults.suite("CastColourTests"))
        let store = ThemeStore(defaults: defaults)
        let previous = ThemeStore.shared.selected
        defer { ThemeStore.shared.selected = previous }
        for theme in ColourTheme.allCases {
            store.selected = theme
            ThemeStore.shared.selected = theme
            for dark in [false, true] {
                let palette = store.selected.palette(dark: dark)
                let backgrounds = ThemePalette.surfaceTokens.map { palette[$0] }
                for (index, category) in DesignTokens.castCategories.enumerated() {
                    let drone = DroneRegistry.speaker(for: category)
                    let hex = dark ? drone.darkColour : drone.lightColour
                    let value = try XCTUnwrap(UInt32(hex.dropFirst(), radix: 16))
                    XCTAssertEqual(palette.castRings[index], ThemeRGB(value).legible(on: backgrounds, target: 4.5), "\(theme) \(category) \(dark)")
                    let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
                    appearance.performAsCurrentDrawingAppearance {
                        let actual = NSColor(droneColor(for: category)).usingColorSpace(.sRGB)!
                        let expected = palette.castRings[index].nsColor
                        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.00001)
                        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.00001)
                        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.00001)
                    }
                }
                let voyager = palette.castRings[1]
                XCTAssertGreaterThan(voyager.red, voyager.green, "Voyager stays orange in \(theme)")
                XCTAssertGreaterThan(voyager.green, voyager.blue)
            }
        }
    }

    func testSharedFaceRendersEveryCastRingInBothAppearances() throws {
        try XCTSkipUnless(UISnapshotMode.enabled, "Run with PULSAR_UI_SNAPSHOTS=.build")
        for dark in [false, true] {
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            var result: Result<Void, Error>!
            appearance.performAsCurrentDrawingAppearance {
                result = Result {
                    for category in DroneRegistry.categories {
                        let renderer = ImageRenderer(content: FaceView(category: category, size: 64)
                            .environment(\.colorScheme, dark ? .dark : .light))
                        renderer.scale = 2
                        let image = try XCTUnwrap(renderer.cgImage)
                        let bitmap = NSBitmapImageRep(cgImage: image)
                        let actual = try XCTUnwrap(bitmap.colorAt(x: 64, y: 3)?.usingColorSpace(.sRGB))
                        // Compare rendered pixels in the same renderer colour space.
                        let swatch = ImageRenderer(content: droneColor(for: category).frame(width: 8, height: 8)
                            .environment(\.colorScheme, dark ? .dark : .light))
                        swatch.scale = 2
                        let reference = NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage))
                        let expected = try XCTUnwrap(reference.colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB))
                        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.025, category)
                        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.025, category)
                        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.025, category)
                    }
                }
            }
            try result.get()
        }
    }

    func testSurfaceIdentityRoutesAndSeparateStateIndicators() throws {
        let renderer = try source("CommandCentre/LiveMapRenderer.swift")
        XCTAssertTrue(renderer.contains("color = droneColor(for: node.category)"))
        XCTAssertFalse(renderer.contains("private func color("))
        XCTAssertTrue(renderer.contains(".color(DesignTokens.accent), lineWidth: width(ring.width)"), "Keyboard focus is the accent, apart from every cast ring")
        XCTAssertTrue(renderer.contains("foregroundColor(state == .waiting ? DesignTokens.warning"))
        let stacked = try source("LiveMap/StackedMap.swift")
        XCTAssertTrue(stacked.contains("droneColor(for: Self.drone(row))"))
        XCTAssertTrue(stacked.contains("FaceView(category: Self.drone(row), size: 32)"))
        XCTAssertTrue(stacked.contains("private var warm: Color { droneColor(for: \"pulsar\") }"))
        XCTAssertFalse(stacked.contains("DesignTokens.success"))
        XCTAssertTrue(stacked.contains("Circle().fill(DesignTokens.warning)"))
        let motion = try source("LiveMap/MapMotionLayer.swift")
        for ring in ["ring(node.radius + 13, identityColour(node.id)", "ring(node.radius + 8, identityColour(node.id)", "identityColour(node.id).copy(alpha: alpha)"] {
            XCTAssertTrue(motion.contains(ring), ring)
        }
        XCTAssertTrue(motion.contains("NSColor(droneColor(for: category))"))
        XCTAssertTrue(motion.contains("self.colour(direction == .down ? .done : .waiting)"))
        for (path, route) in [
            ("CommandCentre/CommandCentreConstellation.swift", "FaceView(category: source.droneCategory"),
            ("CommandCentre/CommandCentreConstellation.swift", "return droneColor(for: DroneRegistry.assignedCategory(id: sectionName))"),
            ("CommandCentre/LiveMapView.swift", "FaceView(category: node.category"),
            ("CommandCentre/AgentBar.swift", "foregroundStyle(droneColor(for: line.category))"),
            ("CommandCentre/CastStageView.swift", "FaceView(category: category, size: 120"),
            ("CommandCentre/CommandCentreView.swift", "foregroundStyle(droneColor(for: c))"),
            ("Views/Shared/SpeakingFace.swift", "FaceView(category: category"),
            ("Views/Shared/FaceView.swift", "shape.strokeBorder(droneColor(for: resolved)"),
            ("Views/Popover/PopoverRootView.swift", "FaceView(category: drone.category"),
            ("Views/Popover/RosterView.swift", "FaceView(category: member.id"),
            ("Views/Popover/SettingsView.swift", "foregroundStyle(speaker.color)"),
            ("Support/OrbitColors.swift", "static var pulsarGlowMuted: Color { droneColor(for: \"pulsar\") }")
        ] { XCTAssertTrue(try source(path).contains(route), path) }
        XCTAssertTrue(try source("CommandCentre/WorkLogView.swift").contains("foregroundStyle(row.state.colour)"))
        XCTAssertTrue(try source("App/PulsarApp.swift").contains("BrandMark(size: 18)"))
    }

    func testMotionKeepsVoyagerColourWhileSpeakingAndLeaving() throws {
        try XCTSkipUnless(UISnapshotMode.enabled, "Run with PULSAR_UI_SNAPSHOTS=.build")
        _ = NSApplication.shared
        let size = CGSize(width: 600, height: 500)
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let surface = MapMotionSurface(frame: CGRect(origin: .zero, size: size))
        window.contentView = surface; window.orderFront(nil)
        defer { surface.clear(); window.orderOut(nil); window.contentView = nil; window.close() }
        let agent = "job/agent-voyager"
        let geometry = StackedMapLayout.make(jobs: [.init(id: "job", agents: [agent])], size: size).geometry
        surface.categories = ["job": "nova", agent: "voyager"]
        surface.update(geometry: geometry, viewport: .init(), events: [], speaker: agent, visible: true, reduceMotion: true)
        func shapes(_ layer: CALayer) -> [CAShapeLayer] {
            (layer as? CAShapeLayer).map { [$0] } ?? [] + (layer.sublayers ?? []).flatMap(shapes)
        }
        func assertCast(_ shape: CAShapeLayer) throws {
            let actual = try XCTUnwrap(shape.strokeColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB))
            var expected: NSColor!
            surface.effectiveAppearance.performAsCurrentDrawingAppearance {
                expected = NSColor(droneColor(for: "voyager")).usingColorSpace(.sRGB)
            }
            XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.00001)
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.00001)
            XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.00001)
        }
        let root = try XCTUnwrap(surface.layer)
        let speaking = shapes(root).filter { $0.lineWidth == 1.2 }
        XCTAssertEqual(speaking.count, 2)
        for shape in speaking { try assertCast(shape) }
        // A finished agent has already left the next snapshot. Its farewell retains its cast.
        surface.categories = ["job": "nova"]
        let next = StackedMapLayout.make(jobs: [.init(id: "job", agents: [])], size: size).geometry
        let finished = MapEvent(id: "finished", edge: MapGeometry.edgeID("job", agent), kind: .finished, at: Date())
        surface.update(geometry: next, viewport: .init(), events: [finished], speaker: nil, visible: true, reduceMotion: true)
        let farewell = shapes(root).filter { $0.lineWidth == 1.6 }
        XCTAssertEqual(farewell.count, 1)
        for shape in farewell { try assertCast(shape) }
    }

    func testStackedMapFixtureScreenshot() async throws {
        try XCTSkipUnless(UISnapshotMode.enabled, "Run with PULSAR_UI_SNAPSHOTS=.build")
        _ = NSApplication.shared
        let now = Date()
        var build = LiveSession(id: "fixture-build", title: "Command Centre build", startedAt: now, lastActivityAt: now)
        build.droneCategory = "nova"; build.state = .thinking; build.isRunning = true; build.processBusy = true
        var agent = LiveSession(id: "fixture-build/agent-voyager", title: "Inspect data", startedAt: now, lastActivityAt: now)
        agent.parentId = build.id; agent.droneCategory = "voyager"; agent.state = .tool
        var waiting = LiveSession(id: "fixture-wait", title: "Review proposal", startedAt: now, lastActivityAt: now)
        waiting.droneCategory = "sentinel"; waiting.state = .waiting_on_user; waiting.desktopNeedsUser = true; waiting.desktopQuestion = true; waiting.isRunning = true
        let rows = [build, agent, waiting]
        XCTAssertEqual(StackedMapView.drone(build), "nova")
        XCTAssertEqual(StackedMapView.drone(agent), "voyager")
        XCTAssertTrue(waiting.hasOpenQuestion)
        let size = CGSize(width: 1000, height: 680)
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone -> (String, Image)? in
            guard let url = PulsarResources.url(forResource: drone.portraitAsset, withExtension: "png"),
                  let image = NSImage(contentsOf: url) else { return nil }
            return (drone.category, Image(nsImage: image))
        })
        let view = StackedMapView(rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), portraits: portraits,
            size: size, stale: false, isSeat: { _ in false }, ask: { _ in })
            .background(DesignTokens.surface)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: size.width, height: size.height + StackedMapView.controlsHeight),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for _ in 0..<10 { try await SafeSleep.sleep(.milliseconds(30)); host.layoutSubtreeIfNeeded() }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let output = package.appendingPathComponent(".build/map-cast.png")
        try png.write(to: output)
        XCTAssertGreaterThan(png.count, 10_000)
    }

    /// One portrait keyline weight: the live map sets it, the Agents panel and the speaking card follow.
    func testPortraitRingsShareTheLiveMapToken() throws {
        XCTAssertEqual(DesignTokens.portraitRing, 1.5)
        XCTAssertEqual(DesignTokens.portraitRing(for: .standard), DesignTokens.portraitRing)
        XCTAssertEqual(DesignTokens.portraitRing(for: .increased), DesignTokens.portraitRing * 2)
        XCTAssertEqual(SpeakingCardView.ringWidth, DesignTokens.portraitRing)
        // Agents panel transcript portraits: 24 pt grown by about 15%.
        XCTAssertEqual(DesignTokens.transcriptPortrait, 28)
        let map = try source("LiveMap/StackedMap.swift")
        XCTAssertTrue(map.contains("Circle().strokeBorder(ring.opacity(dim), lineWidth: DesignTokens.portraitRing)"))
        let stage = try source("CommandCentre/CastStageView.swift")
        XCTAssertTrue(stage.contains("ringWidth: DesignTokens.portraitRing(for: contrast)"))
        XCTAssertFalse(stage.contains("strokeBorder(tint"), "The stage head draws one keyline, from FaceView")
        let bar = try source("CommandCentre/AgentBar.swift")
        XCTAssertTrue(bar.contains("size: DesignTokens.transcriptPortrait)"))
        XCTAssertEqual(bar.components(separatedBy: "ringWidth: DesignTokens.portraitRing").count - 1, 2, "Transcript portrait and hover card")
        let card = try source("Views/SpeakingCard/SpeakingCard.swift")
        XCTAssertTrue(card.contains("ringWidth: Self.ringWidth"))
    }
}
