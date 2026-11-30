import XCTest

final class ClaudeWriteGuardTests: XCTestCase {
    // Source guard, including local aliases: Claude's application-support tree is read-only.
    private func writesToClaude(_ source: String) throws -> [String] {
        let declaration = try NSRegularExpression(pattern: #"\b(?:(?:let|var)\s+)?(\w+)(?:\s*:[^=]+)?\s*=(?!=)\s*(.*)"#)
        let mutation = try NSRegularExpression(pattern: #"\.(?:write|createFile|createDirectory|copyItem|moveItem|removeItem|replaceItemAt|setAttributes|truncate|delete|rename)\s*\(|FileHandle\s*\(\s*for(?:Writing|Updating)"#)
        let words = try NSRegularExpression(pattern: #"\b[A-Za-z_]\w*\b"#)
        var aliases = Set<String>()
        var previousDeclaration: String?
        var failures: [String] = []
        let lines = source.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        func tainted(_ text: String) -> Bool {
            text.contains("Application Support/Claude") || words.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains {
                Range($0.range, in: text).map { aliases.contains(String(text[$0])) } == true
            }
        }
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if let match = declaration.firstMatch(in: line, range: range),
               let nameRange = Range(match.range(at: 1), in: line), let valueRange = Range(match.range(at: 2), in: line) {
                let name = String(line[nameRange])
                let value = String(line[valueRange])
                if tainted(value) { aliases.insert(name) } else { aliases.remove(name) }
                previousDeclaration = name
            } else if line.trimmingCharacters(in: .whitespaces).hasPrefix("."), let name = previousDeclaration {
                if tainted(line) { aliases.insert(name) }
            } else { previousDeclaration = nil }
            if mutation.firstMatch(in: line, range: range) != nil {
                var statement = line
                var balance = line.filter { $0 == "(" }.count - line.filter { $0 == ")" }.count
                var next = index + 1
                while balance > 0 && next < lines.count {
                    statement += lines[next]
                    balance += lines[next].filter { $0 == "(" }.count - lines[next].filter { $0 == ")" }.count
                    next += 1
                }
                if tainted(statement) { failures.append(line.trimmingCharacters(in: .whitespaces)) }
            }
        }
        return failures
    }

    func testSourcesNeverWriteClaudeApplicationSupport() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            XCTAssertEqual(try writesToClaude(String(contentsOf: url, encoding: .utf8)), [], url.lastPathComponent)
        }
    }

    func testGuardDetectsDirectAliasedAndMultilineWrites() throws {
        for source in [
            #"try data.write(to: URL(fileURLWithPath: "Library/Application Support/Claude/test.json"))"#,
            "var root: URL\nroot = home.appendingPathComponent(\"Library/Application Support/Claude\")\ntry data.write(to: root)",
            "let root = home\n .appendingPathComponent(\"Library/Application Support/Claude\")\nlet target = root.appendingPathComponent(\"test.json\")\ntry data.write(to: target)",
            "let root = home.appendingPathComponent(\"Library/Application Support/Claude\")\ntry fm.removeItem(\n at: root\n)",
            "let root = home.appendingPathComponent(\"Library/Application Support/Claude\")\nlet handle = try FileHandle(forWritingTo: root)"
        ] { XCTAssertFalse(try writesToClaude(source).isEmpty) }
        XCTAssertTrue(try writesToClaude("let root = home.appendingPathComponent(\"Library/Application Support/Claude\")\nlet data = try Data(contentsOf: root)").isEmpty)
    }
}
