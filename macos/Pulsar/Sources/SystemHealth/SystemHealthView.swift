import AppKit
import Combine
import SwiftUI

enum HealthReviewSection: String, CaseIterable {
    case cpu = "CPU", memory = "Memory", gpu = "GPU"
    init(alert: String) {
        let text = alert.lowercased()
        self = text.contains("gpu") ? .gpu : text.contains("memory") || text.contains("footprint") || text.contains("swap") ? .memory : .cpu
    }
    var metricKey: String {
        switch self { case .cpu: return "pulsarCPU"; case .memory: return "footprint"; case .gpu: return "pulsarGPU" }
    }
}

@MainActor
final class HealthAlertStore: ObservableObject {
    static let shared = HealthAlertStore()
    @Published private(set) var alerts: [String] = []
    @Published var reviewSheet = false
    func apply(_ value: [String]) { if alerts != value { alerts = value } }
}

@MainActor
final class SystemHealthModel: ObservableObject {
    static let shared = SystemHealthModel(attention: .shared)
    @Published var snapshot = HealthSnapshot() { didSet { attention.apply(snapshot.alerts) } }
    @Published var stopError: String?
    var reviewSheet: Bool {
        get { attention.reviewSheet }
        set { attention.reviewSheet = newValue }
    }
    @Published private(set) var reviewSection: HealthReviewSection?
    @Published private(set) var reviewRequest = UUID()
    private var reviewTask: Task<Void, Never>?
    private var configuredMode: HealthSamplingMode?
    private let sampler: SystemHealthSampler
    private let attention: HealthAlertStore
    init(sampler: SystemHealthSampler = .shared, attention: HealthAlertStore? = nil) {
        self.sampler = sampler; self.attention = attention ?? HealthAlertStore()
    }
    /// Synchronous feedback precedes layout/scrolling; a missing or tiny host gets a sheet.
    func review(_ alert: String, store: ModuleLayoutStore = .shared) {
        reviewTask?.cancel()
        reviewSection = HealthReviewSection(alert: alert)
        reviewRequest = UUID()
        reviewSheet = !store.reveal(.systemHealth)
        let request = reviewRequest
        let expires = ProcessInfo.processInfo.systemUptime + 2
        reviewTask = Task { [weak self] in
            // Queueing behind layout must not extend the highlight's deadline.
            let remaining = max(0, expires - ProcessInfo.processInfo.systemUptime)
            if remaining > 0 {
                do { try await SafeSleep.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) } catch { return }
            }
            guard let self, self.reviewRequest == request else { return }
            self.reviewSection = nil
        }
    }
    func configure(windowOpen: Bool, moduleVisible: Bool) {
        guard !UISnapshotMode.enabled else { return }
        let mode: HealthSamplingMode = windowOpen ? (moduleVisible ? .visible : .hidden) : .stopped
        guard configuredMode != mode else { return }; configuredMode = mode
        Task { await sampler.configure(mode) { [weak self] in self?.snapshot = $0 } }
    }
    func setOwners(_ owners: [Int: String]) {
        Task { await sampler.setOwners(owners) }
    }
    func stop(_ process: HealthProcess) {
        Task {
            let stopped = await sampler.stop(process, confirmed: true)
            stopError = stopped ? nil : "Could not stop \(process.reading.name). It may have exited or changed."
        }
    }
    static let focusSession = Notification.Name("Pulsar.healthFocusSession")
    func showSession(_ id: String) {
        ModuleLayoutStore.shared.reveal(.map)
        NotificationCenter.default.post(name: Self.focusSession, object: id)
    }
}

