import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Settings > Appearance > Interface size: the slider, the scaled design tokens and the live map.
@MainActor
final class InterfaceSizeSettingTests: XCTestCase {
    private var suite = ""
    private var previousLive = 1.0
    override func setUp() {
        suite = "PulsarTests.interfaceSize." + UUID().uuidString
        previousLive = InterfaceScale.live.scale
    }
    override func tearDown() {
        InterfaceScale.live.scale = previousLive
        TestDefaults.suite(suite)?.removePersistentDomain(forName: suite)
    }

    func testAppearanceSectionHoldsTheSlider() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Views/Popover/SettingsView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "case .appearance:"))
        let block = source[start.upperBound...].prefix(200)
        XCTAssertTrue(block.contains("InterfaceSizeSection()"))
    }

    func testControlSizeFollowsTheScale() {
        XCTAssertEqual(SettingsView.controlSize(0.70), .small)
        XCTAssertEqual(SettingsView.controlSize(0.85), .small)
        XCTAssertEqual(SettingsView.controlSize(0.90), .regular)
        XCTAssertEqual(SettingsView.controlSize(1.00), .regular)
        XCTAssertEqual(SettingsView.controlSize(1.10), .large)
    }

    func testDesignTokensFollowTheLiveScale() {
        InterfaceScale.live.scale = 1.0
        XCTAssertEqual(DesignTokens.Space.lg, 16)
        XCTAssertEqual(DesignTokens.TypeSize.body, 13)
        XCTAssertEqual(DesignTokens.Layout.controlHeight, 28)
        InterfaceScale.live.scale = 0.75
        XCTAssertEqual(DesignTokens.Space.lg, 12)
        XCTAssertEqual(DesignTokens.Space.sm, 6)
        XCTAssertEqual(DesignTokens.TypeSize.body, 10)       // 9.75 on the half point
        XCTAssertEqual(DesignTokens.Radius.medium, 6)
        XCTAssertEqual(DesignTokens.Layout.controlHeight, 21)
        XCTAssertEqual(DesignTokens.Layout.inlineIcon, 12)
        XCTAssertEqual(DesignTokens.Radius.pill, .infinity)
        XCTAssertEqual(DesignTokens.Layout.windowWidth, 1280, "window sizes do not scale")
        InterfaceScale.live.scale = 1.10
        XCTAssertEqual(DesignTokens.Space.lg, 17.5)
    }

    func testSharedStoreDrivesTheLiveValue() {
        XCTAssertEqual(InterfaceScale.current, InterfaceScale.live.scale)
        XCTAssertEqual(InterfaceScale.live.scale, InterfaceScaleStore.shared.scale)
    }

    func testMapShrinksEveryCardFaceAndLineTogether() {
        let jobs: [StackedMapLayout.Job] = [
            .init(id: "job-a", agents: ["a1", "a2", "a3"]),
            .init(id: "job-b", agents: ["b1"], nested: ["b1": ["b1x", "b1y"]]),
        ]
        let panel = CGSize(width: 900, height: 600)
        let full = StackedMapLayout.make(jobs: jobs, size: panel)
        let small = StackedMapLayout.make(jobs: jobs, size: panel, scale: 0.75)
        XCTAssertEqual(full.items.map(\.id), small.items.map(\.id))
        XCTAssertGreaterThanOrEqual(small.size.width, panel.width)
        XCTAssertGreaterThanOrEqual(small.size.height, panel.height)
        let fullByID = Dictionary(uniqueKeysWithValues: full.items.map { ($0.id, $0) })
        for item in small.items {
            let design = try? XCTUnwrap(fullByID[item.id])
            XCTAssertEqual(item.node.radius, (design?.node.radius ?? 0) * 0.75, accuracy: 0.001, item.id)
            XCTAssertEqual(item.words.width, (design?.words.width ?? 0) * 0.75, accuracy: 0.001, item.id)
            XCTAssertTrue(small.geometry.nodes.contains { $0.id == item.id && $0.frame == item.node.frame }, item.id)
        }
        // Still nothing touches: a uniform scale keeps every gap, only smaller.
        let frames = small.items.map(\.node.frame)
        for i in frames.indices { for j in frames.indices where j > i { XCTAssertFalse(frames[i].intersects(frames[j]), "\(i) \(j)") } }
        XCTAssertEqual(small.geometry.edges.map(\.id), full.geometry.edges.map(\.id))
        XCTAssertEqual(StackedMapLayout.make(jobs: jobs, size: panel, scale: 1), full)
    }

    func testMapCacheRelayoutsWhenTheScaleChanges() {
        let cache = StackedMapView.Cache(), jobs: [StackedMapLayout.Job] = [.init(id: "job", agents: ["a"])]
        let size = CGSize(width: 600, height: 400)
        let first = cache.layout(jobs, size)
        XCTAssertEqual(cache.layout(jobs, size).items, first.items)
        XCTAssertEqual(cache.computations, 1)
        let smaller = cache.layout(jobs, size, scale: 0.8)
        XCTAssertEqual(cache.computations, 2)
        XCTAssertLessThan(smaller.items[0].node.radius, first.items[0].node.radius)
    }

    func testSliderMovesTheStoreInFivePercentSteps() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let store = InterfaceScaleStore(defaults: defaults)
        let host = NSHostingView(rootView: Form { InterfaceSizeSection(store: store) }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 200)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 40)
        store.scale = 0.7349
        XCTAssertEqual(store.scale, 0.75)
        XCTAssertEqual(defaults.double(forKey: InterfaceScale.preferenceKey), 0.75)
    }

    /// The Appearance page as Settings draws it, at 100%, 75% and 70%. Writes PNGs only when
    /// INTERFACE_SIZE_SHOTS names a folder; always checks the page fits the Settings window.
    func testAppearancePageAtEachSize() throws {
        let folder = ProcessInfo.processInfo.environment["INTERFACE_SIZE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for scale in [1.0, 0.75, 0.70] {
            let defaults = try XCTUnwrap(TestDefaults.suite(suite))
            let store = InterfaceScaleStore(defaults: defaults)
            store.scale = scale
            InterfaceScale.live.scale = scale
            let page = AppearancePagePreview(store: store).environment(\.interfaceScale, scale)
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: DesignTokens.Layout.settingsWidth + 180,
                                                                 height: DesignTokens.Layout.settingsHeight),
                                             styleMask: [.borderless], backing: .buffered, defer: false)
            window.pinnedBackingScale = 2
            window.appearance = NSAppearance(named: .aqua)
            let host = NSHostingView(rootView: page)
            host.frame = window.contentRect(forFrameRect: window.frame)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, host.frame.width + 0.5, "the page fits the Settings window at \(scale)")
            if let folder {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: folder.appendingPathComponent("settings-appearance-interface-size-\(Int((scale * 100).rounded())).png"))
            }
            window.close()
        }
    }
}

/// Settings' frame around the Appearance page: the sidebar, the title and the same Form.
private struct AppearancePagePreview: View {
    let store: InterfaceScaleStore
    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: .constant(.appearance))
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(SettingsSection.appearance.title).font(DesignTokens.Typography.system(17, weight: .bold))
                Form {
                    AppearanceModeSection()
                    InterfaceSizeSection(store: store)
                    ThemePicker()
                }.formStyle(.grouped)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(DesignTokens.surface)
        .font(DesignTokens.Typography.system(13))
        .controlSize(SettingsView.controlSize(store.scale))
        .buttonStyle(SecondaryButtonStyle())
    }
}
