import Foundation

/// Process presence supplies identity only. Activity still comes from hooks/transcripts.
struct ClaudeProcess: Equatable, Sendable {
    let pid: Int
    var refs: [String] = []
    var transcripts: [String] = []
    var directories: [String] = []
}

enum ClaudeProcessResolver {
    static func resolve(_ process: ClaudeProcess, nodes: [AgentNode]) -> AgentNode? {
        let transcriptIDs = process.transcripts.filter { $0.hasSuffix(".jsonl") && !$0.contains("/tool-results/") }
            .map { path in
                let url = URL(fileURLWithPath: path)
                return url.deletingLastPathComponent().lastPathComponent == "subagents"
                    ? url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    : url.deletingPathExtension().lastPathComponent
            }
        for ref in process.refs + transcriptIDs {
            let matches = nodes.filter { $0.matches(sessionRef: ref) }
            if Set(matches.map(\.id)).count == 1 { return matches.first }
        }
        for directory in process.directories {
            let path = URL(fileURLWithPath: directory).standardizedFileURL.path
            let matches = nodes.filter { $0.workingDirectories.contains { URL(fileURLWithPath: $0).standardizedFileURL.path == path } }
            if Set(matches.map(\.id)).count == 1 { return matches.first }
            if matches.count > 1 { return nil }
        }
        return nil
    }
}

actor ClaudeProcessProbe {
    private var lastScan = Date.distantPast
    private var cached: [ClaudeProcess] = []
    func processes() -> [ClaudeProcess] {
        guard Date().timeIntervalSince(lastScan) >= 20 else { return cached }
        lastScan = Date()
        let rows = CodexProbe.output("/bin/ps", ["-axo", "pid=,args="])
        cached = Array(rows.split(separator: "\n").lazy.compactMap { row -> ClaudeProcess? in
            let parts = row.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let pid = Int(parts[0]) else { return nil }
            let args = parts[1].split(whereSeparator: \.isWhitespace).map(String.init)
            let desktopHelper = parts[1].range(of: #"/claude-code/[^\n]*/claude(?:\s|$)"#, options: .regularExpression) != nil
            guard let executable = args.first,
                  executable == "claude" || executable.hasSuffix("/claude") || desktopHelper else { return nil }
            var refs: [String] = []
            for (index, arg) in args.enumerated() {
                if ["--session-id", "--resume", "-r"].contains(arg), index + 1 < args.count { refs.append(args[index + 1]) }
                for prefix in ["--session-id=", "--resume=", "CLAUDE_CODE_HOST_SESSION_ID=", "CLAUDE_CODE_SESSION_ID="] where arg.hasPrefix(prefix) {
                    refs.append(String(arg.dropFirst(prefix.count)))
                }
            }
            let openFiles = CodexProbe.output("/usr/sbin/lsof", ["-a", "-p", String(pid), "-Fn"])
                .split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
            let cwd = CodexProbe.output("/usr/sbin/lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"])
                .split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
            return ClaudeProcess(pid: pid, refs: refs, transcripts: Array(openFiles.filter { $0.hasSuffix(".jsonl") }.prefix(32)), directories: Array(cwd.prefix(4)))
        }.prefix(256))
        return cached
    }
}
