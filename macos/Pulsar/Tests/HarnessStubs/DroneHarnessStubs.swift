// Compiled ONLY into the standalone drone-lifecycle harness (scripts/run-tests.sh), never
// into the app or the SwiftPM tests. AudioQueueActor logs each spoken line through these
// three app types, which pull in the MLX voice stack the harness cannot compile. The
// stubs keep the same signatures and do nothing, so the harness exercises the queue alone.
enum DroneRegistry {
    static func resolvedCategory(_ category: String?) -> String {
        let key = (category ?? "pulsar").lowercased()
        return key == "orchestrator" ? "pulsar" : key
    }
}

enum DaemonAuth {
    static func appendSpeechRecord(text: String, rawCategory: String?, resolvedCategory: String,
                                   coerced: Bool, voice: String, id: String? = nil, timestamp: String? = nil, status: String? = nil) {}
}

enum VoiceEngine {
    static func voice(forAgent category: String?) -> String { "harness" }
}

final class EventPresentation { static let shared = EventPresentation(); var speechSurface: String { "audio-only" } }

enum PulsarBuild { static let commit = "harness" }
