import Foundation

/// Turns consecutive readings of the work into the things that happened between them.
/// A value type with no clock, timer or IO: the same calls always give the same events.
///
/// Feeds that exist
/// - Agent started: a row with a lineage to the drawn owner, not seen before, or run again.
/// - Job started by Pulsar: a `start` routing hop, or a new row whose parent is a command seat.
/// - Message down to a job: an `out` hop (delivered or queued sends from the command seats).
/// - Message up from a job: an `incoming` hop.
/// - Message down to an agent: its owner's delivered send, on the agent's row (`briefedAt`).
/// - Hand-back from an agent, interim or final: its owner's notice of it (`handedBackAt`), or its row
///   ends with "Done" (its stop hook or its hand-over tool). Both tell of one hand-back, drawn once.
/// - Finished: an agent or worker row ends; a job's process exits or it is archived.
///
/// Feeds that do not exist, so nothing is drawn for them
/// - Messages or briefs to and from Codex and other external workers (start and finish only).
/// - Messages between two agents of one owner.
/// - Progress inside a turn, and a job ending a turn: neither is a message to anyone drawn here.
/// - Job to job messages that bypass the command seats.
struct MapEvents {
    /// How long a line is remembered after it stops being drawn.
    private static let lineMemory: TimeInterval = 90
    /// Older evidence is history, however late it was read.
    static let freshness: TimeInterval = 60
    private static let memory: TimeInterval = 900

    private struct Seen { var startedAt: Date; var ended: Bool; var exited: Bool; var at: Date; var briefed: Date?; var handed: Date? }
    /// Two records of the same hand-back arrive within this.
    private static let sameHandback: TimeInterval = 45
    private var lastRead: Date?
    private var rowsSince: Date?, hopsSince: Date?
    private var seen: [String: Seen] = [:]
    private var emitted: [String: Date] = [:]
    /// One record of a hand-back seen; the other, of the same one, is not drawn again.
    private var unpaired: [String: (byRow: Bool, at: Date)] = [:]
    /// The last drawn edge into each node: a finished agent can leave the map in the same reading.
    private var lastEdges: [String: (edge: MapGeometry.Edge, at: Date)] = [:]

    /// Call when the reader fails or the map was hidden. The next reading is a baseline. Silence is
    /// not a reason: the reader speaks only when something changed, so the last reading still held.
    mutating func reset() { self = MapEvents() }

