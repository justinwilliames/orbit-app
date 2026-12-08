import SwiftUI

/// What the three map lanes share. FROZEN: change only by agreement.
/// Layout (look) produces `MapGeometry`; motion draws over it; zoom transforms it.

/// The drawn map in content points, before any zoom. Pure data, stable ids.
struct MapGeometry: Equatable {
    struct Node: Equatable, Identifiable {
        enum Kind: Equatable { case pulsar, job, agent }
        var id: String
        /// Nearest drawn owner: an agent's starter, a job's Pulsar. nil for Pulsar.
        var parent: String?
        var kind: Kind
        /// The face or dot.
        var centre: CGPoint
        var radius: CGFloat
        /// Everything that must not touch anything else: face plus its words.
        var frame: CGRect
        /// Running agents started by this one that are counted here instead of drawn.
        var hiddenAgents = 0
    }
    struct Edge: Equatable, Identifiable {
        /// "parent>child", using node ids.
        var id: String
        var from: String
        var to: String
        /// Runs from the parent to the child. Never through text.
        var path: CGPath
    }
    var size: CGSize = .zero
    var nodes: [Node] = []
    var edges: [Edge] = []
    static let pulsarID = LiveMapGraph.centreID
    static func edgeID(_ parent: String, _ child: String) -> String { parent + ">" + child }
}

/// Screen = content * scale + offset. Scale 1 is fit. Owned by the zoom lane.
struct MapViewport: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    var transform: CGAffineTransform { CGAffineTransform(translationX: offset.width, y: offset.height).scaledBy(x: scale, y: scale) }
}

/// One real thing that happened. Nothing is ever invented: no evidence, no event.
struct MapEvent: Equatable, Identifiable {
    enum Kind: Equatable {
        /// Parent to child: started, or a message sent down.
        case started, brief
        /// Child to parent: a message, result or hand-back coming up.
        case result
        case finished
    }
    var id: String
    /// `MapGeometry.Edge.id`; an event whose edge is not drawn is dropped.
    var edge: String
    var kind: Kind
    var at: Date
}
