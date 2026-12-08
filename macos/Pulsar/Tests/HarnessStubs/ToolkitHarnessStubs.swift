import Foundation

// Stand-in for the app's Claude CLI lookup, so the toolkit harness compiles
// Toolkits.swift alone and can never find or run a real `claude`.
enum ClaudeAddOns {
    static func claudeCLI(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? { nil }
}
