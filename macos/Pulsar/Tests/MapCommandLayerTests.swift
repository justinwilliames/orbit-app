import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class MapCommandLayerTests: XCTestCase {
    func testSessionRoutesAvoidCommandKeepOuts() {
        for size in [CGSize(width: 640, height: 600), CGSize(width: 1200, height: 800), CGSize(width: 960, height: 600)] {
            for count in [1, 3, 8] {
                let targets = (0..<count).map { SessionSource(id: "fixture-\($0)") }
                let geometry = MapGeometry(size: size, targets: targets, hops: [])
                XCTAssertEqual(geometry.routes.count, count)
                XCTAssertEqual(geometry.packets.count, count)
                XCTAssertEqual((geometry.user.x + geometry.orchestrator.x) / 2, geometry.centre.x)
                for frame in geometry.topNodeFrames { XCTAssertLessThan(frame.maxY, geometry.centre.y - 48) }
                for point in geometry.points {
                    let angle = atan2(point.y - geometry.centre.y, point.x - geometry.centre.x) * 180 / .pi
                    XCTAssertTrue(angle >= -20.0001 || angle <= -159.9999, "Session entered command arc: \(angle)")
                }
                for route in geometry.routes {
                    XCTAssertGreaterThanOrEqual(route.control1.y, geometry.centre.y)
                    for sample in 0..<64 {
                        let point = route.point(Double(sample) / 63)
                        for node in [geometry.user, geometry.orchestrator] {
                            XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), MapGeometry.keepOutRadius,
                                                       "\(size) / \(count) / \(sample)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testCompactSectionCardsAndUncompressedCornerControls() throws {
        let source = SessionSource(id: "section", title: "A long session title that must truncate",
                                   section: "🧪 Research", sectionColor: "#8B5CF6")
        let card = MapSessionCard(source: source, status: "Working on a long status report", size: CGSize(width: 156, height: 56))
        XCTAssertEqual(card.sectionEmoji, "🧪")
        XCTAssertEqual(card.sectionAccent, Color(hex: "#8B5CF6"))
        XCTAssertNil(MapSessionCard(source: SessionSource(id: "unknown"), status: "Working", size: card.size).sectionAccent)
        let snapshot = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        XCTAssertEqual(snapshot.source(for: "fixture-1")?.sectionColor, "#8B5CF6")
        for width: CGFloat in [636, 640, 720, 960, 1200, 1440, 1920] {
            for expanded in [false, true] {
                let frame = MapCardLayout.controlFrame(size: CGSize(width: width, height: 600), expanded: expanded)
                let host = NSHostingView(rootView: MapListControl(expanded: expanded, action: {}))
                XCTAssertEqual(host.fittingSize.width, frame.width)
                XCTAssertEqual(host.fittingSize.height, frame.height)
                let label = NSHostingView(rootView: Button(expanded ? "Hide list" : "List", action: {})
                    .buttonStyle(SecondaryButtonStyle()).fixedSize())
                XCTAssertLessThanOrEqual(label.fittingSize.width, frame.width)
                XCTAssertLessThanOrEqual(label.fittingSize.height, frame.height)
            }
        }
        for dark in [false, true] {
            let renderer = ImageRenderer(content: card.environment(\.colorScheme, dark ? .dark : .light))
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size, card.size)
            if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                    .appendingPathComponent("map-card-\(dark ? "dark" : "light").png"))
            }
        }
    }

    @MainActor
    func testEightSessionMapRendersAtCompactAndWideWidths() throws {
        let metadata = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        let sources = metadata.requestNodes.map { node in
            var source = metadata.source(for: node.id) ?? SessionSource(id: node.id, title: node.title)
            source.isRunning = true
            return source
        }
        let snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        for width: CGFloat in [640, 1200] {
            for dark in [false, true] {
                let renderer = ImageRenderer(content: MapConstellation(snapshot: snapshot, metadata: metadata, visible: false)
                    .frame(width: width, height: 600).environment(\.colorScheme, dark ? .dark : .light))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("map-\(Int(width))-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    func testOriginalBrandAssetsHaveFullResolution() throws {
        for dark in [false, true] {
            let image = try XCTUnwrap(BrandMark.image(dark: dark))
            XCTAssertEqual(image.representations.first?.pixelsWide, 1024)
            XCTAssertEqual(image.representations.first?.pixelsHigh, 1024)
        }
    }
}
