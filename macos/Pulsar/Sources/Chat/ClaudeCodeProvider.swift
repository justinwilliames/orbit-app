import AppKit
import Foundation

/// The Claude Code CLI behind the provider-neutral `ChatProvider` boundary.
///
/// It owns the transport (one `claude -p` stream-json process per conversation), builds the
/// launch arguments, and maps stream-json objects to `ChatProviderEvent`s. Everything that
/// knows Claude's wire format or its session ids lives here or in `ChatTransport.swift`;
/// history and storage only ever see `providerState` as an opaque dictionary.
///
/// `NativeChatModel` holds one of these. Today the model still reads the transport's raw
/// events itself for rendering (tool input streaming, artifact links, the phone transport's
/// transcript), and uses this type for capabilities, interrupt, stop, launch arguments and
/// resume state. `send(_:resume:)` is a complete standalone conformance for a provider-driven
/// view model.
@MainActor
final class ClaudeCodeProvider: ChatProvider {
    static let id = "claude-code"
    /// The CLI session id, in `ChatConversationRecord.providerState`.
    static let sessionKey = "claude.session"
    /// The transcript message a branch keeps up to (`--resume-session-at`), only while a
    /// fork is pending.
    static let resumeAtKey = "claude.resumeAt"

    let providerID = ClaudeCodeProvider.id
    let displayName = "Claude Code"
    var transport: any ChatTransport
    var launchOptions = ChatLaunchOptions()
    private let resolve: () -> URL?
    private let cwd: URL
    private var decoder = ChatJSONLines()
    private var mapper = ClaudeStreamMapper()
    private var reader: Task<Void, Never>?
    private var events: AsyncStream<ChatProviderEvent>.Continuation?
    private var running = false
    private var runningSession: String?
    private var generation = UUID()
    /// Tool input per open permission request; the CLI wants it echoed back on allow.
    private var permissionInputs: [String: Data] = [:]
    private var exitReason: String?

    init(transport: any ChatTransport, cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
         resolve: @escaping () -> URL? = { ClaudeCLIResolver().resolveBundled() ?? ClaudeCLIResolver().resolve() }) {
        self.transport = transport; self.cwd = cwd; self.resolve = resolve
    }

    /// Images go inline; other files go as a path to a copy in the chat folder (see ChatAttachFiles).
    var capabilities: ChatProviderCapabilities { .claudeCodeCLI }

    // MARK: Resume state (the only place that knows the keys)

