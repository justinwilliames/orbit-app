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
    /// Finished before. Without that record, a Mac that has both seats and the installed skill and
    /// no trace of a setup in progress was set up by an earlier version whose settings were lost.
    /// A layout is no evidence: it lives in the same settings, and opening a panel in setup saves one.
    static func alreadyDone(defaults: UserDefaults, home: URL) -> Bool {
        if defaults.bool(forKey: "onboarding.complete") { return true }
        if FileManager.default.fileExists(atPath: file(home: home).path) { return true }
        let started = ["onboarding.currentStep", "onboarding.welcomed", "onboarding.skipped", "onboarding.skippedSteps",
                       "onboarding.skipConfirmed", "onboarding.voiceStepAdded"].contains { defaults.object(forKey: $0) != nil }
        guard !started, FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/skills/pulsar/SKILL.md").path),
              let data = try? Data(contentsOf: home.appendingPathComponent(".claude/command-centre.json")),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return ["chiefOfStaffSessionId", "commandCentreSessionId"].allSatisfy { (raw[$0] as? String)?.isEmpty == false }
    }
    /// Before the window exists, so setup can't flash up.
    static func restore(defaults: UserDefaults, home: URL) {
        guard alreadyDone(defaults: defaults, home: home) else { return }
        if !defaults.bool(forKey: "onboarding.complete") || !FileManager.default.fileExists(atPath: file(home: home).path) {
            finish(defaults: defaults, home: home)
        }
    }
}
