import AppKit
import SwiftUI

/// One keyboard shortcut of the chat, as the Actions panel lists it.
struct ChatShortcut: Identifiable, Equatable {
    enum Action: String { case actions, newConversation, focusComposer, stop, copyLastReply, jumpToTop, jumpToLatest }
    let action: Action
    let title: String
    /// What the Actions panel shows, for example "⌘⇧C".
    let display: String
    /// The key and modifiers as AppKit reports them; nil for Esc, which the shell handles itself.
    let key: String?
    let modifiers: NSEvent.ModifierFlags
    var id: String { action.rawValue }

    static func == (a: Self, b: Self) -> Bool { a.action == b.action && a.key == b.key && a.modifiers == b.modifiers }
}

enum ChatShortcuts {
    static let upArrow = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    static let downArrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)

    /// Search history (⌘F) is left out until a history search exists to receive it.
    static let all: [ChatShortcut] = [
        .init(action: .actions, title: "Show or hide actions", display: "⌘K", key: "k", modifiers: .command),
        .init(action: .newConversation, title: "New conversation", display: "⌘N", key: "n", modifiers: .command),
        .init(action: .focusComposer, title: "Type a message", display: "⌘L", key: "l", modifiers: .command),
        .init(action: .stop, title: "Stop the reply or close the preview", display: "Esc", key: nil, modifiers: []),
        .init(action: .copyLastReply, title: "Copy the last reply", display: "⌘⇧C", key: "c", modifiers: [.command, .shift]),
        .init(action: .jumpToTop, title: "Jump to the first message", display: "⌘↑", key: upArrow, modifiers: .command),
        .init(action: .jumpToLatest, title: "Jump to the latest message", display: "⌘↓", key: downArrow, modifiers: .command),
    ]

    /// Shortcuts the Command Centre window already owns (View menu and other modules).
    /// The chat must not take any of them.
    static let reservedByWindow: [(key: String, modifiers: NSEvent.ModifierFlags, owner: String)] =
        (1...9).map { ("\($0)", NSEvent.ModifierFlags.command, "View menu: saved view \($0)") }
        + (1...ModuleID.toggleOrder.count).map { ("\($0)", [.command, .option], "View menu: show module \($0)") }
        + [("m", [.command, .shift], "View menu: Move module"), ("e", [.command, .shift], "View menu: Expand focused module"),
           (",", .command, "View menu: Settings"), ("r", .command, "View menu: Reload focused panel"),
           ("f", [.control, .command], "View menu: Full Screen"), ("f", .command, "Live map: Search"),
           ("a", [.command, .shift], "Agent bar"), ("q", .command, "Quit"), ("w", .command, "Close window"),
           ("c", .command, "Copy"), ("v", .command, "Paste"), ("x", .command, "Cut"), ("a", .command, "Select all"),
           ("z", .command, "Undo")]

    /// Pairs of shortcuts that share a key and modifiers, inside the table or with the window.
    static func clashes(_ table: [ChatShortcut] = all) -> [String] {
        let relevant: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        var found: [String] = []
        let keyed = table.filter { $0.key != nil }
        for (i, a) in keyed.enumerated() {
            for b in keyed.dropFirst(i + 1) where a.key == b.key && a.modifiers.intersection(relevant) == b.modifiers.intersection(relevant) {
                found.append("\(a.display): \(a.title) and \(b.title)")
            }
            for r in reservedByWindow where r.key == a.key && r.modifiers.intersection(relevant) == a.modifiers.intersection(relevant) {
                found.append("\(a.display): \(a.title) and \(r.owner)")
            }
        }
        return found
    }

    static func shortcut(_ action: ChatShortcut.Action) -> ChatShortcut { all.first { $0.action == action }! }

    /// The most recent reply text, or nil when there is none yet.
    static func lastReply(in entries: [ChatEntry]) -> String? {
        entries.last { $0.kind == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text
    }

    /// SwiftUI's form of a table key, for `.keyboardShortcut`.
    static func keyEquivalent(_ shortcut: ChatShortcut) -> KeyEquivalent? {
        switch shortcut.key {
        case nil: return nil
        case upArrow?: return .upArrow
        case downArrow?: return .downArrow
        case let key?: return KeyEquivalent(Character(key))
        }
    }
    static func eventModifiers(_ shortcut: ChatShortcut) -> EventModifiers {
        var out: EventModifiers = []
        if shortcut.modifiers.contains(.command) { out.insert(.command) }
        if shortcut.modifiers.contains(.shift) { out.insert(.shift) }
        if shortcut.modifiers.contains(.option) { out.insert(.option) }
        if shortcut.modifiers.contains(.control) { out.insert(.control) }
        return out
    }
}

/// Invisible buttons that carry the chat's keyboard shortcuts while the chat is in the key window.
/// ⌘↑ and ⌘↓ stand aside while the message box has text, where they move the cursor instead.
struct ChatShortcutKeys: View {
    var composerHasText: Bool
    var perform: (ChatShortcut.Action) -> Void
    var body: some View {
        ZStack {
            ForEach(ChatShortcuts.all.filter { $0.key != nil && $0.action != .actions }) { shortcut in
                if let key = ChatShortcuts.keyEquivalent(shortcut) {
                    EventButton(id: "NativeChatView.shortcut." + shortcut.action.rawValue, surface: "chat", shortcut.title) { perform(shortcut.action) }
                        .keyboardShortcut(key, modifiers: ChatShortcuts.eventModifiers(shortcut))
                        .disabled(composerHasText && (shortcut.action == .jumpToTop || shortcut.action == .jumpToLatest))
                }
            }
        }
        .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The shortcut list in the Actions panel.
struct ChatShortcutList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Keyboard shortcuts").font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(ChatShortcuts.all) { shortcut in
                HStack(spacing: 8) {
                    Text(shortcut.display).font(.system(size: 11, weight: .medium).monospaced())
                        .foregroundStyle(DesignTokens.text)
                        .frame(minWidth: 40, alignment: .leading)
                    Text(shortcut.title).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(shortcut.title + ", " + spoken(shortcut.display))
            }
        }
    }
    private func spoken(_ display: String) -> String {
        display.replacingOccurrences(of: "⌘", with: "Command ").replacingOccurrences(of: "⇧", with: "Shift ")
            .replacingOccurrences(of: "↑", with: "Up Arrow").replacingOccurrences(of: "↓", with: "Down Arrow")
    }
}
