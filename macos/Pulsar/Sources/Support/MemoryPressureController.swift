import AppKit
import Combine
import WebKit

/// One process-wide pressure source; handlers are injectable for deterministic tests.
@MainActor
final class MemoryPressureController {
    static let shared = MemoryPressureController()
    enum Level { case warning, critical }
    private var source: DispatchSourceMemoryPressure?
    private let clearImages: @MainActor () -> Void
    private let clearReaders: @MainActor () async -> Void
    private let unloadVoice: @MainActor () -> Void
    private let releaseWeb: @MainActor () -> Void
    private var handling: Task<Void, Never>?
    private var pendingCritical = false
    private let mapReaders = NSHashTable<AgentMapReader>.weakObjects()
    func register(_ reader: AgentMapReader) { mapReaders.add(reader); start() }
    private let panels = NSHashTable<PanelWebView>.weakObjects()

    init(clearImages: (@MainActor () -> Void)? = nil,
         clearReaders: (@MainActor () async -> Void)? = nil,
         unloadVoice: @escaping @MainActor () -> Void = { KokoroVoiceClient.unloadIfIdle() },
         releaseWeb: @escaping @MainActor () -> Void = {}) {
        self.clearImages = clearImages ?? { SharedFaceImageCache.shared.clear() }
        self.clearReaders = clearReaders ?? {
            await LiveSessions.shared.releaseMemoryPressureCaches()
            await RoutingFlowReader.shared.releaseCaches()
        }
        self.unloadVoice = unloadVoice; self.releaseWeb = releaseWeb
    }
    func start() {
        guard source == nil else { return }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self, weak pressure] in
            MainActor.assumeIsolated {
                guard let pressure else { return }
                self?.handle(pressure.data.contains(.critical) ? .critical : .warning)
            }
        }
        source = pressure; pressure.resume()
        PulsarPerformance.startMemoryLogging()
    }
    func register(_ panel: PanelWebView) { panels.add(panel); start() }
    func handle(_ level: Level) {
        clearImages(); URLCache.shared.removeAllCachedResponses(); unloadVoice()
        for reader in mapReaders.allObjects { reader.releaseCaches() }
        if level == .critical {
            releaseWeb()
            for panel in panels.allObjects { panel.releaseHiddenContent() }
        }
        if handling != nil { pendingCritical = pendingCritical || level == .critical; return }
        handling = Task { [weak self, clearReaders] in
            await clearReaders()
            guard let self else { return }
            self.handling = nil
            if self.pendingCritical { self.pendingCritical = false; self.handle(.critical) }
        }
    }
    func waitForHandlers() async { await handling?.value }
    deinit { source?.cancel(); handling?.cancel() }
}

/// The footprint (including charged Metal allocations), rather than app RSS.
enum ProcessMemory {
    static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : nil
    }
}
