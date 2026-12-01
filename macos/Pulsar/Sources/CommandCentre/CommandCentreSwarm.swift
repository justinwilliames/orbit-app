import AppKit
import Foundation
import SwiftUI

/// Presence comes only from daemon registrations or observed Codex processes.
struct Drone: Identifiable, Equatable, Sendable {
    let id: String
    let category: String?
    let sessionID: String?
    var name: String { category.map { DroneRegistry.speaker(for: $0).name } ?? "Codex" }
}

/// One clock and one set of transitions for the canvas. No per-sprite timers.
struct CommandCentrePlayback {
    struct Flight {
        var drone: Drone
        var started: TimeInterval
        var returning = false
        /// A stop during launch returns from its actual progress, without a jump.
        var launchProgress: Double = 1
    }
    struct Event {
        let hop: RoutingHop
        let started: TimeInterval
    }
    static let flightDuration = 0.7
    static let eventLimit = 20
    var flights: [String: Flight] = [:]
    var events: [Event] = []
    private var seen = Set<String>()
    private var elapsed: TimeInterval = 0
    private var resumedAt: Date?

    func time(at date: Date) -> TimeInterval { elapsed + (resumedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0) }
    mutating func setVisible(_ visible: Bool, at date: Date) {
        elapsed = time(at: date)
        resumedAt = visible ? date : nil
    }
    static func easeOutExpo(_ progress: Double) -> Double {
        let t = min(1, max(0, progress))
        return t == 1 ? 1 : 1 - pow(2, -10 * t)
    }
    mutating func sync(drones: [Drone], hops: [RoutingHop], at date: Date) {
        let now = time(at: date)
        flights = flights.filter { !$0.value.returning || now - $0.value.started < Self.flightDuration }
        let current = Dictionary(uniqueKeysWithValues: drones.map { ($0.id, $0) })
        for (id, flight) in flights where current[id] != flight.drone && !flight.returning {
            var returning = flight
            returning.returning = true
            returning.launchProgress = Self.easeOutExpo((now - flight.started) / Self.flightDuration)
            returning.started = now
            flights[id] = returning
        }
        for drone in drones {
            if let existing = flights[drone.id], existing.drone == drone, !existing.returning { continue }
            flights[drone.id] = Flight(drone: drone, started: now)
        }
        for hop in hops.sorted(by: { $0.timestamp < $1.timestamp }) where hop.kind != .start {
            guard seen.insert(hop.id).inserted else { continue }
            events.append(Event(hop: hop, started: now))
        }
        events = Array(events.suffix(Self.eventLimit))
    }
    func activeFlights(at time: TimeInterval) -> [Flight] {
        Array(flights.values.filter { !$0.returning || time - $0.started < Self.flightDuration }
            .sorted { $0.drone.id < $1.drone.id })
    }
}

/// Retained across Command Centre tab lifetimes so a read of recent hops cannot replay them.
@MainActor
final class CommandCentreActivityStore: ObservableObject {
    static let shared = CommandCentreActivityStore()
    @Published var playback = CommandCentrePlayback()
}

/// Deterministic cluster slots above each opaque card, outside all text.
struct CommandCentreDroneCluster {
    static let diameter: CGFloat = 20
    static let orbitAmplitude: CGFloat = 2
    let points: [CGPoint]
    let overflow: Int
    let badge: CGPoint?

    init(anchor: CGPoint, count: Int, visibleCount: Int = 4, satellite: Bool = false) {
        let shown = min(visibleCount, count)
        overflow = max(0, count - shown)
        let slots = shown + (overflow > 0 ? 1 : 0)
        points = (0..<shown).map {
            if satellite {
                let angle = Double($0) * .pi * 2 / Double(max(1, shown))
                return CGPoint(x: anchor.x + cos(angle) * 18, y: anchor.y + sin(angle) * 18)
            }
            return CGPoint(x: anchor.x + CGFloat($0) * 24 - CGFloat(slots - 1) * 12, y: anchor.y)
        }
        badge = overflow > 0 ? (satellite ? anchor : CGPoint(x: anchor.x + CGFloat(slots - 1) * 12, y: anchor.y)) : nil
    }
}

