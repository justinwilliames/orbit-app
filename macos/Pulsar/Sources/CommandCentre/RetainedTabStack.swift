import AppKit
import QuartzCore
import SwiftUI

/// Stable slots: selecting a tab never changes the identity or lifetime of its panes.
struct RetainedTabStack<Orchestrator: View, Missions: View, Centre: View>: View {
    var selection: CommandCentreView.Tab
    var orchestratorVisible: Bool = true
    var orchestrator: Orchestrator
    var missions: Missions
    var centre: Centre

    var body: some View {
        ZStack {
            orchestrator.retainedPane(visible: selection == .chief && orchestratorVisible)
            missions.retainedPane(visible: selection == .programs)
            centre.retainedPane(visible: selection == .commandCentre)
        }
        .overlay(TabFrameProbe(tab: selection.rawValue).allowsHitTesting(false))
    }
}

private extension View {
    func retainedPane(visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
    }
}

@MainActor
final class CommandCentreSelection: ObservableObject {
    @Published var tab: CommandCentreView.Tab {
        willSet {
            if newValue != tab { PulsarPerformance.beginSwitch(newValue.rawValue) }
        }
    }

    init(tab: CommandCentreView.Tab = CommandCentreView.Tab(rawValue: ProcessInfo.processInfo.environment["PULSAR_CC_TAB"] ?? "") ?? .chief) {
        self.tab = tab
    }
}

/// Always compiled; completely opt-in, including in release builds.
@MainActor
enum PulsarPerformance {
    static let enabled = ProcessInfo.processInfo.environment["PULSAR_PERF_LOG"] == "1"
    private static var pending: [String: (id: UUID, start: TimeInterval)] = [:]
    private static var preloading = Set<String>()
    private static var memoryTimer: DispatchSourceTimer?
    static func startMemoryLogging() {
        guard enabled, memoryTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 60, leeway: .seconds(1))
        timer.setEventHandler {
            if let bytes = ProcessMemory.physicalFootprint() {
                NSLog("[PulsarPerf] phys_footprint_bytes=%llu uptime_s=%.0f", bytes, ProcessInfo.processInfo.systemUptime)
            }
        }
        memoryTimer = timer; timer.resume()
    }

    static func beginSwitch(_ tab: String) {
        guard enabled else { return }
        pending[tab] = (UUID(), ProcessInfo.processInfo.systemUptime)
    }

    static func frameDrawn(_ tab: String) {
        guard enabled, let measurement = pending.removeValue(forKey: tab) else { return }
        // An AppKit draw of the selected pane's marker, then the Core Animation
        // transaction completion: no timer or navigation-finish approximation.
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            let ms = (ProcessInfo.processInfo.systemUptime - measurement.start) * 1000
            NSLog("[PulsarPerf] tab=%@ first_frame_ms=%.3f switch=%@", tab, ms, measurement.id.uuidString)
        }
        CATransaction.commit()
    }

    static func preloadStarted(slackEnabled: Bool) {
        guard enabled else { return }
        preloading = ["Orchestrator", "Command Centre", "Missions"]
        if slackEnabled { preloading.insert("Slack") }
    }

    static func preloadFinished(_ pane: String) {
        guard enabled, preloading.remove(pane) != nil, preloading.isEmpty else { return }
        logPreloadMemory(phase: "loaded")
    }

    static func logPreloadMemory(phase: String = "mounted") {
        guard enabled else { return }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            NSLog("[PulsarPerf] preload=%@ app_resident_bytes=%llu", phase, UInt64(info.resident_size))
        }
    }
}

/// Draws no pixels. It observes the first displayed AppKit frame for the selected
/// tab, after SwiftUI has updated the retained pane's visibility in this transaction.
struct TabFrameProbe: NSViewRepresentable {
    var tab: String
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.tab = tab
        view.needsDisplay = true
        view.layer?.setNeedsDisplay()
    }

    final class Probe: NSView {
        var tab = ""
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }
        required init?(coder: NSCoder) { nil }
        override var wantsUpdateLayer: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateLayer() {
            guard window?.isVisible == true, window?.isMiniaturized == false else { return }
            PulsarPerformance.frameDrawn(tab)
        }
    }
}
