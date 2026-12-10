import SwiftUI

/// The composer's slash commands. Each one is done by the app itself, never sent as text,
/// and one only appears when the provider can honour it.
struct ChatSlashCommand: Identifiable, Equatable {
    enum Action: Equatable { case newConversation, model, effort, clear, help }
    let name: String
    let detail: String
    let action: Action
    var id: String { name }

    static let all: [ChatSlashCommand] = [
        ChatSlashCommand(name: "/new", detail: "Start a new conversation", action: .newConversation),
        ChatSlashCommand(name: "/model", detail: "Choose the model", action: .model),
        ChatSlashCommand(name: "/effort", detail: "Choose the effort", action: .effort),
        ChatSlashCommand(name: "/clear", detail: "Clear this draft", action: .clear),
        ChatSlashCommand(name: "/help", detail: "Commands and keys", action: .help),
    ]

    static func available(_ capabilities: ChatProviderCapabilities) -> [ChatSlashCommand] {
        all.filter {
            switch $0.action {
            case .model: return !capabilities.models.isEmpty
            case .effort: return !capabilities.efforts.isEmpty
            default: return true
            }
        }
    }

    /// The commands the draft is typing: it starts with "/" and is one word so far.
    /// Empty for ordinary text, so "/path/to/file is broken" never opens the menu.
    static func matches(_ draft: String, in capabilities: ChatProviderCapabilities) -> [ChatSlashCommand] {
        guard draft.hasPrefix("/"), !draft.contains(where: { $0.isWhitespace }), !draft.dropFirst().contains("/") else { return [] }
        let typed = draft.lowercased()
        return available(capabilities).filter { $0.name.hasPrefix(typed) }
    }
}

/// Keys the text box hands to an open menu before it treats them as typing.
enum ChatComposerMenuKey { case up, down, choose, close }

/// The menu above the composer while a command is being typed.
struct ChatSlashMenu: View {
    let commands: [ChatSlashCommand]
    let selection: Int
    let choose: (ChatSlashCommand) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                let selected = index == selection
                EventButton(id: "ChatComposer.slash_" + command.name.dropFirst(), surface: "chat", action: { choose(command) }) {
                    HStack(spacing: 10) {
                        Text(command.name).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(DesignTokens.text)
                            .frame(width: 64, alignment: .leading)
                        Text(command.detail).font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(selected ? DesignTokens.accentTint : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(ChatQuietButtonStyle())
                .accessibilityLabel(command.name + ", " + command.detail)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Text("Up and down to move · Return to choose · Esc to close")
                .font(.system(size: 10)).foregroundStyle(DesignTokens.textSecondary)
                .padding(.horizontal, 8).padding(.top, 4)
        }
        .padding(6)
        .frame(width: 300, alignment: .leading)
        .modifier(ChatComposerPanelChrome())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }
}

/// What /help shows: the commands this chat honours and the composer's keys.
struct ChatComposerHelp: View {
    let commands: [ChatSlashCommand]
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Commands and keys").font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                EventButton(id: "ChatComposer.help_close", surface: "chat", action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                }
                .buttonStyle(IconButtonStyle())
                .accessibilityLabel("Close help")
            }
            ForEach(commands) { command in line(command.name, command.detail) }
            Divider()
            line("Return", "Send, or queue while a reply is on its way")
            line("Shift-Return", "New line")
            line("Esc", "Stop the reply")
            line("⌘V", "Paste text, images or copied files")
        }
        .padding(10)
        .frame(width: 320, alignment: .leading)
        .modifier(ChatComposerPanelChrome())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands and keys")
    }
    private func line(_ key: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key).font(.system(size: 11, weight: .semibold, design: .monospaced)).frame(width: 92, alignment: .leading)
            Text(text).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
        }.accessibilityElement(children: .combine)
    }
}
