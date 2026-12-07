import Foundation
import Darwin

/// The chat module owns an interactive foreground CLI, independent of the session launcher.
enum ChatTransportEvent: Sendable {
    case bytes(Data)
    case exited(Int32)
    case writeFailed
    case remoteControl(URL)
    case session(String)
    case fallback
    case transcript(Data)
    case usageLimit
    /// The CLI's own reason for a failed exit, sent just before `.exited`. Shown to the
    /// user in the chat only; never logged, since diagnostics can name the account.
    case failed(String)
}

@MainActor
protocol ChatTransport: AnyObject {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent>
    func write(_ data: Data) throws
    func interrupt() throws
    func stop()
}

@MainActor
final class ChatProcessTransport: ChatTransport {
    private let environment: [String: String]
    init(environment: [String: String] = ChatEnvironment.clean()) { self.environment = environment }
    private var process: Process?
    private var input: FileHandle?
    private let writes = DispatchQueue(label: "com.pulsar.chat.stdin", qos: .userInitiated)
    private var events: AsyncStream<ChatTransportEvent>.Continuation?

    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        stop()
        let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = cwd
        child.environment = environment
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        try child.run()
        process = child; input = stdin.fileHandleForWriting; events = continuation
        // Read pipes off the main thread. Preserve byte order and drain stdout before exit.
        let diagnostics = ChatDiagnostics()
        let drained = DispatchGroup()
        drained.enter()
        DispatchQueue.global(qos: .utility).async {
            // Never mix diagnostics (which can contain account details) into protocol or logs.
            // The tail is kept only to tell the user why Claude stopped.
            Self.readChunks(stderr.fileHandleForReading) { diagnostics.append($0) }
            try? stderr.fileHandleForReading.close()
            drained.leave()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            Self.readChunks(stdout.fileHandleForReading) { continuation.yield(.bytes($0)) }
            child.waitUntilExit()
            _ = drained.wait(timeout: .now() + 1)
            if child.terminationStatus != 0, let reason = diagnostics.reason { continuation.yield(.failed(reason)) }
            continuation.yield(.exited(child.terminationStatus)); continuation.finish()
            try? stdout.fileHandleForReading.close()
        }
        return stream
    }

    /// Foundation's bounded FileHandle reads can fill the requested size before returning.
    /// POSIX pipe reads return as soon as bytes arrive, even while stdin remains open.
    nonisolated private static func readChunks(_ handle: FileHandle, receive: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 { receive(Data(buffer.prefix(count))) }
            else if count < 0 && errno == EINTR { continue }
            else { return }
        }
    }

    func write(_ data: Data) throws {
        guard let input, process?.isRunning == true else { throw CocoaError(.fileWriteUnknown) }
        let events = events
        // Large prompts and tool inputs must never block the main thread on a full pipe.
        writes.async {
            do { try input.write(contentsOf: data) }
            catch { events?.yield(.writeFailed) }
        }
    }

    func interrupt() throws {
        try write(ChatWire.line(["type": "control_request", "request_id": UUID().uuidString,
                                 "request": ["subtype": "interrupt"]]))
    }

    func stop() {
        try? input?.close(); input = nil; events = nil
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

/// The CLI's stderr, kept only to tell the user why Claude stopped. The first KB is kept
/// as well as the last few, because an error line can be followed by a long tool list.
final class ChatDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var head = Data()
    private var tail = Data()
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if head.count < 1_024 { head.append(data.prefix(1_024 - head.count)) }
        tail.append(data)
        if tail.count > 4_096 { tail = Data(tail.suffix(4_096)) }
    }
    /// The first line that starts with "Error", else the last non-empty line; at most 200 characters.
    var reason: String? {
        lock.lock(); defer { lock.unlock() }
        func lines(_ data: Data) -> [String] {
            String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let line = (lines(head) + lines(tail)).first { $0.lowercased().hasPrefix("error") } ?? lines(tail).last
        return line.map { String($0.prefix(200)) }
    }
}

enum ChatWire {
    static func arguments(resume: String?, session: String = UUID().uuidString, cwd: URL = FileManager.default.homeDirectoryForCurrentUser, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-mode", "default"]
        args += permissionArguments(session: resume ?? session, cwd: cwd, home: home)
        if let resume { args += ["--resume", resume] }
        else { args += ["--session-id", session] }
        return args
    }
    /// The permission helper Claude calls before a tool runs. Prefer the copy that
    /// Set up Claude Code installs; when it is missing, use the copy inside this app.
    /// Without either, Claude exits 1 at the first tool that needs permission.
    static func permissionArguments(session: String, cwd: URL, home: URL, bundled: URL? = Bundle.main.resourceURL) -> [String] {
        let installed = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions")
        let inApp = bundled?.appendingPathComponent("claude-integration/scripts/pulsar-permissions")
        let fm = FileManager.default
        guard !fm.isExecutableFile(atPath: installed.path), let inApp, fm.isExecutableFile(atPath: inApp.path) else {
            return PermissionBridge.arguments(session: session, name: "Orchestrator", cwd: cwd, home: home)
        }
        let config: [String: Any] = ["mcpServers": ["pulsar_permissions": ["command": inApp.path,
            "args": ["--session", session, "--name", "Orchestrator", "--cwd", cwd.path]]]]
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        return ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config", json]
    }
    static func line(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(10); return data
    }
    static func user(_ text: String) throws -> Data {
        try line(["type": "user", "message": ["role": "user", "content": text], "parent_tool_use_id": NSNull()])
    }
    static func permission(id: String, allow: Bool, input: Data) throws -> Data {
        var answer: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if allow { answer["updatedInput"] = try JSONSerialization.jsonObject(with: input) }
        else { answer["message"] = "Denied by the user or permission timeout." }
        return try line(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": answer]])
    }
}

/// Frame bytes before decoding UTF-8: a token or code point may span arbitrary pipe reads.
struct ChatJSONLines {
    private var buffer = Data()
    mutating func append(_ data: Data) throws -> [[String: Any]] {
        buffer.append(data)
        guard buffer.count <= 4_194_304 else { throw CocoaError(.fileReadTooLarge) }
        var result: [[String: Any]] = []
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]; buffer.removeSubrange(...end)
            if line.allSatisfy({ $0 == 13 || $0 == 32 || $0 == 9 }) { continue }
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            result.append(object)
        }
        return result
    }
    var hasRemainder: Bool { !buffer.isEmpty }
}
