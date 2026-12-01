import Foundation
import Darwin

/// Only the process's own argv/environment are evidence. Never walk shell ancestry.
struct SessionProcess: Equatable, Sendable {
    enum Kind: String, Sendable { case claude, codex }
    var pid: Int
    var kind: Kind
    var sessionID: String?
    var name: String?
    var headless: Bool
    var workerID: String?
    var transcriptPaths: [String] = []
    var hasExplicitIdentity = false
    var sessionTitle: String?
    var fallbackID: String { "cli-\(kind.rawValue)-\(pid)" }

    static func parse(pid: Int, arguments: [String], environment: [String: String] = [:]) -> SessionProcess? {
        guard let executable = arguments.first else { return nil }
        let basename = URL(fileURLWithPath: executable).lastPathComponent
        guard let kind = Kind(rawValue: basename) else { return nil }
        // Authentication/version probes and persistent services do not run work sessions.
        let command = arguments.dropFirst().first ?? ""
        if ["--help", "-h", "--version", "-v"].contains(command) { return nil }
        if kind == .claude, ["auth", "doctor", "install", "update", "mcp", "plugin"].contains(command) { return nil }
        if kind == .codex, ["app-server", "mcp-server", "login", "logout"].contains(command) { return nil }
        func flag(_ names: [String]) -> String? {
            for (index, argument) in arguments.enumerated() {
                if names.contains(argument), arguments.indices.contains(index + 1), !arguments[index + 1].hasPrefix("-") { return arguments[index + 1] }
                for name in names where argument.hasPrefix(name + "=") { return String(argument.dropFirst(name.count + 1)) }
            }
            return nil
        }
        let resume = arguments.firstIndex(of: "resume").flatMap { index in
            arguments.indices.contains(index + 1) && !arguments[index + 1].hasPrefix("-") ? arguments[index + 1] : nil
        }
        let explicit = flag(["--session-id", "--resume", "-r"]) ?? (kind == .codex ? resume : nil)
        let inherited = environment["CLAUDE_CODE_SESSION_ID"] ?? environment["CLAUDE_CODE_HOST_SESSION_ID"]
        // A new print/background child may inherit the calling session's env. Its
        // own explicit id or open transcript wins; otherwise keep a separate PID card.
        let newChild = arguments.contains("-p") || arguments.contains("--print") || arguments.contains("--bg") || arguments.contains("--desktop")
        let ref = explicit ?? (kind == .claude && !newChild ? inherited : nil)
        let name = flag(["--name"]) ?? environment["PULSAR_CODEX_NAME"]?.replacingOccurrences(of: "_", with: " ")
        return SessionProcess(pid: pid, kind: kind, sessionID: ref, name: name,
            headless: !arguments.contains("--desktop"), workerID: environment["PULSAR_CODEX_WORKER_ID"], hasExplicitIdentity: explicit != nil)
    }
    /// Claude's per-PID registry ties generated IDs to their real process. Match
    /// the process start as well as PID so a leftover record cannot survive PID reuse.
    func applyingRegistry(_ raw: [String: Any], processStart: String) -> SessionProcess {
        func normalized(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard kind == .claude, (raw["pid"] as? NSNumber)?.intValue == pid,
              let start = raw["procStart"] as? String, !processStart.isEmpty,
              normalized(start) == normalized(processStart),
              let ref = raw["sessionId"] as? String, SessionLink.canOpen(ref) else { return self }
        var result = self
        if !hasExplicitIdentity { result.sessionID = ref }
        if let title = raw["name"] as? String, SessionTitle.isMeaningful(title) { result.sessionTitle = SessionTitle.plain(title) }
        return result
    }

}

actor SessionProcessProbe {
    static let shared = SessionProcessProbe()
    private var lastScan = Date.distantPast
    private var cached: [SessionProcess] = []
    private var recoveryTable: [RecoveryProcess] = []
    private(set) var readError: String?

    /// KERN_PROCARGS2 preserves argument boundaries (including multiword --name).
    /// Environment values are transient; retain only fields used for identity.
    private static func arguments(pid: Int32) -> ([String], [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 4_194_304 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 65_536 else { return nil }
        var cursor = 4
        func next() -> String {
            let start = cursor
            while cursor < size && bytes[cursor] != 0 { cursor += 1 }
            let result = String(decoding: bytes[start..<cursor], as: UTF8.self)
            if cursor < size { cursor += 1 }
            return result
        }
        _ = next() // executable path, then NUL padding
        while cursor < size && bytes[cursor] == 0 { cursor += 1 }
        var argv: [String] = []
        for _ in 0..<argc where cursor < size { argv.append(next()) }
        let allowed: Set<String> = ["CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_HOST_SESSION_ID", "PULSAR_CODEX_WORKER_ID", "PULSAR_CODEX_NAME"]
        var environment: [String: String] = [:]
        while cursor < size {
            let pair = next().split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2, allowed.contains(pair[0]) { environment[pair[0]] = pair[1] }
        }
        return (argv, environment)
    }

    static func cpuSeconds(_ text: String) -> Double {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
    func recoveryProcesses(fresh: Bool = false) -> [RecoveryProcess] { if fresh { lastScan = .distantPast }; _ = processes(); return readError == nil ? recoveryTable : [] }
    func interruptRecoveryProcess(_ process: RecoveryProcess) -> Bool {
        let raw = CodexProbe.output("/bin/ps", ["-p", String(process.pid), "-o", "lstart="])
        let identity = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard process.pid > 1, identity == process.identity else { return false }
        return Darwin.kill(Int32(process.pid), SIGINT) == 0
    }
    func terminateRecoveryProcess(_ process: RecoveryProcess) -> Bool {
        // Bypass cache for PID-reuse protection immediately before signalling.
        let raw = CodexProbe.output("/bin/ps", ["-p", String(process.pid), "-o", "lstart="])
        let identity = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard process.pid > 1, identity == process.identity else { return false }
        return Darwin.kill(Int32(process.pid), SIGKILL) == 0
    }

    func processes() -> [SessionProcess] {
        guard Date().timeIntervalSince(lastScan) >= 2 else { return cached }
        let listing = CodexProbe.output("/bin/ps", ["-ww", "-axo", "pid=,ppid=,time=,lstart=,comm=,args="])
        readError = listing.isEmpty ? "Process discovery unavailable: ps could not be read." : nil
        // Keep the whole process table from the same scan for per-session CPU/ancestry.
        // An unreadable table must retain its previous sample, never imply an exit.
        guard !listing.isEmpty else { return cached }
        var telemetry: [RecoveryProcess] = []
        cached = listing.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 9, whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count == 10, let pid = Int(fields[0]), let parent = Int(fields[1]) else { return nil }
            telemetry.append(RecoveryProcess(pid: pid, parent: parent, identity: fields[3...7].joined(separator: " "), cpu: Self.cpuSeconds(fields[2])))
            let fallback = fields[9].split(whereSeparator: \.isWhitespace).map(String.init)
            let names = [fields[8], fallback.first ?? ""].map { URL(fileURLWithPath: $0).lastPathComponent }
            guard let kind = names.first(where: { ["claude", "codex"].contains($0) }) else { return nil }
            let own = Self.arguments(pid: Int32(pid))
            var argv = own?.0 ?? fallback
            // Native Claude builds may use a versioned binary path as argv[0].
            if !argv.isEmpty { argv[0] = kind }
            guard var process = SessionProcess.parse(pid: pid, arguments: argv, environment: own?.1 ?? [:]) else { return nil }
            if process.kind == .claude {
                let registry = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions/\(pid).json")
                if let data = try? Data(contentsOf: registry), data.count < 65_536,
                   let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    process = process.applyingRegistry(raw, processStart: fields[3...7].joined(separator: " "))
                }
            }
            // Only unresolved Claude processes need open-file evidence; no cwd guessing.
            if process.kind == .claude, process.sessionID == nil {
                let files = CodexProbe.output("/usr/sbin/lsof", ["-a", "-p", String(pid), "-Fn"])
                process.transcriptPaths = files.split(separator: "\n").filter { $0.hasPrefix("n/") && $0.hasSuffix(".jsonl") && $0.contains("/.claude/projects/") && !$0.contains("/subagents/") && !$0.contains("/tool-results/") }.map { String($0.dropFirst()) }
                if process.transcriptPaths.count == 1 {
                    process.sessionID = URL(fileURLWithPath: process.transcriptPaths[0]).deletingPathExtension().lastPathComponent
                }
            }
            return process
        }
        recoveryTable = telemetry
        lastScan = Date()
        return cached
    }
}
