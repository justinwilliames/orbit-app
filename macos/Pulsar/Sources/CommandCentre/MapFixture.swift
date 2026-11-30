import Foundation

/// Opt-in screenshot data (unset in normal use): numeric and named swarm/traffic fixtures. Not DEBUG-gated, because screenshots are taken of release builds; never persisted.
enum MapFixture {
    static func snapshot(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentMapSnapshot? {
        guard let raw = environment["PULSAR_MAP_FIXTURE"] else { return nil }
        let count: Int
        switch raw {
        case "drones1", "drones3", "traffic": count = 1
        case "two-sessions": count = 2
        default:
            guard let number = Int(raw), (0...100).contains(number) else { return nil }
            count = number
        }
        let nodes = (0..<count).map { index in
            AgentNode(id: "fixture-\(index)", title: "Session \(index + 1)", depth: 0,
                      role: .program, region: nil, state: .running, detail: "Working", statusDetail: "Working",
                      openPRs: 0, lastActivityAt: Date().timeIntervalSince1970 * 1000, children: [])
        }
        let sections = [("📁 Work", "#3B82F6"), ("🧪 Research", "#8B5CF6"), ("🌿 Personal", "#14B8A6")]
            .enumerated().map { index, entry in
                AgentSection(id: "fixture-section-\(index)", name: entry.0,
                             roots: nodes.enumerated().filter { $0.offset % 3 == index }.map(\.element), color: entry.1)
            }
        var snapshot = AgentMapSnapshot(sections: sections, workloadNodes: nodes)
        switch raw {
        case "drones1", "traffic":
            snapshot.drones = [Drone(id: "fixture-nova", category: "nova", sessionID: "fixture-0")]
        case "drones3":
            snapshot.drones = ["nova", "sentinel", "voyager"].map { Drone(id: "fixture-" + $0, category: $0, sessionID: "fixture-0") }
        case "two-sessions":
            snapshot.drones = [Drone(id: "fixture-nova", category: "nova", sessionID: "fixture-0"),
                               Drone(id: "fixture-nebula", category: "nebula", sessionID: "fixture-1"),
                               Drone(id: "fixture-sentinel", category: "sentinel", sessionID: "fixture-1")]
        default: break
        }
        return snapshot
    }
    private static let trafficDate = Date()

    static func trafficTranscript(now: Date = trafficDate) -> Data {
        let timestamp = ISO8601DateFormatter().string(from: now)
        let records: [[String: Any]] = [
            ["uuid": "fixture-report", "timestamp": timestamp,
             "message": ["role": "user", "content": "<cross-session-message from='fixture-0' agent-id='fixture-nova'>Report ready</cross-session-message>"]],
            ["uuid": "fixture-route", "timestamp": timestamp,
             "message": ["role": "assistant", "content": [["type": "tool_use", "id": "fixture-send", "name": "SendMessage", "input": ["to": "fixture-0", "summary": "Continue"]]]]]
        ]
        return records.reduce(into: Data()) { result, record in
            if let line = try? JSONSerialization.data(withJSONObject: record) { result.append(line); result.append(10) }
        }
    }

    static func flow(_ fixture: AgentMapSnapshot, environment: [String: String] = ProcessInfo.processInfo.environment) async -> RoutingFlowSnapshot {
        let sources = fixture.requestNodes.map { SessionSource(id: $0.id, title: $0.title, isRunning: true) }
        var snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        if environment["PULSAR_MAP_FIXTURE"] == "traffic" {
            snapshot.hops = await RoutingFlowReader().parseFixture(trafficTranscript())
        }
        return snapshot
    }

}