    /// Call on every change, with every row (ended ones too: an end is only seen on its row).
    /// `rows` or `hops` is nil until its reader has loaded. `seats` are the command seats' row ids.
    mutating func reduce(rows: [LiveSession]?, hops: [RoutingHop]?, geometry: MapGeometry,
                         seats: Set<String> = [], now: Date) -> [MapEvent] {
        if let lastRead, now < lastRead { reset() }
        // Measured from the reading before: what was drawn until now was drawn all the while.
        let linesSince = (lastRead ?? now).addingTimeInterval(-Self.lineMemory)
        lastRead = now
        for edge in geometry.edges { lastEdges[edge.to] = (edge, now) }
        lastEdges = lastEdges.filter { $0.value.at > linesSince }
        var events: [MapEvent] = []
        func emit(_ id: String, _ edge: MapGeometry.Edge, _ kind: MapEvent.Kind, _ at: Date, to emitted: inout [String: Date]) {
            guard emitted[id] == nil else { return }
            emitted[id] = now
            events.append(MapEvent(id: id, edge: edge.id, kind: kind, at: at))
        }
        func fresh(_ at: Date, since: Date) -> Bool {
            at >= since && now.timeIntervalSince(at) < Self.freshness && at.timeIntervalSince(now) < 5
        }

        // Hops first: a hop names who started a job, its row only that it exists.
        if let hops {
            if let since = hopsSince {
                for hop in hops.sorted(by: { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }) {
                    let key = "hop:" + hop.id
                    guard emitted[key] == nil, fresh(hop.timestamp, since: since), let party = hop.partyID else { continue }
                    // Only a line that really joins Pulsar and that party.
                    guard let edge = lastEdges[party]?.edge, edge.from == MapGeometry.pulsarID else {
                        // Not drawn yet is not played late, except a start: its row may follow.
                        if hop.kind != .start { emitted[key] = now }
                        continue
                    }
                    switch hop.kind {
                    case .out: emit(key, edge, .brief, hop.timestamp, to: &emitted)
                    case .incoming: emit(key, edge, .result, hop.timestamp, to: &emitted)
                    case .start:
                        emitted[key] = now
                        emit("start:" + party, edge, .started, hop.timestamp, to: &emitted)
                    }
                }
            } else { hopsSince = now }
            for hop in hops where hopsSince == now { emitted["hop:" + hop.id] = now }
        }

        if let rows {
            let baseline = rowsSince == nil
            let since = rowsSince ?? now
            let parents = Dictionary(rows.map { ($0.id, $0.parentId) }, uniquingKeysWith: { first, _ in first })
            /// Does this row's own lineage lead to the drawn owner?
            func descends(_ row: LiveSession, from owner: String) -> Bool {
                var step = row.parentId, visited: Set<String> = [row.id]
                while let id = step, visited.insert(id).inserted {
                    if id == owner || (owner == MapGeometry.pulsarID && seats.contains(id)) { return true }
                    step = parents[id] ?? nil
                }
                return false
            }
            for row in rows.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
                let before = seen[row.id]
                let ended = row.state == .ended
                let exited = row.isArchived || (ended && row.recoveryEvidence?.exited == true)
                seen[row.id] = Seen(startedAt: row.startedAt, ended: ended, exited: exited, at: now, briefed: row.briefedAt, handed: row.handedBackAt)
                guard !baseline, let edge = lastEdges[row.id]?.edge else { continue }
                if !ended, fresh(row.startedAt, since: since), descends(row, from: edge.from) {
                    if before == nil {
                        emit("start:" + row.id, edge, .started, row.startedAt, to: &emitted)
                    } else if let before, before.ended, row.startedAt > before.startedAt {
                        emit("start:\(row.id):\(row.startedAt.timeIntervalSince1970)", edge, .started, row.startedAt, to: &emitted)
                    }
                }
                guard let before else { continue }
                if let at = row.briefedAt, at != before.briefed, fresh(at, since: since), descends(row, from: edge.from) {
                    emit("brief:\(row.id):\(at.timeIntervalSince1970)", edge, .brief, at, to: &emitted)
                    unpaired[row.id] = nil
                }
                if let at = row.handedBackAt, at != before.handed, fresh(at, since: since), descends(row, from: edge.from) {
                    if let other = unpaired[row.id], other.byRow, abs(at.timeIntervalSince(other.at)) < Self.sameHandback { unpaired[row.id] = nil }
                    else {
                        emit("handed:\(row.id):\(at.timeIntervalSince1970)", edge, .result, at, to: &emitted)
                        unpaired[row.id] = (false, at)
                    }
                }
                let run = "\(row.id):\(row.startedAt.timeIntervalSince1970)"
                if row.isAgent, ended, !before.ended {
                    if row.externalWorker != true, row.id.contains("/agent-"), row.status == "Done",
                       row.recoveryEvidence?.intentionallyStopped != true, descends(row, from: edge.from) {
                        if let other = unpaired[row.id], !other.byRow, now.timeIntervalSince(other.at) < Self.sameHandback { unpaired[row.id] = nil }
                        else { emit("handback:" + run, edge, .result, now, to: &emitted); unpaired[row.id] = (true, now) }
                    }
                    emit("finished:" + run, edge, .finished, now, to: &emitted)
                } else if !row.isAgent, exited, !before.exited {
                    emit("finished:" + run, edge, .finished, now, to: &emitted)
                }
            }
            rowsSince = since
        }
        // Anything still listed stays remembered; the rest only outlives its own freshness.
        for hop in hops ?? [] where emitted["hop:" + hop.id] != nil { emitted["hop:" + hop.id] = now }
        emitted = emitted.filter { now.timeIntervalSince($0.value) < Self.memory }
        unpaired = unpaired.filter { now.timeIntervalSince($0.value.at) < Self.memory }
        seen = seen.filter { now.timeIntervalSince($0.value.at) < Self.memory }
        return events
    }
}

/// One reading of the work, as the map was drawn from it.
struct MapReading: Equatable {
    /// Every row, ended ones too; nil until loaded.
    var rows: [LiveSession]?
    var hops: [RoutingHop]?
    var seats: Set<String> = []
    /// The reader is late or failing: whatever it says next is a baseline.
    var failed = false
    var visible = false
    /// Moves with every reading, so telling two apart never compares hundreds of rows.
    var stamp = 0
    static func == (a: Self, b: Self) -> Bool { a.stamp == b.stamp && a.failed == b.failed && a.visible == b.visible }
}

/// Keeps the reducer and its recent events between readings. Only `read` ever changes it.
final class MapFeed {
    private var reducer = MapEvents()
    private var recent: [MapEvent] = []
    /// Everything drawn so far. Only these, and rows with a starter, can ever have an event.
    private var drawn: Set<String> = []
    func read(_ reading: MapReading, geometry: MapGeometry, now: Date) -> [MapEvent] {
        guard reading.visible, !reading.failed else { reducer.reset(); recent = []; drawn = []; return recent }
        for node in geometry.nodes { drawn.insert(node.id) }
        let rows = reading.rows?.filter { $0.parentId != nil || drawn.contains($0.id) }
        recent = recent.filter { now.timeIntervalSince($0.at) < MapEvents.freshness }
            + reducer.reduce(rows: rows, hops: reading.hops, geometry: geometry, seats: reading.seats, now: now)
        return recent
    }
}
