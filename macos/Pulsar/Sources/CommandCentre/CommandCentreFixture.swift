import Foundation

/// Opt-in screenshot data (unset in normal use): numeric and named swarm/traffic fixtures. Not DEBUG-gated, because screenshots are taken of release builds; never persisted.
enum CommandCentreFixture {
    static func snapshot(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentMapSnapshot? {
        guard let raw = (environment["PULSAR_CC_FIXTURE"] ?? environment["PULSAR_MAP_FIXTURE"]) else { return nil }
        let count: Int
        var subCount = 0
        switch raw {
        case "drones1", "drones3", "traffic": count = 1
        case "two-sessions": count = 2
        default:
            let parts = raw.split(separator: "x", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let number = Int(parts[0]), (0...100).contains(number) else { return nil }
            if parts.count == 2 {
                guard let children = Int(parts[1]), (0...100).contains(children) else { return nil }
                subCount = children
            }
            count = number
        }
        func node(_ id: String, title: String, depth: Int, children: [AgentNode] = []) -> AgentNode {
            AgentNode(id: id, title: title, depth: depth, role: .program, region: nil, state: .running,
                      detail: "Working", statusDetail: "Working", openPRs: 0,
                      lastActivityAt: Date().timeIntervalSince1970 * 1000, children: children)
        }
        let nodes = (0..<count).map { index in
            node("fixture-\(index)", title: "Session \(index + 1)", depth: 0, children: (0..<subCount).map { child in
                node("fixture-\(index)-sub-\(child)", title: "Task \(child + 1)", depth: 1)
            })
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
        if subCount > 0 {
            snapshot.drones = nodes.compactMap { node in
                node.children.first.map { Drone(id: "drone-" + $0.id, category: "nova", sessionID: $0.id) }
            }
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
             "message": ["role": "assistant", "content": [["type": "tool_use", "id": "fixture-send", "name": "SendMessage", "input": ["to": "fixture-0", "summary": "Continue"]]]]],
            ["message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "fixture-send", "content": "Message delivered"]]]]
        ]
        return records.reduce(into: Data()) { result, record in
            if let line = try? JSONSerialization.data(withJSONObject: record) { result.append(line); result.append(10) }
        }
    }

    static func flow(_ fixture: AgentMapSnapshot, environment: [String: String] = ProcessInfo.processInfo.environment) async -> RoutingFlowSnapshot {
        var sources: [SessionSource] = []
        func append(_ node: AgentNode, parent: String?) {
            sources.append(SessionSource(id: node.id, title: node.title, isRunning: true, status: "Running", parentID: parent))
            for child in node.children { append(child, parent: node.id) }
        }
        for root in fixture.workloadNodes { append(root, parent: nil) }
        var snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        if (environment["PULSAR_CC_FIXTURE"] ?? environment["PULSAR_MAP_FIXTURE"]) == "traffic" {
            snapshot.hops = await RoutingFlowReader().parseFixture(trafficTranscript())
        }
        return snapshot
    }

}
