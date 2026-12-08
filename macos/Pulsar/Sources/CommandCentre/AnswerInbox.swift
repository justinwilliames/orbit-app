import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation

/// Schema 2 is an ask inbox: mission is a label, never an identity or routing key.
struct InboxAsk: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case decision, reply, approve_outward, permission, signin, tap, info }
    enum State: String, Codable, Sendable { case open, answered, stale, done, parked }
    struct Target: Codable, Hashable, Sendable {
        var session_local_id: String?
        var cli_session_id: String?
    }
    struct Action: Codable, Hashable, Sendable {
        enum Verb: String, Codable, Sendable { case post, send, write, merge, force_push, launch, other }
        var verb: Verb
        var target: String
        var label: String { verb.rawValue.replacingOccurrences(of: "_", with: " ").capitalized + " → " + target }
    }
    struct Preview: Codable, Hashable, Sendable {
        var text: String?
        var url: String?
        var sha256: String
    }
    var id: String
    var version: Int
    var mission: String
    var question: String
    var kind: Kind
    var options: [String]
    var target: Target
    var waiting_on: String
    var since: String?
    var action: Action?
    var preview: Preview?
    var state: State
    var updatedAt: String
    enum CodingKeys: String, CodingKey {
        case id, version, mission, question, kind, options, target, waiting_on, since, action, preview, state, updatedAt
    }
    var needsYou: Bool { state == .open && AskOwner.isUser(waiting_on) && kind != .info }
    func age(now: Date) -> String {
        guard let date = MissionParser.date(since) else { return "time unknown" }
        return RelativeAge.label(since: date, now: now)
    }
}

// Keep malformed routing visible as a disabled row. Non-decision asks need no options array.
extension InboxAsk {
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try row.decodeIfPresent(String.self, forKey: .id) ?? "",
            version: (try? row.decode(Int.self, forKey: .version))
                ?? (try? row.decode(String.self, forKey: .version)).flatMap(Int.init) ?? 0,
            mission: try row.decodeIfPresent(String.self, forKey: .mission) ?? "Mission",
            question: try row.decodeIfPresent(String.self, forKey: .question) ?? "",
            kind: (try? row.decode(Kind.self, forKey: .kind)) ?? .info,
            options: try row.decodeIfPresent([String].self, forKey: .options) ?? [],
            target: try row.decodeIfPresent(Target.self, forKey: .target) ?? .init(),
            waiting_on: try row.decodeIfPresent(String.self, forKey: .waiting_on) ?? "unknown",
            since: try row.decodeIfPresent(String.self, forKey: .since),
            action: try row.decodeIfPresent(Action.self, forKey: .action),
            preview: try row.decodeIfPresent(Preview.self, forKey: .preview),
            state: (try? row.decode(State.self, forKey: .state)) ?? .stale,
            updatedAt: try row.decodeIfPresent(String.self, forKey: .updatedAt) ?? "")
    }
}

