import Foundation
import Combine
import os

struct ChatPermission: Equatable {
    var requestID: String
    var input: Data
}

struct ChatEntry: Identifiable, Equatable {
    enum Kind { case user, assistant, tool, permission, artifact, mission, notice }
    var id: String = UUID().uuidString
    var kind: Kind
    var text: String
    var detail = ""
    var url: URL?
    var permission: ChatPermission?
    var turn: UUID?
}

/// Opt-in release gate: only switch this after the complete suite and render budget pass.
enum NativeChatSettings {
    static let key = "chat.useNativeBeta"
    // Off until a team review gate passes on the live build; Settings turns it on.
    static let defaultEnabled = false
    static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultEnabled
    }
}

@MainActor
final class NativeChatModel: ObservableObject {
    static let shared = NativeChatModel()
    @Published var draft = ""
    @Published private(set) var entries: [ChatEntry] = []
    @Published private(set) var busy = false
    @Published private(set) var queued: [String] = []
    @Published private(set) var status = "Ready"
    @Published private(set) var sessionID: String?
    @Published private(set) var tools: [String] = []
    @Published private(set) var firstEventMilliseconds: Double?
    @Published private(set) var firstGlyphMilliseconds: Double?
    @Published private(set) var renderGeneration = UUID()
    private let transport: any ChatTransport
    private let resolve: () -> URL?
    private let cwd: URL
    private let permissionTimeout: UInt64
    private var reader: Task<Void, Never>?
    private var permissionTasks: [String: Task<Void, Never>] = [:]
    private var decoder = ChatJSONLines()
    private var connected = false
    private var generation = UUID()
    private var assistantIndex: Int?
    private var turnStart = 0
    private var voiceReply: ((String) -> Void)?
    private var queuedVoiceReplies: [((String) -> Void)?] = []
    private var blockTools: [Int: String] = [:]
    private var submittedAt: UInt64?
    private var eventAt: UInt64?
    private let log = OSLog(subsystem: "com.pulsar.app", category: "NativeChat")
    private var signpostID: OSSignpostID?

    init(transport: (any ChatTransport)? = nil, cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
         permissionTimeout: UInt64 = 60_000_000_000, resolve: @escaping () -> URL? = { ClaudeCLIResolver().resolve() }) {
        self.transport = transport ?? ChatProcessTransport(); self.cwd = cwd
        self.permissionTimeout = permissionTimeout; self.resolve = resolve
    }

    deinit { reader?.cancel(); for task in permissionTasks.values { task.cancel() } }

