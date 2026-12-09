import Foundation

/// Read-only check of Claude Code's auto-memory index files.
///
/// Claude Code loads only the first 200 lines or 25KB of each `MEMORY.md`, whichever
/// comes first, at session start (code.claude.com/docs/en/memory, read 10 Dec 2026).
/// Anything past that is silently left out of the session. Setup warns about files over
/// either limit so the user can shorten them. This type never writes, moves or trims a
/// memory file: it only reads sizes.
enum MemoryHygiene {
    static let lineLimit = 200
    /// 25KB as documented. Counted as 25,000 bytes so the warning errs early.
    static let byteLimit = 25_000

    struct Finding: Equatable, Identifiable {
        let url: URL
        let lines: Int
        let bytes: Int
        var id: String { url.path }

        /// The path with the home folder shown as `~`.
        func displayPath(home: URL) -> String {
            let root = home.standardizedFileURL.path
            let path = url.standardizedFileURL.path
            return path.hasPrefix(root + "/") ? "~" + path.dropFirst(root.count) : path
        }

        /// One plain sentence for the Setup row.
        func message(home: URL) -> String {
            let size = lines > MemoryHygiene.lineLimit
                ? "\(lines) lines"
                : "\(bytes / 1000)KB"
            return "\(displayPath(home: home)) is \(size). Claude Code only loads the first \(MemoryHygiene.lineLimit) lines or 25KB of it. Shorten it so nothing is left out."
        }
    }

    /// Every `MEMORY.md` Claude Code may load: one per project, plus the global one if present.
    static func candidates(home: URL, fileManager: FileManager = .default) -> [URL] {
        let claude = home.appendingPathComponent(".claude")
        let projects = claude.appendingPathComponent("projects")
        var urls = ((try? fileManager.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent("memory/MEMORY.md") }
        urls.append(claude.appendingPathComponent("memory/MEMORY.md"))
        return urls.filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// Lines as Claude Code would count them: a final line without a newline still counts.
    static func lineCount(_ data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        let newlines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return data.last == 0x0A ? newlines : newlines + 1
    }

    /// Files over either limit, largest first. Unreadable files are skipped.
    static func oversized(home: URL, fileManager: FileManager = .default) -> [Finding] {
        candidates(home: home, fileManager: fileManager).compactMap { url -> Finding? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            let lines = lineCount(data)
            guard lines > lineLimit || data.count > byteLimit else { return nil }
            return Finding(url: url, lines: lines, bytes: data.count)
        }
        .sorted { ($0.lines, $0.bytes, $0.url.path) > ($1.lines, $1.bytes, $1.url.path) }
    }
}