struct InboxDocument: Codable, Equatable, Sendable {
    var schema: Int
    var updatedAt: String
    var asks: [InboxAsk]
}
struct InboxAnswer: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case answer, reply, edit, approve }
    var id: String
    var ask_id: String
    var ask_version: Int
    var kind: Kind
    var answer: String
    var edited_text: String?
    var preview_sha256: String?
    var idempotency_key: String
    var created_at: String
    var approved_by = "user-click"
    enum CodingKeys: String, CodingKey {
        case id, ask_id, ask_version, kind, answer, edited_text, preview_sha256, idempotency_key, created_at, approved_by
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.container(keyedBy: CodingKeys.self)
        try value.encode(id, forKey: .id); try value.encode(ask_id, forKey: .ask_id)
        try value.encode(ask_version, forKey: .ask_version); try value.encode(kind, forKey: .kind)
        try value.encode(answer, forKey: .answer); try value.encode(edited_text, forKey: .edited_text)
        try value.encode(preview_sha256, forKey: .preview_sha256); try value.encode(idempotency_key, forKey: .idempotency_key)
        try value.encode(created_at, forKey: .created_at); try value.encode(approved_by, forKey: .approved_by)
    }
}
struct InboxAck: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case delivered, done, refused, stale, not_sent, unconfirmed }
    var id: String
    var status: Status
    var reason: String?
    var at: String
}
struct InboxSnapshot: Equatable, Sendable {
    var ownerName: String? = nil { didSet { cacheNeedsYou() } }
    func isUser(_ value: String) -> Bool {
        if let ownerName {
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return v == "user" || v == ownerName.split(whereSeparator: \.isWhitespace).first?.lowercased()
        }
        return AskOwner.isUser(value)
    }
    var asks: [InboxAsk] = [] { didSet { cacheNeedsYou() } }
    var history: [MissionAsk] = []
    var answers: [InboxAnswer] = [] { didSet { cacheNeedsYou() } }
    var acks: [String: InboxAck] = [:] { didSet { cacheNeedsYou() } }
    var error: String?
    var updatedAt: Date?
    private var cachedNeedsYou: [InboxAsk] = []
    init(ownerName: String? = nil, asks: [InboxAsk] = [], history: [MissionAsk] = [],
         answers: [InboxAnswer] = [], acks: [String: InboxAck] = [:], error: String? = nil, updatedAt: Date? = nil) {
        self.ownerName = ownerName; self.asks = asks; self.history = history
        self.answers = answers; self.acks = acks; self.error = error; self.updatedAt = updatedAt
        cacheNeedsYou()
    }
    private struct AnswerKey: Hashable, Sendable {
        var id: String
        var version: Int
    }
    private var latestAnswers: [AnswerKey: InboxAnswer] = [:]
    private var firstRefusedVersion: [String: Int] = [:]
    /// Memoise the row inputs once per inbox version. Snapshot copies share the
    /// dictionaries; live transcript updates never filter or sort the answer log.
    private mutating func cacheNeedsYou() {
        latestAnswers = [:]; firstRefusedVersion = [:]
        for answer in answers {
            let key = AnswerKey(id: answer.ask_id, version: answer.ask_version)
            if isRefused(answer) {
                firstRefusedVersion[answer.ask_id] = min(firstRefusedVersion[answer.ask_id] ?? answer.ask_version, answer.ask_version)
            }
            if let old = latestAnswers[key] {
                if answer.created_at < old.created_at { continue }
                if answer.created_at == old.created_at {
                    if isRefused(answer) != isRefused(old) {
                        if isRefused(answer) { continue }
                    } else if answer.id <= old.id { continue }
                }
            }
            latestAnswers[key] = answer
        }
        cachedNeedsYou = asks.filter { requiresReview($0) }
    }
    func answer(for ask: InboxAsk) -> InboxAnswer? {
        latestAnswers[AnswerKey(id: ask.id, version: ask.version)]
    }
    enum Outcome: Equatable {
        case sent, delivered, done, refused, undelivered
        var label: String {
            switch self {
            case .sent: return "Saved · waiting for delivery"
            case .undelivered: return "Saved · delivery not confirmed"
            case .delivered: return "Delivered · the session has it"
            case .done: return "Done"
            case .refused: return "Refused · the ask changed, review the new version"
            }
        }
    }
    func isRefused(_ answer: InboxAnswer) -> Bool {
        acks[answer.id].map { $0.status == .refused || $0.status == .stale } == true
    }
    func outcome(for ask: InboxAsk) -> Outcome? {
        guard let answer = answer(for: ask) else {
            // A refusal belongs beside the current question, even after its version changes.
            return firstRefusedVersion[ask.id].map { $0 < ask.version } == true ? .refused : nil
        }
        switch acks[answer.id]?.status {
        case .delivered: return .delivered
        case .done: return .done
        case .refused, .stale: return .refused
        case .not_sent, .unconfirmed: return .undelivered
        case nil: return .sent
        }
    }
    func status(for ask: InboxAsk, now: Date) -> String? { outcome(for: ask)?.label }
    func requiresReview(_ ask: InboxAsk) -> Bool {
        ask.state == .open && isUser(ask.waiting_on) && ask.kind != .info
            && (outcome(for: ask) == .refused || outcome(for: ask) == nil)
    }
    func group(for ask: InboxAsk, snoozed: Bool = false) -> InboxGroup? {
        if ask.state == .done { return .done }
        switch outcome(for: ask) {
        case .refused: return requiresReview(ask) ? .needs : .others
        case .sent, .delivered, .undelivered: return .others
        case .done: return .done
        case nil: break
        }
        if snoozed { return .parked }
        if requiresReview(ask) { return .needs }
        if ask.state == .open && ask.kind != .info && !isUser(ask.waiting_on) { return .others }
        if ask.state == .stale || ask.state == .parked || (ask.kind == .info && ask.state == .open) { return .parked }
        return nil
    }
    var needsYou: [InboxAsk] { cachedNeedsYou }
    /// Sessions and feeds are evidence for the Orchestrator, never user actions.
    func waitingSessions(_ live: LiveSessionsSnapshot) -> [LiveSession] { [] }
    func attentionCount(_ live: LiveSessionsSnapshot, permissions: [PermissionPrompt] = [], recoveryCount: Int = 0,
                        hasProposal: Bool = false, healthCount: Int = 0, snoozed: [String: Date] = [:], now: Date = Date()) -> Int {
        asks.filter { group(for: $0, snoozed: (snoozed[$0.id] ?? .distantPast) > now) == .needs }.count
    }

