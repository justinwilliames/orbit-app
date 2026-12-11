import Foundation

/// What one agent on the live map is doing, for its ring, badge and the line under its name.
///
/// Justin, 11 Dec 2026: "greyed out should be like a dead/idle agent". Grey is for `.idle`,
/// `.stopped`, and `.done` once `DesignTokens.MapStatus.doneDim` has passed. Every working or
/// waiting state keeps full colour. The cases are listed in the order they win.
enum AgentMapStatus: Equatable {
    /// A question, an approval or a permission prompt is open.
    case needsYou
    /// Blocked by the desktop app, a denied permission, or tool calls failing in a row.
    case error
    /// Its line is playing.
    case speaking
    /// A tool call or command is in flight: the program and when it started.
    case runningCommand(String, since: Date)
    /// Live helper agents below it, however deep.
    case waitingOnHelpers(Int)
    /// A monitor, sleep or wake-up is armed; what it waits for, when known.
    case waitingOutside(String?)
    /// Written recently, or mid-turn and not yet quiet for `stalledAfter`.
    case thinking
    /// A turn left open with nothing written, no command and no helpers.
    case stalled(since: Date)
    /// Finished.
    case done(at: Date)
    /// Cancelled by the person.
    case stopped
    /// No open turn and nothing running.
    case idle

    /// Precedence, highest first. Two signals at once show the lower rank.
    var rank: Int {
        switch self {
        case .needsYou: return 0
        case .error: return 1
        case .speaking: return 2
        case .runningCommand: return 3
        case .waitingOnHelpers: return 4
        case .waitingOutside: return 5
        case .thinking: return 6
        case .stalled: return 7
        case .done: return 8
        case .stopped: return 9
        case .idle: return 10
        }
    }

    /// A stable name per case, for view identity, tests and screenshots.
    var kind: String {
        switch self {
        case .needsYou: return "needs-you"
        case .error: return "error"
        case .speaking: return "speaking"
        case .runningCommand: return "running-command"
        case .waitingOnHelpers: return "waiting-on-helpers"
        case .waitingOutside: return "waiting-outside"
        case .thinking: return "thinking"
        case .stalled: return "stalled"
        case .done: return "done"
        case .stopped: return "stopped"
        case .idle: return "idle"
        }
    }

    /// The only grey states.
    func isGrey(now: Date) -> Bool {
        switch self {
        case .idle, .stopped: return true
        case .done(let at): return now.timeIntervalSince(at) >= DesignTokens.MapStatus.doneDim
        default: return false
        }
    }

    /// Something is happening: the lines to it stay lit and its glow stays on.
    var isActive: Bool {
        switch self {
        case .speaking, .runningCommand, .waitingOnHelpers, .thinking: return true
        default: return false
        }
    }

    /// The words under the name when the state has its own, else nil and the row's own words show.
    func label(now: Date) -> String? {
        switch self {
        case .runningCommand(let program, let since): return program + " · " + Self.age(since, now: now)
        case .waitingOutside(let thing): return thing.map { "waiting · " + $0 } ?? "waiting"
        case .stalled(let since): return "stalled · " + Self.age(since, now: now)
        default: return nil
        }
    }

    /// The same words for the screen reader, with the state named first.
    func spoken(now: Date) -> String {
        switch self {
        case .needsYou: return "Needs you"
        case .error: return "Blocked"
        case .speaking: return "Speaking"
        case .runningCommand: return "Running " + (label(now: now) ?? "a command")
        case .waitingOnHelpers(let n): return "Waiting on " + plural(n, "helper")
        case .waitingOutside: return label(now: now)?.capitalizedFirst ?? "Waiting"
        case .thinking: return "Thinking"
        case .stalled: return label(now: now)?.capitalizedFirst ?? "Stalled"
        case .done: return "Done"
        case .stopped: return "Stopped"
        case .idle: return "Idle"
        }
    }

