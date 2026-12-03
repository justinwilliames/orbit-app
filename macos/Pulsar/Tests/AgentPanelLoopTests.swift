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
            UserDefaults.standard.setVolatileDomain(["AppleShowScrollBars": style], forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain) }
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
