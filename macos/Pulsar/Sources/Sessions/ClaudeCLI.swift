import Foundation
import Darwin

/// All Claude consumers resolve the same executable. No shell is involved in CLI execution.
struct ClaudeCLIResolver: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var path = ProcessInfo.processInfo.environment["PATH"] ?? ""

    func resolve() -> URL? {
        let fm = FileManager.default
        for directory in path.split(separator: ":") where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("claude")
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return resolveBundled()
    }

    func resolveBundled() -> URL? {
        let fm = FileManager.default
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        func newest(_ directory: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        }
        for version in newest(root) {
            for build in newest(version) {
                let candidate = build.appendingPathComponent("claude.app/Contents/MacOS/claude")
                if fm.isExecutableFile(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }
}

struct ClaudeCLIOutput: Sendable {
    var status: Int32
    var output: String
    var pid: Int32? = nil
}

protocol ClaudeCLIRunning: Sendable {
    func start(executable: URL, arguments: [String], cwd: URL, log: URL) async -> ClaudeCLIOutput
    func startRouted(executable: URL, arguments: [String], cwd: URL, log: URL, home: URL,
                     kind: RoutingTaskKind, route: ModelRoute, session: String) async -> ClaudeCLIOutput
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval) async -> ClaudeCLIOutput
}

extension ClaudeCLIRunning {
    func startRouted(executable: URL, arguments: [String], cwd: URL, log: URL, home: URL,
                     kind: RoutingTaskKind, route: ModelRoute, session: String) async -> ClaudeCLIOutput {
        await start(executable: executable, arguments: arguments, cwd: cwd, log: log)
    }
}

struct ClaudeProcessRunner: ClaudeCLIRunning {
    func startRouted(executable: URL, arguments: [String], cwd: URL, log: URL, home: URL,
                     kind: RoutingTaskKind, route: ModelRoute, session: String) async -> ClaudeCLIOutput {
        let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
        var measured = arguments
        if let separator = measured.firstIndex(of: "--") { measured.insert(contentsOf: ["--output-format", "json"], at: separator) }
        guard FileManager.default.isExecutableFile(atPath: worker.path),
              let encoded = try? JSONEncoder().encode(measured) else {
            return ClaudeCLIOutput(status: 126, output: "Run Pulsar Setup to install the outcome observer.")
        }
        return await start(executable: worker, arguments: ["--provider", "claude", "--model", route.model,
            "--effort", route.effort, "--cwd", cwd.path, "--id", session, "--kind", kind.rawValue, "--home", home.path,
            "--executable", executable.path, "--command-json", String(decoding: encoded, as: UTF8.self)], cwd: cwd, log: log)
    }
    /// Start the real brief without tying its lifetime to a queue scan or a pipe.
    func start(executable: URL, arguments: [String], cwd: URL, log: URL) async -> ClaudeCLIOutput {
        await Task.detached(priority: .utility) {
            let process = Process()
            do {
                let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { return ClaudeCLIOutput(status: 126, output: "Cannot open CLI log") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                      fchmod(fd, 0o600) == 0 else { return ClaudeCLIOutput(status: 126, output: "Invalid CLI log") }
                process.executableURL = executable; process.arguments = arguments
                process.currentDirectoryURL = cwd
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = handle; process.standardError = handle
                var environment = ProcessInfo.processInfo.environment
                environment.removeValue(forKey: "CLAUDECODE")
                process.environment = environment
                try process.run()
                try await SafeSleep.sleep(.milliseconds(100))
                return ClaudeCLIOutput(status: process.isRunning ? 0 : process.terminationStatus,
                    output: "", pid: process.processIdentifier)
            } catch { return ClaudeCLIOutput(status: 126, output: error.localizedDescription) }
        }.value
    }

    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval) async -> ClaudeCLIOutput {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process(), pipe = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.currentDirectoryURL = cwd
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = pipe
                // An app started by Claude must not accidentally inherit its nested-session marker.
                var environment = ProcessInfo.processInfo.environment
                environment.removeValue(forKey: "CLAUDECODE")
                process.environment = environment
                do { try process.run() } catch {
                    continuation.resume(returning: ClaudeCLIOutput(status: 126, output: error.localizedDescription)); return
                }
                let pid = process.processIdentifier
                let terminate = DispatchWorkItem { if process.isRunning { process.terminate() } }
                let kill = DispatchWorkItem { if process.isRunning { Darwin.kill(pid, SIGKILL) } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: terminate)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 2, execute: kill)
                var output = Data()
                while let chunk = try? pipe.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                    if output.count < 1_048_576 { output.append(chunk.prefix(1_048_576 - output.count)) }
                }
                process.waitUntilExit()
                terminate.cancel(); kill.cancel()
                continuation.resume(returning: ClaudeCLIOutput(status: process.terminationStatus,
                    output: String(decoding: output, as: UTF8.self), pid: pid))
            }
        }
    }
}

struct ClaudeCLIStatus: Equatable, Sendable {
    var path: URL?
    var version: String = ""
    var loggedIn = false
    var authMethod: String?
    var subscription: String?
    var verifiedAt: Date?
    var reason: String?

    var verifiedTime: String? {
        guard let verifiedAt else { return nil }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter.string(from: verifiedAt)
    }
    var loginCommand: String? { path.map { Self.quote($0.path) + " auth login" } }
    // Double quoting is deliberate: the displayed command is also the exact Terminal command.
    static func quote(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`") + "\""
    }
}

struct ClaudeCLI: Sendable {
    var resolver = ClaudeCLIResolver()
    var runner: any ClaudeCLIRunning = ClaudeProcessRunner()

    func status(now: Date = Date()) async -> ClaudeCLIStatus {
        guard let path = resolver.resolveBundled() ?? resolver.resolve() else {
            return ClaudeCLIStatus(verifiedAt: now, reason: "Install Claude desktop or Claude Code to continue.")
        }
        let auth = await runner.run(executable: path, arguments: ["auth", "status"], cwd: nil, timeout: 15)
        let raw = (try? JSONSerialization.jsonObject(with: Data(auth.output.utf8))) as? [String: Any]
        let version = await runner.run(executable: path, arguments: ["--version"], cwd: nil, timeout: 10)
        let loggedIn = auth.status == 0 && raw?["loggedIn"] as? Bool == true
        return ClaudeCLIStatus(path: path, version: String(version.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)),
            loggedIn: loggedIn, authMethod: raw?["authMethod"] as? String,
            subscription: raw?["subscription"] as? String ?? raw?["subscriptionType"] as? String,
            verifiedAt: now, reason: loggedIn ? nil : "Claude CLI: not logged in — run claude auth login in Terminal")
    }
}
