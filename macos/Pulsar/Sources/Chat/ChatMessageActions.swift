import AppKit
import SwiftUI

/// What a person can do with one message. Provider-neutral: it reads only `ChatEntry`.
enum ChatMessageAction: String, CaseIterable, Identifiable {
    case copy, retry, edit
    var id: String { rawValue }
    var title: String {
        switch self {
        case .copy: "Copy"
        case .retry: "Retry"
        case .edit: "Edit"
        }
    }
    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .retry: "arrow.clockwise"
        case .edit: "pencil"
        }
    }
    /// What VoiceOver reads and the tooltip shows.
    var help: String {
        switch self {
        case .copy: "Copy message"
        case .retry: "Retry: send the same prompt again. The earlier reply stays."
        case .edit: "Edit: put this message back in the composer. Sending it starts a branch from here; the original stays in history."
        }
    }
}

enum ChatMessageActions {
    /// Copy on every user and assistant message; Retry on the last reply once it is complete;
    /// Edit on a user message with text.
    static func available(for entry: ChatEntry, in entries: [ChatEntry], busy: Bool) -> [ChatMessageAction] {
        switch entry.kind {
        case .user:
            var actions: [ChatMessageAction] = []
            if !entry.text.isEmpty { actions.append(.copy) }
            if !busy && (!entry.text.isEmpty || !entry.images.isEmpty) { actions.append(.edit) }
            return actions
        case .assistant:
            var actions: [ChatMessageAction] = entry.text.isEmpty ? [] : [.copy]
            if !busy, entries.last(where: { $0.kind == .assistant })?.id == entry.id, prompt(for: entry, in: entries) != nil {
                actions.append(.retry)
            }
            return actions
        default:
            return []
        }
    }

    /// The user message that produced this reply: the nearest one above it.
    static func prompt(for reply: ChatEntry, in entries: [ChatEntry]) -> ChatEntry? {
        guard let index = entries.firstIndex(where: { $0.id == reply.id }) else { return nil }
        return entries[..<index].last { $0.kind == .user }
    }

    /// The text Copy puts on the pasteboard: the message's markdown source, unchanged.
    static func copyPayload(for entry: ChatEntry) -> String { entry.text }

    static func copy(_ entry: ChatEntry, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(copyPayload(for: entry), forType: .string)
    }

    /// Runs an action. Retry sends the prompt again as a new turn; Edit stages the message in
    /// the composer. Neither rewrites history: the earlier replies stay in the conversation.
    @MainActor
    static func perform(_ action: ChatMessageAction, on entry: ChatEntry, model: NativeChatModel, pasteboard: NSPasteboard = .general) {
        switch action {
        case .copy: copy(entry, to: pasteboard)
        case .retry: if let prompt = prompt(for: entry, in: model.entries) { model.resend(prompt.id) }
        case .edit: model.edit(entry.id)
        }
    }
}

/// The small row of actions under a message. It shows while the pointer is over the message
/// or while one of its buttons has keyboard focus; it keeps its space when hidden so the
/// transcript does not jump. VoiceOver reaches the same actions as named row actions.
struct ChatMessageActionBar: View {
    let actions: [ChatMessageAction]
    var visible: Bool
    var perform: (ChatMessageAction) -> Void
    @State private var copied = false
    @FocusState private var focused: ChatMessageAction?
    @Environment(\.chatMessageActionsPinned) private var pinned

    var body: some View {
        HStack(spacing: 2) {
            ForEach(actions) { action in
                EventButton(id: "ChatMessageAction." + action.rawValue, surface: "chat", action: {
                    perform(action)
                    if action == .copy {
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: action == .copy && copied ? "checkmark" : action.symbol).accessibilityHidden(true)
                        Text(action == .copy && copied ? "Copied" : action.title)
                    }
                    .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ChatQuietButtonStyle())
                .focused($focused, equals: action)
                .help(action.help)
                .accessibilityLabel(action == .copy && copied ? "Copied" : action.help)
            }
        }
        .frame(height: 22)
        .opacity(visible || pinned || focused != nil ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: visible)
    }
}

private struct ChatMessageActionsPinnedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Shows message actions without hover: for review captures, or a host that wants them always visible.
    var chatMessageActionsPinned: Bool {
        get { self[ChatMessageActionsPinnedKey.self] }
        set { self[ChatMessageActionsPinnedKey.self] = newValue }
    }
}
