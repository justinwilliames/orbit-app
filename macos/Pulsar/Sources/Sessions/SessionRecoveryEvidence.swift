import Foundation

/// Evidence belongs to one CLI transcript. Idle alone is never an unfinished task.
struct SessionRecoveryEvidence: Codable, Hashable, Sendable {
    var openTools = Set<String>()
    var transcriptTools: Set<String>?
    var backgroundJobs = Set<String>()
    var toolNames: [String: String] = [:]
    var unfinishedPlan = false
    var overnightPlan = false
    var turnEnded = false
    var permissionPending = false
    var permissionAt: Date?
    var limitMessage: String?
    var limitAt: Date?
    var resetAt: Date?
    var exitStatus: Int32?
    var exited = false
    var exitAt: Date?
    var intentionallyStopped = false
    var lastGrowthAt: Date?
    var lastUserTurnAt: Date?
    var turnStartedAt: Date?
    var processDiedAt: Date?
    var cwd: String?
    var permissionMode: String?
    var loop: SessionLoopEvidence?

    /// The small, rarely changing part the map needs; transcript evidence stays on the actor.
    var presentation: Self? {
        var value = Self()
        if !backgroundJobs.isEmpty { value.backgroundJobs = ["background"] }
        value.exited = exited; value.intentionallyStopped = intentionallyStopped; value.turnEnded = turnEnded
        for name in ["Agent", "Task", "Monitor"] where toolNames.values.contains(name) { value.toolNames[name] = name }
        return value == Self() ? nil : value
    }

    static let eligibilitySetting = "sessionRecovery.eligibilityMinutes"
    static var eligibilityWindow: TimeInterval {
        let minutes = UserDefaults.standard.object(forKey: eligibilitySetting) as? Double ?? 60
        return boundedWindow(minutes * 60)
    }
    static func boundedWindow(_ seconds: TimeInterval) -> TimeInterval {
        seconds.isFinite ? min(3600, max(1, seconds)) : 3600
    }
    static func recent(_ date: Date?, now: Date, window: TimeInterval) -> Bool {
        guard let date else { return false }
        return (0...boundedWindow(window)).contains(now.timeIntervalSince(date))
    }
    func eligible(now: Date, window: TimeInterval, liveProcess: Bool) -> Bool {
        guard !intentionallyStopped else { return false }
        return liveProcess || Self.recent(lastGrowthAt, now: now, window: window)
    }
    func recentLimit(now: Date, window: TimeInterval) -> Bool {
        limitMessage != nil && Self.recent(limitAt, now: now, window: window)
    }

    var needsMonitoring: Bool {
        !pendingTranscriptTools.isEmpty || !backgroundJobs.isEmpty || unfinishedPlan || overnightPlan || limitMessage != nil || permissionPending || exitStatus.map { $0 != 0 } == true || loop?.needsMonitoring == true
    }

    /// Only the latest transcript conversation entry establishes pending calls.
    /// Hook pre/post events cannot invent or resolve transcript calls.
    var pendingTranscriptTools: Set<String> { transcriptTools ?? [] }
    var cleanlyEnded: Bool { turnEnded && pendingTranscriptTools.isEmpty }
    var midTurn: Bool { !turnEnded && (turnStartedAt != nil || !pendingTranscriptTools.isEmpty) }
    var realPermissionPrompt: Bool { PermissionHookPrompt.awaitingPermission(self) }
    static func isConversation(_ raw: [String: Any]) -> Bool {
        ["assistant", "user"].contains(raw["type"] as? String ?? "") && raw["timestamp"] is String
    }

    mutating func tool(_ name: String, id: String, input: [String: Any]) {
        if id != name { openTools.remove(name); backgroundJobs.remove(name); toolNames[name] = nil }
        openTools.insert(id); toolNames[id] = name; turnEnded = false

        if input["run_in_background"] as? Bool == true { backgroundJobs.insert(id) }
        if name == "update_plan" || name.hasSuffix("__update_plan") || name == "TodoWrite" {
            let items = input["plan"] as? [[String: Any]] ?? input["todos"] as? [[String: Any]] ?? []
            unfinishedPlan = items.contains { ["pending", "in_progress"].contains($0["status"] as? String ?? "") }
            if !unfinishedPlan { overnightPlan = false }
        }
    }

