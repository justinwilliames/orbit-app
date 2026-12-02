import Foundation

enum SourcePolicy {
    static func violations(_ source: String, filename: String) -> [String] {
        // Preserve braces and offsets while removing comments and literal contents.
        // Swift raw strings are conservatively removed too; comments cannot hide a call.
        let ignored = "(?s)/\\*.*?\\*/|//[^\\n]*|#*\"\"\".*?\"\"\"#*|#*\"(?:\\\\.|[^\"\\\\])*\"#*"
        let regex = try! NSRegularExpression(pattern: ignored)
        let code = regex.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: " ")
        var failures: [String] = []
        if filename != "EventButton.swift", code.range(of: #"\bButton\s*[(\{]"#, options: .regularExpression) != nil {
            failures.append("\(filename): use EventButton with an immutable action id")
        }
        if filename != "SafeSleep.swift", code.range(of: #"\bTask\s*(?:<[^>]*>)?\s*\.\s*sleep\s*\("#, options: .regularExpression) != nil {
            failures.append("\(filename): use SafeSleep; direct Task sleeping is forbidden")
        }
        let views = try! NSRegularExpression(pattern: #"\bstruct\s+\w+(?:\s*<[^>]*>)?\s*:[^{]*\b(?:View|ViewModifier)\b[^{]*\{"#)
        let ns = code as NSString
        for match in views.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
            let start = match.range.location + match.range.length - 1
            guard let end = closingBrace(in: ns, from: start) else { continue }
            let body = ns.substring(with: NSRange(location: start, length: end - start + 1)) as NSString
            let tasks = try! NSRegularExpression(pattern: #"\bTask\s*(?:<[^>]*>)?\s*(?:\([^)]*\))?\s*\{"#)
            for task in tasks.matches(in: body as String, range: NSRange(location: 0, length: body.length)) {
                let opening = task.range.location + task.range.length - 1
                guard let closing = closingBrace(in: body, from: opening) else { continue }
                let closure = body.substring(with: NSRange(location: opening, length: closing - opening + 1))
                if closure.range(of: #"\b(?:sleep|nanoseconds)\s*\("#, options: .regularExpression) != nil {
                    failures.append("\(filename): View Task contains a sleep; use .task(id:) with cancellation or a generation-checked asyncAfter")
                }
            }
        }
        return failures
    }

    private static func closingBrace(in code: NSString, from start: Int) -> Int? {
        var depth = 0
        for index in start..<code.length {
            if code.character(at: index) == 123 { depth += 1 }
            if code.character(at: index) == 125 { depth -= 1; if depth == 0 { return index } }
        }
        return nil
    }
}
