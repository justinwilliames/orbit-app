import Foundation

/// Reuse the reader's lineage tree; activity never invents a parent relationship.
struct CommandCentreSessionTopology {
    let targets: [SessionSource]
    let children: [String: [SessionSource]]

    init(snapshot: RoutingFlowSnapshot, metadata: AgentMapSnapshot, now: Date = Date()) {
        let nodes = metadata.requestNodes
        var parent: [String: String] = [:]
        for node in metadata.allNodes + nodes {
            for child in node.children where child.id != node.id { parent[child.id] = node.id }
        }
        for source in snapshot.sources.values { if let owner = source.parentID { parent[source.id] = owner } }
        let active = snapshot.sources.filter { id, source in
            !source.excludedFromFlow && source.isReadable && source.isActive(now: now)
                && id != snapshot.seat?.id && id != snapshot.team?.id
        }
        let seats = Set([snapshot.seat?.id, snapshot.team?.id].compactMap { $0 })
        func owner(of id: String) -> String {
            var current = id, visited: Set<String> = [id]
            var owner = id
            while let ancestor = parent[current], visited.insert(ancestor).inserted {
                if active[ancestor] != nil || seats.contains(ancestor) && snapshot.sources[ancestor]?.isActive(now: now) == true { owner = ancestor }
                current = ancestor
            }
            return owner
        }
        var children: [String: [SessionSource]] = [:]
        var targets: [SessionSource] = []
        for source in active.values.sorted(by: SessionSource.ordered) {
            let owner = owner(of: source.id)
            if owner == source.id { targets.append(source) }
            else { children[owner, default: []].append(source) }
        }
        self.targets = targets
        self.children = children
    }
}
