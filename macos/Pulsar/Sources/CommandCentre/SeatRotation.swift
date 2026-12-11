import AppKit
import SwiftUI
import Foundation

// Daily rotation of the Orchestrator seat (Justin, 10 Dec 2026).
//
// A long-lived Orchestrator seat re-reads its whole context on every turn, even after it
// compacts. Pulsar starts a fresh seat once a day instead: the old seat writes a handover,
// a new seat reads only its rules, that handover and the work log, and Pulsar points
// `~/.claude/command-centre.json` at the new seat. The old seat is never archived or
// stopped by Pulsar: it winds itself down once its background agents have reported.

/// The user's rotation settings. Stored in the app's own preferences.
struct SeatRotationSettings: Equatable {
    static let enabledKey = "seatRotation.enabled"
    static let hourKey = "seatRotation.hour"
    static let minuteKey = "seatRotation.minute"
    static let compactionLimitKey = "seatRotation.compactionLimit"
    static let lastAttemptKey = "seatRotation.lastAttemptAt"

    /// Daily rotation is off by default (security review, 11 Dec 2026): it drives a
    /// claude.ai session on a schedule without a click. Turn it on in Setup.
    var enabled = false
    /// Local time in Brisbane at which a new day's seat is due.
    var hour = 4
    var minute = 0
    /// Also rotate after this many compactions of the seat. 0 means off, the default.
    var compactionLimit = 0
    /// How long the old seat has to write its handover before Pulsar rotates anyway.
    var handoverTimeout: TimeInterval = 300
    /// How long Pulsar watches for the new seat's session to appear.
    var newSeatTimeout: TimeInterval = 1800

    static func load(_ defaults: UserDefaults) -> SeatRotationSettings {
        var s = SeatRotationSettings()
        if let on = defaults.object(forKey: enabledKey) as? Bool { s.enabled = on }
        if let h = defaults.object(forKey: hourKey) as? Int, (0...23).contains(h) { s.hour = h }
        if let m = defaults.object(forKey: minuteKey) as? Int, (0...59).contains(m) { s.minute = m }
        if let c = defaults.object(forKey: compactionLimitKey) as? Int, c >= 0 { s.compactionLimit = c }
        return s
    }

    func save(_ defaults: UserDefaults) {
        defaults.set(enabled, forKey: Self.enabledKey)
        defaults.set(hour, forKey: Self.hourKey)
        defaults.set(minute, forKey: Self.minuteKey)
        defaults.set(compactionLimit, forKey: Self.compactionLimitKey)
    }
}

/// Rotation timing. Brisbane has no daylight saving, so the boundary is the same UTC
/// instant all year: 04:00 Brisbane is always 18:00 UTC the day before.
enum SeatRotationClock {
    static let timeZone = TimeZone(identifier: "Australia/Brisbane") ?? TimeZone(secondsFromGMT: 10 * 3600)!

    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    /// Today's boundary in Brisbane, for the Brisbane calendar day that contains `now`.
    static func todaysBoundary(_ now: Date, hour: Int, minute: Int) -> Date {
        let start = calendar.startOfDay(for: now)
        return start.addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }

    /// The Brisbane calendar date of `date`, as yyyy-MM-dd. Names the handover file.
    static func dayStamp(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Due when it is past today's boundary, the seat was created before it, and Pulsar has
    /// not already tried today. One attempt per day: a failed attempt waits for tomorrow or
    /// the manual action, so a missing new seat can never cause a rotation loop.
    static func isDue(now: Date, seatCreatedAt: Date?, lastAttemptAt: Date?, settings: SeatRotationSettings) -> Bool {
        guard settings.enabled, let seatCreatedAt else { return false }
        let boundary = todaysBoundary(now, hour: settings.hour, minute: settings.minute)
        guard now >= boundary, seatCreatedAt < boundary else { return false }
        if let lastAttemptAt, lastAttemptAt >= boundary { return false }
        return true
    }

    /// The optional compaction trigger, off by default. At most one attempt an hour.
    static func compactionDue(compactions: Int, now: Date, lastAttemptAt: Date?, settings: SeatRotationSettings) -> Bool {
        guard settings.compactionLimit > 0, compactions >= settings.compactionLimit else { return false }
        if let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < 3600 { return false }
        return true
    }
}

/// Reads and writes `~/.claude/command-centre.json` for a rotation.
enum SeatRotationConfig {
    static let retiredSeatsKey = "retiredSeats"