    func waiting(local: String?, cli: String?) -> Bool {
        needsYou.contains { ask in
            (local != nil && ask.target.session_local_id == local) || (cli != nil && ask.target.cli_session_id == cli)
        }
    }
    func routeDisabledReason(_ ask: InboxAsk, sessions: [LiveSession] = []) -> String? {
        if asks.filter({ $0.id == ask.id }).count != 1 || ask.id.isEmpty { return "Missing or duplicate ask ID" }
        let ids = [ask.target.session_local_id, ask.target.cli_session_id].compactMap { $0 }
        if ids.isEmpty || !ids.allSatisfy(SessionLink.canOpen) { return "Missing or invalid target session ID" }
        let localMatches = sessions.filter { $0.id == ask.target.session_local_id }
        let cliMatches = sessions.filter { $0.cliSessionId == ask.target.cli_session_id && ask.target.cli_session_id != nil }
        if localMatches.count > 1 || cliMatches.count > 1 { return "Duplicate target session ID" }
        if let local = localMatches.first, let cli = ask.target.cli_session_id, let actual = local.cliSessionId, cli != actual {
            return "Target session IDs disagree"
        }
        return nil
    }

    func disabledReason(_ ask: InboxAsk, sessions: [LiveSession] = []) -> String? {
        if let error { return "Inbox unavailable: " + error }
        if asks.filter({ $0.id == ask.id }).count != 1 || ask.id.isEmpty { return "Missing or duplicate ask ID" }
        if ask.version < 1 || ask.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Invalid ask version or question" }
        if let outcome = outcome(for: ask), outcome != .refused { return outcome.label }
        if !requiresReview(ask) { return "This ask is not waiting on you" }
        if let reason = routeDisabledReason(ask, sessions: sessions) { return reason }
        if ask.kind == .decision && (ask.options.isEmpty || ask.options.contains(where: { $0.isEmpty }) || Set(ask.options).count != ask.options.count) { return "Decision options are missing or duplicated" }
        if ask.kind == .approve_outward {
            guard let preview = ask.preview,
                  preview.sha256.range(of: "^[a-fA-F0-9]{64}$", options: .regularExpression) != nil,
                  preview.text != nil || preview.url != nil else { return "A hashed preview is required" }
            if preview.text == nil {
                guard let link = preview.url, MissionPreview.url(link) != nil else {
                    return "A text preview or valid preview URL is required"
                }
            }
            if let text = preview.text, InboxOutbox.hash(text) != preview.sha256.lowercased() { return "Preview hash mismatch; ask Orchestrator for a fresh draft" }
        }
        return nil
    }
}

