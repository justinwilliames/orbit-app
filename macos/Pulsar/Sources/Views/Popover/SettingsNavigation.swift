import Foundation
import SwiftUI

/// Settings sections in sidebar order. Raw values are the persisted selection.
enum SettingsSection: String, CaseIterable, Hashable, Identifiable {
    case general, appearance, accounts, providers, drones, voice, dictation, panels, setup, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .accounts: return "Accounts"
        case .providers: return "Models"
        case .drones: return "Drones"
        case .voice: return "Voice"
        case .dictation: return "Dictation"
        case .panels: return "Panels"
        case .setup: return "Setup"
        case .advanced: return "Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .accounts: return "person.crop.circle"
        case .providers: return "cpu"
        case .drones: return "person.3"
        case .voice: return "waveform"
        case .dictation: return "mic"
        case .panels: return "rectangle.3.group"
        case .setup: return "wrench.and.screwdriver"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

/// Capture the action in a SwiftUI-managed scene: the main workspace is hosted by
/// AppKit, so its environment alone need not carry the app's Settings coordinator.
@MainActor
final class SettingsWindowAction: ObservableObject {
    static let shared = SettingsWindowAction(defaults: UISnapshotMode.defaults)
    static let sectionKey = "settings.section"
    private let defaults: UserDefaults?
    @Published var section: SettingsSection {
        didSet { defaults?.set(section.rawValue, forKey: Self.sectionKey) }
    }
    var handler: (() -> Void)?
    /// Pass defaults to remember the last section across launches; nil keeps it in memory only.
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        section = defaults?.string(forKey: Self.sectionKey).flatMap(SettingsSection.init(rawValue:)) ?? .general
    }
    @discardableResult func open(section: SettingsSection? = nil) -> Bool {
        if let section { self.section = section }
        guard let handler else { return false }
        handler(); return true
    }
}

/// System Settings style navigation: icon and label per section, arrow keys move the selection.
struct SettingsSidebar: View {
    @Binding var selection: SettingsSection
    @ObservedObject private var dronesBadge = DronesPendingBadge.shared
    var body: some View {
        List(SettingsSection.allCases, selection: Binding<SettingsSection?>(
            get: { selection }, set: { if let value = $0 { selection = value } })) { section in
            Label(section.title, systemImage: section.systemImage)
                .font(DesignTokens.Typography.system(13))
                .badge(section == .drones ? dronesBadge.count : 0)
                .tag(section)
                .accessibilityIdentifier("settings.sidebar." + section.rawValue)
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, Self.rowSize(DesignTokens.scale))
        .frame(width: DesignTokens.scaled(180))
        .accessibilityLabel("Settings sections")
        .onAppear { dronesBadge.refresh() }
    }
    /// Sidebar rows come in three sizes; pick the one nearest the interface size.
    static func rowSize(_ scale: Double) -> SidebarRowSize {
        scale < 0.9 ? .small : scale > 1.05 ? .large : .medium
    }
}
