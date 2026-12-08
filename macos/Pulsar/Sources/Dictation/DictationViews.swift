import AppKit
import Combine
import SwiftUI

/// A floating, non-activating panel at the top of the screen, so the frontmost app keeps focus
/// and receives the text. It stays up the whole time hands-free prompting is listening.
@MainActor
final class DictationHUDController {
    private let service: DictationService
    private var window: NSPanel?
    private var subscription: AnyCancellable?
    init(service: DictationService) { self.service = service }

    func start() {
        guard subscription == nil else { return }
        subscription = service.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    func stop() {
        subscription = nil
        window?.orderOut(nil); window?.close(); window = nil
    }

    var isShowing: Bool { window?.isVisible == true }

    func refresh() {
        guard service.status != nil else { window?.orderOut(nil); return }
        let panel = window ?? makePanel()
        if let host = panel.contentView {
            host.invalidateIntrinsicContentSize()
            let size = host.fittingSize
            panel.setContentSize(size)
            if let screen = NSScreen.main {
                let visible = screen.visibleFrame
                panel.setFrameOrigin(CGPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 18))
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 380, height: 64),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: DictationHUD(service: service))
        panel.setAccessibilityLabel("\(AppName.name) Dictation")
        window = panel
        return panel
    }
}

struct DictationHUD: View {
    @ObservedObject var service: DictationService
    var body: some View {
        if let status = service.status {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: status.symbol).foregroundStyle(status.listening ? DesignTokens.accentText : DesignTokens.textSecondary)
                    Text(status.title).font(.headline)
                    Spacer()
                    if service.handsFree != .off {
                        EventButton(id: "Dictation.hud_stop_hands_free", surface: "dictation", "Turn off") { service.disarmHandsFree() }
                            .buttonStyle(GhostButtonStyle())
                    } else if service.talkState != .idle {
                        EventButton(id: "Dictation.hud_cancel", surface: "dictation", "Cancel") { service.talk.cancel() }
                            .buttonStyle(GhostButtonStyle())
                    }
                }
                if status.listening { ProgressView(value: Double(service.inputLevel)).accessibilityLabel("Microphone input level") }
                if let detail = status.detail {
                    Text(detail).font(.caption).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12).frame(width: 380)
            .background(DesignTokens.raised)
            .foregroundStyle(DesignTokens.text)
            .accessibilityIdentifier("dictation-hud")
        }
    }
}

/// Settings → Dictation.
struct DictationSettingsView: View {
    @ObservedObject var service: DictationService
    @AppStorage private var enabled: Bool
    @AppStorage private var handsFree: Bool
    @AppStorage private var handsFreeSends: Bool
    @AppStorage private var preserveClipboard: Bool
    @AppStorage private var hold: String
    @AppStorage private var toggle: String
    @AppStorage private var handsFreeShortcut: String

    init(service: DictationService = .shared) {
        self.service = service
        let store = service.defaults
        _enabled = AppStorage(wrappedValue: false, DictationSettings.enabledKey, store: store)
        _handsFree = AppStorage(wrappedValue: false, DictationSettings.handsFreeEnabledKey, store: store)
        _handsFreeSends = AppStorage(wrappedValue: false, DictationSettings.handsFreeSendsKey, store: store)
        _preserveClipboard = AppStorage(wrappedValue: true, DictationSettings.preserveClipboardKey, store: store)
        _hold = AppStorage(wrappedValue: DictationAction.hold.defaultShortcut.rawValue, DictationSettings.shortcutKey(.hold), store: store)
        _toggle = AppStorage(wrappedValue: DictationAction.toggle.defaultShortcut.rawValue, DictationSettings.shortcutKey(.toggle), store: store)
        _handsFreeShortcut = AppStorage(wrappedValue: DictationAction.handsFree.defaultShortcut.rawValue, DictationSettings.shortcutKey(.handsFree), store: store)
    }

    var body: some View {
        Form {
            Section("\(AppName.name) Dictation") {
                Toggle("Turn speech into text in any app", isOn: $enabled)
                    .accessibilityIdentifier("dictation-enabled")
                Text("Use a shortcut to talk, and \(AppName.name) types what you said into the app in front. Speech is recognised on this Mac; audio is never saved or sent anywhere. Switching this on asks for the microphone, speech recognition and Accessibility, which lets \(AppName.name) press Command-V for you.")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                shortcutPicker(.hold, $hold)
                shortcutPicker(.toggle, $toggle)
                Toggle("Put my clipboard back after typing", isOn: $preserveClipboard).disabled(!enabled)
                if enabled && !service.accessibility.isTrusted {
                    HStack {
                        Text("Accessibility is off, so text is copied for you to paste.").font(.caption)
                        EventButton(id: "Dictation.open_accessibility", surface: "settings", "Open Accessibility settings") { service.accessibility.openSettings() }
                    }
                }
            }
            Section("Hands-free prompting") {
                Toggle("Listen for “Orbit start”", isOn: $handsFree).disabled(!enabled)
                    .accessibilityIdentifier("dictation-hands-free")
                Text("When you turn it on with its shortcut, \(AppName.name) listens on this Mac until you turn it off. Say “Orbit start”, then your prompt. A two-second pause or “Orbit stop” types it into the app in front; “Orbit send” also presses Return; “Orbit cancel” drops it. A panel at the top of the screen and a waveform in the menu bar show whenever it is listening. It turns itself off after 15 minutes without a prompt.")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                shortcutPicker(.handsFree, $handsFreeShortcut).disabled(!enabled || !handsFree)
                Toggle("Press Return after a pause, too", isOn: $handsFreeSends).disabled(!enabled || !handsFree)
            }
        }
        .formStyle(.grouped)
        .onChange(of: enabled) { _, on in
            if on { Task { await service.switchedOn() } } else { service.apply() }
        }
        .onChange(of: handsFree) { _, _ in service.apply() }
        .onChange(of: hold) { _, _ in service.apply() }
        .onChange(of: toggle) { _, _ in service.apply() }
        .onChange(of: handsFreeShortcut) { _, _ in service.apply() }
    }

    private func shortcutPicker(_ action: DictationAction, _ selection: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(action.title, selection: selection) {
                ForEach(DictationShortcut.allCases) { Text($0.title).tag($0.rawValue) }
            }.disabled(!enabled)
            if let error = service.shortcutErrors[action] { Text(error).font(.caption).foregroundStyle(DesignTokens.warning) }
        }
    }
}

/// Voice menu items: hands-free on or off, shown only when it is switched on in Settings.
struct DictationMenuItems: View {
    @ObservedObject var service = DictationService.shared
    var body: some View {
        if service.handsFreeEnabled {
            EventButton(id: "Dictation.menu_hands_free", surface: "menu",
                        service.handsFree == .off ? "Start hands-free prompting" : "Stop hands-free prompting") { service.toggleHandsFree() }
        }
    }
}