/// Serial disk boundary. It re-reads asks.json at the click, and persists idempotency across restarts.
actor InboxOutbox {
    let home: URL
    private let cli: ClaudeCLI
    private let ownerName: String?
    private var sending = Set<String>()
    private var sendingTargets = Set<String>()
    // A disk record, including approved_by, is never authorization. Only AnswerInbox.send's
    // UI call path can mint this in-memory, single-use capability. Loading never mints one.
    fileprivate struct Tap: Sendable { fileprivate let id = UUID() }
    private var taps: [UUID: InboxAnswer] = [:]
    fileprivate func authorizeUITap(_ value: InboxAnswer) -> Tap {
        let tap = Tap(); taps[tap.id] = value; return tap
    }
    private let resumeCheck: @Sendable (String, String?) async -> Bool
    private let previewReader: @Sendable (InboxAsk.Preview) async throws -> Data

    init(home: URL = UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser,
         cli: ClaudeCLI = ClaudeCLI(), ownerName: String? = nil,
         resumeCheck: @escaping @Sendable (String, String?) async -> Bool = MissionDelivery.resumeCheck, previewReader: @escaping @Sendable (InboxAsk.Preview) async throws -> Data = MissionPreview.read) {
        self.home = home; self.cli = cli; self.ownerName = ownerName; self.resumeCheck = resumeCheck; self.previewReader = previewReader
    }
    var directory: URL { home.appendingPathComponent(".claude/pulsar") }
    nonisolated static func hash(_ text: String) -> String { hash(Data(text.utf8)) }
    nonisolated static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T { try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
    private func write<T: Encodable>(_ value: T, _ url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func load(settings: MissionSettings = .load(UISnapshotMode.defaults)) -> InboxSnapshot {
        var result = InboxSnapshot(ownerName: ownerName)
        let asksURL = directory.appendingPathComponent("asks.json")
        do {
            if FileManager.default.fileExists(atPath: asksURL.path) {
                let document = try read(InboxDocument.self, asksURL)
                guard document.schema == 2 else { throw Failure("Expected asks.json schema 2") }
                result.asks = document.asks
                result.updatedAt = MissionParser.date(document.updatedAt)
            } else {
                // Markdown is history only. No state inference or action routing from prose.
                let path = settings.asksLog.hasPrefix("~/") ? home.appendingPathComponent(String(settings.asksLog.dropFirst(2))) : URL(fileURLWithPath: settings.asksLog)
                if let text = try? String(contentsOf: path, encoding: .utf8) { result.history = MissionParser.markdown(text, fallbackDate: Date()) }
            }
            let outbox = directory.appendingPathComponent("outbox")
            let files = (try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                let answer = try read(InboxAnswer.self, file)
                guard UUID(uuidString: answer.id) != nil, file.deletingPathExtension().lastPathComponent == answer.id else {
                    throw Failure("Invalid outbox entry ID")
                }
                result.answers.append(answer)
                let ackURL = outbox.appendingPathComponent("acks/\(answer.id).json")
                if FileManager.default.fileExists(atPath: ackURL.path) {
                    let ack = try read(InboxAck.self, ackURL)
                    guard ack.id == answer.id else { throw Failure("Acknowledgement ID mismatch") }
                    result.acks[answer.id] = ack
                }
            }
        } catch { result.error = error.localizedDescription }
        return result
    }
    struct Failure: LocalizedError { var errorDescription: String?; init(_ text: String) { errorDescription = text } }
    private func log(_ event: String, id: String, ask: InboxAsk, result: String, now: Date) throws {
        let object = ["event": event, "id": id, "ask_id": ask.id, "version": String(ask.version),
                      "preview_sha256": ask.preview?.sha256 ?? "", "target": ask.action?.target ?? [ask.target.session_local_id, ask.target.cli_session_id].compactMap { $0 }.joined(separator: ","),
                      "result": result, "at": ISO8601DateFormatter().string(from: now)]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]); data.append(10)
        let fd = Darwin.open(directory.appendingPathComponent("actions.log").path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("Cannot append actions.log") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              fchmod(fd, 0o600) == 0 else { throw Failure("Invalid actions.log owner or type") }
        try handle.write(contentsOf: data); try handle.synchronize()
    }
    func enqueueAnswer(_ rendered: InboxAsk, kind: InboxAnswer.Kind, answer: String, editedText: String? = nil,
                shownHash: String? = nil, sessions: [LiveSession] = [], now: Date = Date()) async throws -> InboxAnswer {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID().uuidString
        try log("intent", id: id, ask: rendered, result: kind.rawValue, now: now)
        do {
            let snapshot = load()
            guard snapshot.error == nil else { throw Failure(snapshot.error!) }
            guard let current = snapshot.asks.first(where: { $0.id == rendered.id }), current == rendered else { throw Failure("Ask changed; refreshed before answering. Review the new version.") }
            let payload = kind == .edit ? editedText ?? "" : answer
            let refused = snapshot.answers.filter {
                $0.ask_id == rendered.id && $0.ask_version == rendered.version && snapshot.isRefused($0)
            }.sorted { $0.created_at > $1.created_at }.first
            let key = "\(rendered.id):\(rendered.version):\(kind.rawValue):\(Self.hash(payload)):\(kind == .approve ? shownHash ?? "" : "")"
                + (refused.map { ":retry-after:" + $0.id } ?? "")
            if let existing = snapshot.answers.first(where: { $0.idempotency_key == key }) {
                guard existing.ask_id == rendered.id, existing.ask_version == rendered.version, existing.kind == kind,
                      existing.answer == answer, existing.edited_text == (kind == .edit ? editedText : nil),
                      existing.preview_sha256 == (kind == .approve ? shownHash : nil) else { throw Failure("Saved answer does not match this Send") }
                try log("result", id: id, ask: rendered, result: "already sent: " + existing.id, now: now)
                return existing
            }
            if let reason = snapshot.disabledReason(rendered, sessions: sessions) { throw Failure(reason) }
            if rendered.kind == .approve_outward && kind == .approve {
                guard let preview = rendered.preview, shownHash?.lowercased() == preview.sha256.lowercased(),
                      Self.hash(try await previewReader(preview)) == preview.sha256.lowercased() else {
                    throw Failure("Preview changed; review it again")
                }
                // The preview read suspends: validate the ask again before persisting.
                let fresh = load()
                guard fresh.error == nil, fresh.asks.first(where: { $0.id == rendered.id }) == rendered,
                      fresh.disabledReason(rendered, sessions: sessions) == nil else { throw Failure("Ask changed; review it again") }
            }
            switch kind {
            case .answer:
                guard rendered.kind == .decision, rendered.options.contains(answer) else { throw Failure("Choose an option from this ask") }
            case .approve:
                guard rendered.kind == .approve_outward, let hash = rendered.preview?.sha256, shownHash?.lowercased() == hash.lowercased() else { throw Failure("Preview changed; review it again") }
            case .edit:
                guard rendered.preview?.text != nil, let editedText, !editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("An editable preview is required") }
            case .reply:
                guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("Enter a reply") }
            }
            let value = InboxAnswer(id: id, ask_id: rendered.id, ask_version: rendered.version, kind: kind, answer: answer,
                edited_text: kind == .edit ? editedText : nil, preview_sha256: kind == .approve ? shownHash : nil,
                idempotency_key: key, created_at: ISO8601DateFormatter().string(from: now))
            let outbox = directory.appendingPathComponent("outbox")
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try write(value, outbox.appendingPathComponent(id + ".json"))
            try log("result", id: id, ask: rendered, result: "sent", now: now)
            return value
        } catch {
            try log("result", id: id, ask: rendered, result: "refused: " + error.localizedDescription, now: now)
            throw error
        }
    }
    nonisolated static func resumeArguments(cliID: String, message: String) -> [String] {
        ["--resume", cliID, "-p", message, "--output-format", "json", "--permission-mode", "default"]
    }
    /// Timestamps and launch registry entries do not prove a process has stopped.
    nonisolated static func canResume(_ ask: InboxAsk, sessions: [LiveSession], launched: Set<String> = [], now: Date = Date()) -> Bool {
        guard let id = ask.target.cli_session_id else { return false }
        return canResume(cliID: id, localID: ask.target.session_local_id, sessions: sessions, launched: launched, now: now)
    }
    nonisolated static func canResume(cliID id: String, localID: String?, sessions: [LiveSession], launched: Set<String>, now: Date) -> Bool {
        guard SessionLink.canOpen(id) else { return false }
        let matches = sessions.filter { $0.cliSessionId == id || $0.id == localID || $0.id == id }
        return !matches.isEmpty && matches.allSatisfy {
            ($0.modelRoute == nil || $0.modelRoute?.provider == .claude) && !$0.id.hasPrefix("codex-") && $0.state == .ended && !$0.isRunning && !$0.live && !MissionDelivery.processExists($0.cliPID)
        }
    }
    nonisolated static func userTurn(_ value: InboxAnswer, owner: String) -> String {
        var text = "\(owner) (via Pulsar Missions): \(value.edited_text ?? value.answer)"
        if let hash = value.preview_sha256 {
            text += "\n\nPreview SHA256 shown with this answer: \(hash). Follow the user's selected answer above. Before any outward action, re-hash the current preview bytes and refuse if they changed."
        }
        return text
    }
    private func acknowledge(_ value: InboxAnswer, status: InboxAck.Status, reason: String) throws {
        let folder = directory.appendingPathComponent("outbox/acks")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(InboxAck(id: value.id, status: status, reason: reason, at: ISO8601DateFormatter().string(from: Date())), folder.appendingPathComponent(value.id + ".json"))
    }
    private func observeUserTurn(_ value: InboxAnswer, message: String, transcript: URL?) async {
        guard let transcript else { return }
        while !Task.isCancelled {
            if MissionDelivery.hasUserTurn(message, in: transcript) {
                try? acknowledge(value, status: .delivered, reason: "User turn received; waiting for reply")
                return
            }
            do { try await SafeSleep.sleep(.milliseconds(100)) } catch { return }
        }
    }
    fileprivate func deliverFromUITap(_ tap: Tap, ask: InboxAsk, sessions: [LiveSession], owner: String,
                                     native: @MainActor @Sendable (InboxAsk, String) throws -> Bool,
                                     remote: @MainActor @Sendable (MissionRemoteSend) async -> MissionRemoteResult) async {
        guard let value = taps.removeValue(forKey: tap.id), !sending.contains(value.id) else { return }
        let snapshot = load()
        guard snapshot.error == nil, snapshot.routeDisabledReason(ask, sessions: sessions) == nil,
              snapshot.asks.first(where: { $0.id == ask.id }) == ask,
              snapshot.answers.contains(value), snapshot.acks[value.id] == nil else { return }
        let targetKey = ask.target.cli_session_id ?? ask.target.session_local_id ?? ""
        guard sendingTargets.insert(targetKey).inserted else { return }
        sending.insert(value.id)
        defer { sending.remove(value.id); sendingTargets.remove(targetKey) }
        let claim = directory.appendingPathComponent("outbox/\(value.id).delivery")
        guard !FileManager.default.fileExists(atPath: claim.path) else { return }
        do {
            if value.kind == .approve {
                guard let preview = ask.preview, value.preview_sha256?.lowercased() == preview.sha256.lowercased(),
                      Self.hash(try await previewReader(preview)) == preview.sha256.lowercased() else {
                    throw Failure("Preview changed; review it again")
                }
            }
            guard load().asks.first(where: { $0.id == ask.id }) == ask else { throw Failure("Ask changed; review it again") }
            let message = Self.userTurn(value, owner: owner)
            // This writes only to a transport already owned by Pulsar, never starts a second one.
            if try await native(ask, message) {
                try Data(value.id.utf8).write(to: claim, options: [.withoutOverwriting])
                try acknowledge(value, status: .delivered, reason: "User turn sent; waiting for reply")
                return
            }
            if let row = MissionDelivery.target(ask, sessions: sessions), let url = MissionDelivery.remoteURL(row) {
                guard let account = ClaudeAccount(row.account ?? "default") else { throw Failure("Invalid owning account") }
                let state = try ClaudeAccounts(home: home).load()
                guard account == .default || state.accounts.contains(account.name) else { throw Failure("Owning account removed; check Settings") }
                // Claim before WebKit can click: a crash or lost confirmation must never replay a turn.
                try Data(value.id.utf8).write(to: claim, options: [.withoutOverwriting])
                try acknowledge(value, status: .unconfirmed, reason: "Delivery started; confirmation unavailable. Check before copying; automatic retry is disabled.")
                let authorization = MissionRemoteSend(url: url, account: account, message: message)
                switch await remote(authorization) {
                case .confirmed:
                    try acknowledge(value, status: .delivered, reason: "User turn confirmed in the conversation; waiting for reply")
                case .notSent(let reason):
                    try acknowledge(value, status: .not_sent, reason: reason)
                case .unconfirmed(let reason):
                    try acknowledge(value, status: .unconfirmed, reason: reason)
                }
                return // Remote Control never falls through to a concurrent headless resume.
            }
            guard Self.canResume(ask, sessions: sessions), let cliID = ask.target.cli_session_id,
                  let executable = cli.resolver.resolve() else { return }
            // Fresh process evidence vetoes stale desktop and hook "Stop" records.
            guard await resumeCheck(cliID, ask.target.session_local_id) else { return }
            guard load().asks.first(where: { $0.id == ask.id }) == ask else { throw Failure("Ask changed; review it again") }
            try Data(value.id.utf8).write(to: claim, options: [.withoutOverwriting])
            let registry = directory.appendingPathComponent("session-requests/launches.json")
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: registry))) ?? []
            let owningSession = sessions.first { $0.cliSessionId == cliID || $0.id == cliID || $0.id == ask.target.session_local_id }
            let accountName = try records.first(where: { $0.sessionId == cliID })?.account ?? owningSession?.account
                ?? owningSession?.cwd.map { try ClaudeAccounts(home: home).assigned(to: $0).name } ?? "default"
            guard let account = ClaudeAccount(accountName) else { throw Failure("Invalid Claude account") }
            let state = try ClaudeAccounts(home: home).load()
            guard account == .default || state.accounts.contains(account.name) else { throw Failure("Owning account removed; check Settings") }
            try ClaudeAccounts(home: home).prepare(account)
            let transcript = MissionDelivery.transcript(home: home, account: account, session: cliID, cwd: owningSession?.cwd)
            let monitor = Task { await self.observeUserTurn(value, message: message, transcript: transcript) }
            defer { monitor.cancel() }
            let result = await cli.runner.run(executable: executable, arguments: Self.resumeArguments(cliID: cliID, message: message),
                cwd: owningSession?.cwd.map { URL(fileURLWithPath: $0) }, timeout: 120, environment: account.environment(home: home))
            // Exit status alone proves nothing. Require a successful result for this exact session.
            guard result.status == 0, let data = result.output.data(using: .utf8),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "result", object["session_id"] as? String == cliID,
                  object["is_error"] as? Bool == false else { throw Failure("Delivery unconfirmed; automatic retry is disabled") }
            try acknowledge(value, status: .done, reason: "Session replied")
            try log("result", id: value.id, ask: ask, result: "user turn delivered; session replied", now: Date())
        } catch {
            try? acknowledge(value, status: .refused, reason: error.localizedDescription)
            try? log("result", id: value.id, ask: ask, result: error.localizedDescription, now: Date())
        }
    }
}

