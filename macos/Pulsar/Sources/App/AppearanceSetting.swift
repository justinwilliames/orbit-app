import AppKit
import Observation
import SwiftUI

/// The app-wide light/dark choice. `.system` hands control back to macOS.
enum AppearanceOverride: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var name: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .system: return nil
        }
    }
}

/// Persists the appearance choice and applies it to `NSApp`, which every window,
/// panel, popover, menu-bar extra and web view inherits through effectiveAppearance.
/// SwiftUI's `colorScheme` follows the window, so no view sets its own scheme.
@Observable
final class AppearanceStore {
    static let shared = AppearanceStore(defaults: UISnapshotMode.defaults)
    static let preferenceKey = "appearance.mode"
    /// Dev-only screenshot override; wins over the stored choice at launch.
    static let environmentKey = "PULSAR_APPEARANCE"
    private let defaults: UserDefaults
    var selected: AppearanceOverride {
        didSet {
            defaults.set(selected.rawValue, forKey: Self.preferenceKey)
            Self.apply(selected)
        }
    }
    init(defaults: UserDefaults) {
        self.defaults = defaults
        selected = defaults.string(forKey: Self.preferenceKey).flatMap(AppearanceOverride.init(rawValue:)) ?? .system
    }

    /// The mode to apply at launch: the dev environment override, else the stored choice.
    func launchMode(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppearanceOverride {
        environment[Self.environmentKey].flatMap(AppearanceOverride.init(rawValue:)) ?? selected
    }

    static func apply(_ mode: AppearanceOverride) {
        guard Thread.isMainThread else { return DispatchQueue.main.async { apply(mode) } }
        MainActor.assumeIsolated { NSApp?.appearance = mode.appearance }
    }
}

/// Background, surface and accent of one palette, in that order.
enum ThemeSwatch {
    static func colours(_ theme: ColourTheme, dark: Bool) -> [ThemeRGB] {
        let palette = theme.palette(dark: dark)
        return [palette[.surface], palette[.raised], palette[.accent]]
    }
    /// Rows for an appearance tile: System shows the light trio over the dark trio.
    static func rows(for mode: AppearanceOverride, theme: ColourTheme) -> [[ThemeRGB]] {
        switch mode {
        case .system: return [colours(theme, dark: false), colours(theme, dark: true)]
        case .light: return [colours(theme, dark: false)]
        case .dark: return [colours(theme, dark: true)]
        }
    }
    static func accessibilityLabel(_ kind: String, _ name: String, selected: Bool) -> String {
        "\(kind): \(name)" + (selected ? ", selected" : "")
    }
}

/// A small tri-colour icon: each row is three segments (background, surface, accent).
struct TriColourSwatch: View {
    let rows: [[ThemeRGB]]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(rows[row].indices, id: \.self) { Color(nsColor: rows[row][$0].nsColor) }
                }
            }
        }
        .frame(width: DesignTokens.scaled(56), height: DesignTokens.scaled(36))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.scaled(7), style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.scaled(7), style: .continuous).strokeBorder(DesignTokens.border, lineWidth: 1))
    }
}

/// Swatch first, name as a small label under it. Selection: accent ring plus a checkmark badge.
struct SwatchTile: View {
    let rows: [[ThemeRGB]]
    let name: String
    let selected: Bool
    let accessibilityLabel: String
    let eventID: String
    let action: () -> Void
    var body: some View {
        EventButton(id: eventID, surface: "settings", action: action) {
            VStack(spacing: DesignTokens.scaled(6)) {
                TriColourSwatch(rows: rows)
                    .padding(3)
                    .overlay(RoundedRectangle(cornerRadius: DesignTokens.scaled(9), style: .continuous)
                        .strokeBorder(selected ? DesignTokens.accentText : Color.clear, lineWidth: 2))
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(DesignTokens.onPrimary, DesignTokens.accentText)
                                .font(DesignTokens.Typography.system(14, weight: .semibold))
                                .offset(x: DesignTokens.scaled(5), y: -DesignTokens.scaled(5))
                        }
                    }
                Text(name).font(DesignTokens.Typography.system(10)).fontWeight(selected ? .semibold : .regular)
                    .foregroundStyle(selected ? DesignTokens.text : DesignTokens.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }
}

struct AppearanceModeSection: View {
    @Bindable private var store = AppearanceStore.shared
    @Bindable private var themes = ThemeStore.shared
    var body: some View {
        Section("Mode") {
            HStack(spacing: DesignTokens.scaled(18)) {
                ForEach(AppearanceOverride.allCases) { mode in
                    SwatchTile(rows: ThemeSwatch.rows(for: mode, theme: themes.selected), name: mode.name,
                               selected: store.selected == mode,
                               accessibilityLabel: ThemeSwatch.accessibilityLabel("Appearance", mode.name, selected: store.selected == mode),
                               eventID: "SettingsView.appearance_mode.\(mode.rawValue)") {
                        store.selected = mode
                    }
                    .accessibilityIdentifier("settings.appearanceMode." + mode.rawValue)
                }
            }
            .padding(.vertical, 4)
            Text("System follows your Mac. Light and Dark apply to every Orbit window straight away.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
        }
    }
}

/// Interface size: one slider for type, icons and spacing in every Orbit window, applied as it moves.
struct InterfaceSizeSection: View {
    @ObservedObject private var store: InterfaceScaleStore
    init(store: InterfaceScaleStore = .shared) { self.store = store }
    var body: some View {
        Section {
            HStack(spacing: DesignTokens.Space.md) {
                Text("Interface size")
                Slider(value: $store.scale, in: InterfaceScale.minimum...InterfaceScale.maximum, step: InterfaceScale.step) {
                    Text("Interface size")
                } minimumValueLabel: {
                    Text(InterfaceScale.percentLabel(InterfaceScale.minimum)).font(DesignTokens.Typography.system(10))
                        .foregroundStyle(DesignTokens.textSecondary)
                } maximumValueLabel: {
                    Text(InterfaceScale.percentLabel(InterfaceScale.maximum)).font(DesignTokens.Typography.system(10))
                        .foregroundStyle(DesignTokens.textSecondary)
                }
                .labelsHidden()
                .accessibilityLabel("Interface size")
                .accessibilityValue(InterfaceScale.percentLabel(store.scale))
                .accessibilityIdentifier("settings.interfaceSize")
                Text(InterfaceScale.percentLabel(store.scale))
                    .monospacedDigit()
                    .frame(minWidth: DesignTokens.scaled(40), alignment: .trailing)
                    .accessibilityHidden(true)
            }
            Text("Makes text, icons and spacing smaller or larger in every Orbit window. 100% is the standard size.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
        }
    }
}
