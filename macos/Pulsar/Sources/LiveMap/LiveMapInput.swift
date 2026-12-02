import Foundation

/// The only thing the live map draws from. Truth produces it, the view consumes it, and
/// neither reaches past it. FROZEN: change it only by agreement between both sides.
struct LiveMapInput: Equatable, Sendable {
    /// Running work only. Order carries no meaning; ids are stable for the life of the work.
    var nodes: [Node] = []
    /// Jobs that are open but not working. A count only, never drawn as nodes.
    var idleJobs = 0
    /// What really happened recently, oldest first. One pulse per event; nothing invented.
    var events: [Event] = []
    /// Who is audibly speaking now, as a node id. nil when nobody is.
    var speaker: String?
    /// When the last good read finished; nil before the first one.
    var checkedAt: Date?

    /// Pulsar itself is the centre and is not a node. `nodes` empty means Idle.
    static let centreID = "pulsar-orchestrator"

    struct Node: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case job, agent }
        enum State: Equatable, Sendable { case working, waitingOnUser }
        var id: String
        /// `centreID` for a job; the owning job or agent id for an agent. Always resolvable.
        var parent: String
        var kind: Kind
        var state: State = .working
        /// Job title, or the agent's character or role name.
        var name: String
        /// What it is doing: its title or last status, never invented words. Empty if unknown.
        var words: String
        /// Cast category for a face; nil means no character (a Codex process): draw a symbol.
        var category: String?
        var startedAt: Date
        /// Only when the agent published a real plan. nil means no ring.
        var steps: Steps?
    }
    struct Steps: Equatable, Sendable {
        var done: Int
        var total: Int
    }
    struct Event: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case brief, result }
        var id: String
        /// Node ids (or `centreID`). A brief travels out from the parent; a result travels back.
        var from: String
        var to: String
        var kind: Kind
        var at: Date
    }
}