struct CommandCentreSwarmLayout {
    struct Sprite: Identifiable {
        let flight: CommandCentrePlayback.Flight
        let point: CGPoint
        let route: CommandCentreGeometry.Route
        var orbitCentre: CGPoint? = nil
        var diameter: CGFloat { orbitCentre == nil ? 20 : 12 }
        var id: String { flight.drone.id }
        func position(at time: TimeInterval, reduceMotion: Bool) -> CGPoint {
            if reduceMotion { return point }
            let progress = CommandCentrePlayback.easeOutExpo((time - flight.started) / CommandCentrePlayback.flightDuration)
            if flight.returning { return route.point(flight.launchProgress * (1 - progress)) }
            if time - flight.started < CommandCentrePlayback.flightDuration { return route.point(progress) }
            if let centre = orbitCentre {
                let phase = atan2(point.y - centre.y, point.x - centre.x)
                    + max(0, time - flight.started - CommandCentrePlayback.flightDuration) * 1.8
                let drift = time * 0.6 + Double(centre.x)
                return CGPoint(x: centre.x + cos(drift) * 2 + cos(phase) * 18,
                               y: centre.y + sin(drift) * 2 + sin(phase) * 18)
            }
            // Tiny bounded elliptical orbit in the reserved cluster strip.
            let phase = time * 1.8 + Double(point.x)
            return CGPoint(x: point.x + cos(phase) * CommandCentreDroneCluster.orbitAmplitude,
                           y: point.y + sin(phase) * CommandCentreDroneCluster.orbitAmplitude)
        }
        func opacity(at time: TimeInterval, reduceMotion: Bool) -> Double {
            flight.returning ? (reduceMotion ? 0 : max(0, 1 - (time - flight.started) / CommandCentrePlayback.flightDuration)) : 1
        }
    }
    struct Badge {
        let point: CGPoint
        let count: Int
    }
    var sprites: [Sprite] = []
    var badges: [Badge] = []

    init(geometry: CommandCentreGeometry, targets: [SessionSource], flights: [CommandCentrePlayback.Flight]) {
        let displayedIDs = Set(targets.prefix(geometry.points.count).map(\.id)).union(geometry.satellites.flatMap(\.sessionIDs))
        let groups = Dictionary(grouping: flights, by: { flight in
            guard let id = flight.drone.sessionID, displayedIDs.contains(id) else { return "" }
            return geometry.satellites.first(where: { $0.sessionIDs.contains(id) })?.id ?? id
        })
        for key in groups.keys.sorted() {
            let group = groups[key]!.sorted { $0.drone.id < $1.drone.id }
            let shown = min(4, CommandCentreGeometry.droneLimit - sprites.count, group.count)
            let cluster = geometry.cluster(sessionID: key.isEmpty ? nil : key, targets: targets, count: group.count, visibleCount: shown)
            for index in 0..<shown {
                let satellite = geometry.satellites.first { $0.id == key }
                let point = cluster.points[index]
                sprites.append(Sprite(flight: group[index], point: point, route: geometry.flightRoute(to: point), orbitCentre: satellite?.point))
            }
            let hidden = group.count - shown
            if hidden > 0 {
                let fallback = geometry.cluster(sessionID: key.isEmpty ? nil : key, targets: targets, count: 1).points[0]
                badges.append(Badge(point: cluster.badge ?? fallback, count: hidden))
            }
        }
    }
}

/// Resolve portrait assets once, outside the animation tick.
enum CommandCentreDronePortraits {
    static let images: [String: Image] = Dictionary(uniqueKeysWithValues: DroneRegistry.categories.compactMap { category in
        guard let name = DroneFace.portraitResourceName(for: category),
              let url = Bundle.module.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        return (category, Image(nsImage: image))
    })
}

struct CommandCentreTrafficLayout {
    struct Comet {
        let event: CommandCentrePlayback.Event
        let route: CommandCentreGeometry.Route?
        let card: CGRect?
        var arrival: CGPoint? = nil
    }
    let comets: [Comet]
    func activeCount(at time: TimeInterval) -> Int {
        comets.filter { time >= $0.event.started && time - $0.event.started < 1.2 }.count
    }

    init(events: [CommandCentrePlayback.Event], geometry: CommandCentreGeometry, targets: [SessionSource], swarm: CommandCentreSwarmLayout) {
        comets = events.map { event in
            let hop = event.hop
            let index = targets.prefix(geometry.points.count).firstIndex { $0.id == hop.partyID }
            let sender = swarm.sprites.first { sprite in
                let drone = sprite.flight.drone
                return (hop.droneID != nil && (drone.id == hop.droneID || drone.id == "subagent:" + hop.droneID!))
                    || (hop.droneCategory != nil && drone.category == hop.droneCategory && drone.sessionID == hop.partyID)
            }
            let point = hop.kind == .incoming ? sender?.position(at: event.started, reduceMotion: false) : nil
            let satellite = geometry.satellites.first { $0.sessionIDs.contains(hop.partyID ?? "") }
            let destination = point ?? index.map { geometry.points[$0] }
            return Comet(event: event, route: satellite?.route ?? destination.map { geometry.flightRoute(to: $0) },
                         card: satellite?.frame ?? index.map { geometry.cardFrames[$0] }, arrival: satellite?.route.from)
        }
    }
}

