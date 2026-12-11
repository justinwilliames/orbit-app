import SwiftUI

/// The composer's slash commands. The app's own commands are done by the app, never sent as
/// text, and one only appears when the provider can honour it. Claude Code's commands
/// (`.cli`) are sent as the message text, as typing them in the terminal would.
struct ChatSlashCommand: Identifiable, Equatable {
    enum Action: Equatable { case newConversation, model, effort, clear, help, cli }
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

    /// The most rows the menu shows at once; typing more narrows the list.
    static let menuLimit = 8

    /// The commands the draft is typing: it starts with "/" and is one word so far.
    /// Empty for ordinary text, so "/path/to/file is broken" never opens the menu.
    /// The app's commands come first, then Claude Code's. A Claude Code command also
    /// matches on the part after a plugin prefix, so "/cav" finds "/caveman:caveman".
    static func matches(_ draft: String, in capabilities: ChatProviderCapabilities, cli: [ChatSlashCommand] = []) -> [ChatSlashCommand] {
        guard draft.hasPrefix("/"), !draft.contains(where: { $0.isWhitespace }), !draft.dropFirst().contains("/") else { return [] }
        let typed = draft.lowercased()
        let own = available(capabilities).filter { $0.name.hasPrefix(typed) }
        let bare = String(typed.dropFirst())
        let first = cli.filter { $0.name.lowercased().hasPrefix(typed) }
        let plugin = bare.isEmpty ? [] : cli.filter { command in
            !command.name.lowercased().hasPrefix(typed) &&
            command.name.split(separator: ":").dropFirst().contains { $0.lowercased().hasPrefix(bare) }
        }
        return Array((own + first + plugin).prefix(menuLimit))
    }

    // MARK: Claude Code's own commands

    /// Names the app answers itself, so Claude Code's command of the same name is not offered.
    static let appOwned: Set<String> = ["new", "model", "effort", "clear", "help"]

    /// What the menu says about Claude Code's commands it knows. Anything else is named by kind.
    static let cliDetails: [String: String] = [
        "compact": "Summarise to free up context",
        "context": "Show what fills the context",
        "usage": "Show plan usage",
        "cost": "Show plan usage",
        "mcp": "List MCP servers",
        "agents": "List agents",
        "init": "Write a CLAUDE.md",
        "recap": "Recap this session",
        "rename": "Rename this session",
        "review": "Review a pull request",
        "security-review": "Security review",
        "insights": "Report on recent sessions",
    ]

    /// Before Claude Code reports its commands (the first reply), the menu offers these.
    static let cliFallback = ["compact", "context", "usage", "mcp"]

    /// Claude Code's commands as menu rows. `names` come without the slash, as the CLI's
    /// `system/init` lists them; app-owned names, duplicates and blanks are dropped.
    static func cli(_ names: [String], skills: Set<String> = []) -> [ChatSlashCommand] {
        var seen = Set<String>()
        return names.compactMap { raw in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == "/" }),
                  !appOwned.contains(name.lowercased()), seen.insert(name.lowercased()).inserted else { return nil }
            let detail = cliDetails[name] ?? (skills.contains(name) ? "Skill" : "Claude Code command")
            return ChatSlashCommand(name: "/" + name, detail: detail, action: .cli)
        }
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
                            .lineLimit(1).truncationMode(.middle)
                            .frame(minWidth: 64, maxWidth: 180, alignment: .leading).fixedSize(horizontal: true, vertical: false)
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
        .frame(width: 320, alignment: .leading)
        .modifier(ChatComposerPanelChrome())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }
}

/// What /help shows: the commands this chat honours and the composer's keys.
struct ChatComposerHelp: View {
    let commands: [ChatSlashCommand]
    var cliCount = 0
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
            if cliCount > 0 {
                line("/…", "\(cliCount) Claude Code commands and skills; type / to find one")
            }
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