    struct RetiredSeat: Equatable {
        var id: String
        var retiredAt: Date
        var successor: String?
    }

    enum Failure: LocalizedError, Equatable {
        case invalidConfig
        case seatChanged(current: String?)
        case sameSeat

        var errorDescription: String? {
            switch self {
            case .invalidConfig: return "Repair command-centre.json before starting a fresh Pulsar seat."
            case .seatChanged: return "The Pulsar seat changed while Pulsar was rotating it. Nothing was switched."
            case .sameSeat: return "The new seat is the same session as the old one. Nothing was switched."
            }
        }
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// Point `chiefOfStaffSessionId` at the new seat. Every other key is kept. The old id
    /// joins `retiredSessionIds` (which the map and routing already leave out) and
    /// `retiredSeats`, which carries the date so the app can show it as winding down.
    static func switched(_ data: Data, from old: String, to new: String, at date: Date) throws -> Data {
        guard var raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              raw["retiredSessionIds"] == nil || raw["retiredSessionIds"] is [String],
              raw[retiredSeatsKey] == nil || raw[retiredSeatsKey] is [[String: Any]] else { throw Failure.invalidConfig }
        let current = raw[SetupStatus.Seat.orchestrator.rawValue] as? String
        guard current == old else { throw Failure.seatChanged(current: current) }
        guard !OrchestratorSeat.sameSession(old, new) else { throw Failure.sameSeat }
        raw[SetupStatus.Seat.orchestrator.rawValue] = new
        var retired = raw["retiredSessionIds"] as? [String] ?? []
        if !retired.contains(old) { retired.append(old) }
        raw["retiredSessionIds"] = retired
        var seats = raw[retiredSeatsKey] as? [[String: Any]] ?? []
        seats.removeAll { $0["id"] as? String == old }
        seats.append(["id": old, "retiredAt": iso(date), "successor": new])
        raw[retiredSeatsKey] = Array(seats.suffix(30))
        return try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
    }

    static func retiredSeats(in data: Data) -> [RetiredSeat] {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let seats = raw[retiredSeatsKey] as? [[String: Any]] else { return [] }
        let parser = ISO8601DateFormatter()
        return seats.compactMap { seat in
            guard let id = seat["id"] as? String, let at = (seat["retiredAt"] as? String).flatMap(parser.date(from:)) else { return nil }
            return RetiredSeat(id: id, retiredAt: at, successor: seat["successor"] as? String)
        }
    }

    /// Write to a temp file in the same folder, then rename it over the config. Readers see
    /// the old file or the new one, never half of either. The panel watches the folder,
    /// so the rename re-points it.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temp)
        guard Darwin.rename(temp.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }
}

/// Read-only lookups in the Claude desktop app's session records and transcripts.
enum SeatRecords {
    static func sessionsRoot(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
    }

    static func notesFolder(home: URL, seat: String) -> URL {
        home.appendingPathComponent("Library/Application Support/Claude/side-session-notes/\(seat)", isDirectory: true)
    }

    static func handoverURL(home: URL, seat: String, day: String) -> URL {
        notesFolder(home: home, seat: seat).appendingPathComponent("handover-\(day).md")
    }