    func stage(_ context: String) {
        draft = draft.isEmpty ? context : draft + "\n\n" + context
    }
    func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        if busy { queued.append(text); queuedVoiceReplies.append(nil); return }
        submit(text)
    }
    func sendVoiceText(_ text: String, reply: @escaping (String) -> Void) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if busy { queued.append(text); queuedVoiceReplies.append(reply); return }
        submit(text, voiceReply: reply)
    }
    private func submit(_ text: String, voiceReply: ((String) -> Void)? = nil) {
        guard let executable = resolve() else { status = "Install Claude Code in Settings."; stage(text); return }
        self.voiceReply = voiceReply; turnStart = entries.count
        entries.append(ChatEntry(kind: .user, text: text))
        busy = true; status = "Working · Esc to interrupt"
        assistantIndex = nil; blockTools = [:]
        submittedAt = DispatchTime.now().uptimeNanoseconds; eventAt = nil
        firstEventMilliseconds = nil; firstGlyphMilliseconds = nil; renderGeneration = UUID()
        signpostID = OSSignpostID(log: log)
        if let id = signpostID { os_signpost(.begin, log: log, name: "ChatSubmitToFirstEvent", signpostID: id) }
        do {
            if !connected {
                decoder = ChatJSONLines(); generation = UUID()
                let token = generation
                let stream = try transport.start(executable: executable, arguments: ChatWire.arguments(resume: sessionID), cwd: cwd)
                connected = true
                reader = Task { [weak self] in
                    for await event in stream {
                        guard !Task.isCancelled, let self, self.generation == token else { return }
                        switch event {
                        case .bytes(let data): self.receive(data)
                        case .exited(let code): self.exited(code)
                        case .writeFailed: self.fail("Couldn’t write to Claude Code. Send a message to resume.")
                        }
                    }
                }
            }
            try transport.write(ChatWire.user(text))
        } catch { fail("Couldn’t start or write to Claude Code. Check your connection in Settings.") }
    }

    func receive(_ data: Data) {
        do { for object in try decoder.append(data) { consume(object) } }
        catch { fail("Claude sent an invalid or oversized stream. The session can be resumed.") }
    }
    private func firstEvent() {
        guard busy, eventAt == nil, let submittedAt else { return }
        let now = DispatchTime.now().uptimeNanoseconds; eventAt = now
        firstEventMilliseconds = Double(now - submittedAt) / 1_000_000
        if let id = signpostID {
            os_signpost(.end, log: log, name: "ChatSubmitToFirstEvent", signpostID: id)
            os_signpost(.begin, log: log, name: "ChatFirstEventToGlyph", signpostID: id)
        }
    }
    /// Called by the text renderer after drawing actual text, not onAppear/layout.
    func didDrawGlyph(generation: UUID) {
        guard generation == renderGeneration, firstGlyphMilliseconds == nil, let eventAt else { return }
        firstGlyphMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - eventAt) / 1_000_000
        if let id = signpostID { os_signpost(.end, log: log, name: "ChatFirstEventToGlyph", signpostID: id) }
    }
    private func consume(_ object: [String: Any]) {
        let type = object["type"] as? String
        if type == "system", object["subtype"] as? String == "init" {
            sessionID = object["session_id"] as? String ?? sessionID
            tools = object["tools"] as? [String] ?? []
        }
        if type == "stream_event", let event = object["event"] as? [String: Any] {
            firstEvent()
            let index = event["index"] as? Int ?? 0
            switch event["type"] as? String {
            case "message_start": assistantIndex = nil; blockTools = [:]
            case "content_block_start":
                if let block = event["content_block"] as? [String: Any], block["type"] as? String == "tool_use" {
                    tool(block); blockTools[index] = block["id"] as? String
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any] {
                    if let text = delta["text"] as? String { appendText(text) }
                    if let partial = delta["partial_json"] as? String, let id = blockTools[index], let row = entries.firstIndex(where: { $0.id == id }) {
                        entries[row].detail += partial
                    }
                }
            default: break
            }
        } else if type == "assistant", let message = object["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] {
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            if !text.isEmpty {
                firstEvent()
                if let index = assistantIndex { entries[index].text = text }
                else { appendText(text) }
            }
            for block in blocks where block["type"] as? String == "tool_use" { tool(block) }
        } else if type == "user", let message = object["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] {
            for block in blocks where block["type"] as? String == "tool_result" { toolResult(block) }
        } else if type == "control_request" {
            permission(object)
        } else if type == "control_cancel_request", let id = object["request_id"] as? String {
            cancelPermission(id)
        } else if type == "result" {
            sessionID = object["session_id"] as? String ?? sessionID
            guard busy else { return } // A duplicate result must not speak twice.
            let completedReply = entries.dropFirst(turnStart).last { $0.kind == .assistant }?.text ?? ""
            let completion = voiceReply; voiceReply = nil
            denyPending()
            busy = false
            if object["is_error"] as? Bool != true, !completedReply.isEmpty { completion?(completedReply) }
            status = object["is_error"] as? Bool == true ? "Claude ended the turn with an error." : "Ready"
            assistantIndex = nil
            if !queued.isEmpty { submit(queued.removeFirst(), voiceReply: queuedVoiceReplies.removeFirst()) }
        }
    }
    private func appendText(_ text: String) {
        guard !text.isEmpty else { return }
        if assistantIndex == nil {
            entries.append(ChatEntry(kind: .assistant, text: "", turn: renderGeneration)); assistantIndex = entries.count - 1
        }
        entries[assistantIndex!].text += text
    }
    private func tool(_ block: [String: Any]) {
        guard let id = block["id"] as? String, let name = block["name"] as? String else { return }
        let input = (try? JSONSerialization.data(withJSONObject: block["input"] ?? [:], options: [.sortedKeys])) ?? Data()
        let detail = String(decoding: input, as: UTF8.self)
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].detail = detail }
        else { entries.append(ChatEntry(id: id, kind: .tool, text: name, detail: detail == "{}" ? "" : detail)) }
    }
    private func toolResult(_ block: [String: Any]) {
        guard let id = block["tool_use_id"] as? String else { return }
        let content = block["content"]
        let text = content as? String ?? (content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].text += block["is_error"] as? Bool == true ? " · failed" : " · done"
            entries[index].detail += "\n" + text
        }
        for url in Self.artifactURLs(text) where !entries.contains(where: { $0.url == url }) {
            entries.append(ChatEntry(kind: .artifact, text: "Open artifact", url: url))
        }
        // A versioned public widget contract: JSON in tool-result text, no executable content.
        if let data = text.data(using: .utf8), let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           value["type"] as? String == "pulsar.mission", value["version"] as? Int == 1, let title = value["title"] as? String {
            entries.append(ChatEntry(kind: .mission, text: String(title.prefix(200)), detail: String((value["status"] as? String ?? "Ready").prefix(200))))
        }
    }
    static func artifactURLs(_ text: String) -> [URL] {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return (detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).compactMap {
            guard let url = $0.url, url.scheme == "https", url.host == "claude.ai", url.user == nil, url.password == nil,
                  url.path.hasPrefix("/artifacts/") || url.path.hasPrefix("/public/artifacts/") else { return nil }
            return url
        }
    }
    private func permission(_ object: [String: Any]) {
        guard let id = object["request_id"] as? String, let request = object["request"] as? [String: Any] else { return }
        guard request["subtype"] as? String == "can_use_tool", let tool = request["tool_name"] as? String,
              let input = request["input"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) else {
            // Fail closed for unsupported permission/control requests.
            try? transport.write(ChatWire.line(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Unsupported request"]]))
            return
        }
        guard !entries.contains(where: { $0.permission?.requestID == id }) else { return }
        entries.append(ChatEntry(kind: .permission, text: tool, detail: String(decoding: data, as: UTF8.self), permission: ChatPermission(requestID: id, input: data)))
        let timeout = permissionTimeout
        permissionTasks[id] = Task { [weak self] in
            do { try await SafeSleep.sleep(nanoseconds: timeout) } catch { return }
            self?.answer(id, allow: false)
        }
    }
    func answer(_ id: String, allow: Bool) {
        guard let index = entries.firstIndex(where: { $0.permission?.requestID == id }), let prompt = entries[index].permission else { return }
        do {
            try transport.write(ChatWire.permission(id: id, allow: allow, input: prompt.input))
            entries[index].permission = nil; entries[index].detail = allow ? "Allowed once" : "Denied"
            permissionTasks.removeValue(forKey: id)?.cancel()
        } catch { fail("Permission response failed. Claude was stopped safely.") }
    }
    private func cancelPermission(_ id: String) {
        permissionTasks.removeValue(forKey: id)?.cancel()
        if let i = entries.firstIndex(where: { $0.permission?.requestID == id }) { entries[i].permission = nil; entries[i].detail = "Cancelled" }
    }
    private func denyPending() {
        for id in entries.compactMap({ $0.permission?.requestID }) { answer(id, allow: false) }
    }
    func interrupt() {
        guard busy else { return }
        queued = []; queuedVoiceReplies = []; voiceReply = nil; denyPending()
        do { try transport.interrupt(); status = "Interrupt requested" }
        catch { fail("Claude was stopped. Send a message to resume.") }
    }
    func disconnect() {
        denyPending(); transport.stop(); reader?.cancel(); reader = nil
        generation = UUID(); connected = false; busy = false; queued = []; queuedVoiceReplies = []; voiceReply = nil; status = "Paused · send to resume"
    }
    func newConversation() {
        disconnect(); sessionID = nil; entries = []; draft = ""; status = "Ready"
    }
    private func exited(_ code: Int32) {
        let wasBusy = busy
        disconnect()
        if wasBusy { status = decoder.hasRemainder ? "Claude closed an incomplete stream. Send to resume." : "Claude exited (\(code)). Send to resume." }
    }
    private func fail(_ message: String) {
        // Closing the pipe denies any unanswered request; never retry an approval.
        for id in Array(permissionTasks.keys) { cancelPermission(id) }
        transport.stop(); reader?.cancel(); reader = nil; generation = UUID()
        connected = false; busy = false; queued = []; queuedVoiceReplies = []; voiceReply = nil; status = message
    }
}