@MainActor
final class AnswerInbox: ObservableObject {
    static let shared = AnswerInbox(outbox: InboxOutbox(home: UISnapshotMode.enabled
        ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser))
    @Published private(set) var snapshot = InboxSnapshot() {
        didSet { version &+= 1; groupedRows = nil }
    }
    private(set) var version: UInt64 = 0
    private var groupedRows: [InboxGroup: [InboxAsk]]?
    private var groupsExpireAt = Date.distantPast
    private(set) var rowBuildCount = 0

    func rows(_ group: InboxGroup, now: Date = Date()) -> [InboxAsk] {
        if groupedRows == nil || now >= groupsExpireAt {
            var rows: [InboxGroup: [InboxAsk]] = [:]
            for ask in snapshot.asks {
                if let group = snapshot.group(for: ask, snoozed: (snoozed[ask.id] ?? .distantPast) > now) {
                    rows[group, default: []].append(ask)
                }
            }
            groupedRows = rows
            groupsExpireAt = snoozed.values.filter { $0 > now }.min() ?? .distantFuture
            rowBuildCount += 1
        }
        return groupedRows?[group] ?? []
    }
    @Published var actionError: String?
    @Published private(set) var busy = Set<String>()
    @Published var snoozed: [String: Date] = [:] { didSet { groupedRows = nil } }
    @Published private(set) var lastUpdated: Date?
    let connection: ClaudeConnection
    var hasReadableCache: Bool { !snapshot.asks.isEmpty || !snapshot.history.isEmpty }
    var unavailable: Bool { !connection.connected && !hasReadableCache }
    var unavailableMessage: String? {
        unavailable ? "Can't check what needs you while Claude Code is disconnected" : nil
    }
    var freshness: String? {
        guard !connection.connected || snapshot.error != nil else { return nil }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        let time = lastUpdated.map { formatter.string(from: $0) } ?? "unknown"
        return (connection.connected ? "Stale data" : "Disconnected") + " · last updated " + time
    }
    let outbox: InboxOutbox
    private var task: Task<Void, Never>?
    let ownerName: String
    private let sessionSource: @Sendable () async -> [LiveSession]
    private let nativeDelivery: @MainActor @Sendable (InboxAsk, String) throws -> Bool
    private let remoteDelivery: @MainActor @Sendable (MissionRemoteSend) async -> MissionRemoteResult

