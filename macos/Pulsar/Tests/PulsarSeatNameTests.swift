import Foundation
import XCTest
@testable import Pulsar

/// The seat is called Pulsar everywhere the user or an agent reads (Justin, 8 Dec 2026).
/// "Orchestrator" survives only in type and property names, file names, and the few
/// legacy lookups below that keep seats made before the rename working.
@MainActor
final class PulsarSeatNameTests: XCTestCase {
    private var package: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<2 { url.deleteLastPathComponent() }
        return url
    }

    /// Each entry is "<file name>: <trimmed line of the string literal's text>".
    private static let allowed: Set<String> = [
        // Legacy route: menus, scripts and PULSAR_CC_TAB may still say Orchestrator.
        "CommandCentreView.swift: Orchestrator",
        // Legacy title lookup: seats titled "Orchestrator" in Claude display as Pulsar.
        "SessionTitle.swift: Orchestrator",
        // Notification identifier, never shown.
        "SessionLink.swift: Pulsar.showOrchestrator",
        // Codable raw value persisted in recovery budgets; renaming it would drop saved state.
        "StallRecovery.swift: Session ended; ask Orchestrator",
        // Setup prompt: reuse an existing seat that still has the old title.
        #"ClaudeAddOns.swift: "Orchestrator" is the same seat: reuse it, never create a second one."#,
    ]

    func testNoSwiftStringLiteralNamesTheOrchestrator() throws {
        var hits: [String] = []
        for file in try files(in: package.appendingPathComponent("Sources"), extensions: ["swift"]) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for literal in Self.literals(in: source) {
                for line in literal.split(separator: "\n", omittingEmptySubsequences: false) where line.contains("Orchestrator") {
                    let key = file.lastPathComponent + ": " + line.trimmingCharacters(in: .whitespaces)
                    if !Self.allowed.contains(key) { hits.append(key) }
                }
            }
        }
        XCTAssertEqual(hits, [], "User-facing strings say Pulsar, not Orchestrator")
    }

    func testBundledDocsHooksAndSkillsSayPulsar() throws {
        let resources = package.appendingPathComponent("Sources/Resources")
        var hits: [String] = []
        for file in try files(in: resources, extensions: ["md", "json", "sh", "py", ""]) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.contains("Orchestrator") {
                hits.append("\(file.path.replacingOccurrences(of: resources.path + "/", with: "")):\(index + 1)")
            }
        }
        XCTAssertEqual(hits, [], "Installed text names the seat Pulsar")
        // The installed path that hooks read keeps its name.
        XCTAssertTrue(FileManager.default.fileExists(atPath: resources.appendingPathComponent("claude-integration/ORCHESTRATOR.md").path))
        let installer = try String(contentsOf: package.appendingPathComponent("Sources/Engine/ClaudeIntegrationInstaller.swift"), encoding: .utf8)
        XCTAssertTrue(installer.contains(#""ORCHESTRATOR.md""#))
    }

    func testTheSeatIsCreatedAsPulsarAndTheOldTitleStillMatches() {
        XCTAssertTrue(ClaudeAddOns.workspaceSkill.contains(#"- "Pulsar": the user's voice and front door."#))
        XCTAssertFalse(ClaudeAddOns.workspaceSkill.contains(#"- "Orchestrator":"#))
        XCTAssertEqual(SessionTitle.plain("Orchestrator"), "Pulsar")
        XCTAssertEqual(SessionTitle.plain("🧠 Orchestrator"), "Pulsar")
        XCTAssertEqual(SessionTitle.plain("Orchestrator notes"), "Orchestrator notes", "Only the exact old seat title maps")
        XCTAssertEqual(SessionTitle.display("Orchestrator"), "Pulsar")
        XCTAssertTrue(MissionEngine.excludedText("Pulsar"))
        XCTAssertTrue(MissionEngine.excludedText("Orchestrator"))
    }

    func testLabelsRoutesAndRoleSayPulsar() {
        XCTAssertEqual(CommandCentreView.Tab.chief.rawValue, "Pulsar")
        XCTAssertEqual(CommandCentreView.Tab(route: "Pulsar"), .chief)
        XCTAssertEqual(CommandCentreView.Tab(route: "Orchestrator"), .chief)
        XCTAssertEqual(CommandCentreView.Tab(route: "Missions"), .programs)
        XCTAssertEqual(ModuleID.chat.title, "Pulsar")
        XCTAssertEqual(DroneRegistry.role(for: "pulsar"), "Pulsar")
        XCTAssertEqual(DroneRegistry.resolvedCategory("Orchestrator"), "pulsar")
        XCTAssertEqual(UserFacingText.recovery("x"), "Pulsar is checking this session")
    }

    // MARK: - Helpers

    private func files(in root: URL, extensions: Set<String>) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return walker.compactMap { $0 as? URL }.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && extensions.contains($0.pathExtension)
        }.sorted { $0.path < $1.path }
    }

    /// The text of every string literal, without comments or the code inside `\( )`.
    static func literals(in source: String) -> [String] {
        let chars = Array(source)
        var result: [String] = []
        var i = 0
        func at(_ k: Int) -> Character? { k < chars.count ? chars[k] : nil }
        func starts(_ s: String, _ k: Int) -> Bool {
            for (offset, c) in s.enumerated() where at(k + offset) != c { return false }
            return true
        }
        /// Reads a literal whose opening quote(s) start at `k`; returns the index after it.
        func literal(from start: Int) -> Int {
            var k = start, hashes = 0
            while at(k) == "#" { hashes += 1; k += 1 }
            let multi = starts("\"\"\"", k)
            k += multi ? 3 : 1
            let close = (multi ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
            let escape = "\\" + String(repeating: "#", count: hashes)
            var text = ""
            while k < chars.count {
                if starts(close, k) { k += close.count; break }
                if starts(escape, k) {
                    let next = k + escape.count
                    if at(next) == "(" {
                        k = code(from: next + 1, until: ")")
                        continue
                    }
                    text.append(chars[k]); if let c = at(next) { text.append(c) }
                    k = next + 1; continue
                }
                if !multi && chars[k] == "\n" { break }
                text.append(chars[k]); k += 1
            }
            result.append(text)
            return k
        }
        /// Skips code (an interpolation) up to its closing bracket; literals inside still count.
        func code(from start: Int, until end: Character) -> Int {
            var k = start, depth = 0
            while k < chars.count {
                let c = chars[k]
                if starts("//", k) { while k < chars.count, chars[k] != "\n" { k += 1 }; continue }
                if starts("/*", k) { k += 2; while k < chars.count, !starts("*/", k) { k += 1 }; k += 2; continue }
                if c == "\"" || (c == "#" && (at(k + 1) == "\"" || at(k + 1) == "#")) { k = literal(from: k); continue }
                if c == "(" { depth += 1 }
                if c == end { if depth == 0 { return k + 1 }; depth -= 1 }
                k += 1
            }
            return k
        }
        while i < chars.count { i = code(from: i, until: "\u{0}") }
        return result
    }

    func testLiteralScannerSkipsCommentsAndInterpolations() {
        let source = #"""
        // "Orchestrator" in a comment
        let a = "Ask \(OrchestratorSender.shared) now" /* "Orchestrator" */
        let b = #"raw "Orchestrator""#
        let c = """
            line one
            Orchestrator two
            """
        """#
        let found = Self.literals(in: source)
        XCTAssertEqual(found.filter { $0.contains("Orchestrator") }.count, 2, "\(found)")
        XCTAssertTrue(found.contains("Ask  now"), "\(found)")
    }
}