struct SystemHealthView: View {
    @ObservedObject var model: SystemHealthModel = .shared
    @Environment(\.webPanelVisible) private var moduleVisible
    @State private var windowOpen = false
    @State private var windowVisible = false
    @State private var pendingStop: HealthProcess?
    var fixture = false
    var embedded = false
    private var snapshot: HealthSnapshot { model.snapshot }
    /// Tiles and counts read as current, so nothing shows until the first sample lands.
    static func ready(_ snapshot: HealthSnapshot, fixture: Bool) -> Bool { fixture || snapshot.sampleCount > 0 }
    var body: some View {
        ModuleLoadingGate(ready: Self.ready(snapshot, fixture: fixture), fetching: "Measuring Orbit and the Mac…",
                          timedOut: "System Health couldn’t take a reading.") { readings }
        .background(DesignTokens.surface)
        .background(HealthWindowOpen { value in windowOpen = value; configure() })
        .background(FlowWindowVisibility { value in windowVisible = value; configure() })
        .onChange(of: moduleVisible) { configure() }
        .onReceive(LiveSessionStore.shared.$snapshot.map(\.processOwners).removeDuplicates()) { owners in
            if !fixture { model.setOwners(owners) }
        }
        .onAppear { if !fixture { configure() } }
        .onDisappear { if !fixture { model.configure(windowOpen: false, moduleVisible: false) } }
        .alert(pendingStop?.confirmation ?? "Stop process?", isPresented: Binding(get: { pendingStop != nil }, set: { if !$0 { pendingStop = nil } })) {
            EventButton(id: "SystemHealthView.cancel", surface: "systemHealth", "Cancel", role: .cancel) { pendingStop = nil }
            EventButton(id: "SystemHealthView.stop_process", surface: "systemHealth", "Stop process", role: .destructive) { if let process = pendingStop { model.stop(process) }; pendingStop = nil }
        } message: { Text("Sends a termination request to this process. Unsaved work may be lost.") }
    }
    private var readings: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if !embedded { HStack {
                    Label("System Health", systemImage: "waveform.path.ecg").font(.title2.bold())
                    Spacer(minLength: 0)
                }
                }
                Text("Last 10 minutes · one CPU core = 100% for processes")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                ForEach(snapshot.processes.filter(\.runaway)) { process in processRow(process) }
                section("Orbit", subtitle: "Idle budgets · CPU 2% · footprint 400 MB") {
                    tiles([
                        metric("CPU", key: "pulsarCPU", value: snapshot.pulsarCPU, limit: 2),
                        metric("Footprint", key: "footprint", value: snapshot.pulsarFootprint.map { Double($0) }, limit: 400_000_000, bytes: true),
                        metric("GPU", key: "pulsarGPU", value: snapshot.pulsarGPU, limit: 90)
                    ])
                    Text("Per-process GPU utilization is unavailable when the driver exposes only device totals.")
                        .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                }
                ForEach(snapshot.alerts, id: \.self) { alert in
                    Label(UserFacingText.health(alert), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.bold()).foregroundStyle(DesignTokens.warning)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesignTokens.warningTint, in: RoundedRectangle(cornerRadius: 8))
                }
                section("The Mac", subtitle: "System load and available headroom") {
                    tiles([
                        metric("CPU", key: "macCPU", value: snapshot.macCPU, limit: 90),
                        metric("Memory used", key: "memoryUsed", value: snapshot.raw?.memoryUsed.map { Double($0) }, limit: .infinity, bytes: true),
                        metric("Memory pressure", key: "pressure", value: snapshot.raw?.pressure.map { Double($0) }, limit: 1, pressure: true),
                        metric("GPU", key: "gpu", value: snapshot.raw?.gpu, limit: 90)
                    ])
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), alignment: .leading)], alignment: .leading, spacing: 10) {
                        detail("Swap used", SystemHealthFormat.bytes(snapshot.raw?.swapUsed))
                        detail("Thermal", snapshot.raw?.thermal ?? "Unknown")
                        detail("Disk available", SystemHealthFormat.bytes(snapshot.raw?.diskFree.flatMap { $0 >= 0 ? UInt64($0) : nil }))
                        detail("Power", (snapshot.raw?.battery.map { String(format: "%.0f%% · ", $0) } ?? "") + (snapshot.raw?.power ?? "Unknown"))
                    }
                }
                section("Agent processes", subtitle: "Runaway: CPU >90% for 5 min or footprint >2 GB") {
                    if snapshot.processes.isEmpty { Text("No matching processes").font(.callout).foregroundStyle(DesignTokens.textSecondary) }
                    ForEach(snapshot.processes.filter { !$0.runaway }) { process in processRow(process) }
                    if let error = model.stopError { Text(UserFacingText.line(error)).font(.caption).foregroundStyle(DesignTokens.danger) }
                }
                UsageHeadroomSection(lines: snapshot.usage)
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: model.reviewRequest) { _, _ in scrollToReview(proxy) }
        .onAppear { scrollToReview(proxy) }
        }
    }
    private func scrollToReview(_ proxy: ScrollViewProxy) {
        guard let section = model.reviewSection else { return }
        DispatchQueue.main.async { proxy.scrollTo(section.metricKey, anchor: .center) }
    }
    private func configure() { if !fixture { model.configure(windowOpen: windowOpen, moduleVisible: moduleVisible && windowVisible) } }
    private func section<Content: View>(_ title: String, subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            content()
        }
    }
    private func detail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) { Text(title).font(.caption).foregroundStyle(DesignTokens.textSecondary); Text(value).font(.callout).fixedSize(horizontal: false, vertical: true) }
    }
    private func tiles(_ metrics: [HealthMetric]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
            ForEach(metrics) { metric in
                HealthMetricTile(metric: metric, now: snapshot.time)
                    .id(metric.key ?? metric.title)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                        model.reviewSection?.metricKey == metric.key ? DesignTokens.warning : .clear, lineWidth: 3))
            }
        }
    }
    private func metric(_ title: String, key: String?, value: Double?, limit: Double, bytes: Bool = false, pressure: Bool = false) -> HealthMetric {
        HealthMetric(title: title, value: value, limit: limit, bytes: bytes, pressure: pressure, key: key,
            points: key.flatMap { snapshot.history[$0]?.points(now: snapshot.time) } ?? [])
    }
    private func processRow(_ process: HealthProcess) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(UserFacingText.line(process.reading.name, fallback: "Agent process")).font(.callout.bold())
                Text("PID \(process.reading.pid)").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: 0)
            }
            Text("CPU \(SystemHealthFormat.percent(process.cpu)) · \(SystemHealthFormat.bytes(process.reading.footprint)) footprint").font(.caption)
            Label(process.runaway ? "Using a lot of CPU or memory" : "Normal use", systemImage: process.runaway ? "exclamationmark.triangle.fill" : "checkmark.circle")
                .font(.caption).foregroundStyle(process.runaway ? DesignTokens.warning : DesignTokens.textSecondary)
            HStack {
                if let session = process.session {
                    EventButton(id: "SystemHealthView.ask_orchestrator", surface: "systemHealth", "Ask Orchestrator") {
                        SessionLink.ask(title: LiveSessionStore.shared.snapshot.sessions.first { $0.id == session || $0.cliSessionId == session }?.displayTitle ?? process.reading.name,
                            status: process.runaway ? "Using a lot of CPU or memory" : "Normal CPU and memory use")
                    }
                }
                else { Text("Session unknown").font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                Spacer(minLength: 0)
                if fixture { Text("Stopping unavailable in this preview").font(.caption2).foregroundStyle(DesignTokens.textSecondary) }
                EventButton(id: "SystemHealthView.stop_process_2", surface: "systemHealth", "Stop process", role: .destructive) { pendingStop = process }.disabled(fixture)
            }
        }.padding(10).background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct HealthMetric: Identifiable {
    var title: String
    var value: Double?
    var limit: Double
    var bytes = false
    var pressure = false
    var key: String? = nil
    var points: [HealthPoint] = []
    var id: String { title }
    func formatted(_ value: Double?) -> String {
        guard let value else { return "Unavailable" }
        if pressure { return value >= 4 ? "Critical" : value >= 2 ? "Warning" : "Normal" }
        return bytes ? SystemHealthFormat.bytes(UInt64(max(0, value))) : SystemHealthFormat.percent(value)
    }
    var status: String { value.map { $0 > limit ? "Elevated" : "Within range" } ?? "Unavailable" }
    var color: Color { value == nil ? DesignTokens.textSecondary : value! > limit ? DesignTokens.warning : DesignTokens.accentText }
}
struct HealthMetricTile: View {
    let metric: HealthMetric
    let now: TimeInterval
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(metric.title).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Text(metric.formatted(metric.value)).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Label(metric.status, systemImage: metric.value == nil ? "minus.circle" : metric.value! > metric.limit ? "exclamationmark.circle" : "checkmark.circle")
                .font(.caption2).foregroundStyle(metric.color)
            if !metric.points.isEmpty {
                HealthSparkline(points: metric.points, now: now).stroke(metric.color, lineWidth: 1.5).frame(height: 24).accessibilityHidden(true)
                Text("10m peak · " + metric.formatted(metric.points.compactMap(\.value).max())).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            } else {
                Text("10m peak · Unavailable").font(.caption2).foregroundStyle(DesignTokens.textSecondary).padding(.top, 29)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 8))
    }
}
struct HealthSparkline: Shape {
    var points: [HealthPoint]
    var now: TimeInterval
    func path(in rect: CGRect) -> Path {
        var path = Path(), connected = false
        let maximum = max(1, points.compactMap(\.value).max() ?? 1)
        for point in points {
            guard let value = point.value else { connected = false; continue }
            let p = CGPoint(x: rect.minX + max(0, min(1, (point.time - (now - 600)) / 600)) * rect.width,
                            y: rect.maxY - value / maximum * rect.height)
            if connected { path.addLine(to: p) } else { path.move(to: p) }; connected = true
        }
        return path
    }
}

/// Sampling runs only when the module and its window are visible.
struct HealthWindowOpen: NSViewRepresentable {
    let changed: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop(); view.changed(false) }
    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []
        init(changed: @escaping (Bool) -> Void) { self.changed = changed; super.init(frame: .zero) }
        /// Watches only: never takes a click or a scroll from the content it sits on.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard let window else { changed(false); return }
            for name in [NSWindow.didUpdateNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] note in
                    MainActor.assumeIsolated { self?.changed(note.name != NSWindow.willCloseNotification && window?.isVisible == true) }
                })
            }
            DispatchQueue.main.async { [weak self, weak window] in self?.changed(window?.isVisible == true) }
        }
        func stop() { observers.forEach(NotificationCenter.default.removeObserver); observers = [] }
    }
}

/// Session and weekly use for every Claude account, from Claude Code's status
/// line, plus the Codex line. Read-only.
struct UsageHeadroomSection: View {
    let lines: [String]
    static let subtitle = "From Claude Code's status line · every account"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Usage headroom").font(.headline)
            Text(Self.subtitle).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            ForEach(lines.isEmpty ? ["Main · no usage seen yet", "Codex · unknown"] : lines, id: \.self) {
                Text(UserFacingText.line($0)).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