    nonisolated static func resumeState(session: String?) -> [String: String] {
        guard let session, !session.isEmpty else { return [:] }
        return [sessionKey: session]
    }
    nonisolated static func session(from state: [String: String]) -> String? {
        state[sessionKey].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `ChatWire.arguments`, plus `--resume-session-at` for a branch that keeps the
    /// conversation only up to an earlier message. Without a resume id it adds nothing.
    nonisolated static func arguments(resume: String?, session: String, cwd: URL, options: ChatLaunchOptions,
                                      resumeAt: String? = nil) -> [String] {
        var args = ChatWire.arguments(resume: resume, session: session, cwd: cwd, options: options)
        if resume != nil, let resumeAt, !resumeAt.isEmpty { args += ["--resume-session-at", resumeAt] }
        return args
    }

    // MARK: ChatProvider

    func send(_ message: ChatOutgoingMessage, resume: [String: String]) throws -> AsyncStream<ChatProviderEvent> {
        guard let executable = resolve() else { throw ChatProviderError("Install Claude Code in Settings.") }
        let session = Self.session(from: resume)
        var options = launchOptions
        if let model = message.model { options.model = model }
        if let effort = message.effort { options.effort = effort }
        if !running || (session != nil && session != runningSession) || options != launchOptions {
            launchOptions = options
            try start(executable, session: session, resumeAt: resume[Self.resumeAtKey])
        }
        events?.finish()
        let (stream, continuation) = AsyncStream<ChatProviderEvent>.makeStream()
        events = continuation; mapper.beginTurn()
        let images = message.attachments.filter { ChatImageAttach.accepted.contains($0.mediaType) }.map {
            ChatImage(id: $0.id, mediaType: $0.mediaType, data: $0.data, pixelSize: .zero, thumbnail: NSImage(size: .zero))
        }
        do { try transport.write(ChatWire.user(message.text, images: images)) }
        catch { finish(.failed("Couldn’t write to Claude Code. Send again to resume.")); stop(); throw error }
        return stream
    }

    /// The CLI answers an interrupt with an error result (`error_during_execution`); the
    /// mapper reports that turn as finished, not failed.
    func interrupt() throws { mapper.interrupted = true; try transport.interrupt() }

    func answerPermission(id: String, allow: Bool) {
        guard let input = permissionInputs.removeValue(forKey: id) else { return }
        do { try transport.write(ChatWire.permission(id: id, allow: allow, input: input)) }
        catch { finish(.failed("Permission response failed. Claude was stopped safely.")); stop() }
    }

    func stop() {
        transport.stop(); reader?.cancel(); reader = nil
        generation = UUID(); running = false; runningSession = nil; permissionInputs = [:]
        events?.finish(); events = nil
    }

    // MARK: Process and stream

    private func start(_ executable: URL, session: String?, resumeAt: String?) throws {
        stop()
        decoder = ChatJSONLines(); mapper = ClaudeStreamMapper(); exitReason = nil
        let stream = try transport.start(executable: executable,
                                         arguments: Self.arguments(resume: session, session: UUID().uuidString, cwd: cwd,
                                                                   options: launchOptions, resumeAt: resumeAt), cwd: cwd)
        running = true; runningSession = session
        let token = generation
        reader = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: ChatTransportEvent) {
        switch event {
        case .bytes(let data):
            do {
                for object in try decoder.append(data) {
                    if object["type"] as? String == "control_request", let id = object["request_id"] as? String,
                       let request = object["request"] as? [String: Any], let input = request["input"] {
                        permissionInputs[id] = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
                    }
                    if object["type"] as? String == "control_cancel_request", let id = object["request_id"] as? String {
                        permissionInputs.removeValue(forKey: id)
                    }
                    for mapped in mapper.map(object) { emit(mapped) }
                }
            } catch { finish(.failed("Claude sent an invalid or oversized stream. Try again.")); stop() }
        case .session(let id): emit(.resumeState(Self.resumeState(session: id)))
        case .usageLimit: finish(.failed("Usage limit reached. Waiting for reset."))
        case .writeFailed: finish(.failed("Claude Code I/O failed. Send a message to resume.")); stop()
        case .failed(let reason): exitReason = reason
        case .exited(let code):
            running = false
            finish(.failed(exitReason.map(NativeChatModel.exitReason) ?? "Claude exited (\(code)). Send to resume."))
        case .remoteControl, .fallback, .transcript: break
        }
    }

    private func emit(_ event: ChatProviderEvent) {
        switch event {
        case .turnFinished, .failed: finish(event)
        default: events?.yield(event)
        }
    }
    private func finish(_ event: ChatProviderEvent) {
        events?.yield(event); events?.finish(); events = nil
    }
}

/// A failure that is safe to show the user.
struct ChatProviderError: Error, Equatable, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Maps Claude Code stream-json objects (with `--include-partial-messages`) to provider events.
/// Pure and synchronous, so tests feed it fixture lines.
struct ClaudeStreamMapper {
    private var toolIDs: Set<String> = []
    private var finishedTools: Set<String> = []
    /// Text already arrived as deltas this message; the full message that follows repeats it.
    private var streamedText = false
    private var finished = false
    /// The user stopped this turn; its error result is a clean finish.
    var interrupted = false

    mutating func beginTurn() { streamedText = false; finished = false; interrupted = false }