    mutating func observe(_ raw: [String: Any], at: Date, includeLoop: Bool = true) {
        guard Self.isConversation(raw) else { return }
        if includeLoop {
            var evidence = loop ?? SessionLoopEvidence()
            evidence.observe(raw, at: at); loop = evidence
        }
        // Prefix scans retain final state; replaying the bounded tail may still build loop
        // evidence, but it must not rewind a newer conversation or recent user turn.
        guard at >= (lastGrowthAt ?? .distantPast) else { return }
        lastGrowthAt = max(lastGrowthAt ?? .distantPast, at)
        cwd = raw["cwd"] as? String ?? cwd
        let mode = raw["permissionMode"] as? String ?? raw["permission_mode"] as? String
        if let mode { permissionMode = mode }
        if raw["overnight_plan"] as? Bool == true { overnightPlan = true }
        let type = raw["type"] as? String ?? ""
        if let exitAt, at > exitAt, ["assistant", "user"].contains(type) { exited = false; exitStatus = nil }
        let message = raw["message"] as? [String: Any] ?? [:]
        let role = type
        let blocks = message["content"] as? [[String: Any]] ?? []
        let text = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        if role == "assistant", let limitAt, at > limitAt, !Self.isLimitMessage(text) { limitMessage = nil; resetAt = nil }
        // Assistant error fields are authoritative CLI output, not quoted user/tool text.
        if role == "assistant", raw["isApiErrorMessage"] as? Bool == true || Self.isLimitMessage(text) {
            if let limitAt, at > limitAt { limitMessage = nil; resetAt = nil }
            observeOutput(text + " " + (raw["result"] as? String ?? "") + " " + (raw["error"] as? String ?? ""), at: at)
        }
        if role == "user", !text.isEmpty, !text.contains("<task-notification>"),
           !blocks.contains(where: { $0["type"] as? String == "tool_result" }), raw["isMeta"] as? Bool != true {
            lastUserTurnAt = at; turnStartedAt = at; turnEnded = false; processDiedAt = nil
            if at >= (permissionAt ?? .distantPast) { permissionPending = false }
            limitMessage = nil; resetAt = nil; exited = false; exitStatus = nil
            if text.lowercased().contains("overnight plan") { overnightPlan = true }
        }
        // Pending belongs ONLY to the latest timestamped conversation entry. A
        // later result, user message or final text supersedes every older call.
        openTools.removeAll(); toolNames.removeAll()
        transcriptTools = []
        for block in blocks {
            if type == "assistant", block["type"] as? String == "tool_use", let id = block["id"] as? String {
                let name = block["name"] as? String ?? "tool"
                transcriptTools = (transcriptTools ?? []).union([id])
                tool(name, id: id, input: block["input"] as? [String: Any] ?? [:])
            }
            if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String {
                openTools.remove(id); transcriptTools?.remove(id); toolNames[id] = nil
                if at >= (permissionAt ?? .distantPast) { permissionPending = false }
                let result = raw["toolUseResult"] as? [String: Any] ?? [:]
                if backgroundJobs.contains(id) {
                    let content = block["content"] as? String ?? ""
                    let task = result["task_id"] as? String ?? result["taskId"] as? String ?? result["shell_id"] as? String ?? result["backgroundTaskId"] as? String ?? result["agentId"] as? String
                        ?? Self.backgroundID(content)
                    if let task { backgroundJobs.remove(id); backgroundJobs.insert(task) }
                }
            }
        }
        let result = raw["toolUseResult"] as? [String: Any] ?? [:]
        if let task = result["task_id"] as? String ?? result["taskId"] as? String,
           ["completed", "failed", "killed"].contains(result["status"] as? String ?? "") { backgroundJobs.remove(task) }
        if text.contains("<task-notification>"), let start = text.range(of: "<task-id>"),
           let end = text.range(of: "</task-id>", range: start.upperBound..<text.endIndex),
           text.contains("<status>completed</status>") || text.contains("<status>failed</status>") {
            backgroundJobs.remove(String(text[start.upperBound..<end.lowerBound]))
        }
        if message["stop_reason"] as? String == "end_turn" || message["stop_reason"] as? String == "stop"
            || raw["isFinal"] as? Bool == true || raw["subtype"] as? String == "turn_complete" { turnEnded = true }
        if role == "assistant", !blocks.contains(where: { $0["type"] as? String == "tool_use" }),
           message["stop_reason"] == nil, !text.isEmpty, raw["isApiErrorMessage"] as? Bool != true {
            // Persisted text-only assistant messages are final responses; streamed tool calls carry tool_use.
            turnEnded = true
        }
        if let code = raw["exit_code"] as? Int32 { exitStatus = code; exited = true; exitAt = at }
    }

