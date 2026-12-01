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
    func processes() async -> [ClaudeProcess] {
        await SessionProcessProbe.shared.processes().filter { $0.kind == .claude }.map {
            ClaudeProcess(pid: $0.pid, refs: $0.sessionID.map { [$0] } ?? [], transcripts: $0.transcriptPaths)
        }
    }
}