enum CommandCentreActivityRenderer {
    static func connection(_ path: Path, context: inout GraphicsContext, real: Bool) {
        var glow = context
        glow.addFilter(.blur(radius: 3))
        glow.stroke(path, with: .color(DesignTokens.accent.opacity(0.12)), lineWidth: 6)
        context.stroke(path, with: .color(DesignTokens.accent.opacity(real ? 0.7 : 0.55)),
                       style: StrokeStyle(lineWidth: real ? 2 : 1.5, lineCap: .round))
    }
    static func draw(context: inout GraphicsContext, geometry: CommandCentreGeometry, swarm: CommandCentreSwarmLayout,
                     traffic: CommandCentreTrafficLayout, time: TimeInterval, reduceMotion: Bool) {
        for sprite in swarm.sprites {
            let opacity = sprite.opacity(at: time, reduceMotion: reduceMotion)
            guard opacity > 0 else { continue }
            let point = sprite.position(at: time, reduceMotion: reduceMotion)
            let diameter = sprite.diameter
            let frame = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2, width: diameter, height: diameter)
            var portrait = context
            portrait.opacity = opacity
            let color = sprite.flight.drone.category.map { DroneRegistry.droneColor(for: $0) } ?? DesignTokens.accent
            let outline = Path(roundedRect: frame, cornerRadius: diameter * DesignTokens.Layout.faceRadiusRatio)
            portrait.clip(to: outline)
            let image = sprite.flight.drone.category.flatMap { CommandCentreDronePortraits.images[$0] } ?? Image(systemName: "terminal.fill")
            portrait.draw(image, in: frame)
            var rim = context
            rim.opacity = opacity
            var glow = rim
            glow.addFilter(.blur(radius: 4))
            glow.stroke(outline, with: .color(color.opacity(0.22)), lineWidth: 7)
            rim.stroke(Path(roundedRect: frame.insetBy(dx: 2.5, dy: 2.5), cornerRadius: max(0, diameter * DesignTokens.Layout.faceRadiusRatio - 2.5)), with: .color(color), lineWidth: 5)
        }
        for badge in swarm.badges {
            context.draw(Text("+\(badge.count)").font(.system(size: 11, weight: .semibold)).foregroundColor(DesignTokens.textPrimary), at: badge.point)
        }
        for comet in traffic.comets {
            let age = time - comet.event.started
            guard age >= 0 && age < 1.2 else { continue }
            let incoming = comet.event.hop.kind == .incoming
            let color = incoming ? DesignTokens.accent : DesignTokens.warning
            if reduceMotion {
                if age < 0.5 {
                    let card = comet.card ?? CGRect(x: geometry.centre.x - 48, y: geometry.centre.y - 48, width: 96, height: 96)
                    context.stroke(Path(roundedRect: card.insetBy(dx: -2, dy: -2), cornerRadius: 10),
                                   with: .color(DesignTokens.warning.opacity(1 - age / 0.5)), lineWidth: 3)
                }
                continue
            }
            if age < 0.7, let route = comet.route {
                let phase = age / 0.7
                let t = incoming ? 1 - phase : phase
                let head = route.point(t)
                // Follow the same curve for the full 40pt tail. A straight tangent
                // can cut a keep-out corner even when the head is on the route.
                var tail = Path(); tail.move(to: head)
                var previous = head, distance: CGFloat = 0
                let direction: Double = incoming ? 1 : -1
                for sample in 1...200 {
                    let sampleT = min(1, max(0, t + direction * Double(sample) / 400))
                    let point = route.point(sampleT)
                    let segment = hypot(point.x - previous.x, point.y - previous.y)
                    if distance + segment >= 40 {
                        let fraction = (40 - distance) / max(0.001, segment)
                        previous = CGPoint(x: previous.x + (point.x - previous.x) * fraction,
                                           y: previous.y + (point.y - previous.y) * fraction)
                        tail.addLine(to: previous)
                        break
                    }
                    tail.addLine(to: point); distance += segment; previous = point
                    if sampleT == 0 || sampleT == 1 { break }
                }
                context.stroke(tail, with: .linearGradient(Gradient(colors: [color, color.opacity(0.05)]),
                    startPoint: head, endPoint: previous), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                context.fill(Path(ellipseIn: CGRect(x: head.x - 3.5, y: head.y - 3.5, width: 7, height: 7)), with: .color(color))
            }
            if incoming && age >= 0.7 {
                let progress = (age - 0.7) / 0.5
                let centre = comet.arrival ?? geometry.centre
                let radius = comet.arrival == nil ? 48 + progress * 28 : 7 + progress * 10
                let frame = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: frame), with: .color(DesignTokens.accent.opacity(1 - progress)), lineWidth: 3)
            }
        }
    }
}
