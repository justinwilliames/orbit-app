import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// The Agents panel at real sizes with a full transcript, lines arriving as they are spoken.
/// A layout that never settles blocks the main thread, so a watchdog ends the run.
@MainActor
final class AgentPanelLoopTests: XCTestCase {
    private final class Watchdog: @unchecked Sendable {
        private let lock = NSLock(); private var beat = Date(), note = "", stopped = false
        func start(limit: TimeInterval) {
            Thread.detachNewThread { [self] in
                while true {
                    Thread.sleep(forTimeInterval: 0.25)
                    lock.lock(); let age = Date().timeIntervalSince(beat), at = note, done = stopped; lock.unlock()
                    if done { return }
                    if age > limit {
                        FileHandle.standardError.write(Data("LAYOUT LOOP \(at): main thread stuck \(Int(age)) s\n".utf8))
                        _exit(86)
                    }
                }
            }
        }
        func mark(_ text: String) { lock.lock(); beat = Date(); note = text; lock.unlock() }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }
    private func line(_ id: String, _ type: String, _ words: Int, _ agent: String) throws -> SSEEvent {
        let text = (0..<words).map { ["sample", "review", "notes", "a", "longer", "palette", "of"][$0 % 7] }.joined(separator: " ")
        let raw: [String: Any] = ["id": id, "type": type, "voice": "fixture", "agent": agent, "text": text, "duration": 3,
            "session_ref": "seat", "envelope": [0, 1, 0.3, 1, 0.2, 1], "chunk_ms": 500, "audio_started_at": Date().timeIntervalSince1970]
        return .voiceActive(try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw)))
    }
    private func model(_ lines: Int) -> DashboardViewModel {
        let model = DashboardViewModel(), now = Date()
        model.playback = PlaybackState(spokenHistoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        model.playback.recentLines = (0..<lines).map {
            .init(id: "old-\($0)", timestamp: now.addingTimeInterval(Double(-$0) * 3600), category: "nova", text: String(repeating: "Earlier sample line. ", count: 1 + $0 % 7))
        }
        return model
    }
    private func mount(_ model: DashboardViewModel, _ width: Int, _ height: Int) -> (OffscreenTestWindow, NSView) {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host = NSHostingView.frameSized(rootView: CastTranscriptModule(viewModel: model).environment(\.webPanelVisible, true))
        window.contentView = host; window.orderFront(nil)
        return (window, host)
    }
    private func scrolls(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls) }

    /// 3 Dec hang: the panel took its height from the lazy transcript's estimated height, inside
    /// an outer scroll view whose bar narrowed the text again. Its height must come from its module.
    func testTheTranscriptNeverSetsThePanelsHeight() async throws {
        for style in ["Always", "WhenScrolling"] {
            // Restore the launch arguments afterwards, or the scroll-bar style leaks into later suites.
            let saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain(saved.merging(["AppleShowScrollBars": style]) { _, new in new }, forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
            for (width, height) in [(240, 300), (276, 420), (276, 640), (276, 836), (334, 860), (420, 1300)] {
                for lines in [0, 1, 5, 50] {
                    let model = model(lines), (window, host) = mount(model, width, height)
                    defer { window.orderOut(nil); window.contentView = nil; window.close() }
                    for step in 0..<10 {
                        if step == 5 { model.applySSEUpdate([try line("new", "speak", 40, "nova")]) }
                        try await SafeSleep.sleep(.milliseconds(20)); host.layoutSubtreeIfNeeded()
                        let all = scrolls(host), at = "\(style) \(width)x\(height) lines \(lines) step \(step)"
                        let outer = try XCTUnwrap(all.first, at)
                        XCTAssertEqual(outer.documentView?.frame.height ?? 0, CGFloat(max(640, height)), accuracy: 1, at)
                        for (index, scroll) in all.enumerated() {
                            XCTAssertEqual(scroll.documentView?.frame.width ?? 0, CGFloat(width), accuracy: 1, "scroll \(index) loses width to a bar: " + at + " frame \(scroll.frame) clip \(scroll.contentView.bounds) style \(scroll.scrollerStyle.rawValue) v \(scroll.hasVerticalScroller)")
                            XCTAssertLessThanOrEqual(scroll.frame.height, CGFloat(max(640, height)) + 1, at)
                        }
                    }
                    model.applySSEUpdate([try line("new", "ended", 40, "nova")])
                }
            }
        }
    }
    func testThePanelSettlesAtEverySizeWhileLinesArrive() async throws {
        let dog = Watchdog(); dog.mark("setup"); dog.start(limit: 8); defer { dog.stop() }
        let model = model(50), (window, host) = mount(model, 330, 860)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var spoken = 0
        for height in stride(from: 300, through: 1000, by: 44) {
            for width in [240, 276, 299, 334] {
                let at = "\(width)x\(height)"
                dog.mark(at); window.setContentSize(CGSize(width: width, height: height)); spoken += 1
                for type in ["speak", "ended"] {
                    model.applySSEUpdate([try line("new-\(spoken)", type, 4 + spoken % 30, spoken % 2 == 0 ? "nova" : "pulsar")])
                    for _ in 0..<3 { try await SafeSleep.sleep(.milliseconds(10)); host.layoutSubtreeIfNeeded(); dog.mark(at) }
                }
            }
        }
    }
    /// The reported case: moving a module with a full Agents panel on screen.
    func testDraggingEveryModuleWithAFullAgentsPanelSettles() async throws {
        _ = NSApplication.shared
        let dog = Watchdog(); dog.mark("setup"); dog.start(limit: 8); defer { dog.stop() }
        for style in ["Always", "WhenScrolling"] {
            // Restore the launch arguments afterwards, or the scroll-bar style leaks into later suites.
            let saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain(saved.merging(["AppleShowScrollBars": style]) { _, new in new }, forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(saved, forName: UserDefaults.argumentDomain) }
            let model = model(50), store = ModuleLayoutStore(defaults: TestDefaults.suite("drag." + UUID().uuidString)!)
            let workspace = ModuleWorkspaceView(store: store) { id, visibility in
                id == .cast ? NSHostingView.frameSized(rootView: AnyView(ModuleHostedContent(visibility: visibility, content: CastTranscriptModule(viewModel: model)))) : NSView()
            }
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 852), styleMask: [.borderless], backing: .buffered, defer: false)
            window.simulatedOcclusion = .visible
            window.contentView = workspace; window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            workspace.layoutSubtreeIfNeeded()
            for (round, id) in [ModuleID.cast, .chat, .map, .missions, .cast, .systemHealth, .cast].enumerated() where !store.layout.hidden.contains(id) {
                dog.mark("\(style) drag \(id)")
                let frame = try XCTUnwrap(workspace.modules[id]).frame
                workspace.beginPointerMove(id, at: CGPoint(x: frame.minX + 30, y: frame.minY + 10))
                if round == 2 { model.applySSEUpdate([try line("mid", "speak", 25, "nova")]) }
                for step in 0..<24 {
                    workspace.queuePointerMove(to: CGPoint(x: 40 + CGFloat(step) * 50, y: 60 + CGFloat((step * 137) % 740))); workspace.flushPointerMove()
                    try await SafeSleep.sleep(.milliseconds(8)); workspace.layoutSubtreeIfNeeded(); dog.mark("\(style) drag \(id) \(step)")
                }
                workspace.endPointerMove(at: CGPoint(x: 200 + CGFloat(round) * 150, y: 120 + CGFloat(round) * 90))
                for width in stride(from: 1280, through: 920, by: -45) { window.setContentSize(CGSize(width: width, height: 852 - (1280 - width) / 2)); workspace.layoutSubtreeIfNeeded(); dog.mark("resize") }
                if round == 2 { model.applySSEUpdate([try line("mid", "ended", 25, "nova")]) }
            }
            for id in ModuleID.allCases { store.toggle(id); workspace.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(10)); dog.mark("toggle"); store.toggle(id) }
            for name in store.viewNames { store.applyView(name); workspace.layoutSubtreeIfNeeded(); dog.mark("view " + name) }
        }
    }
    func testModulesSitOnWholePixelsAt1xAnd2x() {
        _ = NSApplication.shared
        for scale: CGFloat in [1, 2] {
            for width in stride(from: 901.0, through: 1921, by: 37) {
                let store = ModuleLayoutStore(defaults: TestDefaults.suite("px." + UUID().uuidString)!)
                store.resizeColumns(0, delta: 0.0137, initial: store.layout.widths)
                let workspace = ModuleWorkspaceView(store: store) { _, _ in NSView() }
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 777), styleMask: [.borderless], backing: .buffered, defer: true)
                window.pinnedBackingScale = scale; window.contentView = workspace
                workspace.frame = CGRect(x: 0, y: 0, width: width, height: 777); workspace.layoutSubtreeIfNeeded()
                for (id, module) in workspace.modules where !module.isHidden {
                    for edge in [module.frame.minX, module.frame.minY, module.frame.maxX, module.frame.maxY] {
                        XCTAssertEqual(edge * scale, (edge * scale).rounded(), accuracy: 1e-6, "\(id) at \(width) @\(scale)x")
                    }
                }
                window.contentView = nil
            }
        }
    }
    func testPicture() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PULSAR_FILL_SHOTS"] else { throw XCTSkip("opt-in") }
        for (width, height) in [(276, 836), (299, 420), (334, 860)] {
            let model = model(50), (window, host) = mount(model, width, height)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            for _ in 0..<12 { try await SafeSleep.sleep(.milliseconds(25)); host.layoutSubtreeIfNeeded() }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("agents-\(width)x\(height).png"))
        }
    }
}
