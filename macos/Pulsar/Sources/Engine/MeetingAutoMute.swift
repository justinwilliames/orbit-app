import Combine
import Foundation

struct MeetingSignals: Equatable {
    var microphone = false // Already excludes this process in MeetingDeviceMonitor.
    var camera = false
    var calendar = false
}

/// Transient meeting state never writes PULSAR_MUTED or changes the user's mute choice.
@MainActor
final class MeetingAutoMute: ObservableObject {
    static let shared = MeetingAutoMute(defaults: UISnapshotMode.defaults)
    @Published var enabled: Bool { didSet { save("meeting.autoMute", enabled) } }
    @Published var microphoneEnabled: Bool { didSet { save("meeting.microphone", microphoneEnabled) } }
    @Published var cameraEnabled: Bool { didSet { save("meeting.camera", cameraEnabled) } }
    @Published private(set) var calendarEnabled: Bool
    @Published private(set) var isMuted = false
    @Published private(set) var calendarNotice: String?
    private(set) var releaseDeadline: Date?
    private var signals = MeetingSignals()
    private let defaults: UserDefaults
    private let now: () -> Date
    private let apply: (Bool) -> Void
    var calendarChanged: ((Bool) async -> Bool)?
    private var calendarRevision = UUID()

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         apply: @escaping (Bool) -> Void = { PulsarConfig.shared.setMeetingMuted($0) }) {
        self.defaults = defaults; self.now = now; self.apply = apply
        enabled = defaults.object(forKey: "meeting.autoMute") as? Bool ?? true
        microphoneEnabled = defaults.object(forKey: "meeting.microphone") as? Bool ?? true
        cameraEnabled = defaults.object(forKey: "meeting.camera") as? Bool ?? true
        calendarEnabled = defaults.bool(forKey: "meeting.calendar")
    }
    private func save(_ key: String, _ value: Bool) {
        defaults.set(value, forKey: key); evaluate()
    }
    func setCalendarEnabled(_ value: Bool) async {
        let revision = UUID(); calendarRevision = revision
        let granted = await calendarChanged?(value) == true
        guard revision == calendarRevision else { return }
        if value && !granted {
            calendarNotice = "Calendar access wasn't enabled. You can allow it in System Settings."
            return
        }
        calendarNotice = nil; calendarEnabled = value
        defaults.set(value, forKey: "meeting.calendar"); evaluate()
    }
    func update(_ signals: MeetingSignals) { self.signals = signals; evaluate() }
    func tick() { evaluate() }
    private func evaluate() {
        let detected = enabled && ((microphoneEnabled && signals.microphone) ||
            (cameraEnabled && signals.camera) || (calendarEnabled && signals.calendar))
        if !enabled { releaseDeadline = nil; setMuted(false); return }
        if detected { releaseDeadline = nil; setMuted(true) }
        else if isMuted {
            if releaseDeadline == nil { releaseDeadline = now().addingTimeInterval(30) }
            if let deadline = releaseDeadline, now() >= deadline { releaseDeadline = nil; setMuted(false) }
        }
    }
    private func setMuted(_ value: Bool) {
        guard isMuted != value else { return }
        isMuted = value; apply(value)
    }
}
