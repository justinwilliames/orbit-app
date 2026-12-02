import Foundation

/// Shell tools can run with the app down. Import their bounded metadata spool on
/// launch and on a cheap background cadence, retaining original occurrence times.
enum EventInbox {
    static func collect(home: URL = FileManager.default.homeDirectoryForCurrentUser, events: LocalEvents = .shared) {
        let directory = home.appendingPathComponent(".claude/pulsar/events-pending")
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey])) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".event.json") }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(512)
        let allowed: Set<String> = ["spawn.request", "spawn.outcome", "spawn.launch_intent", "needs.add", "needs.resolve"]
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]), values.isSymbolicLink != true,
                  (values.fileSize ?? Int.max) <= 8192,
                  let data = try? Data(contentsOf: file), let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let name = event["name"] as? String, allowed.contains(name),
                  let surface = event["surface"] as? String, ["launcher", "missions"].contains(surface),
                  let timestamp = event["ts"] as? Double, timestamp.isFinite else { continue }
            let input = event["props"] as? [String: Any] ?? [:]
            var props: [String: Any] = ["origin": "cli"]
            for key in ["status", "ok", "session_id", "route"] { if let value = input[key] { props[key] = value } }
            events.record(name, surface: surface, target: event["target"] as? String, props: props, at: Date(timeIntervalSince1970: timestamp), build: (event["build"] as? String).flatMap { $0 == "unknown" ? nil : $0 })
            if events.flush() { try? FileManager.default.removeItem(at: file) }
        }
    }
}
