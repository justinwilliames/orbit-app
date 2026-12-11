import Darwin
import Foundation

/// Where the OpenAI Codex CLI lives on a Mac, and how a running Codex process names its thread.
///
/// A GUI app inherits launchd's short PATH (`/usr/bin:/bin:/usr/sbin:/sbin`), which holds
/// none of the places Codex installs itself. Every Codex lookup in the app goes through
/// `searchPath` so a Codex-only Mac is detected the same way from Finder as from Terminal.
enum CodexCLI {
    /// Install folders, in the order a person most likely set them up: the npm/standalone
    /// installer's `~/.local/bin`, Homebrew on Apple silicon and Intel, then the CLI that ships
    /// inside the ChatGPT desktop app.
    static func installFolders(home: URL) -> [String] {
        [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
         "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin"]
    }

    /// `path` with the install folders appended (never reordered), without duplicates.
    static func searchPath(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        var seen = Set<String>(), parts: [String] = []
        for part in path.split(separator: ":").map(String.init) + installFolders(home: home)
        where !part.isEmpty && seen.insert(part).inserted { parts.append(part) }
        return parts.joined(separator: ":")
    }

    /// The first executable `codex` on `path` (absolute entries only).
    static func locate(path: String) -> URL? {
        path.split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("codex") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The thread id in a rollout path: `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<time>-<uuid>.jsonl`.
    /// Nil for any other file, so an unrelated open `.jsonl` never names a session.
    static func threadID(rolloutPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "jsonl", name.hasPrefix("rollout-"), path.contains("/sessions/"), name.count > 44 else { return nil }
        let id = String(name.suffix(36))
        guard name.dropLast(36).hasSuffix("-"), UUID(uuidString: id) != nil else { return nil }
        return id.lowercased()
    }

    /// Rollouts a running Codex process holds open. Codex keeps its thread's rollout open for
    /// writing for the life of the session (observed with codex-cli 0.174.0-alpha.17 via
    /// `lsof`), which identifies an interactive `codex` or a fresh `codex exec` that has no
    /// thread id in its arguments. Reads file descriptors only, never file contents.
    static func openRollouts(pid: Int32) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size < 4_194_304 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
        let bytes = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [] }
        return Array(Set(fds.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride).compactMap { fd -> String? in
            guard fd.proc_fdtype == PROX_FDTYPE_VNODE else { return nil }
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) > 0 else { return nil }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            return threadID(rolloutPath: path) == nil ? nil : path
        })).sorted()
    }

    /// One thread id when the process holds exactly one rollout open; nil when it holds none
    /// or several (no guessing).
    static func threadID(pid: Int32) -> String? {
        let ids = Set(openRollouts(pid: pid).compactMap { threadID(rolloutPath: $0) })
        return ids.count == 1 ? ids.first : nil
    }
}
