import Darwin
import Foundation

/// Machine-readable evidence never doubles as user-facing copy.
enum OrchestratorFeed {
    static func append(_ fields: [String: Any], to name: String = "pulsar-events.jsonl", home: URL) {
        do {
            let directory = home.appendingPathComponent(".claude/pulsar")
            var row = fields
            row["at"] = ISO8601DateFormatter().string(from: Date())
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); data.append(10)
            // 0600, rotated at 5 MB keeping two old generations.
            try PrivateLog.append(data, to: directory.appendingPathComponent(name))
        } catch { NSLog("[Pulsar] Could not append seat evidence") }
    }
}
