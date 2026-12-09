import Combine
import Darwin
import Foundation

/// Only a live Notification following this session's PreToolUse proves a prompt.
enum PermissionHookPrompt {
    /// UI waiting state and notification text alone cannot prove a stalled permission.
    static func awaitingPermission(_ evidence: SessionRecoveryEvidence) -> Bool {
        evidence.permissionPending && !evidence.turnEnded
            && !evidence.pendingTranscriptTools.isEmpty
    }

    static func matches(_ body: [String: Any], call: LiveSession.ToolCall?) -> Bool {
        guard let call, !call.tool.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let command = call.command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let message = (body["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if message.lowercased().contains("waiting for your input") { return false }
        let prefix = "Claude needs your permission to use "
        if message.hasPrefix(prefix) {
            let tool = String(message.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " .:!\n"))
            return tool == call.tool
        }
        return message.isEmpty && body["notification_type"] as? String == "permission_prompt"
    }
}

struct PermissionPrompt: Identifiable, Codable, Sendable, Equatable {
    var id: String
    var session: String
    var name: String
    var tool: String
    var command: String
    var project: String
    var input: Data
    var hosted: Bool
    var canAllowOnce: Bool? = nil
    var cliSession: String? = nil
    var state = "waiting"
    var at = Date()
    var resolvedAt: Date? = nil
    var account: String? = nil

    var shownCommand: String { String(command.prefix(200)) }
    // CLI rule syntax has metacharacters. Refuse persistence when it cannot
    // represent the exact displayed call; Allow once still works for every input.
    var exactRule: String? {
        guard hosted, canAllowOnce != false, !command.isEmpty, command.count <= 200,
              tool.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression) != nil,
              !command.contains(where: { "*?[]():\\\n\r".contains($0) }),
              ["Bash", "Read", "Write", "Edit"].contains(tool) else { return nil }
        let value = tool == "Bash" || !command.hasPrefix("/") ? command : "/" + command
        return "\(tool)(\(value))"
    }
}

