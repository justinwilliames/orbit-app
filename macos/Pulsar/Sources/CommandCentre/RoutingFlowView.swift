import AppKit
import SwiftUI

/// The live reader owns working membership; routing metadata enriches the map.
struct RoutingFlowView: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    private let reader = RoutingFlowReader.shared
    @WindowObservedObject var store: AgentMapStore
    /// Who is speaking, for the one face that talks.
    var viewModel: DashboardViewModel?
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
    @State private var snapshot = RoutingFlowSnapshot()
    @Environment(\.webPanelVisible) private var moduleVisible
    @State private var mounted = false
    @State private var windowVisible = false

    private var visible: Bool { mounted && windowVisible && moduleVisible }

    var body: some View {
        ClaudeConnectionGate(connection: connection, feature: .commandCentre) { connectedContent }
    }
    private var connectedContent: some View {
        LiveMapView(flow: snapshot.includingDrones(store.snapshot), metadata: store.snapshot, missions: store.missions, visible: visible, open: open, viewModel: viewModel)
        .background(FlowWindowVisibility { windowVisible = $0; store.windowVisibilityChanged($0) })
        .onAppear { mounted = true }
        .onDisappear { mounted = false }
        .task(id: visible) {
            for await _ in await LiveLayerClock.shared.ticks(every: visible ? 3 : 20) {
                guard !Task.isCancelled else { return }
                await refresh()
            }
        }
    }

    private func refresh() async {
        let next: RoutingFlowSnapshot
        if UISnapshotMode.enabled {
            next = await CommandCentreFixture.flow(store.snapshot, environment: [:])
        } else if let fixture = CommandCentreFixture.snapshot() {
            next = await CommandCentreFixture.flow(fixture)
        } else {
            let live = await LiveSessions.shared.publishedSnapshot()
            next = await reader.read(live: live)
        }
        guard !Task.isCancelled else { return }
        if snapshot != next { snapshot = next }
        PulsarPerformance.preloadFinished("Command Centre")
    }
}

/// Window visibility gates animation only; the retained snapshot keeps refreshing.
struct FlowWindowVisibility: NSViewRepresentable {
    var changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []
        private var reportedVisibility: Bool?

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        /// Watches only: never takes a click or a scroll from the content it sits on.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { report(false); return }
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                              NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                                              NSWindow.willCloseNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.report(note.name != NSWindow.willCloseNotification && self.isShown)
                    }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { guard let self else { return }; self.report(self.isShown) }
                })
            }
            // Don't publish SwiftUI state synchronously during view mounting.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.report(self.isShown)
            }
        }

        private func report(_ visible: Bool) {
            guard reportedVisibility != visible else { return }
            reportedVisibility = visible
            changed(visible)
        }
        private var isShown: Bool {
            guard let window else { return false }
            return !NSApp.isHidden && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }
    }
}
