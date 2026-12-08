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
                // The program name only: skip VAR=value prefixes, which can hold secrets.
                let program = text("command")?.split(whereSeparator: { $0 == " " || $0 == "\n" })
                    .first { !$0.contains("=") }.map { (String($0) as NSString).lastPathComponent }
                line = program.map { "Running \($0)" } ?? "Running a shell step"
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
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
