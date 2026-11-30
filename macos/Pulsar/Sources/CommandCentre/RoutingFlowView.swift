import AppKit
import SwiftUI

/// The routing reader owns membership; session metadata only enriches its cards.
struct RoutingFlowView: View {
    private let reader = RoutingFlowReader.shared
    private let metadataReader = AgentMapReader()
    @State private var snapshot = RoutingFlowSnapshot()
    @State private var metadata = AgentMapSnapshot()
    @State private var nodes: [MapSession] = []
    @State private var events: [MapEvent] = []
    @State private var seen = Set<String>()
    @State private var mounted = false
    @State private var windowVisible = false
    @State private var loading = true
    @State private var retryID = 0
    @State private var drone = "pulsar"

    private var visible: Bool { mounted && windowVisible }

    var body: some View {
        Group {
            if loading { SurfaceLoading(message: "Reading routing…") }
            else if let reason = snapshot.reason {
                SurfaceError(message: reason) { loading = true; retryID += 1 }
            } else {
                MapConstellation(snapshot: snapshot, metadata: metadata, nodes: nodes,
                                 events: events, drone: drone, visible: visible)
            }
        }
        .background(FlowWindowVisibility { windowVisible = $0 })
        .onAppear { mounted = true }
        .onDisappear { mounted = false; events = [] }
        .task(id: "\(visible)-\(retryID)") { await poll() }
    }

    private func poll() async {
        guard visible else { return }
        while !Task.isCancelled {
            let next = await reader.read()
            let metadataReader = metadataReader
            let (details, config) = await Task.detached(priority: .utility) {
                (metadataReader.build(), CommandCentreConfig.load().0)
            }.value
            guard !Task.isCancelled else { return }
            let now = Date()
            let active = Set(next.targets.map(\.id))
            nodes = nodes.filter { node in
                node.leftAt.map { now.timeIntervalSince($0) < 0.5 } ?? true
            }.map { node in
                var node = node
                if !active.contains(node.source.id), node.leftAt == nil { node.leftAt = now }
                return node
            }
            for source in next.targets {
                if let index = nodes.firstIndex(where: { $0.source.id == source.id }) {
                    nodes[index].source = source
                    if nodes[index].leftAt != nil { nodes[index].enteredAt = now }
                    nodes[index].leftAt = nil
                } else { nodes.append(MapSession(source: source, enteredAt: now)) }
            }
            events = events.filter { now.timeIntervalSince($0.began) < 2.8 }
            for hop in next.hops {
                let age = now.timeIntervalSince(hop.timestamp)
                guard age >= 0, age < 30, let id = hop.partyID,
                      active.contains(id), seen.insert(hop.id).inserted else { continue }
                events.append(MapEvent(hop: hop, began: now))
            }
            // Bound deduplication to the reader's ten-minute event window.
            seen.formIntersection(Set(next.hops.map(\.id)))
            drone = config.drones[next.seat?.id ?? ""]
                ?? config.drones[next.team?.id ?? ""] ?? "pulsar"
            snapshot = next
            metadata = details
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
            // Don't publish SwiftUI state synchronously during view mounting.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changed(self.isShown)
            }
        }

        private var isShown: Bool {
            guard let window else { return false }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }
    }
}
