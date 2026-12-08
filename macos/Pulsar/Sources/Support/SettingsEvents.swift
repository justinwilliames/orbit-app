import Foundation

/// Observe only app preferences, never the user's global defaults domain. Values
/// are scalar preferences; paths, names and serialized account/config blobs are
/// withheld. Config-file settings use the same before/after event in PulsarConfig.
final class SettingsEvents: @unchecked Sendable {
    static let shared = SettingsEvents()
    private let lock = NSLock()
    private var previous: [String: Any] = [:]
    private var observer: NSObjectProtocol?
    private let defaults: UserDefaults
    private let events: LocalEvents
    init(defaults: UserDefaults = .standard, events: LocalEvents = .shared) { self.defaults = defaults; self.events = events }
    private func values() -> [String: Any] {
        defaults.dictionaryRepresentation().filter { key, _ in
            ["voice.", "routing.", "sessionLauncher.", "sessionRecovery.", "advanced.", "meeting.", "modules.", "chat.", "commandCentre.", "missions.", "agentBar.", "feature.", "appearance", "colourTheme", "onboarding."].contains { key.hasPrefix($0) }
        }
    }
    func start() {
        lock.lock(); previous = values(); lock.unlock()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in self?.changed() }
    }
    func changed() {
        lock.lock()
        let next = values(), before = previous; previous = next
        lock.unlock()
        for key in Set(before.keys).union(next.keys) {
            if let a = before[key] as? NSObject, let b = next[key] as? NSObject, a == b { continue }
            func safe(_ value: Any?) -> Any {
                guard let value else { return NSNull() }
                if LocalEvents.sensitive(key) { return "[redacted]" }
                if value is NSNumber { return value }
                // Enumerations and shortcut identifiers are safe; free-form names,
                // paths, and structured values do not belong in the event stream.
                if let string = value as? String, ["appearance", "theme", "engine", "mode"].contains(where: { key.lowercased().contains($0) }) { return string }
                return "[redacted]"
            }
            events.record("settings.change", surface: "settings", target: key, props: ["before": safe(before[key]), "after": safe(next[key])])
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}
