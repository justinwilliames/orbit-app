import AppKit
import SwiftUI

/// The routing reader owns membership; session metadata only enriches its cards.
struct RoutingFlowView: View {
    private let reader = RoutingFlowReader.shared
    @ObservedObject var store: AgentMapStore
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
    @State private var snapshot = RoutingFlowSnapshot()
    @State private var mounted = false
    @State private var windowVisible = false
    @State private var loading = true

    private var visible: Bool { mounted && windowVisible }

    var body: some View {
        Group {
            if loading { SurfaceLoading(message: "Reading routing…") }
            else {
                MapConstellation(snapshot: snapshot, metadata: store.snapshot, visible: visible, open: open)
            }
        }
        .background(FlowWindowVisibility { windowVisible = $0 })
        .onAppear { mounted = true }
        .onDisappear { mounted = false }
        .task(id: visible) { await poll() }
    }

    private func poll() async {
        guard visible else { return }
        while !Task.isCancelled {
            let next: RoutingFlowSnapshot
            if let fixture = MapFixture.snapshot() {
                let sources = fixture.requestNodes.map { SessionSource(id: $0.id, title: $0.title, isRunning: true) }
                next = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
            } else {
                next = await reader.read()
            }
            guard !Task.isCancelled else { return }
            if snapshot != next { snapshot = next }
            loading = false
            do { try await Task<Never, Never>.sleep(nanoseconds: 3_000_000_000) }
            catch { return }
        }
    }
}

/// Closing or minimizing the retained Command Centre window also stops polling.
/// Occlusion notifications restart it when the window becomes visible again.
private struct FlowWindowVisibility: NSViewRepresentable {
    var changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                              NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                                              NSWindow.willCloseNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.changed(note.name != NSWindow.willCloseNotification && self.isShown)
                    }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { guard let self else { return }; self.changed(self.isShown) }
                })
            }
            // Don't publish SwiftUI state synchronously during view mounting.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changed(self.isShown)
            }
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