/// The only production decision entry point is the native card's button action.
/// No transcript writes, composer sends, or model-supplied approval endpoint.
@MainActor
final class PermissionCenter: ObservableObject {
    static let shared = PermissionCenter()
    @Published private(set) var prompts: [PermissionPrompt] = []
    @Published private(set) var error: String?
    private let home: URL
    private let timeout: UInt64
    private var responses: [String: (Data) -> Void] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private struct PreTool {
        var call: LiveSession.ToolCall
        var at: Date
        var reported = false
    }
    private var preTools: [String: PreTool] = [:]
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: UInt64 = 600_000_000_000) {
        self.home = home; self.timeout = timeout
    }
    var pending: [PermissionPrompt] { prompts.filter { $0.state == "waiting" } }

    func installUISnapshot(_ value: [PermissionPrompt]) {
        precondition(UISnapshotMode.enabled)
        prompts = value
    }

    func request(_ data: Data) async -> Data {
        await withCheckedContinuation { continuation in
            enqueue(data) { continuation.resume(returning: $0) }
        }
    }

    /// Compatibility for a CLI's stdio control request: still a Pulsar card,
    /// with no permission entry in the chat and no automatic answer on result.
    @discardableResult
    func enqueue(_ data: Data, timeout override: UInt64? = nil, completion: @escaping (Data) -> Void) -> String? {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = body["session"] as? String, SessionLink.canOpen(session),
              let tool = body["tool_name"] as? String, !tool.isEmpty, tool.count <= 200,
              let input = body["input"] as? [String: Any],
              let encoded = try? JSONSerialization.data(withJSONObject: input),
              let project = body["cwd"] as? String, project.hasPrefix("/") else { completion(Self.denial("Invalid permission request")); return nil }
        let command = input["command"] as? String ?? input["file_path"] as? String ?? input["path"] as? String ?? input["prompt"] as? String ?? ""
        let requestedAccount = (body["account"] as? String).flatMap { ClaudeAccount($0)?.name }
        let known = LiveSessionStore.shared.title(sessionRef: session, fallback: body["name"] as? String)
        let observedPrompt = pending.first { !$0.hosted && $0.tool == tool && $0.command == command &&
            ($0.session == session || $0.cliSession == session || $0.session == "local_" + session) }
        let prompt = PermissionPrompt(id: observedPrompt?.id ?? UUID().uuidString, session: observedPrompt?.session ?? session,
            name: SessionTitle.plain(known ?? "Claude session"), tool: tool, command: command, project: project, input: encoded, hosted: true, canAllowOnce: body["can_allow_once"] as? Bool, cliSession: session, account: requestedAccount ?? observedPrompt?.account)
        // Upgrade the hook observation in place: one card and one waiting feed
        // line when a permission Notification arrives before the MCP call.
        prompts.removeAll { !$0.hosted && ($0.session == session || $0.cliSession == session || $0.session == "local_" + session) }
        responses[prompt.id] = completion
        prompts.append(prompt)
        if observedPrompt == nil { do { try feed(prompt, state: "waiting") } catch { self.error = "Couldn’t update Pulsar" } }
        let delay = override ?? timeout
        timers[prompt.id] = Task { [weak self] in
            do { try await SafeSleep.sleep(nanoseconds: delay) } catch { return }
            self?.finish(prompt.id, state: "timeout", by: "timeout")
        }
        return prompt.id
    }

    /// The CLI withdrew its control request or closed its pipe. Remove the
    /// card without inventing a decision or writing an answer into that pipe.
    func withdraw(_ id: String) {
        responses.removeValue(forKey: id)
        timers.removeValue(forKey: id)?.cancel()
        prompts.removeAll { $0.id == id && $0.state == "waiting" }
    }

    func unrepresentedCount(in snapshot: LiveSessionsSnapshot) -> Int {
        pending.filter { prompt in !snapshot.sessions.contains { row in
            row.state == .waiting_on_user && (row.id == prompt.session || row.cliSessionId == prompt.session)
        } }.count
    }

    enum Choice { case once, project, deny }
    func userClicked(_ id: String, choice: Choice) {
        guard let prompt = pending.first(where: { $0.id == id }), prompt.hosted else { return }
        guard choice == .deny || prompt.canAllowOnce != false else { return }
        if choice == .project {
            do { try persist(prompt) }
            catch { self.error = error.localizedDescription; return }
        }
        finish(id, state: choice == .deny ? "denied" : "allowed", by: "user-click")
    }
    private func finish(_ id: String, state: String, by: String) {
        guard let index = prompts.firstIndex(where: { $0.id == id && $0.state == "waiting" }), prompts[index].hosted else { return }
        let prompt = prompts[index]
        // An audit failure cannot grant a call.
        var outcome = state
        do { try feed(prompt, state: state, by: by) }
        catch { self.error = error.localizedDescription; outcome = "denied" }
        prompts[index].state = outcome
        prompts[index].resolvedAt = Date()
        timers.removeValue(forKey: id)?.cancel()
        var response: [String: Any] = ["behavior": outcome == "allowed" ? "allow" : "deny"]
        if outcome == "allowed" { response["updatedInput"] = (try? JSONSerialization.jsonObject(with: prompt.input)) ?? [:] }
        else { response["message"] = outcome == "timeout" ? "Permission request timed out" : "Denied by the user" }
        responses.removeValue(forKey: id)?((try? JSONSerialization.data(withJSONObject: response)) ?? Self.denial("Permission error"))
    }
    static func denial(_ message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["behavior": "deny", "message": message])) ?? Data()
    }

    /// Snapshots can enrich a live hook card, but never create audit events.
    /// In particular, startup transcript replay is not a permission request.
    func observe(_ snapshot: LiveSessionsSnapshot) {
        for index in prompts.indices where !prompts[index].hosted && prompts[index].state == "waiting" {
            let prompt = prompts[index]
            if let row = snapshot.sessions.first(where: { $0.id == prompt.session || $0.cliSessionId == prompt.cliSession }) {
                prompts[index].name = row.displayTitle
                prompts[index].session = row.openSessionId
                prompts[index].account = row.account ?? prompt.account
            }
        }
    }

    func observeHook(_ event: String, body: [String: Any], now: Date = Date()) {
        guard let session = body["session_id"] as? String, SessionLink.canOpen(session) else { return }
        if event == "PreToolUse" {
            clearObservation(session)
            let tool = body["tool_name"] as? String ?? ""
            let call = LiveSession.ToolCall(tool: tool, input: body["tool_input"] as? [String: Any] ?? [:])
            preTools[session] = PreTool(call: call, at: now)
            return
        }
        if ["PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "SessionStart", "Stop", "SessionEnd"].contains(event) {
            preTools[session] = nil
            clearObservation(session)
            return
        }
        guard event == "Notification", var pre = preTools[session], !pre.reported,
              SessionRecoveryEvidence.recent(pre.at, now: now, window: 3600),
              PermissionHookPrompt.matches(body, call: pre.call) else { return }
        let hosted = pending.first { $0.hosted && ($0.session == session || $0.cliSession == session) && $0.tool == pre.call.tool && $0.command == pre.call.command }
        let prompt = hosted ?? PermissionPrompt(id: UUID().uuidString, session: session,
            name: SessionTitle.plain(body["title"] as? String ?? "Claude session"),
            tool: pre.call.tool, command: pre.call.command ?? "", project: body["cwd"] as? String ?? "",
            input: Data(), hosted: false, cliSession: session, account: body["account"] as? String)
        do {
            try feed(prompt, state: "waiting")
            pre.reported = true; preTools[session] = pre
            if hosted == nil { prompts.append(prompt) }
        } catch { self.error = error.localizedDescription }
    }

    private func clearObservation(_ session: String) {
        // A completed tool proves the prompt went away, not that a user clicked.
        prompts.removeAll { !$0.hosted && ($0.session == session || $0.cliSession == session) }
    }

    private func feed(_ prompt: PermissionPrompt, state: String, by: String? = nil) throws {
        let directory = home.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("permission-feed.jsonl")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        var row = ["at": ISO8601DateFormatter().string(from: Date()),
            "session": prompt.session, "tool": prompt.tool, "command": prompt.command, "state": state]
        if state != "waiting", let by { row["by"] = by }
        var line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        line.append(10); try handle.write(contentsOf: line)
    }
    private func persist(_ prompt: PermissionPrompt) throws {
        guard let rule = prompt.exactRule else { throw CocoaError(.fileWriteInvalidFileName) }
        let project = URL(fileURLWithPath: prompt.project).standardizedFileURL.resolvingSymlinksInPath()
        let directory = project.appendingPathComponent(".claude")
        // Do not follow a settings symlink outside the project.
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("settings.local.json")
        guard file.resolvingSymlinksInPath().path == file.path else { throw CocoaError(.fileWriteNoPermission) }
        var settings: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            settings = object
        }
        if let value = settings["permissions"], !(value is [String: Any]) { throw CocoaError(.fileReadCorruptFile) }
        var permissions = settings["permissions"] as? [String: Any] ?? [:]
        if let value = permissions["allow"], !(value is [String]) { throw CocoaError(.fileReadCorruptFile) }
        var allow = permissions["allow"] as? [String] ?? []
        if !allow.contains(rule) { allow.append(rule) }
        permissions["allow"] = allow; settings["permissions"] = permissions
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }
}

