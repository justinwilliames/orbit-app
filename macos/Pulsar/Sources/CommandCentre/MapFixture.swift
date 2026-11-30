import Foundation

/// Dev-only screenshot data (unset in normal use): PULSAR_MAP_FIXTURE=<n> substitutes n fake
/// active sessions. Not DEBUG-gated, because screenshots are taken of release builds; never persisted.
enum MapFixture {
    static func snapshot(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentMapSnapshot? {
        guard let raw = environment["PULSAR_MAP_FIXTURE"], let count = Int(raw), (0...100).contains(count) else { return nil }
        let nodes = (0..<count).map { index in
            AgentNode(id: "fixture-\(index)", title: "Session \(index + 1)", depth: 0,
                      role: .program, region: nil, state: .running, detail: "Working", statusDetail: "Working",
                      openPRs: 0, lastActivityAt: Date().timeIntervalSince1970 * 1000, children: [])
        }
        return AgentMapSnapshot(workloadNodes: nodes)
    }
}