    init(outbox: InboxOutbox = InboxOutbox(), connection: ClaudeConnection = .shared,
         ownerName: String? = nil, sessionSource: @escaping @Sendable () async -> [LiveSession] = { await LiveSessions.shared.snapshot().sessions },
         nativeDelivery: @escaping @MainActor @Sendable (InboxAsk, String) throws -> Bool = { try NativeChatModel.shared.sendMissionAnswer($1, to: $0.target) },
         remoteDelivery: @escaping @MainActor @Sendable (MissionRemoteSend) async -> MissionRemoteResult = { await MissionRemoteDelivery.send($0) }) {
        self.outbox = outbox; self.connection = connection
        self.ownerName = ownerName ?? AskOwner.firstName(); self.sessionSource = sessionSource; self.nativeDelivery = nativeDelivery; self.remoteDelivery = remoteDelivery
    }
    func apply(_ next: InboxSnapshot, now: Date = Date()) {
        if let error = next.error {
            if snapshot.error != error { snapshot.error = error }
        } else if connection.connected || !hasReadableCache {
            if snapshot != next {
                let before = Set(snapshot.asks.filter { $0.needsYou }.map(\.id))
                let after = Set(next.asks.filter { $0.needsYou }.map(\.id))
                for id in after.subtracting(before) { LocalEvents.shared.record("needs.add", surface: "missions", target: id) }
                for id in before.subtracting(after) { LocalEvents.shared.record("needs.resolve", surface: "missions", target: id, props: ["state": next.asks.first { $0.id == id }?.state.rawValue ?? "removed"]) }
                snapshot = next
            }
            let updated = next.updatedAt ?? now
            if lastUpdated.map({ Int($0.timeIntervalSince1970 / 60) }) != Int(updated.timeIntervalSince1970 / 60) { lastUpdated = updated }
        }
    }
    func installUISnapshot(_ next: InboxSnapshot) {
        precondition(UISnapshotMode.enabled)
        snapshot = next; lastUpdated = Date(); actionError = nil; snoozed = [:]
    }
    func start() {
        guard !UISnapshotMode.enabled else { return }
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await refresh()
                do { try await SafeSleep.sleep(.seconds(2)) } catch { return }
            }
        }
    }
    func refresh() async {
        guard !UISnapshotMode.enabled else { return }
        apply(await outbox.load())
    }
    func send(_ ask: InboxAsk, kind: InboxAnswer.Kind, answer: String, editedText: String? = nil, shownHash: String? = nil) async -> Bool {
        guard !UISnapshotMode.enabled else { actionError = "Answers are disabled in UI snapshots"; return false }
        guard connection.connected else {
            actionError = "Reconnect Claude Code to answer. Your last readable asks are kept here."
            return false
        }
        guard busy.insert(ask.id).inserted else { return false }
        defer { busy.remove(ask.id) }
        do {
            let sessions = await sessionSource()
            let value = try await outbox.enqueueAnswer(ask, kind: kind, answer: answer, editedText: editedText, shownHash: shownHash, sessions: sessions)
            actionError = nil
            await refresh()
            let tap = await outbox.authorizeUITap(value)
            let owner = ownerName
            Task {
                // Recheck current ownership at delivery, rather than using a stale render snapshot.
                let current = await sessionSource()
                await outbox.deliverFromUITap(tap, ask: ask, sessions: current, owner: owner, native: nativeDelivery, remote: remoteDelivery)
                await refresh()
            }
            return true
        } catch { actionError = error.localizedDescription; await refresh(); return false }
    }
    func open(_ ask: InboxAsk) {
        SessionLink.ask(title: ask.mission, status: ask.question,
                        sessionID: ask.target.session_local_id ?? ask.target.cli_session_id ?? ask.id)
    }
}

/// Who "waiting_on" means is the person using Pulsar: "user" or their own first
/// name (the Mac account's, unless set in Settings as missions.ownerName). Anyone else is a colleague.
enum AskOwner {
    static func firstName(defaults: UserDefaults = UISnapshotMode.defaults, fullName: String = UISnapshotMode.enabled ? "" : NSFullUserName()) -> String {
        let name = defaults.string(forKey: "missions.ownerName") ?? fullName
        return name.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "You"
    }
    static func isUser(_ value: String, defaults: UserDefaults = UISnapshotMode.defaults, fullName: String = UISnapshotMode.enabled ? "User" : NSFullUserName()) -> Bool {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v == "user" { return true }
        let configured = defaults.string(forKey: "missions.ownerName")?.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
        let first = configured ?? fullName.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
        return !v.isEmpty && v == first
    }
}

/// Created only after InboxOutbox consumes the UI's single-use Tap and validates the answer.
/// Neither Codable nor an externally constructible request: disk and peer input cannot mint it.
struct MissionRemoteSend: Sendable {
    let url: URL
    let account: ClaudeAccount
    let message: String
    fileprivate init(url: URL, account: ClaudeAccount, message: String) {
        self.url = url; self.account = account; self.message = message
    }
}
