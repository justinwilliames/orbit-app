import Foundation

/// Adapts an interactive foreground CLI to the phase 0 model. Terminal output is
/// only setup/control state; conversation text always comes from the transcript.
@MainActor
final class ChatRemoteTransport: ChatTransport {
    private let workspace: ChatWorkspace
    private let terminal: any ChatTransport
    private let fallback: any ChatTransport
    private let startupTimeout: UInt64
    private var reader: Task<Void, Never>?
    private var tailer: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var events: AsyncStream<ChatTransportEvent>.Continuation?
    private var executable: URL?
    private var cwd: URL?
    private var resume: String?
    private var session = ""
    private var pending: [Data] = []
    private var screen = Data()
    private var setupAnswered: Set<String> = []
    private var active = false
    private(set) var usesTranscript = true
    private var permissionID: String?
    private var permissionScreen = ""
    private var allowKey: String?
    private var denyKey: String?
    private var permissionFileSize: UInt64 = 0
    private var permissionDecoder = ChatJSONLines()

    init(workspace: ChatWorkspace = ChatWorkspace(), terminal: (any ChatTransport)? = nil,
         fallback: (any ChatTransport)? = nil, startupTimeout: UInt64 = 20_000_000_000) {
        self.workspace = workspace
        self.terminal = terminal ?? ChatPTYTransport(environment: workspace.account.environment(home: workspace.home))
        self.fallback = fallback ?? ChatProcessTransport(environment: workspace.account.environment(home: workspace.home))
        self.startupTimeout = startupTimeout
    }
    deinit { reader?.cancel(); tailer?.cancel(); deadline?.cancel() }

    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        stop()
        self.executable = executable
        self.cwd = try workspace.prepare()
        resume = arguments.lastIndex(of: "--resume").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        session = resume ?? arguments.lastIndex(of: "--session-id").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? UUID().uuidString.lowercased()
        guard UUID(uuidString: session) != nil else { throw CocoaError(.fileReadCorruptFile) }
        usesTranscript = true; active = false; screen = Data(); setupAnswered = []
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        events = continuation
        let args = ["--remote-control", "Pulsar", "--permission-mode", "default"] +
            (resume == nil ? ["--session-id", session] : ["--resume", session])
        do {
            let output = try terminal.start(executable: executable, arguments: args, cwd: self.cwd!)
            reader = Task { [weak self] in
                for await event in output {
                    guard !Task.isCancelled, let self else { return }
                    switch event {
                    case .bytes(let data): self.receiveTerminal(data)
                    case .exited(let code):
                        if self.active { self.events?.yield(.exited(code)); self.events?.finish() }
                        else { self.startFallback() }
                    case .writeFailed: self.events?.yield(.writeFailed)
                    default: break
                    }
                }
            }
            let timeout = startupTimeout
            deadline = Task { [weak self] in
                do { try await SafeSleep.sleep(nanoseconds: timeout) } catch { return }
                self?.startFallback()
            }
        } catch { startFallback() }
        return stream
    }

    private func startFallback() {
        guard usesTranscript, !active, let executable, let cwd else { return }
        usesTranscript = false
        deadline?.cancel(); deadline = nil; reader?.cancel(); terminal.stop()
        screen = Data()
        events?.yield(.fallback)
        do {
            // No prompt has been delivered to the PTY yet. Reuse the allocated
            // session if one exists, so startup failures cannot create a second turn.
            // The PTY may already have created this session; reusing --session-id then
            // exits 1 ("Session ID … is already in use"), so resume it instead.
            let existing = resume ?? (FileManager.default.fileExists(atPath: workspace.transcript(session: session).path) ? session : nil)
            let output = try fallback.start(executable: executable, arguments: ChatWire.arguments(resume: existing, session: session, cwd: cwd, home: workspace.home), cwd: cwd)
            reader = Task { [weak self] in
                for await event in output {
                    guard !Task.isCancelled, let self else { return }
                    self.events?.yield(event)
                }
                self?.events?.finish()
            }
            for data in pending { try fallback.write(data) }
            pending = []
        } catch { events?.yield(.writeFailed); events?.finish() }
    }

    func write(_ data: Data) throws {
        guard usesTranscript else { try fallback.write(data); return }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if object?["type"] as? String == "user" {
            guard active, permissionID == nil else { pending.append(data); return }
            let text = try Self.terminalText(object?["message"] as? [String: Any], attachments: workspace.directory.appendingPathComponent("attachments", isDirectory: true))
            // Bracketed paste preserves multiline input. Strip control bytes so a
            // draft cannot inject terminal navigation, approvals, or a second submit.
            let safe = text.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 || $0 == "\n" || $0 == "\t" }.map(String.init).joined()
            try terminal.write(Data(("\u{1b}[200~" + safe + "\u{1b}[201~\r").utf8))
        } else if object?["type"] as? String == "control_response",
                  let response = object?["response"] as? [String: Any], response["request_id"] as? String == permissionID {
            let allow = (response["response"] as? [String: Any])?["behavior"] as? String == "allow"
            // Only explicit 'Yes' / 'allow once' options can be approved. Never
            // select 'always', change permission mode, or type a queued user turn.
            let key = allow ? allowKey : denyKey
            try terminal.write(Data((key.map { $0 + "\r" } ?? "\u{1b}").utf8))
            permissionID = nil; allowKey = nil; denyKey = nil
        }
    }

    /// What the interactive CLI is given for one user message. A terminal cannot take image
    /// bytes, so each image is saved (0600) in the chat's attachments folder and named by path
    /// for Claude to read; the text follows.
    static func terminalText(_ message: [String: Any]?, attachments: URL) throws -> String {
        if let text = message?["content"] as? String { return text }
        let blocks = message?["content"] as? [[String: Any]] ?? []
        var lines: [String] = []
        for block in blocks where block["type"] as? String == "image" {
            guard let source = block["source"] as? [String: Any], let encoded = source["data"] as? String,
                  let data = Data(base64Encoded: encoded) else { continue }
            let ext = (source["media_type"] as? String).flatMap { $0.split(separator: "/").last.map(String.init) } ?? "png"
            try ChatAttachFiles.prepare(attachments)
            let file = attachments.appendingPathComponent("image-\(UUID().uuidString.prefix(8).lowercased()).\(ext == "jpeg" ? "jpg" : ext)")
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            lines.append("[Attached image. Read it at \(file.path)]")
        }
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        if !text.isEmpty { lines.append(text) }
        return lines.joined(separator: "\n")
    }

    func interrupt() throws {
        pending = []
        if usesTranscript && !active {
            events?.yield(.exited(130)); stop()
        } else if usesTranscript { try terminal.interrupt() } else { try fallback.interrupt() }
    }
    func stop() {
        deadline?.cancel(); deadline = nil; tailer?.cancel(); tailer = nil
        reader?.cancel(); reader = nil; terminal.stop(); fallback.stop()
        pending = []; permissionID = nil; permissionScreen = ""; allowKey = nil; denyKey = nil
        events?.finish(); events = nil
    }

    private func receiveTerminal(_ data: Data) {
        screen.append(data)
        if screen.count > 65_536 { screen = Data(screen.suffix(32_768)) }
        let text = Self.plainTerminal(screen)
        let lower = text.lowercased()
        if ClaudeUsageLimit.isLimit(lower) {
            deadline?.cancel(); deadline = nil
            events?.yield(.usageLimit); terminal.stop(); events?.finish()
            return
        }
        if !active {
            for (key, matches) in [
                ("theme", lower.contains("choose the text style") || lower.contains("select a theme")),
                ("security", (lower.contains("security notes") || lower.contains("safety check")) && lower.contains("enter to continue"))
            ] where matches && !setupAnswered.contains(key) {
                setupAnswered.insert(key); try? terminal.write(Data([13])); screen = Data()
            }
            if lower.contains("/remote-control is active"), let url = Self.remoteURL(text) {
                active = true; deadline?.cancel(); deadline = nil
                events?.yield(.session(session)); events?.yield(.remoteControl(url)); screen = Data()
                beginTailing()
                let waiting = pending; pending = []
                do { for data in waiting { try write(data) } } catch { events?.yield(.writeFailed) }
            } else if lower.contains("unknown option") || lower.contains("remote control is not available") ||
                        lower.contains("remote control is unavailable") || lower.contains("remote control is not enabled") {
                startFallback()
            }
            return
        }
        // Interactive permissions are terminal menus, not stdio control RPCs.
        // Recognize only explicit one-shot yes/no choices, and retain the entire
        // prompt for review. Unknown menus are interrupted rather than approved.
        if lower.contains("do you want to") || lower.contains("allow claude to") {
            guard text != permissionScreen else { return }
            let options = text.components(separatedBy: .newlines)
            func option(_ accepted: [String]) -> String? {
                for line in options {
                    let clean = line.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "❯›>")))
                    let parts = clean.components(separatedBy: ". ")
                    if parts.count == 2, let n = Int(parts[0]), (1...9).contains(n),
                       accepted.contains(parts[1].lowercased().trimmingCharacters(in: .whitespaces)) { return String(n) }
                }
                return nil
            }
            // Wait for the full menu, which may span arbitrary PTY reads.
            let deny = option(["no", "no, and tell claude what to do differently"])
            guard deny != nil || lower.contains("esc to cancel") else { return }
            cancelTerminalPermission()
            allowKey = option(["yes", "yes, allow once", "allow once"]); denyKey = deny
            permissionFileSize = ((try? FileManager.default.attributesOfItem(atPath: workspace.transcript(session: session).path)[.size]) as? NSNumber)?.uint64Value ?? 0
            permissionDecoder = ChatJSONLines()
            permissionScreen = text; screen = Data()
            let id = UUID().uuidString; permissionID = id
            if let line = try? ChatWire.line(["type": "control_request", "request_id": id,
                "request": ["subtype": "can_use_tool", "tool_name": "Claude Code", "can_allow_once": allowKey != nil, "input": ["prompt": text]]]) {
                events?.yield(.bytes(line))
            }
        }
    }

    private func cancelTerminalPermission() {
        guard let id = permissionID else { return }
        permissionID = nil; allowKey = nil; denyKey = nil
        if let line = try? ChatWire.line(["type": "control_cancel_request", "request_id": id]) { events?.yield(.bytes(line)) }
    }

    private func beginTailing() {
        var tail = ChatTranscriptTail(url: workspace.transcript(session: session))
        let id = session
        tailer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let oldOffset = tail.offset
                    let data = try tail.read()
                    if self.permissionID != nil, tail.offset > self.permissionFileSize {
                        let skip = Int(min(UInt64(data.count), self.permissionFileSize > oldOffset ? self.permissionFileSize - oldOffset : 0))
                        for object in try self.permissionDecoder.append(Data(data.dropFirst(skip))) {
                            let message = object["message"] as? [String: Any]
                            let blocks = message?["content"] as? [[String: Any]] ?? []
                            if object["subtype"] as? String == "turn_duration" || message?["stop_reason"] as? String == "end_turn" ||
                                blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
                                self.cancelTerminalPermission()
                            }
                        }
                    }
                    if !data.isEmpty { self.events?.yield(.transcript(data)) }
                    try await SafeSleep.sleep(nanoseconds: 40_000_000)
                } catch {
                    if !Task.isCancelled { self.events?.yield(.writeFailed) }
                    return
                }
                guard self.session == id else { return }
            }
        }
    }
    static func plainTerminal(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}\\][^\u{7}\u{1b}]*(?:\u{7}|\u{1b}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "\n")
    }
    static func remoteURL(_ text: String) -> URL? {
        let pattern = "https://claude\\.ai/code/session_[a-zA-Z0-9_-]+(?=\\s)"
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return URL(string: String(text[range]))
    }
}
