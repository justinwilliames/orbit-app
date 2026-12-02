import AppKit
import XCTest
@testable import Pulsar

/// Opt-in pictures of the header and workspace: PULSAR_FILL_SHOTS=<folder>.
@MainActor
final class ModuleFillShots: XCTestCase {
    func testPictures() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PULSAR_FILL_SHOTS"] else { throw XCTSkip("opt-in") }
        _ = NSApplication.shared
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PulsarTests.fill.shots"))
        let looks: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua),
            ("contrast-light", .accessibilityHighContrastAqua), ("contrast-dark", .accessibilityHighContrastDarkAqua)]
        let states: [(String, Set<ModuleID>)] = [("reported", [.map, .systemHealth, .slack]), ("all-on", []),
            ("all-off", Set(ModuleID.allCases)), ("no-chat", [.chat, .slack])]
        for (mode, appearance) in looks {
            for size in [CGSize(width: 480, height: 620), CGSize(width: 900, height: 620), CGSize(width: 1240, height: 720), CGSize(width: 1600, height: 900)] {
                for (state, hidden) in states {
                    let store = ModuleLayoutStore(defaults: defaults)
                    store.reset()
                    for id in ModuleID.allCases where hidden.contains(id) != store.layout.hidden.contains(id) {
                        if hidden.contains(id) { store.hide(id) } else { store.restore(id) }
                    }
                    let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
                        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: appearance)
                    window.contentView = ModuleWorkspaceScrollView(workspace: ModuleWorkspaceView(store: store) { _, _ in NSView() })
                    let coordinator = ModuleToolbar.Coordinator(store: store, viewModel: DashboardViewModel())
                    coordinator.install(on: window); window.setContentSize(size); window.orderBack(nil)
                    try await SafeSleep.sleep(.milliseconds(150))
                    let frame = try XCTUnwrap(window.contentView?.superview)
                    frame.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    let file = URL(fileURLWithPath: folder).appendingPathComponent("\(Int(size.width))-\(state)-\(mode).png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
                    print("SHOT \(Int(size.width)) \(state) \(mode)", window.toolbar?.visibleItems?.map(\.label) ?? [],
                          window.toolbar?.items.compactMap { ($0.view as? ModuleToggleBar)?.frame.size } ?? [])
                    XCTAssertFalse(window.isOnAnyScreen)
                    window.close()
                }
            }
        }
    }
}
