import Foundation

/// Check only a caller's candidate transcripts against the shared path index.
enum RecentTranscripts {
    static let windowSeconds: TimeInterval = 180
    static func activeCliIDs(candidates: Set<String>, now: Date = Date(),
                             index: SessionFileIndex = .projects) -> Set<String> {
        Set(index.files(cliIDs: candidates).compactMap { file in
            guard file.deletingLastPathComponent().lastPathComponent != "subagents",
                  let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) >= 0, now.timeIntervalSince(modified) < windowSeconds else { return nil }
            return file.deletingPathExtension().lastPathComponent
        })
    }
}