    mutating func hook(_ event: String, body: [String: Any], at: Date) {
        cwd = body["cwd"] as? String ?? cwd
        permissionMode = body["permission_mode"] as? String ?? permissionMode
        let name = body["tool_name"] as? String ?? "tool"
        let id = body["tool_use_id"] as? String ?? name
        switch event {
        case "PreToolUse": exited = false; exitStatus = nil; tool(name, id: id, input: body["tool_input"] as? [String: Any] ?? [:])
        case "PostToolUse", "PostToolUseFailure":
            permissionPending = false
            openTools.remove(id)
            if body["tool_use_id"] == nil {
                for (key, tool) in toolNames where tool == name { openTools.remove(key); toolNames[key] = nil }
            }
            let result = body["tool_response"] as? [String: Any] ?? [:]
            if let task = result["task_id"] as? String ?? result["backgroundTaskId"] as? String,
               backgroundJobs.contains(id) { backgroundJobs.remove(id); backgroundJobs.insert(task) }
        case "PermissionRequest":
            if openTools.contains(id) { permissionPending = true; permissionAt = at }
        case "Notification":
            if body["notification_type"] as? String == "permission_prompt", !openTools.isEmpty { permissionPending = true; permissionAt = at }
        case "UserPromptSubmit":
            lastUserTurnAt = at; turnStartedAt = at; processDiedAt = nil
            intentionallyStopped = false; permissionPending = false; turnEnded = false; limitMessage = nil; resetAt = nil
        case "SessionStart": intentionallyStopped = false; permissionPending = false; turnEnded = false; limitMessage = nil; resetAt = nil
        case "Stop": turnEnded = true
        case "SessionEnd": exited = true; exitAt = at
        default: break
        }
    }

    private static let limitPhrases = ["usage limit reached", "usage limit exceeded", "usage limit has been reached", "you've hit your limit", "you have hit your limit", "rate limit reached", "out of extra usage"]
    private static func isLimitMessage(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return limitPhrases.contains { lower.hasPrefix($0) || lower.hasPrefix("claude ai " + $0) || lower.hasPrefix("you're " + $0) }
    }
    mutating func observeOutput(_ output: String, at: Date) {
        let lower = output.lowercased()
        guard Self.limitPhrases.contains(where: { lower.contains($0) }) else { return }
        limitMessage = "Usage limit"; limitAt = at
        resetAt = Self.resetTime(output, now: at)
    }

    private static func backgroundID(_ text: String) -> String? {
        let pattern = #"(?i)(?:background (?:with )?(?:ID|task)|agentId)[:\s]+([A-Za-z0-9_-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func resetTime(_ text: String, now: Date) -> Date? {
        // ISO timestamps and epoch reset values in structured CLI output.
        if let regex = try? NSRegularExpression(pattern: #"(?i)(?:(?:reset_at|resetAt|resets_at|resetsAt|reset_time)["\s:]+|usage limit reached\|)(\d{10,13})"#),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text), let value = Double(text[range]) {
            return Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1000 : value)
        }
        for pattern in [#"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)"#] {
            if let range = text.range(of: pattern, options: .regularExpression) {
                let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = iso.date(from: String(text[range])) ?? ISO8601DateFormatter().date(from: String(text[range])) { return date }
            }
        }
        let pattern = #"(?i)resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?(?:\s*\(([^)]+)\))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
        guard var hour = group(1).flatMap(Int.init), hour <= 23 else { return nil }
        if let period = group(3)?.lowercased() {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (period == "pm" ? 12 : 0)
        }
        var calendar = Calendar(identifier: .gregorian)
        if let name = group(4) {
            guard let zone = TimeZone(identifier: name) ?? TimeZone(abbreviation: name) else { return nil }
            calendar.timeZone = zone
        }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: group(2).flatMap(Int.init) ?? 0), matchingPolicy: .nextTime)
    }
}
