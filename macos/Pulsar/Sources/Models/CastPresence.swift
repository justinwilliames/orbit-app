import Foundation

/// Presence in the Agents module. The whole cast stays visible; these rules
/// determine emphasis without owning geometry or windows.
struct CastPresence: Equatable {
    var present: [String]
    var queued: [String]
    var speaker: String?
    var hasContent: Bool
    init(inFlight: [String: String], playing: Bool, currentVoice: String?, category: String?, queue: [QueueItem]) {
        let hasDrones = !inFlight.isEmpty
        let pulsarPresent = hasDrones || playing
        speaker = currentVoice == nil ? nil : DroneRegistry.resolvedCategory(category)
        // The old participant model renders only the lingering speaker at a938a2f.
        // In-flight presence survives separately and used to control panel lifecycle.
        present = Set(inFlight.values.map { $0.lowercased() }).sorted()
        if pulsarPresent && !present.contains("pulsar") { present.append("pulsar") }
        hasContent = speaker != nil || hasDrones || pulsarPresent
        var shown = Set(speaker.map { [$0] } ?? [])
        var pending: [String] = []
        for item in queue where !item.isPlaying {
            let key = item.agent?.lowercased() ?? "pulsar"
            if shown.insert(key).inserted { pending.append(key) }
        }
        queued = hasDrones ? [] : Array(pending.prefix(5))
    }
}

struct CastStageState: Equatable {
    private(set) var category = "pulsar"
    private(set) var idleSince: Date?
    private(set) var lastPlaybackID: String?
    static let idleReset: TimeInterval = 600
    mutating func playbackStarted(category: String?, id: String?, at now: Date) {
        self.category = DroneRegistry.resolvedCategory(category)
        lastPlaybackID = id; idleSince = nil
    }
    mutating func idle(at now: Date) { if idleSince == nil { idleSince = now } }
    mutating func tick(at now: Date) {
        if let idleSince, now.timeIntervalSince(idleSince) >= Self.idleReset { category = "pulsar" }
    }
    /// A stable home for every cast member, including the stage occupant's empty home.
    static var homes: [String: Int] { Dictionary(uniqueKeysWithValues: DroneRegistry.categories.enumerated().map { ($0.element, $0.offset) }) }
}

/// Shared by the live stage and its offscreen motion proof.
enum CastStageGeometry {
    static let headSize: Double = 120
    static let homeSize: Double = 32
    static let height: Double = 224
    static func point(category: String, stage: String, width: Double, shown: [String]? = nil) -> CGPoint {
        if category == stage { return CGPoint(x: width / 2, y: 68) }
        let row = (shown ?? DroneRegistry.drones.map(\.category)).filter { $0 != stage }
        let spacing = row.count > 1 ? min(44, max(0, width - homeSize - 8) / Double(row.count - 1)) : 0
        let index = Double(row.firstIndex(of: category) ?? 0)
        return CGPoint(x: width / 2 + (index - Double(max(0, row.count - 1)) / 2) * spacing, y: 196)
    }
    static func size(category: String, stage: String) -> Double { category == stage ? headSize : homeSize }
    static func easeOut(_ progress: Double) -> Double { 1 - pow(1 - min(1, max(0, progress)), 3) }
}
