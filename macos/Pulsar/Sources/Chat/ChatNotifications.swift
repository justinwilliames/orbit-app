import AppKit
import Foundation
import UserNotifications

/// Posts a system notification. Tests inject a recorder, so no test ever posts a real one.
@MainActor
protocol ChatNotificationPosting: AnyObject {
    /// Asks once, the first time a notification is needed. Returns whether posting is allowed.
    func authorize() async -> Bool
    func post(identifier: String, title: String, body: String)
}

/// Tells the reader a reply has landed when they are not looking at the chat: the app is not
/// frontmost, or the chat module is hidden. Clicking the notification opens the chat.
@MainActor
final class ChatReplyNotifier {
    static let shared = ChatReplyNotifier()
    /// The Actions toggle; on unless the reader turns it off.
    static let enabledKey = "chat.notifyOnReply"
    static let identifierPrefix = "pulsar.chat.reply."

    let poster: ChatNotificationPosting
    let defaults: UserDefaults
    var isAppActive: () -> Bool
    /// The shell keeps this current: true while the chat module is on screen.
    var chatVisible = false
    private var authorized: Bool?

    init(poster: ChatNotificationPosting? = nil, defaults: UserDefaults = UISnapshotMode.defaults,
         isAppActive: @escaping () -> Bool = { NSApp?.isActive ?? false }) {
        // Snapshot runs and the test runner never reach the real notification centre.
        self.poster = poster ?? (UISnapshotMode.enabled || Self.underTest ? ChatSilentPoster() : ChatSystemPoster())
        self.defaults = defaults
        self.isAppActive = isAppActive
    }

    nonisolated static var underTest: Bool { NSClassFromString("XCTestCase") != nil }

    var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    /// The decision, kept pure for tests.
    nonisolated static func shouldNotify(enabled: Bool, appActive: Bool, chatVisible: Bool, reply: String, isError: Bool) -> Bool {
        enabled && !isError && !(appActive && chatVisible) && !firstLine(reply).isEmpty
    }

    /// The first line of the reply with markdown markers removed, at most 140 characters.
    nonisolated static func firstLine(_ reply: String) -> String {
        let line = reply.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("```") } ?? ""
        var text = line
        while let first = text.first, "#>-*+".contains(first) { text.removeFirst() }
        text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespaces)
        return text.count > 140 ? String(text.prefix(139)) + "…" : text
    }

    /// Called when a turn ends. Returns true when a notification was handed to the poster.
    @discardableResult
    func turnFinished(reply: String, isError: Bool) async -> Bool {
        guard Self.shouldNotify(enabled: enabled, appActive: isAppActive(), chatVisible: chatVisible, reply: reply, isError: isError) else { return false }
        if authorized == nil { authorized = await poster.authorize() }
        guard authorized == true else { return false }
        poster.post(identifier: Self.identifierPrefix + UUID().uuidString, title: "Reply ready", body: Self.firstLine(reply))
        return true
    }

    /// What a click on the notification does: bring the app forward and show the chat.
    static func openChat() {
        if !UISnapshotMode.enabled { AppDelegate.shared?.openCommandCentre() }
        NotificationCenter.default.post(name: SessionLink.showOrchestrator, object: nil)
        NativeChatModel.shared.focusComposer()
    }
}

/// Used in snapshot runs and tests: never asks, never posts.
@MainActor
final class ChatSilentPoster: ChatNotificationPosting {
    func authorize() async -> Bool { false }
    func post(identifier: String, title: String, body: String) {}
}

/// The real poster. Permission is requested lazily, on the first reply that needs it.
@MainActor
final class ChatSystemPoster: NSObject, ChatNotificationPosting, UNUserNotificationCenterDelegate {
    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }
    func authorize() async -> Bool {
        // Nothing else in the app handles notification clicks; never replace a delegate that does.
        if center.delegate == nil { center.delegate = self }
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional: return true
        case .notDetermined: return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        default: return false
        }
    }
    func post(identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let isChat = response.notification.request.identifier.hasPrefix(ChatReplyNotifier.identifierPrefix)
        Task { @MainActor in
            if isChat { ChatReplyNotifier.openChat() }
            completionHandler()
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // The app can be frontmost with the chat hidden; the banner still shows then.
        completionHandler([.banner, .sound])
    }
}

/// VoiceOver hears when a reply finishes, wherever focus is.
enum ChatAnnouncer {
    static func text(isError: Bool) -> String { isError ? "Reply ended with an error" : "Reply finished" }
    @MainActor static func replyFinished(isError: Bool) {
        let text = text(isError: isError)
        NSAccessibility.post(element: NSApp?.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
