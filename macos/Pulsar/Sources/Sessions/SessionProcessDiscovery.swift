import Foundation
import Darwin

/// Identity comes from argv/environment; process ancestry only attaches external workers.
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
    var seat: String? = nil
    var remoteControl = false
    var sessionTitle: String?
    var ownerPID: Int? = nil
    var prompt: String? = nil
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
        let prompt = kind == .codex ? (Self.codexPrompt(arguments) ?? (arguments.contains("review") ? "Review changes" : nil)) : nil
        var parsed = SessionProcess(pid: pid, kind: kind, sessionID: ref, name: name,
            headless: !arguments.contains("--desktop"), workerID: environment["PULSAR_CODEX_WORKER_ID"], hasExplicitIdentity: explicit != nil, seat: environment["PULSAR_SEAT"],
            remoteControl: arguments.contains(where: { $0 == "--remote-control" || $0.hasPrefix("--remote-control=") || $0 == "--rc" || $0 == "remote-control" || $0 == "rc" }))
        parsed.prompt = prompt
        return parsed
    }
    static func codexPrompt(_ arguments: [String]) -> String? {
        let values: Set<String> = ["-m", "--model", "-C", "--cd", "-c", "--config", "-s", "--sandbox", "-a", "--ask-for-approval", "--output-last-message", "-o", "--image", "-i", "--profile", "-p", "--color"]
        var skip = false, positional: [String] = []
        for argument in arguments.dropFirst() {
            if skip { skip = false; continue }
            if values.contains(argument) { skip = true; continue }
            if argument.hasPrefix("-") || ["exec", "e", "resume", "review"].contains(argument) { continue }
            positional.append(argument)
        }
        return positional.last.map { String(($0.split(separator: "\n").first ?? "").prefix(160)) }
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
        let allowed: Set<String> = ["CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_HOST_SESSION_ID", "PULSAR_CODEX_WORKER_ID", "PULSAR_CODEX_NAME", "PULSAR_SEAT"]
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
    func recoveryOwners() -> [SessionProcess]? { lastScan = .distantPast; let rows = processes(); return readError == nil ? rows : nil }
    func recoveryProcesses(fresh: Bool = false) -> [RecoveryProcess] { if fresh { lastScan = .distantPast }; _ = processes(); return readError == nil ? recoveryTable : [] }
    func interruptRecoveryProcess(_ process: RecoveryProcess) -> Bool {
        let identity = ProcessTable.read(pid: Int32(process.pid))?.identity
        guard process.pid > 1, identity == process.identity else { return false }
        return Darwin.kill(Int32(process.pid), SIGINT) == 0
    }
    func terminateRecoveryProcess(_ process: RecoveryProcess) -> Bool {
        // Bypass cache for PID-reuse protection immediately before signalling.
        let identity = ProcessTable.read(pid: Int32(process.pid))?.identity
        guard process.pid > 1, identity == process.identity else { return false }
        return Darwin.kill(Int32(process.pid), SIGKILL) == 0
    }

    static func attachingWorkers(_ processes: [SessionProcess], parents: [Int: Int]) -> [SessionProcess] {
        let ids = Set(processes.map(\.pid))
        return processes.map { process in
            guard process.kind == .codex else { return process }
            var next = process, cursor = parents[process.pid], seen: Set<Int> = [process.pid]
            while let pid = cursor, pid > 1, seen.insert(pid).inserted {
                if ids.contains(pid) { next.ownerPID = pid; break }
                cursor = parents[pid]
            }
            return next
        }
    }

    func processes() -> [SessionProcess] {
        guard Date().timeIntervalSince(lastScan) >= 2 else { return cached }
        guard let listing = ProcessTable.read(), !listing.isEmpty else {
            readError = "Process discovery unavailable: libproc could not be read."
            return cached
        }
        readError = nil
        recoveryTable = listing.map { RecoveryProcess(pid: $0.pid, parent: $0.parent, identity: $0.identity, cpu: Double($0.cpuNanoseconds ?? 0) / 1_000_000_000) }
        cached = listing.compactMap { reading in
            let pid = reading.pid
            guard ["claude", "codex"].contains(reading.name) else { return nil }
            let kind = reading.name
            let own = Self.arguments(pid: Int32(pid))
            var argv = own?.0 ?? [kind]
            // Native Claude builds may use a versioned binary path as argv[0].
            if !argv.isEmpty { argv[0] = kind }
            guard var process = SessionProcess.parse(pid: pid, arguments: argv, environment: own?.1 ?? [:]) else { return nil }
            if process.kind == .claude {
                let registry = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions/\(pid).json")
                if let data = try? Data(contentsOf: registry), data.count < 65_536,
                   let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    process = process.applyingRegistry(raw, processStart: ProcessTable.registryStart(reading))
                }
            }
            // Only unresolved Claude processes need open-file evidence; no cwd guessing.
            if process.kind == .claude, process.sessionID == nil {
                process.transcriptPaths = ProcessTable.transcriptPaths(pid: Int32(pid))
                if process.transcriptPaths.count == 1 {
                    process.sessionID = URL(fileURLWithPath: process.transcriptPaths[0]).deletingPathExtension().lastPathComponent
                }
            }
            return process
        }
        let parents = Dictionary(uniqueKeysWithValues: listing.map { ($0.pid, $0.parent) })
        cached = Self.attachingWorkers(cached, parents: parents)
        lastScan = Date()
        return cached
    }
}
