import Darwin
import Foundation

/// The OpenAI Codex CLI behind the provider-neutral `ChatProvider` boundary.
///
/// Each turn is one `codex exec --json` process. The first turn starts a Codex thread and
/// reports its id; later turns run `codex exec resume <thread>` against the same rollout, so
/// the conversation survives an app restart. Everything that knows Codex's JSONL events or
/// its thread ids lives in this file; history and storage see `providerState` only.
///
/// `codex exec` cannot route approval requests to a person: it rejects them. The provider
/// therefore never emits `.permissionRequested`. It passes `approval_policy="never"` with an
/// explicit sandbox instead, so a command the sandbox forbids fails inside Codex rather than
/// waiting on a prompt nobody can answer. The default sandbox is read-only.
@MainActor
final class CodexExecProvider: ChatProvider {
    static let id = "codex-exec"
    /// The Codex thread id, in `ChatConversationRecord.providerState`.
    static let threadKey = "codex.thread"

    /// Codex's own sandbox modes, passed as `-c sandbox_mode=...` so that `exec resume`
    /// (which has no `--sandbox` flag) gets the same policy as `exec`.
    enum Sandbox: String, CaseIterable, Sendable {
        case readOnly = "read-only"
        case workspaceWrite = "workspace-write"
    }

    let providerID = CodexExecProvider.id
    let displayName = "Codex"
    var sandbox: Sandbox = .readOnly
    var capabilities: ChatProviderCapabilities { .codexExec }

    private let resolve: () -> URL?
    private let cwd: URL
    private let process: any CodexExecRunning
    private var decoder = ChatJSONLines()
    private var mapper = CodexExecMapper()
    private var reader: Task<Void, Never>?
    private var events: AsyncStream<ChatProviderEvent>.Continuation?
    private var generation = UUID()
    private var imageFolder: URL?
    private var exitReason: String?
    private var interrupted = false

    init(process: any CodexExecRunning = CodexExecProcess(),
         cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
         resolve: @escaping () -> URL? = { CodexExecProvider.locate() }) {
        self.process = process; self.cwd = cwd; self.resolve = resolve
    }

    // MARK: Resume state (the only place that knows the key)

