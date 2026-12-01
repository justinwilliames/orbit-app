import Foundation

/// Only observes a reply after the user has sent the staged voice draft themselves.
/// No clicks, key events, focus changes, or network requests are issued here.
struct WebVoiceReply {
    struct Snapshot: Equatable {
        var users: [String]
        var assistants: [String]
        var responding: Bool
        init(users: [String] = [], assistants: [String] = [], responding: Bool = false) {
            self.users = users; self.assistants = assistants; self.responding = responding
        }
        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let users = value["users"] as? [String],
                  let assistants = value["assistants"] as? [String], let responding = value["responding"] as? Bool else { return nil }
            self.init(users: users, assistants: assistants, responding: responding)
        }
    }
    static let snapshotScript = """
        (() => {
            const texts = selector => [...document.querySelectorAll(selector)]
                .filter(e => !e.isContentEditable && !e.closest('[contenteditable="true"]'))
                .map(e => (e.innerText || '').trim());
            return {
                users: texts('[data-testid="user-message"], [data-message-author-role="user"], [data-is-user-message="true"]'),
                assistants: texts('[data-testid="assistant-message"], [data-message-author-role="assistant"], [data-is-assistant-message="true"], .font-claude-message'),
                responding: !!document.querySelector('[data-testid="stop-button"], button[aria-label="Stop response"], button[aria-label="Stop generating"]')
            };
        })()
        """
    let text: String
    let baseline: Snapshot
    private var candidate = ""
    private var stableSince: Date?
    private(set) var completed = false
    init(text: String, baseline: Snapshot) { self.text = text; self.baseline = baseline }
    mutating func update(_ snapshot: Snapshot, now: Date) -> String? {
        guard !completed, snapshot.users.dropFirst(baseline.users.count).contains(where: { $0.contains(text) }),
              snapshot.assistants.count > baseline.assistants.count,
              let reply = snapshot.assistants.last, !reply.isEmpty else { return nil }
        if snapshot.responding || candidate != reply {
            candidate = reply; stableSince = snapshot.responding ? nil : now
            return nil
        }
        guard let since = stableSince, now.timeIntervalSince(since) >= 3 else {
            if stableSince == nil { stableSince = now }
            return nil
        }
        completed = true
        return reply
    }
}
