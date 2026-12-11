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
    /// Claude's own word for this process: true while a turn runs, false when idle or
    /// waiting, nil when its registry record does not say.
    var busy: Bool? = nil
    /// Idle, but a shell it started is still doing something.
    var runsCommand = false
    var fallbackID: String { "cli-\(kind.rawValue)-\(pid)" }

    static func parse(pid: Int, arguments: [String], environment: [String: String] = [:]) -> SessionProcess? {
        guard let executable = arguments.first else { return nil }
        let basename = URL(fileURLWithPath: executable).lastPathComponent
        guard let kind = Kind(rawValue: basename) else { return nil }
        // Authentication/version probes and persistent services do not run work sessions.
        let command = arguments.dropFirst().first ?? ""
        if ["--help", "-h", "--version", "-v"].contains(command) { return nil }
        if kind == .claude, ["auth", "doctor", "install", "update", "mcp", "plugin"].contains(command) { return nil }
        if kind == .codex, ["app-server", "exec-server", "mcp-server", "login", "logout"].contains(Self.codexCommand(arguments) ?? "") { return nil }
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
    /// The subcommand, past any leading options such as `-c key=value`.
    static func codexCommand(_ arguments: [String]) -> String? {
        let values: Set<String> = ["-m", "--model", "-C", "--cd", "-c", "--config", "-s", "--sandbox", "-a", "--ask-for-approval", "--profile", "-p", "-i", "--image"]
        var skip = false
        for argument in arguments.dropFirst() {
            if skip { skip = false; continue }
            if values.contains(argument) { skip = true; continue }
            if !argument.hasPrefix("-") { return argument }
        }
        return nil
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
        if let status = raw["status"] as? String { result.busy = status == "busy" }
        return result
    }

}

