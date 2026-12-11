import Foundation

/// One short line for the reply bubble about the tool Claude is using, built from the
/// tool's own description or its target. Never a bare "Running a command", and never
/// the raw input: a shell command or URL query can carry secrets.
enum ChatToolActivity {
    static func describe(name: String, input: [String: Any]) -> String {
        func text(_ key: String) -> String? {
            (input[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        func file(_ key: String) -> String? { text(key).map { ($0 as NSString).lastPathComponent } }
        let line: String
        if let description = text("description") {
            line = description
        } else {
            switch name {
            case "Read": line = file("file_path").map { "Reading \($0)" } ?? "Reading a file"
            case "Edit", "MultiEdit": line = file("file_path").map { "Editing \($0)" } ?? "Editing a file"
            case "Write": line = file("file_path").map { "Writing \($0)" } ?? "Writing a file"
            case "NotebookEdit": line = file("notebook_path").map { "Editing \($0)" } ?? "Editing a notebook"
            case "Grep": line = text("pattern").map { "Searching for “\($0)”" } ?? "Searching files"
            case "Glob": line = text("pattern").map { "Finding files matching \($0)" } ?? "Finding files"
            case "WebSearch": line = text("query").map { "Searching the web for “\($0)”" } ?? "Searching the web"
            case "WebFetch": line = text("url").flatMap { URL(string: $0)?.host }.map { "Reading \($0)" } ?? "Reading a web page"
            case "SendMessage": line = text("to").map { "Messaging \($0)" } ?? "Sending a message"
            case "Task", "Agent": line = text("prompt").map { _ in "Starting a helper agent" } ?? "Starting a helper agent"
            case "Bash":
                line = text("command").flatMap(program).map { "Running \($0)" } ?? "Running a shell step"
            case let connector where connector.hasPrefix("mcp__"):
                line = SessionStatusSentence.connector(connector, input: input)
            default:
                let parts = name.components(separatedBy: "__")
                let tool = parts.count >= 3 ? parts.dropFirst(2).joined(separator: " ") : name
                line = "Using " + tool.replacingOccurrences(of: "_", with: " ")
            }
        }
        let flat = line.split(whereSeparator: \.isWhitespace).filter { !SessionStatusSentence.isCode(String($0)) }.joined(separator: " ")
        return flat.count > 80 ? String(flat.prefix(79)) + "…" : flat
    }

    /// The program a shell step runs, by name only. Skips VAR=value prefixes (they can hold
    /// secrets), a leading `cd …` and wrappers such as bash, python3 or `uv run`, so
    /// `cd app && bash scripts/build.sh` reads as build.sh.
    static func program(_ command: String) -> String? {
        let wrappers: Set<String> = ["bash", "sh", "zsh", "python", "python3", "node", "ruby", "perl", "env", "sudo", "exec", "time", "nohup", "uv", "npx", "xcrun"]
        let segments = command.components(separatedBy: CharacterSet(charactersIn: "\n;")).flatMap { $0.components(separatedBy: "&&") }
        for segment in segments {
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.contains("=") }
            guard let first = words.first, first != "cd", first != "export" else { continue }
            var name = (first as NSString).lastPathComponent
            while wrappers.contains(name), words.count > 1 {
                words.removeFirst()
                if words.first == "run" { words.removeFirst() } // uv run, npm run
                guard let next = words.first(where: { !$0.hasPrefix("-") }) else { break }
                words = Array(words.drop { $0 != next })
                name = (next as NSString).lastPathComponent
            }
            guard !name.isEmpty else { return nil }
            // Tools whose first word says little on its own: name the subcommand too.
            let subcommands: Set<String> = ["swift", "git", "npm", "pnpm", "yarn", "cargo", "go", "gh", "docker", "kubectl", "xcodebuild", "brew", "make"]
            if subcommands.contains(name), let sub = words.dropFirst().first, !sub.hasPrefix("-"), !sub.contains("/"), sub.count <= 24 {
                return name + " " + sub
            }
            return name
        }
        return nil
    }

    /// The SF Symbol for a tool's card.
    static func symbol(for name: String) -> String {
        switch name {
        case "Bash", "BashOutput", "KillShell": return "terminal"
        case "Read": return "doc.text"
        case "Edit", "MultiEdit": return "pencil"
        case "Write": return "square.and.pencil"
        case "NotebookEdit": return "book"
        case "Grep": return "magnifyingglass"
        case "Glob": return "folder"
        case "WebFetch": return "globe"
        case "WebSearch": return "safari"
        case "Task", "Agent": return "person.2"
        case "SendMessage": return "paperplane"
        case "TodoWrite": return "checklist"
        default:
            if name == "Artifact" || name.hasPrefix("Artifact ·") { return "doc.richtext" }
            return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }

    /// The command, path, pattern or address a card shows in monospace, or nil. Secrets are
    /// masked: VAR=value assignments with key-like names, bearer tokens and URL credentials.
    static func target(name: String, input: [String: Any]) -> String? {
        func text(_ key: String) -> String? {
            (input[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        let raw: String?
        switch name {
        case "Bash": raw = text("command").map { $0.split(whereSeparator: \.isNewline).first.map(String.init) ?? $0 }
        case "Read", "Edit", "MultiEdit", "Write": raw = text("file_path").map(shortPath)
        case "NotebookEdit": raw = text("notebook_path").map(shortPath)
        case "Grep": raw = text("pattern").map { pattern in text("path").map { "\(pattern)  in \(shortPath($0))" } ?? pattern }
        case "Glob": raw = text("pattern")
        case "WebFetch": raw = text("url")
        case "WebSearch": raw = text("query")
        case "Task", "Agent": raw = text("subagent_type")
        default: raw = nil
        }
        guard let raw else { return nil }
        let flat = mask(raw.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        return flat.count > 160 ? String(flat.prefix(159)) + "…" : flat
    }

    /// The last three parts of a path, with the home folder shown as ~.
    static func shortPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        guard parts.count > 3 else {
            let home = NSHomeDirectory()
            return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        }
        return "…/" + parts.suffix(3).joined(separator: "/")
    }

    private static let secrets: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"(?i)\b([A-Z0-9_]*(?:TOKEN|KEY|SECRET|PASSWORD|PASS|AUTH)[A-Z0-9_]*)=("[^"]*"|'[^']*'|\S+)"#), "$1=•••"),
        (try! NSRegularExpression(pattern: #"(?i)(bearer\s+)[A-Za-z0-9._~+/=-]+"#), "$1•••"),
        (try! NSRegularExpression(pattern: #"(?i)(--?(?:token|password|api-key|key|secret)[= ])("[^"]*"|'[^']*'|\S+)"#), "$1•••"),
        (try! NSRegularExpression(pattern: #"(://)[^/\s:@]+:[^/\s@]+@"#), "$1•••@"),
    ]
    static func mask(_ text: String) -> String {
        secrets.reduce(text) { value, rule in
            rule.0.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: rule.1)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
