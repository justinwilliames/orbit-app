import AppKit
import Combine
import SwiftUI

/// Where the nav sits, set by the workspace on every arrangement.
@MainActor
final class NavRailPlacement: ObservableObject {
    @Published var strip = false
    /// Space kept clear for the window's close, minimise and zoom buttons.
    @Published var topClearance: CGFloat = 0
    @Published var leadingClearance: CGFloat = 0
    /// The grip that moves the nav sits at the end; the bar leaves room for it.
    static let gripLength: CGFloat = 18
}

/// The navigation bar: module switches on top, then voice, saving and picking a view, and
/// Settings, like a chat app's sidebar. A rail down a side, or a strip across the top.
struct NavRailView: View {
    @ObservedObject var store: ModuleLayoutStore
    @ObservedObject var placement: NavRailPlacement
    let actions: ModuleMenu
    let viewModel: DashboardViewModel
    @ObservedObject var meeting: MeetingAutoMute
    let openSettings: () -> Void
    @Environment(\.interfaceScale) private var scale

    static let background = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(red: 0.075, green: 0.071, blue: 0.086, alpha: 1)
            : NSColor(red: 0.133, green: 0.122, blue: 0.157, alpha: 1)
    })
    static func shortTitle(_ id: ModuleID) -> String {
        switch id {
        case .map: return "Map"
        case .systemHealth: return "Health"
        default: return id.title
        }
    }

    private func m(_ value: CGFloat) -> CGFloat { InterfaceScale.scaled(value, by: scale) }

    var body: some View {
        let toggles = ForEach(ModuleID.toggleOrder) { id in
            let shown = !store.layout.hidden.contains(id)
            NavRailItem(id: "NavRail.toggle." + id.rawValue, symbol: id.symbol(shown: shown), title: Self.shortTitle(id), on: shown,
                        help: (shown ? "Hide " : "Show ") + id.title, strip: placement.strip) { store.toggle(id) }
        }
        let muted = viewModel.isMuted || meeting.isMuted
        let voiceStatus = meeting.isMuted ? "Muted: meeting" : viewModel.isMuted ? "Agents speak: off" : "Agents speak: on"
        let viewTitle = ModuleMenu.viewTitle(store)
        let bottom = Group {
            NavRailItem(id: "NavRail.voice", symbol: muted ? "speaker.slash" : "speaker.wave.2", title: "Voice", on: !muted,
                        help: voiceStatus, strip: placement.strip) { Task { await viewModel.toggleMute() } }
                .disabled(meeting.isMuted)
                .accessibilityLabel("Agents speak").accessibilityValue(voiceStatus)
            NavRailItem(id: "NavRail.save_view", symbol: "square.and.arrow.down", title: "Save", on: false,
                        help: "Save this arrangement as a view", strip: placement.strip) { actions.perform("save", cause: "nav") }
            NavRailItem(id: "NavRail.views", symbol: "rectangle.3.group", title: "Views", on: false,
                        help: viewTitle, strip: placement.strip) { showViewsMenu() }
                .accessibilityLabel("Views").accessibilityValue(viewTitle)
            NavRailItem(id: "NavRail.settings", symbol: "gearshape", title: "Settings", on: false,
                        help: "Settings", strip: placement.strip) { openSettings() }
        }
        Group {
            if placement.strip {
                HStack(spacing: m(4)) {
                    toggles
                    Spacer(minLength: m(12))
                    bottom
                }
                .padding(.leading, max(m(8), placement.leadingClearance))
                .padding(.trailing, NavRailPlacement.gripLength + m(4))
                .padding(.top, placement.topClearance)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: m(4)) {
                        toggles
                        Spacer(minLength: m(16))
                        bottom
                    }
                    .padding(.top, max(m(8), placement.topClearance))
                    .padding(.bottom, NavRailPlacement.gripLength + m(4))
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Self.background)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
    }

    /// The views menu: every view, then save, update, rename, delete and reset.
    private func showViewsMenu() {
        let menu = NSMenu(title: "Layout popup")
        actions.populate(menu)
        menu.delegate = actions
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// One nav item: an icon with a short label under it (beside it in a strip), on a rounded
/// tile while its module is shown or its setting is on.
struct NavRailItem: View {
    let id: String
    let symbol: String
    let title: String
    let on: Bool
    let help: String
    let strip: Bool
    let action: () -> Void
    @Environment(\.interfaceScale) private var scale
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    private func m(_ value: CGFloat) -> CGFloat { InterfaceScale.scaled(value, by: scale) }

    var body: some View {
        EventButton(id: id, surface: "nav", action: action) {
            VStack(spacing: m(3)) {
                Image(systemName: symbol)
                    .font(.system(size: m(17), weight: .medium))
                    .frame(width: m(36), height: m(30))
                    .background(RoundedRectangle(cornerRadius: m(8), style: .continuous)
                        .fill(Color.white.opacity(on ? 0.2 : hovering ? 0.1 : 0)))
                Text(title)
                    .font(.system(size: m(10), weight: on ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(Color.white.opacity(enabled ? (on ? 1 : 0.72) : 0.35))
            .frame(width: m(strip ? 56 : 60))
            .padding(.vertical, m(3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityIdentifier(id)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Clicking empty top space moves the window, as a title bar would; a double-click zooms it.
@MainActor
final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 { window.performZoom(nil); return }
        window.performDrag(with: event)
    }
    override func accessibilityIsIgnored() -> Bool { true }
}