actor SessionProcessProbe {
    static let shared = SessionProcessProbe()
    private var lastScan = Date.distantPast
    private var shellProgress = ShellProgress()
    private var cached: [SessionProcess] = []
    private var argumentCache: [Int: (identity: String, process: SessionProcess)] = [:]
    private struct RegistryStamp: Equatable {
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int
        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            inode = info.st_ino; size = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
        }
    }
    private let registryRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    private var registryCache: [Int: (identity: String, stamp: RegistryStamp, process: SessionProcess)] = [:]
    private var transcriptCache: [Int: (identity: String, at: Date, paths: [String])] = [:]
    /// Codex thread ids read from open rollouts, per process identity (nil: none or several open).
    private var rolloutCache: [Int: (identity: String, at: Date, thread: String?)] = [:]
    private var liveAndVisible = false
    private let candidates: @Sendable () -> [ProcessReading]?
    private let readArguments: @Sendable (Int32) -> ([String], [String: String])?
    init(candidates: @escaping @Sendable () -> [ProcessReading]? = { ProcessTable.sessionCandidates() },
         arguments: @escaping @Sendable (Int32) -> ([String], [String: String])? = { SessionProcessProbe.arguments(pid: $0) }) {
        self.candidates = candidates; self.readArguments = arguments
    }
    static func interval(liveAndVisible: Bool) -> TimeInterval { liveAndVisible ? 2 : 10 }
    func invalidate() { lastScan = .distantPast }
    func setLiveAndVisible(_ value: Bool) { liveAndVisible = value }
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
    func recoveryOwners() -> [SessionProcess]? { ProcessTable.invalidateNameCache(); lastScan = .distantPast; let rows = processes(); return readError == nil ? rows : nil }
    func recoveryProcesses(fresh: Bool = false) -> [RecoveryProcess] {
        // Recovery decisions use PID/start identity, not CPU or footprint. Health
        // owns usage sampling. Always read fresh identities before an action.
        (ProcessTable.sessionCandidates(fresh: fresh) ?? []).map {
            RecoveryProcess(pid: $0.pid, parent: $0.parent, identity: $0.identity, cpu: 0)
        }
    }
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
        guard Date().timeIntervalSince(lastScan) >= Self.interval(liveAndVisible: liveAndVisible) else { return cached }
        guard let listing = candidates() else {
            readError = "Process discovery unavailable: libproc could not be read."
            return cached
        }
        readError = nil
        let current = Set(listing.map(\.pid))
        argumentCache = argumentCache.filter { current.contains($0.key) }
        transcriptCache = transcriptCache.filter { current.contains($0.key) }
        rolloutCache = rolloutCache.filter { current.contains($0.key) }
        registryCache = registryCache.filter { current.contains($0.key) }
        cached = listing.compactMap { reading in
            let pid = reading.pid
            guard ["claude", "codex"].contains(reading.name) else { return nil }
            let kind = reading.name
            var process: SessionProcess
            if let hit = argumentCache[pid], hit.identity == reading.identity {
                process = hit.process
            } else {
                let own = readArguments(Int32(pid))
                var argv = own?.0 ?? [kind]
                // Native Claude builds may use a versioned argv[0].
                if !argv.isEmpty { argv[0] = kind }
                guard let parsed = SessionProcess.parse(pid: pid, arguments: argv, environment: own?.1 ?? [:]) else { return nil }
                process = parsed
                if own != nil { argumentCache[pid] = (reading.identity, parsed) }
            }
            if process.kind == .claude {
                let registry = registryRoot.appendingPathComponent("\(pid).json")
                if let stamp = RegistryStamp(registry.path) {
                    if let hit = registryCache[pid], hit.identity == reading.identity, hit.stamp == stamp {
                        process = hit.process
                    } else {
                        if let data = try? Data(contentsOf: registry), data.count < 65_536,
                           let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                            let before = process
                            process = process.applyingRegistry(raw, processStart: ProcessTable.registryStart(reading))
                            if process == before { process = process.applyingRegistry(raw, processStart: ProcessTable.registryStart(reading, utc: false)) }
                            registryCache[pid] = (reading.identity, stamp, process)
                        } else { registryCache[pid] = nil }
                    }
                } else { registryCache[pid] = nil }
            }
            // Only unresolved Claude processes need open-file evidence; no cwd guessing.
            if process.kind == .claude, process.sessionID == nil {
                if let hit = transcriptCache[pid], hit.identity == reading.identity, Date().timeIntervalSince(hit.at) < 10 {
                    process.transcriptPaths = hit.paths
                } else {
                    process.transcriptPaths = ProcessTable.transcriptPaths(pid: Int32(pid))
                    transcriptCache[pid] = (reading.identity, Date(), process.transcriptPaths)
                }
                if process.transcriptPaths.count == 1 {
                    process.sessionID = URL(fileURLWithPath: process.transcriptPaths[0]).deletingPathExtension().lastPathComponent
                }
            }
            // A Codex process with no thread id in its arguments (interactive `codex`, a fresh
            // `codex exec`) holds its own rollout open; that file names the thread.
            if process.kind == .codex, process.sessionID == nil {
                if let hit = rolloutCache[pid], hit.identity == reading.identity, Date().timeIntervalSince(hit.at) < 10 {
                    process.sessionID = hit.thread
                } else {
                    process.sessionID = CodexCLI.threadID(pid: Int32(pid))
                    rolloutCache[pid] = (reading.identity, Date(), process.sessionID)
                }
            }
            return process
        }
        var shellPIDs = Set<Int32>()
        for index in cached.indices where cached[index].kind == .claude && cached[index].busy == false {
            let shells = ShellProgress.shells(of: Int32(cached[index].pid))
            shellPIDs.formUnion(shells.map(\.pid))
            cached[index].runsCommand = shellProgress.update(shells, now: Date())
        }
        shellProgress.forget(except: shellPIDs)
        let parents = Dictionary(uniqueKeysWithValues: listing.map { ($0.pid, $0.parent) })
        cached = Self.attachingWorkers(cached, parents: parents)
        lastScan = Date()
        return cached
    }
}
