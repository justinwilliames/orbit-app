import Darwin
import Foundation

/// Machine-readable evidence never doubles as user-facing copy.
enum OrchestratorFeed {
    static func append(_ fields: [String: Any], to name: String = "pulsar-events.jsonl", home: URL) {
        do {
            let directory = home.appendingPathComponent(".claude/pulsar")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var row = fields
            row["at"] = ISO8601DateFormatter().string(from: Date())
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); data.append(10)
            let fd = open(directory.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { return }
            try handle.write(contentsOf: data)
        } catch { NSLog("[Pulsar] Could not append Orchestrator evidence") }
    }
}
