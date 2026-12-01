import Combine
import Darwin
import Foundation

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
    private var observed: Set<String> = []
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
        if observedPrompt == nil {
            do { try feed(prompt, state: "waiting", by: "user-click") }
            catch { self.error = error.localizedDescription; completion(Self.denial("Permission feed unavailable")); return nil }
        }
        // Upgrade the hook observation in place: one card and one waiting feed
        // line when PermissionRequest arrives immediately before the MCP call.
        prompts.removeAll { !$0.hosted && ($0.session == session || $0.cliSession == session || $0.session == "local_" + session) }
        responses[prompt.id] = completion
        prompts.append(prompt)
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

    /// Desktop/hook waits are observations only: their answers stay in the host.
    func observe(_ snapshot: LiveSessionsSnapshot) {
        let rows = snapshot.sessions.filter { $0.state == .waiting_on_user && $0.hasPendingAttention }
        var active: Set<String> = []
        for row in rows {
            let session = row.cliSessionId ?? row.id
            guard !prompts.contains(where: { prompt in
                prompt.hosted && (prompt.session == session || prompt.session == row.id || prompt.cliSession == session) &&
                    (prompt.state == "waiting" || (prompt.resolvedAt.map { row.lastActivityAt <= $0 } ?? false))
            }) else { continue }
            let key = "observed:" + row.id
            active.insert(key)
            if observed.contains(key) {
                if let index = prompts.firstIndex(where: { $0.id == key && $0.state == "waiting" }) {
                    prompts[index].name = row.displayTitle
                    prompts[index].tool = row.pendingToolCall?.tool ?? row.tool ?? "Permission"
                    prompts[index].command = row.pendingToolCall?.command ?? ""
                }
                continue
            }
            let prompt = PermissionPrompt(id: key, session: row.openSessionId, name: row.displayTitle,
                tool: row.pendingToolCall?.tool ?? row.tool ?? "Permission", command: row.pendingToolCall?.command ?? "",
                project: "", input: Data(), hosted: false, cliSession: row.cliSessionId, account: row.account ?? ClaudeAccount.default.name)
            prompts.removeAll { $0.id == key }
            prompts.append(prompt); observed.insert(key)
            do { try feed(prompt, state: "waiting", by: "user-click") } catch { self.error = error.localizedDescription }
        }
        // An observation disappearing is not proof of Allow or Deny. Never invent
        // an outcome or answer a desktop prompt; simply remove the stale card.
        for key in observed.subtracting(active) { prompts.removeAll { $0.id == key && !$0.hosted }; observed.remove(key) }
    }

    func observeHook(_ event: String, body: [String: Any]) {
        guard event == "PostToolUse", let session = body["session_id"] as? String,
              let index = prompts.firstIndex(where: { !$0.hosted && $0.state == "waiting" &&
                  ($0.session == session || $0.session == "local_" + session || $0.cliSession == session) }) else { return }
        let state = "allowed"
        do { try feed(prompts[index], state: state, by: "user-click") }
        catch { self.error = error.localizedDescription }
        prompts[index].state = state
    }

    private func feed(_ prompt: PermissionPrompt, state: String, by: String) throws {
        let directory = home.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("permission-feed.jsonl")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw CocoaError(.fileWriteNoPermission) }
        var line = try JSONSerialization.data(withJSONObject: ["at": ISO8601DateFormatter().string(from: Date()),
            "session": prompt.session, "tool": prompt.tool, "command": prompt.command, "state": state, "by": by], options: [.sortedKeys])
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

/// Per-process config only. Setup installs this stdio server beside the skill.
enum PermissionBridge {
    static func arguments(session: String, name: String, cwd: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let script = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions")
        let config: [String: Any] = ["mcpServers": ["pulsar_permissions": ["command": script.path,
            "args": ["--session", session, "--name", name, "--cwd", cwd.path]]]]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]), as: UTF8.self)
        return ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config", json]
    }
}