/// Per-process config only. The stdio helper Claude calls before a tool runs.
enum PermissionBridge {
    static let tool = "mcp__pulsar_permissions__approve"
    /// The window-layout tools the same server offers the Pulsar seat (scripts/pulsar-layout.py).
    static let layoutTools = ["layout_get", "layout_apply", "layout_preset", "layout_save_view"].map { "mcp__pulsar_permissions__" + $0 }
    private static let script = "pulsar-permissions"

    /// The main Claude config folder: CLAUDE_CONFIG_DIR, unless it points at one of Orbit's
    /// per-account folders (Setup never installs the skill there), else ~/.claude.
    static func configDirectory(home: URL, environment: [String: String]) -> URL {
        if let path = environment["CLAUDE_CONFIG_DIR"], !path.isEmpty, !path.contains("/Pulsar/accounts/"),
           !path.hasSuffix("/Pulsar/accounts") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }

    /// The first executable copy: the one Set up Claude Code installed, else the one inside
    /// this app. Nil when neither exists.
    static func helper(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                       bundled: URL? = Bundle.main.resourceURL) -> URL? {
        let installed = configDirectory(home: home, environment: environment)
            .appendingPathComponent("skills/pulsar/scripts/" + script)
        let inApp = bundled?.appendingPathComponent("claude-integration/scripts/" + script)
        return [installed, inApp].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// No helper means no flags: a config naming a missing command makes Claude exit 1 at
    /// the first tool call, while without the flags Claude only denies that tool.
    /// `layoutTools` adds the window-layout tools; only the Pulsar seat asks for them.
    static func arguments(session: String, name: String, cwd: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          environment: [String: String] = ProcessInfo.processInfo.environment,
                          bundled: URL? = Bundle.main.resourceURL, layoutTools: Bool = false) -> [String] {
        guard let helper = helper(home: home, environment: environment, bundled: bundled) else { return [] }
        var server: [String: Any] = ["command": helper.path, "args": ["--session", session, "--name", name, "--cwd", cwd.path]]
        // An environment switch, not a flag: an older installed helper ignores it instead of failing to start.
        if layoutTools { server["env"] = ["PULSAR_LAYOUT_TOOLS": "1"] }
        let config: [String: Any] = ["mcpServers": ["pulsar_permissions": server]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) else { return [] }
        return ["--permission-prompt-tool", tool, "--mcp-config", String(decoding: data, as: UTF8.self)]
    }
}
