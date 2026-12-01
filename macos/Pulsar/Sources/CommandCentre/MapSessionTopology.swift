import Foundation

/// Reuse the reader's lineage tree; activity never invents a parent relationship.
struct MapSessionTopology {
    let targets: [SessionSource]
    let children: [String: [SessionSource]]

    init(snapshot: RoutingFlowSnapshot, metadata: AgentMapSnapshot, now: Date = Date()) {
        let nodes = metadata.requestNodes
        var parent: [String: String] = [:]
        for node in metadata.allNodes + nodes {
            for child in node.children where child.id != node.id { parent[child.id] = node.id }
        }
        let recent = Set(snapshot.hops.filter {
            let age = now.timeIntervalSince($0.timestamp)
            return age >= 0 && age < 600
        }.compactMap(\.partyID))
        var active = snapshot.sources.filter { id, source in
            !source.excludedFromFlow && (source.isRunning || recent.contains(id))
                && id != snapshot.seat?.id && id != snapshot.team?.id
        }
        for node in nodes where node.state == .running || recent.contains(node.id) {
            guard node.state != .archived, active[node.id] == nil,
                  snapshot.sources[node.id]?.excludedFromFlow != true,
                  node.id != snapshot.seat?.id, node.id != snapshot.team?.id else { continue }
            var source = metadata.source(for: node.id) ?? SessionSource(id: node.id, title: node.title)
            source.isRunning = node.state == .running
            active[node.id] = source
        }
        func owner(of id: String) -> String {
            var current = id, visited: Set<String> = [id]
            var owner = id
            while let ancestor = parent[current], visited.insert(ancestor).inserted {
                if active[ancestor] != nil { owner = ancestor }
                current = ancestor
            }
            return owner
        }
        var children: [String: [SessionSource]] = [:]
        var targets: [SessionSource] = []
        for source in active.values.sorted(by: { $0.id < $1.id }) {
            let owner = owner(of: source.id)
            if owner == source.id { targets.append(source) }
            else { children[owner, default: []].append(source) }
        }
        self.targets = targets
        self.children = children
    }
}