    mutating func map(_ object: [String: Any]) -> [ChatProviderEvent] {
        if ClaudeUsageLimit.isLimit(object) { return [.failed("Usage limit reached. Waiting for reset.")] }
        var out: [ChatProviderEvent] = []
        switch object["type"] as? String {
        case "system":
            if object["subtype"] as? String == "init" {
                if let session = object["session_id"] as? String { out.append(.resumeState(ClaudeCodeProvider.resumeState(session: session))) }
                out.append(.activity("Thinking"))
            }
        case "stream_event":
            guard let event = object["event"] as? [String: Any] else { break }
            switch event["type"] as? String {
            case "message_start": streamedText = false
            case "content_block_start":
                if let block = event["content_block"] as? [String: Any], block["type"] as? String == "tool_use" {
                    out += toolStarted(block)
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any] {
                    if let text = delta["text"] as? String, !text.isEmpty { streamedText = true; out.append(.textDelta(text)) }
                    if delta["type"] as? String == "thinking_delta" { out.append(.activity("Thinking")) }
                }
            default: break
            }
        case "assistant":
            guard let message = object["message"] as? [String: Any] else { break }
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["content"] as? String
                ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            if !text.isEmpty && !streamedText { out.append(.textDelta(text)) }
            streamedText = false
            for block in blocks where block["type"] as? String == "tool_use" { out += toolStarted(block) }
        case "user":
            guard let message = object["message"] as? [String: Any] else { break }
            for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String, finishedTools.insert(id).inserted else { continue }
                let result = ChatArtifactURL.result(block["content"]).text
                out.append(.toolFinished(id: id, detail: block["is_error"] as? Bool == true ? "failed: " + result : result))
            }
        case "control_request":
            if let id = object["request_id"] as? String, let request = object["request"] as? [String: Any],
               request["subtype"] as? String == "can_use_tool", let name = request["tool_name"] as? String {
                out.append(.permissionRequested(id: id, summary: ChatToolActivity.describe(name: name, input: request["input"] as? [String: Any] ?? [:])))
            }
        case "result":
            guard !finished else { break }
            finished = true
            if let session = object["session_id"] as? String { out.append(.resumeState(ClaudeCodeProvider.resumeState(session: session))) }
            out.append(object["is_error"] as? Bool == true && !interrupted ? .failed("Claude ended the turn with an error.") : .turnFinished)
            interrupted = false
        default: break
        }
        return out
    }

    private mutating func toolStarted(_ block: [String: Any]) -> [ChatProviderEvent] {
        guard let id = block["id"] as? String, let name = block["name"] as? String, toolIDs.insert(id).inserted else { return [] }
        return [.toolStarted(id: id, summary: ChatToolActivity.describe(name: name, input: block["input"] as? [String: Any] ?? [:]))]
    }
}

/// Claude Code's part of `ChatConversationRecord.providerState`: the CLI session, the account
/// that owns it, and the transcript message each user message followed (for branching).
/// Only this type reads or writes those keys.
struct ClaudeResumeState: Equatable {
    var session: String?
    var account: String?
    var lastAssistant: String?
    var anchors: [String: String] = [:]

    init(session: String?, account: String?, lastAssistant: String?, anchors: [String: String]) {
        self.session = session; self.account = account; self.lastAssistant = lastAssistant; self.anchors = anchors
    }
    init(_ state: [String: String]) {
        session = ClaudeCodeProvider.session(from: state)
        account = state["claude.account"]; lastAssistant = state["claude.lastAssistant"]
        for (key, value) in state where key.hasPrefix("claude.anchor.") { anchors[String(key.dropFirst("claude.anchor.".count))] = value }
    }
    var encoded: [String: String] {
        var state = ClaudeCodeProvider.resumeState(session: session)
        if let account { state["claude.account"] = account }
        if let lastAssistant { state["claude.lastAssistant"] = lastAssistant }
        for (id, anchor) in anchors { state["claude.anchor." + id] = anchor }
        return state
    }
}
