import Foundation

/// Setup is shown once. The settings flag alone is not enough: a process killed before its
/// settings were saved, or a settings service that can't be read, would show it again.
enum SetupRecord {
    static func file(home: URL) -> URL { home.appendingPathComponent("Library/Application Support/Pulsar/setup-complete.json") }

    /// Written when setup finishes, at once and on its own.
    static func finish(defaults: UserDefaults, home: URL, now: Date = Date()) {
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(false, forKey: "onboarding.skipped")
        guard !UISnapshotMode.enabled else { return }
        let url = file(home: home)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data("{\"version\":1,\"finishedAt\":\"\(ISO8601DateFormatter().string(from: now))\"}\n".utf8).write(to: url, options: .atomic)
    }
    /// Someone with a finished setup, a saved layout or an assigned Orchestrator never sees it again.
    static func alreadyDone(defaults: UserDefaults, home: URL) -> Bool {
        if defaults.bool(forKey: "onboarding.complete") { return true }
        if FileManager.default.fileExists(atPath: file(home: home).path) { return true }
        // Opening a panel during setup also saves a layout: only one from outside setup counts.
        if defaults.data(forKey: ModuleLayoutStore.storageKey) != nil, defaults.object(forKey: "onboarding.currentStep") == nil { return true }
        let seats = home.appendingPathComponent(".claude/command-centre.json")
        guard let data = try? Data(contentsOf: seats),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let seat = raw["chiefOfStaffSessionId"] as? String else { return false }
        return !seat.isEmpty
    }
    /// Before the window exists, so setup can't flash up.
    static func restore(defaults: UserDefaults, home: URL) {
        guard alreadyDone(defaults: defaults, home: home) else { return }
        if !defaults.bool(forKey: "onboarding.complete") || !FileManager.default.fileExists(atPath: file(home: home).path) {
            finish(defaults: defaults, home: home)
        }
    }
}
