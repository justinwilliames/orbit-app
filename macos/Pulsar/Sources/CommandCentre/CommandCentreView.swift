import AppKit
import SwiftUI

/// The Command Centre window: the agent map (with each orchestrator's drone)
/// beside Slack, and a toolbar that tiles the real Claude desktop app next to it.
struct CommandCentreView: View {
    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var workspace: WorkspaceStatus
    let arrange: () async -> WorkspaceArranger.Outcome

    private var banner: WorkspaceArranger.Outcome? { workspace.outcome }
    @State private var arranging = false
    @State private var showSlack = true

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if let banner, banner != .arranged { bannerView(banner) }
            Divider()
            HSplitView {
                AgentMapList(store: store)
                    .frame(minWidth: 300, idealWidth: 380)
                if showSlack {
                    SlackPanel(model: slack)
                        .frame(minWidth: 360)
                }
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var toolbar: some View {
        let snap = store.snapshot
        let nodes = snap.allNodes.filter { $0.state != .archived }
        return HStack(spacing: 10) {
            PulsarMark(size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("Command Centre").font(.headline)
                Text("\(nodes.count) sessions · \(count(nodes, .running)) running · \(snap.attention.count) need you")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $store.speakUpdates) {
                Label("Speak updates", systemImage: "waveform")
            }
            .toggleStyle(.button)
            .help("Drones read out sessions that become blocked, wait on you, or finish.")
            Toggle(isOn: $showSlack) { Label("Slack", systemImage: "number") }
                .toggleStyle(.button)
            Button {
                Task {
                    arranging = true
                    _ = await arrange()
                    arranging = false
                }
            } label: {
                if arranging { ProgressView().controlSize(.small) } else {
                    Label("Arrange with Claude", systemImage: "rectangle.split.2x1")
                }
            }
            .help("Place the Claude desktop app beside this window.")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func bannerView(_ o: WorkspaceArranger.Outcome) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(o.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            if o == .needsAccessibility {
                Button("Open Accessibility Settings") { WorkspaceArranger.openAccessibilitySettings() }
            }
            Button { workspace.outcome = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    private func count(_ nodes: [AgentNode], _ s: AgentNode.State) -> Int { nodes.filter { $0.state == s }.count }
}

// MARK: - Agent map

struct AgentMapList: View {
    @ObservedObject var store: AgentMapStore

    var body: some View {
        let snap = store.snapshot
        List {
            if store.loading {
                HStack { ProgressView().controlSize(.small); Text("Reading Claude sessions…") }
            } else if let error = snap.error {
                Text(error).foregroundStyle(.secondary)
            }
            if let cos = snap.chiefOfStaff {
                Section("Chief of Staff") { AgentRow(node: cos) }
            }
            if !snap.attention.isEmpty {
                Section("Needs you") {
                    ForEach(snap.attention.prefix(8)) { AgentRow(node: $0, flat: true) }
                }
            }
            DroneCast(snapshot: snap)
            ForEach(snap.sections) { section in
                Section(section.name) {
                    if section.roots.isEmpty {
                        Text("No sessions").font(.caption).foregroundStyle(.tertiary)
                    }
                    ForEach(section.roots) { root in
                        AgentTree(node: root)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

private struct AgentTree: View {
    let node: AgentNode
    var body: some View {
        AgentRow(node: node)
        ForEach(node.children) { AgentTree(node: $0) }
    }
}

struct AgentRow: View {
    let node: AgentNode
    var flat = false

    var body: some View {
        Button { SessionLink.openHostSession(node.id) } label: {
            HStack(alignment: .top, spacing: 8) {
                if node.role == .orchestrator || node.role == .chiefOfStaff || flat {
                    DroneFace(category: node.role == .chiefOfStaff ? "pulsar" : node.drone, size: 22)
                } else {
                    Circle().fill(droneColor(for: node.drone).opacity(0.5)).frame(width: 6, height: 6)
                        .padding(.top, 6)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(node.title).font(node.depth == 0 ? .callout.weight(.semibold) : .callout).lineLimit(1)
                        if let r = node.region {
                            Text(r).font(.caption2.weight(.bold))
                                .padding(.horizontal, 4).background(Color.secondary.opacity(0.15), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        if node.openPRs > 0 {
                            Label("\(node.openPRs)", systemImage: "arrow.triangle.pull")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        StatePill(state: node.state)
                    }
                    if !node.detail.isEmpty {
                        Text(node.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .padding(.leading, flat ? 0 : CGFloat(node.depth) * 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open “\(node.title)” in Claude")
    }
}

struct StatePill: View {
    let state: AgentNode.State
    var body: some View {
        Text(state.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(state.color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(state.color.opacity(0.14), in: Capsule())
    }
}

/// Which drone voices which orchestrator, so a spoken update is recognisable
/// before the name is read out.
private struct DroneCast: View {
    let snapshot: AgentMapSnapshot
    var body: some View {
        let roots = snapshot.sections.flatMap(\.roots)
        let byDrone = Dictionary(grouping: roots, by: \.drone)
        if !roots.isEmpty {
            Section("Drone cast") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        if snapshot.chiefOfStaff != nil { castCell("pulsar", ["Chief of Staff"]) }
                        ForEach(byDrone.keys.sorted(), id: \.self) { d in
                            castCell(d, byDrone[d]!.map(\.title))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func castCell(_ drone: String, _ titles: [String]) -> some View {
        VStack(spacing: 3) {
            DroneFace(category: drone, size: 34)
            Text(drone.capitalized).font(.caption2.weight(.semibold))
            Text("\(titles.count) \(titles.count == 1 ? "lead" : "leads")").font(.caption2).foregroundStyle(.secondary)
        }
        .help(titles.joined(separator: "\n"))
    }
}

struct DroneFace: View {
    let category: String
    let size: CGFloat
    var body: some View {
        Group {
            if let img = NSImage(named: "\(category)-mouth-0") {
                Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
            } else {
                Circle().fill(droneColor(for: category))
            }
        }
        .frame(width: size, height: size)
        .background(droneColor(for: category).opacity(0.18), in: RoundedRectangle(cornerRadius: size * 0.28))
        .help("\(category.capitalized) · \(droneRole(for: category))")
    }
}

// MARK: - Window

/// The last "Arrange with Claude" result, whether the toolbar or the menu-bar
/// item started it, so the window can say why Claude didn't move.
@MainActor
final class WorkspaceStatus: ObservableObject {
    @Published var outcome: WorkspaceArranger.Outcome?
}

@MainActor
final class CommandCentreWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let store = AgentMapStore()
    private let slack = SlackWebModel()
    private let workspace = WorkspaceStatus()

    func show(arrangeWithClaude: Bool, activate: Bool = true) {
        let window = self.window ?? makeWindow()
        self.window = window
        // A menu-bar (accessory) app can't own a full-screen window or appear in
        // the Dock / ⌘-Tab, so become a regular app while the window is open.
        NSApp.setActivationPolicy(.regular)
        store.start()
        window.orderFrontRegardless()
        guard activate else { return }
        // The policy change only takes effect on the next run-loop pass; activating
        // in the same pass leaves the window behind whatever app was frontmost
        // (seen with the menu-bar button). So bring it forward on the next tick,
        // and once more shortly after in case the first pass was still too early.
        DispatchQueue.main.async {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if !window.isKeyWindow {
                    NSApp.activate()
                    window.makeKeyAndOrderFront(nil)
                }
                // Tiling Claude only when asked from the menu, and without
                // macOS's permission prompt: that appears only from the explicit
                // Arrange button, so opening the window never pops a dialog.
                if arrangeWithClaude, WorkspaceArranger.isTrusted(prompt: false) {
                    Task { _ = await self.arrange(prompt: false) }
                } else if arrangeWithClaude {
                    self.workspace.outcome = .needsAccessibility
                }
            }
        }
    }

    private func arrange(prompt: Bool = true) async -> WorkspaceArranger.Outcome {
        guard let window else { return .noClaudeWindow }
        let outcome = await WorkspaceArranger.arrange(window, prompt: prompt)
        NSLog("[Pulsar] arrange with Claude: \(outcome)")
        workspace.outcome = outcome
        return outcome
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.title = "Pulsar Command Centre"
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("PulsarCommandCentre")
        w.contentView = NSHostingView(rootView: CommandCentreView(
            store: store, slack: slack, workspace: workspace, arrange: { [weak self] in
                await self?.arrange() ?? .noClaudeWindow
            }))
        if !w.setFrameUsingName("PulsarCommandCentre") { w.center() }
        return w
    }

    func windowWillClose(_ notification: Notification) {
        store.stop()
        // Back to a menu-bar-only app once the window is gone.
        NSApp.setActivationPolicy(.accessory)
    }
}
