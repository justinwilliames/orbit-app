import Foundation
import Darwin

/// Read current bytes only on the user's Send, never while polling the inbox.
enum MissionPreview {
    static func url(_ raw: String) -> URL? {
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        if raw.hasPrefix("~/") { return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath) }
        guard let url = URL(string: raw), ["https", "http", "file"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
    static func read(_ preview: InboxAsk.Preview) async throws -> Data {
        if let text = preview.text { return Data(text.utf8) }
        guard let link = preview.url, let url = url(link) else {
            throw InboxOutbox.Failure("Preview unavailable; wait for a fresh draft")
        }
        if url.isFileURL { return try Data(contentsOf: url) }
        guard ["https", "http"].contains(url.scheme) else { throw InboxOutbox.Failure("Invalid preview URL") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw InboxOutbox.Failure("Preview unavailable; review it again")
        }
        return data
    }
}

enum MissionDelivery {
    static func transcript(home: URL, account: ClaudeAccount, session: String, cwd: String?) -> URL? {
        guard let cwd else { return nil }
        let real = (try? ChatWorkspace.realPath(URL(fileURLWithPath: cwd))) ?? cwd
        let project = real.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        return account.projects(home: home).appendingPathComponent(project).appendingPathComponent(session + ".jsonl")
    }
    static func hasUserTurn(_ text: String, in transcript: URL) -> Bool {
        guard let data = try? Data(contentsOf: transcript), data.count < 16_777_216 else { return false }
        return data.split(separator: 10).contains { line in
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  row["type"] as? String == "user", let message = row["message"] as? [String: Any],
                  message["role"] as? String == "user" else { return false }
            if let content = message["content"] as? String { return content == text }
            let blocks = message["content"] as? [[String: Any]] ?? []
            return blocks.contains { $0["type"] as? String == "text" && $0["text"] as? String == text }
        }
    }
    static func resumeCheck(_ cliID: String, _ localID: String?) async -> Bool {
        ownersAllowResume(cliID, localID, owners: await SessionProcessProbe.shared.recoveryOwners())
    }
    static func ownersAllowResume(_ cliID: String, _ localID: String?, owners: [SessionProcess]?) -> Bool {
        guard let owners else { return false }
        // An unidentified Claude process could be this desktop conversation. Absence
        // of an exact match is insufficient when process identity is incomplete.
        return !owners.contains {
            ($0.kind == .claude && $0.sessionID == nil) || $0.sessionID == cliID || (localID != nil && $0.sessionID == localID)
        }
    }
    static func processExists(_ pid: Int?) -> Bool {
        guard let pid, pid > 0 else { return false }
        return kill(Int32(pid), 0) == 0 || errno == EPERM
    }
    static func target(_ ask: InboxAsk, sessions: [LiveSession]) -> LiveSession? {
        sessions.first { $0.id == ask.target.session_local_id || $0.cliSessionId == ask.target.cli_session_id && ask.target.cli_session_id != nil || $0.id == ask.target.cli_session_id }
    }
    static func remoteURL(_ row: LiveSession) -> URL? {
        guard row.id.hasPrefix("local_"), row.remoteControl,
              row.modelRoute == nil || row.modelRoute?.provider == .claude,
              let bridge = row.bridgeSessionId,
              bridge.range(of: #"\Asession_[A-Za-z0-9]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://claude.ai/code/" + bridge)
    }
    @MainActor static func sendLabel(_ ask: InboxAsk, sessions: [LiveSession]) -> String {
        if InboxOutbox.canResume(ask, sessions: sessions) { return "Resume and send" }
        return limitation(ask, sessions: sessions) == nil ? "Send answer" : "Save answer"
    }
    @MainActor static func limitation(_ ask: InboxAsk, sessions: [LiveSession]) -> String? {
        if NativeChatModel.shared.ownsMissionTarget(ask.target) || InboxOutbox.canResume(ask, sessions: sessions)
            || target(ask, sessions: sessions).flatMap(remoteURL) != nil { return nil }
        if let row = target(ask, sessions: sessions), row.id.hasPrefix("local_") || ask.target.session_local_id != nil {
            return row.remoteControl ? "Remote Control link unavailable — use Copy answer." : "Remote Control is off — use Copy answer."
        }
        return "This session has no connected input transport. Your answer can be saved here; copy it to send it. Resume and send becomes available when the session has ended."
    }
}