    static func workLogURL(home: URL) -> URL { home.appendingPathComponent(".claude/pulsar/work-log.json") }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url), data.count <= 4_194_304 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Every desktop session record, as (file, parsed body).
    static func records(home: URL) -> [(url: URL, body: [String: Any])] {
        let fm = FileManager.default
        var out: [(URL, [String: Any])] = []
        for account in (try? fm.contentsOfDirectory(at: sessionsRoot(home: home), includingPropertiesForKeys: nil)) ?? [] {
            for scope in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                for file in (try? fm.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)) ?? []
                where file.pathExtension == "json" {
                    if let body = json(file) { out.append((file, body)) }
                }
            }
        }
        return out
    }

    /// One record by id, opening only that file in each account folder.
    static func record(home: URL, id: String) -> [String: Any]? {
        guard id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        let fm = FileManager.default
        for account in (try? fm.contentsOfDirectory(at: sessionsRoot(home: home), includingPropertiesForKeys: nil)) ?? [] {
            for scope in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                if let body = json(scope.appendingPathComponent("\(id).json")) { return body }
            }
        }
        return nil
    }

    static func date(_ value: Any?) -> Date? {
        (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }

    static func createdAt(home: URL, id: String) -> Date? { date(record(home: home, id: id)?["createdAt"]) }

    /// The CLI transcript behind a desktop record: `~/.claude/projects/*/<cliSessionId>.jsonl`.
    static func transcript(home: URL, record: [String: Any]) -> URL? {
        guard let cli = record["cliSessionId"] as? String,
              cli.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        let projects = home.appendingPathComponent(".claude/projects")
        for dir in (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            let file = dir.appendingPathComponent("\(cli).jsonl")
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// How many times the transcript has compacted. Read only when the compaction trigger is on.
    static func compactions(transcript: URL) -> Int {
        guard let data = try? Data(contentsOf: transcript, options: .mappedIfSafe) else { return 0 }
        let needle = Data(#""subtype":"compact_boundary""#.utf8)
        var count = 0, start = data.startIndex
        while let hit = data.range(of: needle, in: start..<data.endIndex) {
            count += 1
            start = hit.upperBound
        }
        return count
    }

    /// The new seat is the session created since the rotation began whose first prompt
    /// carries the rotation token. Never the old seat or an archived session.
    static func findNewSeat(home: URL, token: String, since: Date, excluding old: String) -> String? {
        let marker = Data(SeatRotationPrompts.tokenLine(token).utf8)
        let candidates = records(home: home).filter { record in
            let id = record.url.deletingPathExtension().lastPathComponent
            guard !OrchestratorSeat.sameSession(id, old), record.body["isArchived"] as? Bool != true,
                  let created = date(record.body["createdAt"]) else { return false }
            return created >= since.addingTimeInterval(-5)
        }.sorted { (date($0.body["createdAt"]) ?? .distantPast) < (date($1.body["createdAt"]) ?? .distantPast) }
        for record in candidates {
            guard let file = transcript(home: home, record: record.body),
                  let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 262_144)) ?? Data()
            if head.range(of: marker) != nil { return record.url.deletingPathExtension().lastPathComponent }
        }
        return nil
    }

    /// The newest `handover-*.md` in a seat's notes folder, if any.
    static func latestHandover(home: URL, seat: String) -> URL? {
        let dir = notesFolder(home: home, seat: seat)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("handover-") && $0.pathExtension == "md" }
        return files.max { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// The two messages a rotation sends. Plain words; the seats read them as instructions.
enum SeatRotationPrompts {
    static func tokenLine(_ token: String) -> String { "[pulsar-rotation:\(token)]" }

    /// Sent to the old seat through the Pulsar panel's composer.
    static func handoverRequest(day: String, handover: URL, workLog: URL, token: String) -> String {
        """
        Pulsar seat rotation, \(day). Pulsar is starting a fresh Pulsar seat to keep context small. Do these two things now, and nothing else:
        1. Write your handover to \(handover.path). Cover open asks and who owns them, sessions and background agents still running (with their ids), decisions made today, and anything the next seat must not redo. Keep it short.
        2. Refresh \(workLog.path) under the work log rules in ORCHESTRATOR.md.
        After that you are winding down. Once chiefOfStaffSessionId in ~/.claude/command-centre.json no longer names you, you are retired: start no new work. Never archive or stop yourself while any of your background agents is still running, because their reports come only to you. Forward each later report to the seat named there as one line that points to a file. When none of your agents is running, mark this session done in the sidebar. The "Seat rotation" section of ORCHESTRATOR.md has the detail.
        \(tokenLine(token))
        """
    }

    /// The new seat's first prompt. It reads three files and runs nothing else, apart from
    /// turning on Remote Control and its title, without which Pulsar's panel can't show it.
    static func newSeatPrompt(day: String, handover: URL?, oldSeatNotes: URL, workLog: URL, rules: URL, token: String) -> String {
        let handoverLine = handover.map { "2. \($0.path)" }
            ?? "2. The old seat did not write its handover in time. Read the newest handover-*.md in \(oldSeatNotes.path), if there is one."
        return """
        You are the new Pulsar seat, started by Pulsar's daily seat rotation on \(day). Read only these files, in this order:
        1. \(rules.path)
        \(handoverLine)
        3. \(workLog.path)
        Then turn Remote Control on for this session (set_remote_control on yourself) so Pulsar's panel can show you, and set this session's title to Pulsar. Run nothing else: start, resume or message no other session until the user or an agent report asks you to. Reply with one line saying you are ready.
        \(tokenLine(token))
        """
    }
}

/// What one rotation needs from the outside world. Live values talk to the panel, the
/// Claude app and the file system; tests pass fakes.
@MainActor
struct SeatRotationEnvironment {
    var home: URL
    var configURL: URL
    var now: () -> Date = Date.init
    var sleep: (TimeInterval) async throws -> Void = { try await SafeSleep.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    /// Send text to the current seat through the existing composer. False when not delivered.
    var sendToSeat: (String) async -> Bool
    /// Open the Claude app with the new seat's first prompt.
    var openNewSeat: (String) -> Bool
    var findNewSeat: (_ token: String, _ since: Date, _ old: String) -> String?
    /// Re-point the panel after the switch.
    var seatSwitched: (String) -> Void = { _ in }
    var pollInterval: TimeInterval = 2
}

enum SeatRotationOutcome: Equatable {
    case rotated(newSeat: String, handoverWritten: Bool)
    case noNewSeat(handoverWritten: Bool)
    case failed(String)
}

@MainActor
enum SeatRotation {
    /// Wait for a file to be written at or after `since`. False on timeout.
    static func waitForFile(_ url: URL, since: Date, timeout: TimeInterval, env: SeatRotationEnvironment) async -> Bool {
        let deadline = env.now().addingTimeInterval(timeout)
        while true {
            if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               modified >= since.addingTimeInterval(-1) { return true }
            if env.now() >= deadline { return false }
            do { try await env.sleep(env.pollInterval) } catch { return false }
        }
    }

    /// One rotation: handover, new seat, switch. Never archives or stops the old seat.
    static func run(oldSeat: String, settings: SeatRotationSettings, env: SeatRotationEnvironment,
                    token: String = String(UUID().uuidString.prefix(8)).lowercased()) async -> SeatRotationOutcome {
        let started = env.now()
        let day = SeatRotationClock.dayStamp(started)
        let handover = SeatRecords.handoverURL(home: env.home, seat: oldSeat, day: day)
        let workLog = SeatRecords.workLogURL(home: env.home)

        // b) Handover. A failed send goes straight to the timeout path.
        let sent = await env.sendToSeat(SeatRotationPrompts.handoverRequest(day: day, handover: handover, workLog: workLog, token: token))
        let written = sent ? await waitForFile(handover, since: started, timeout: settings.handoverTimeout, env: env) : false

        // c) New seat, through the same Claude-app path Setup uses to create a seat.
        let prompt = SeatRotationPrompts.newSeatPrompt(day: day, handover: written ? handover : nil,
            oldSeatNotes: SeatRecords.notesFolder(home: env.home, seat: oldSeat), workLog: workLog,
            rules: env.home.appendingPathComponent(".claude/skills/pulsar/ORCHESTRATOR.md"), token: token)
        guard env.openNewSeat(prompt) else { return .failed("Pulsar couldn't open Claude to start the new seat.") }

        let deadline = env.now().addingTimeInterval(settings.newSeatTimeout)
        var newSeat: String?
        while newSeat == nil {
            newSeat = env.findNewSeat(token, started, oldSeat)
            if newSeat != nil || env.now() >= deadline { break }
            do { try await env.sleep(env.pollInterval) } catch { break }
        }
        guard let newSeat else { return .noNewSeat(handoverWritten: written) }

        // d) Switch, keeping every other key.
        do {
            let data = try Data(contentsOf: env.configURL)
            try SeatRotationConfig.writeAtomically(
                SeatRotationConfig.switched(data, from: oldSeat, to: newSeat, at: env.now()), to: env.configURL)
        } catch {
            return .failed(error.localizedDescription)
        }
        env.seatSwitched(newSeat)
        return .rotated(newSeat: newSeat, handoverWritten: written)
    }
}

/// Runs rotations in the app: on panel open, on wake, and on the manual action.
@MainActor
final class SeatRotationService: ObservableObject {
    static let shared = SeatRotationService()

    enum Trigger: String { case panelOpen, wake, manual }

    @Published private(set) var running = false
    @Published private(set) var status: String?
    @Published private(set) var retiredSeats: [SeatRotationConfig.RetiredSeat] = []

    private let defaults: UserDefaults
    private var wakeObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var settings: SeatRotationSettings {
        get { SeatRotationSettings.load(defaults) }
        set { newValue.save(defaults); objectWillChange.send() }
    }

    func start() {
        guard !UISnapshotMode.enabled, wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SeatRotationService.shared.check(.wake) }
        }
        refreshRetired()
    }

    func refreshRetired() {
        retiredSeats = (try? Data(contentsOf: CommandCentreConfig.url)).map(SeatRotationConfig.retiredSeats(in:)) ?? []
    }

    /// Automatic triggers rotate only when due; the manual one always does.
    func check(_ trigger: Trigger) {
        guard !UISnapshotMode.enabled, !running else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let old = SetupStatus.seatIDs(home: home)[SetupStatus.Seat.orchestrator.rawValue] else {
            if trigger == .manual { status = "There is no Pulsar seat yet. Set one up first." }
            return
        }
        let now = Date(), settings = self.settings
        let last = (defaults.object(forKey: SeatRotationSettings.lastAttemptKey) as? Double).map(Date.init(timeIntervalSince1970:))
        if trigger != .manual {
            // Cheap gate first: nothing is read from disk once today's attempt is made.
            let boundary = SeatRotationClock.todaysBoundary(now, hour: settings.hour, minute: settings.minute)
            let dailyPossible = settings.enabled && now >= boundary && (last.map { $0 < boundary } ?? true)
            guard dailyPossible || settings.compactionLimit > 0 else { return }
            let record = SeatRecords.record(home: home, id: old)
            let daily = SeatRotationClock.isDue(now: now, seatCreatedAt: SeatRecords.date(record?["createdAt"]),
                                                lastAttemptAt: last, settings: settings)
            var compacted = false
            if !daily, settings.compactionLimit > 0, let record, let file = SeatRecords.transcript(home: home, record: record) {
                compacted = SeatRotationClock.compactionDue(compactions: SeatRecords.compactions(transcript: file),
                                                            now: now, lastAttemptAt: last, settings: settings)
            }
            guard daily || compacted else { return }
        }
        defaults.set(now.timeIntervalSince1970, forKey: SeatRotationSettings.lastAttemptKey)
        running = true
        status = "Asking the Pulsar seat for its handover…"
        Task { @MainActor in
            let outcome = await SeatRotation.run(oldSeat: old, settings: settings, env: Self.liveEnvironment(home: home))
            running = false
            refreshRetired()
            switch outcome {
            case .rotated(_, let written):
                status = written ? "Started a fresh Pulsar seat. The old seat is winding down."
                                 : "Started a fresh Pulsar seat. The handover was late, so the new seat reads the latest one and the work log."
            case .noNewSeat:
                status = "The new seat didn't start. Your Pulsar seat is unchanged. Try Start a fresh Pulsar seat again."
            case .failed(let message):
                status = message
            }
        }
    }

    static func liveEnvironment(home: URL) -> SeatRotationEnvironment {
        SeatRotationEnvironment(
            home: home,
            configURL: CommandCentreConfig.url,
            sendToSeat: { text in await OrchestratorSender.sendToSeat(text, kind: "rotation") != .notAttempted },
            openNewSeat: { prompt in
                // The same route Setup's seat creation uses: prefill Claude's new-session page.
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
                guard let url = ClaudeAddOns.workspaceURL(prompt: prompt) else { return false }
                AppLedger.noteHandoff(app: "claude")
                return NSWorkspace.shared.open(url)
            },
            findNewSeat: { token, since, old in SeatRecords.findNewSeat(home: home, token: token, since: since, excluding: old) },
            seatSwitched: { new in
                ChiefOfStaffWebModel.shared.refreshSeat()
                // The panel shows a seat through its Remote Control link, which the new seat
                // turns on in its first turn. Re-point once more when the link appears.
                Task { @MainActor in
                    for _ in 0..<90 {
                        try? await SafeSleep.sleep(nanoseconds: 2_000_000_000)
                        let ready = await Task.detached { ChiefOfStaffWebModel.remoteSessionURL(forLocalId: new) != nil }.value
                        if ready { ChiefOfStaffWebModel.shared.refreshSeat(); return }
                    }
                }
            })
    }
}

/// Settings: the daily rotation, its time, the optional compaction trigger, the manual
/// action, and seats that are winding down.
struct SeatRotationSettingsView: View {
    @ObservedObject var service: SeatRotationService = .shared

    private func binding<T>(_ key: WritableKeyPath<SeatRotationSettings, T>) -> Binding<T> {
        Binding(get: { service.settings[keyPath: key] },
                set: { var s = service.settings; s[keyPath: key] = $0; service.settings = s })
    }

    private var timeLabel: String {
        String(format: "%02d:%02d", service.settings.hour, service.settings.minute)
    }

    var body: some View {
        Group { content }.onAppear { service.refreshRetired() }
    }

    @ViewBuilder private var content: some View {
        Toggle("Start a fresh Pulsar seat every day", isOn: binding(\.enabled))
        Stepper("After \(timeLabel) Brisbane time", value: binding(\.hour), in: 0...23)
            .disabled(!service.settings.enabled)
        Stepper(service.settings.compactionLimit == 0 ? "Also after compactions: off"
                    : "Also after \(service.settings.compactionLimit) compactions",
                value: binding(\.compactionLimit), in: 0...50)
        Text("The old seat writes a handover first and winds down once its agents have reported. Pulsar never archives it.")
            .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            EventButton(id: "SeatRotation.start_fresh", surface: "setup", "Start a fresh Pulsar seat") { service.check(.manual) }
                .disabled(service.running)
            if service.running { ProgressView().controlSize(.small) }
        }
        if let status = service.status {
            Text(status).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(service.retiredSeats.filter { Date().timeIntervalSince($0.retiredAt) < 2 * 86400 }, id: \.id) { seat in
            Text("Winding down: the seat retired \(seat.retiredAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
        }
    }
}