    nonisolated static func resumeState(thread: String?) -> [String: String] {
        guard let thread, !thread.isEmpty else { return [:] }
        return [threadKey: thread]
    }
    nonisolated static func thread(from state: [String: String]) -> String? {
        state[threadKey].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The full argument list for one turn. Options come first and positionals after `--`, so
    /// a prompt that starts with a dash is never read as a flag and `-i` cannot swallow it.
    nonisolated static func arguments(prompt: String, thread: String?, model: String?, effort: String?,
                                      sandbox: Sandbox, images: [String]) -> [String] {
        var args = ["exec"]
        if thread != nil { args.append("resume") }
        args += ["--json", "--skip-git-repo-check",
                 "-c", "sandbox_mode=\"\(sandbox.rawValue)\"",
                 "-c", "approval_policy=\"never\""]
        if let model, !model.isEmpty { args += ["-m", model] }
        if let effort, !effort.isEmpty { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        for image in images { args += ["-i", image] }
        args.append("--")
        if let thread { args.append(thread) }
        args.append(prompt)
        return args
    }

    /// The Codex CLI, wherever a GUI app can find it: PATH, then the usual install folders.
    nonisolated static func locate(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                   path: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> URL? {
        var candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0)).appendingPathComponent("codex")
        }
        candidates += [home.appendingPathComponent(".local/bin/codex"),
                       URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
                       URL(fileURLWithPath: "/usr/local/bin/codex"),
                       URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    // MARK: ChatProvider

    func send(_ message: ChatOutgoingMessage, resume: [String: String]) throws -> AsyncStream<ChatProviderEvent> {
        guard let executable = resolve() else { throw ChatProviderError("Install the Codex CLI, then run codex login.") }
        stop()
        let images = try writeImages(message.attachments)
        let args = Self.arguments(prompt: message.text, thread: Self.thread(from: resume), model: message.model,
                                  effort: message.effort, sandbox: sandbox, images: images)
        let (stream, continuation) = AsyncStream<ChatProviderEvent>.makeStream()
        events = continuation
        decoder = ChatJSONLines(); mapper = CodexExecMapper(); exitReason = nil; interrupted = false
        let output: AsyncStream<ChatTransportEvent>
        do { output = try process.start(executable: executable, arguments: args, cwd: cwd) }
        catch { events = nil; continuation.finish(); throw ChatProviderError("Couldn’t start Codex.") }
        let token = generation
        reader = Task { [weak self] in
            for await event in output {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.handle(event)
            }
        }
        return stream
    }

    /// SIGINT ends the turn; the thread keeps everything up to it, so the next send resumes.
    func interrupt() throws { try process.interrupt(); interrupted = true }

    /// Codex exec never asks; there is nothing to answer.
    func answerPermission(id: String, allow: Bool) {}

    func stop() {
        process.stop(); reader?.cancel(); reader = nil
        generation = UUID()
        events?.finish(); events = nil
        if let imageFolder { try? FileManager.default.removeItem(at: imageFolder) }
        imageFolder = nil
    }

    // MARK: Stream

    private func handle(_ event: ChatTransportEvent) {
        switch event {
        case .bytes(let data):
            do { for object in try decoder.append(data) { for mapped in mapper.map(object) { emit(mapped) } } }
            catch { finish(.failed("Codex sent an invalid or oversized stream. Try again.")); stop() }
        case .failed(let reason): exitReason = reason
        case .exited(let code):
            if code == 0 || interrupted {
                // A tool cut short by Stop gets a closing event, so its card doesn't spin.
                if interrupted { for id in mapper.openTools() { emit(.toolFailed(id: id, detail: "Stopped")) } }
                finish(mapper.finished ? nil : .turnFinished)
            }
            else { finish(.failed(exitReason ?? "Codex exited (\(code)). Send again to retry.")) }
        case .writeFailed: finish(.failed("Codex I/O failed. Send again to retry.")); stop()
        case .session, .usageLimit, .remoteControl, .fallback, .transcript: break
        }
    }

    private func emit(_ event: ChatProviderEvent) {
        switch event {
        case .turnFinished, .failed: finish(event)
        default: events?.yield(event)
        }
    }
    private func finish(_ event: ChatProviderEvent?) {
        if let event { events?.yield(event) }
        events?.finish(); events = nil
    }

    /// Codex takes images as file paths. Copies live in a private temporary folder for the turn.
    private func writeImages(_ attachments: [ChatAttachment]) throws -> [String] {
        let images = attachments.filter { CodexExecMapper.imageTypes.contains($0.mediaType) }
        guard !images.isEmpty else { return [] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        imageFolder = folder
        return try images.enumerated().map { index, image in
            let ext = image.mediaType.split(separator: "/").last.map(String.init) ?? "png"
            let file = folder.appendingPathComponent("image-\(index).\(ext == "jpeg" ? "jpg" : ext)")
            try image.data.write(to: file, options: .atomic)
            return file.path
        }
    }
}

extension ChatProviderCapabilities {
    /// The Codex CLI in exec mode: images by path, resume by thread id, no branching and no
    /// permission prompts (exec rejects approval requests). Models come from Codex's own
    /// config, so the picker is hidden; effort maps to `model_reasoning_effort`.
    static let codexExec = ChatProviderCapabilities(
        imageTypes: CodexExecMapper.imageTypes, fileTypes: [], models: [],
        efforts: ["low", "medium", "high", "xhigh"],
        canInterrupt: true, canResume: true, canBranch: false, runsTools: true)
}

/// Maps `codex exec --json` events to provider events. Pure and synchronous, so tests feed
/// it lines captured from the real CLI.
///
/// Observed with codex-cli 0.174.0-alpha.17: `thread.started` (thread_id), `turn.started`,
/// `item.started` / `item.completed` with item types `agent_message`, `command_execution`,
/// `error` (a warning, not fatal), then `turn.completed`, or `error` and `turn.failed`.
struct CodexExecMapper {
    static let imageTypes = ["image/png", "image/jpeg", "image/gif", "image/webp"]
    private var started: Set<String> = []
    private var done: Set<String> = []
    private(set) var finished = false

    /// Tools that started and never completed, oldest first by id.
    mutating func openTools() -> [String] {
        let open = started.subtracting(done).sorted()
        done.formUnion(open)
        return open
    }

    mutating func map(_ object: [String: Any]) -> [ChatProviderEvent] {
        guard !finished else { return [] }
        switch object["type"] as? String {
        case "thread.started":
            guard let thread = object["thread_id"] as? String else { return [] }
            return [.resumeState(CodexExecProvider.resumeState(thread: thread))]
        case "turn.started": return [.activity("Thinking")]
        case "item.started", "item.updated":
            guard let item = object["item"] as? [String: Any], let id = item["id"] as? String else { return [] }
            return toolStarted(id: id, item: item)
        case "item.completed":
            guard let item = object["item"] as? [String: Any], let id = item["id"] as? String else { return [] }
            switch item["type"] as? String {
            case "agent_message":
                guard let text = item["text"] as? String, !text.isEmpty else { return [] }
                return [.textDelta(text + "\n\n")]
            case "reasoning": return [.activity("Thinking")]
            case "error": return []
            default:
                var out = toolStarted(id: id, item: item)
                guard done.insert(id).inserted, Self.toolSummary(item) != nil else { return out }
                out.append(Self.toolFailed(item) ? .toolFailed(id: id, detail: Self.toolDetail(item))
                                                 : .toolFinished(id: id, detail: Self.toolDetail(item)))
                return out
            }
        case "turn.completed":
            finished = true
            return [.turnFinished]
        case "turn.failed":
            finished = true
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return [.failed(Self.safe(message) ?? "Codex ended the turn with an error.")]
        default: return []
        }
    }

    private mutating func toolStarted(id: String, item: [String: Any]) -> [ChatProviderEvent] {
        guard let summary = Self.toolSummary(item), started.insert(id).inserted else { return [] }
        return [.toolStarted(id: id, summary: summary)]
    }

    /// "<Tool>: <what>", the shape the chat's tool cards read their icon and wording from.
    static func toolSummary(_ item: [String: Any]) -> String? {
        func line(_ value: String?) -> String? {
            let text = (value ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : String(text.prefix(120))
        }
        switch item["type"] as? String {
        case "command_execution": return "Bash: " + (line(item["command"] as? String) ?? "a command")
        case "file_change":
            let paths = (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
            return "Edit: " + (line(paths.joined(separator: ", ")) ?? "files")
        case "mcp_tool_call":
            let name = [item["server"] as? String, item["tool"] as? String].compactMap { $0 }.joined(separator: ".")
            return "MCP: " + (line(name) ?? "a tool")
        case "web_search": return "WebSearch: " + (line(item["query"] as? String) ?? "the web")
        default: return nil
        }
    }

    static func toolFailed(_ item: [String: Any]) -> Bool {
        if let code = item["exit_code"] as? Int, code != 0 { return true }
        return item["status"] as? String == "failed"
    }

    static func toolDetail(_ item: [String: Any]) -> String {
        let output = String(((item["aggregated_output"] as? String) ?? "").prefix(2_000))
        if let code = item["exit_code"] as? Int, code != 0 { return "exit \(code)" + (output.isEmpty ? "" : "\n" + output) }
        if toolFailed(item) {
            let error = ((item["error"] as? [String: Any])?["message"] as? String) ?? (item["error"] as? String)
            return output.isEmpty ? (safe(error) ?? "failed") : output
        }
        return output
    }

    /// A one-line message, at most 200 characters.
    static func safe(_ message: String?) -> String? {
        guard let line = message?.split(whereSeparator: \.isNewline).first else { return nil }
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(200))
    }
}

/// Runs one Codex process. Injected so tests replay captured output without the CLI.
@MainActor
protocol CodexExecRunning: AnyObject {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent>
    func interrupt() throws
    func stop()
}

/// The real process. Stdin is closed: `codex exec` otherwise waits to append piped input to
/// the prompt. Stderr is read only for a line that starts with "Error", which becomes the
/// failure text; the rest (approval notices, config warnings) is dropped.
@MainActor
final class CodexExecProcess: CodexExecRunning {
    private var process: Process?
    private let environment: [String: String]
    nonisolated init(environment: [String: String] = ChatEnvironment.clean()) { self.environment = environment }

    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        stop()
        let child = Process(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = cwd
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = stdout; child.standardError = stderr
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        try child.run()
        process = child
        let errors = CodexStderr()
        let drained = DispatchGroup()
        drained.enter()
        DispatchQueue.global(qos: .utility).async {
            errors.append(stderr.fileHandleForReading.readDataToEndOfFile())
            drained.leave()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = stdout.fileHandleForReading
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                continuation.yield(.bytes(data))
            }
            child.waitUntilExit()
            _ = drained.wait(timeout: .now() + 1)
            if child.terminationStatus != 0, let reason = errors.reason { continuation.yield(.failed(reason)) }
            continuation.yield(.exited(child.terminationStatus)); continuation.finish()
        }
        return stream
    }

    func interrupt() throws {
        guard let process, process.isRunning else { throw CocoaError(.fileWriteUnknown) }
        Darwin.kill(process.processIdentifier, SIGINT)
    }

    func stop() {
        guard let child = process else { return }
        process = nil
        if child.isRunning {
            child.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
            }
        }
    }
}

/// Codex's stderr, kept only to find the line that says why it stopped.
final class CodexStderr: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk.prefix(65_536)); lock.unlock() }
    var reason: String? {
        lock.lock(); defer { lock.unlock() }
        let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("Error") }
        return CodexExecMapper.safe(line)
    }
}