    /// "3m", "1h 5m", or "<1m".
    static func age(_ since: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(since)) / 60)
        if minutes < 1 { return "<1m" }
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
    }

    // MARK: - Signals

    /// Everything the state is decided from, read from data the app already has.
    struct Signals: Equatable {
        var needsYou = false
        var blocked = false
        var permissionDenied = false
        /// Failed tool calls in a row.
        var failures = 0
        var speaking = false
        /// Program and start of a command in flight.
        var command: String? = nil
        var commandSince: Date? = nil
        var helpers = 0
        /// Armed wait. `outsideArmed` without `outside` means the thing waited on is unknown.
        var outsideArmed = false
        var outside: String? = nil
        /// Mid-turn: a tool call or a thought is open.
        var turnOpen = false
        /// The process says it is busy, or the harness has not marked the agent finished.
        var processAlive = false
        var lastWrite: Date
        var endedAt: Date? = nil
        var cancelled = false
    }

    /// The state, by the precedence in `rank`.
    static func resolve(_ s: Signals, now: Date) -> AgentMapStatus {
        let tokens = DesignTokens.MapStatus.self
        let quiet = now.timeIntervalSince(s.lastWrite)
        if s.needsYou { return .needsYou }
        if s.blocked || s.permissionDenied || s.failures >= tokens.errorFailures { return .error }
        if s.speaking { return .speaking }
        if let command = s.command { return .runningCommand(command, since: s.commandSince ?? s.lastWrite) }
        if s.helpers > 0 { return .waitingOnHelpers(s.helpers) }
        if s.outsideArmed { return .waitingOutside(s.outside) }
        if s.turnOpen {
            // Mid-thought an agent writes nothing for minutes; only a long silence with no process is a stall.
            if s.processAlive || quiet < tokens.stalledAfter { return .thinking }
            return .stalled(since: s.lastWrite)
        }
        if s.endedAt == nil, !s.cancelled, quiet < tokens.thinkingWindow { return .thinking }
        if let ended = s.endedAt { return .done(at: ended) }
        if s.cancelled { return .stopped }
        return .idle
    }

    /// Tools that wait on the world rather than work.
    static let waitTools: Set<String> = ["Monitor", "ScheduleWakeup", "Sleep", "Wait"]
    /// Tools whose work is a helper agent, counted as helpers rather than a command.
    static let helperTools: Set<String> = ["Agent", "Task"]
    /// Tools whose input is a shell command: the label names the program, not the tool.
    static let shellTools: Set<String> = ["Bash", "exec_command", "shell"]

    /// Signals for one live row.
    static func signals(_ row: LiveSession, helpers: Int, needsYou: Bool, blocked: Bool, speaking: Bool, now: Date) -> Signals {
        var s = Signals(lastWrite: row.lastActivityAt)
        s.needsYou = needsYou || row.hasOpenQuestion
        s.blocked = blocked
        // Only the latest failure is on the row today, so this counts at most one.
        s.failures = row.status.contains(" failed") && row.state != .ended ? 1 : 0
        s.speaking = speaking
        s.helpers = helpers
        let tool = row.pendingToolCall?.tool ?? row.tool
        let command = row.pendingToolCall?.command
        let alive = row.processGone != true
        if row.state == .tool, let tool {
            if waitTools.contains(tool) || (tool == "Bash" && command.map(isSleep) == true) {
                s.outsideArmed = true; s.outside = tool == "Bash" ? "sleep" : waitWords(tool)
            } else if !helperTools.contains(tool) {
                s.command = (shellTools.contains(tool) ? program(command) : nil) ?? tool; s.commandSince = row.lastActivityAt
            }
        }
        if s.command == nil, !s.outsideArmed, row.runsCommand == true, row.processBusy != true {
            s.command = program(command ?? row.lastAction) ?? "command"; s.commandSince = row.lastActivityAt
        }
        // A background job or monitor it left armed when its turn ended, while its process lives.
        if s.command == nil, !s.outsideArmed, alive, row.isRunning, row.state != .thinking, row.state != .tool {
            if row.recoveryEvidence?.toolNames["Monitor"] != nil { s.outsideArmed = true; s.outside = "monitor" }
            else if row.recoveryEvidence?.backgroundJobs.isEmpty == false { s.command = "background task"; s.commandSince = row.lastActivityAt }
        }
        s.turnOpen = row.state == .thinking || row.state == .tool || row.processBusy == true
        s.processAlive = row.processBusy == true || row.isOpenAgent(at: now)
        if row.state == .ended { s.endedAt = row.lastTurnEndedAt ?? row.lastActivityAt }
        s.cancelled = row.recoveryEvidence?.intentionallyStopped == true
        return s
    }

    static func of(_ row: LiveSession, helpers: Int, needsYou: Bool, blocked: Bool, speaking: Bool, now: Date) -> AgentMapStatus {
        resolve(signals(row, helpers: helpers, needsYou: needsYou, blocked: blocked, speaking: speaking, now: now), now: now)
    }

    /// Live helpers below each row, however deep, by the map's own rule for who is alive.
    static func liveHelpers(_ rows: [LiveSession], now: Date) -> [String: Int] {
        let children = Dictionary(grouping: rows.filter { $0.parentId != nil }, by: { $0.parentId! })
        var alive: [String: Bool] = [:]
        for row in rows {
            let own = MapPresence.ownState(row, now: now)
            alive[row.id] = own != nil && own != .finished
        }
        var memo: [String: Int] = [:]
        func below(_ id: String, _ seen: Set<String>) -> Int {
            if let hit = memo[id] { return hit }
            var total = 0
            for child in children[id] ?? [] where !seen.contains(child.id) {
                let deeper = below(child.id, seen.union([child.id]))
                total += (alive[child.id] == true || deeper > 0 ? 1 : 0) + deeper
            }
            memo[id] = total
            return total
        }
        var out: [String: Int] = [:]
        for row in rows { let n = below(row.id, [row.id]); if n > 0 { out[row.id] = n } }
        return out
    }

    // MARK: - Words

    private static func isSleep(_ command: String) -> Bool {
        lastSegment(command).first == "sleep"
    }
    private static func waitWords(_ tool: String) -> String {
        switch tool {
        case "Monitor": return "monitor"
        case "ScheduleWakeup": return "wake-up"
        default: return tool.lowercased()
        }
    }
    /// The words of the last command in a chain, without leading variable assignments.
    private static func lastSegment(_ command: String) -> [String] {
        let segment = command.components(separatedBy: "&&").last?.components(separatedBy: ";").last ?? command
        return segment.split(whereSeparator: \.isWhitespace).map(String.init).drop { $0.contains("=") }.map { $0 }
    }
    private static let interpreters: Set<String> = ["bash", "sh", "zsh", "python", "python3", "node", "ruby", "perl"]
    private static let toolchains: Set<String> = ["swift", "npm", "pnpm", "yarn", "cargo", "go", "make", "gh", "git", "uv", "xcodebuild", "npx", "bun", "deno"]
    /// The program a command runs, as "build.sh" or "swift test". Arguments can carry secrets, so only
    /// short plain words survive, and nothing else of the command is kept.
    static func program(_ command: String?) -> String? {
        guard let command else { return nil }
        let words = lastSegment(command)
        guard let first = words.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
        let next = words.dropFirst().first { !$0.hasPrefix("-") }
        var name = first
        if interpreters.contains(first), let next { name = (next as NSString).lastPathComponent }
        else if toolchains.contains(first), let next, safe(next) { name = first + " " + next }
        return safe(name.replacingOccurrences(of: " ", with: "")) ? name : nil
    }
    private static func safe(_ word: String) -> Bool {
        word.count <= 24 && word.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
            && !["token", "secret", "password", "key"].contains(where: word.lowercased().contains)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
