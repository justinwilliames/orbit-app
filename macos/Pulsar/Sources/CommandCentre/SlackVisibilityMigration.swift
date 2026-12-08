import Foundation

/// One-time move of the retired `commandCentre.showSlack` setting into the layout store.
///
/// The layout store is the only source of truth for whether Slack shows. The old key has had
/// no writer since the module system landed, so it is read once here and then removed:
/// - When it is `false` and there is no current layout yet, Slack is hidden in the current
///   layout and that layout is saved. Saved views and presets are never touched.
/// - When a current layout exists, it is the newer choice and wins.
/// - The key is removed whatever its value, so no reader can come back to it.
@MainActor
enum SlackVisibilityMigration {
    static let legacyKey = "commandCentre.showSlack"

    static func run(_ defaults: UserDefaults) {
        guard defaults.object(forKey: legacyKey) != nil else { return }
        if defaults.object(forKey: legacyKey) as? Bool == false,
           defaults.data(forKey: ModuleLayoutStore.storageKey) == nil {
            var layout = ModuleLayout.preset(.default)
            layout.hidden.insert(.slack)
            if let data = try? JSONEncoder().encode(layout) {
                defaults.set(data, forKey: ModuleLayoutStore.storageKey)
                // A fresh store starts on the built-in Default view; keep that selection.
                if defaults.string(forKey: ModuleLayoutStore.storageKey + ".selected") == nil {
                    defaults.set(ModulePreset.default.rawValue, forKey: ModuleLayoutStore.storageKey + ".selected")
                }
            }
        }
        defaults.removeObject(forKey: legacyKey)
    }
}
