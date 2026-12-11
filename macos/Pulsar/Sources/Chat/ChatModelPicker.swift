import SwiftUI

extension ChatProviderCapabilities {
    /// The Claude Code CLI seat: `--model` aliases and `--effort` levels as the CLI takes them.
    /// Images go inline; any other file goes as a path to a copy in the chat folder.
    static let claudeCodeCLI = ChatProviderCapabilities(
        imageTypes: ChatImageAttach.accepted,
        fileTypes: ["*/*"],
        models: [ChatModelOption(id: "opus", label: "Opus"), ChatModelOption(id: "sonnet", label: "Sonnet"),
                 ChatModelOption(id: "haiku", label: "Haiku")],
        efforts: ["low", "medium", "high", "xhigh", "max"],
        canInterrupt: true, canResume: true, canBranch: true, runsTools: true)
}

/// Labels for whatever the capabilities offer. Nil is the provider's own default.
enum ChatModelPickerText {
    static func model(_ id: String?, in capabilities: ChatProviderCapabilities) -> String {
        guard let id, !id.isEmpty else { return "Default model" }
        return capabilities.models.first { $0.id == id }?.label ?? id
    }
    static func effort(_ level: String?) -> String {
        guard let level, !level.isEmpty else { return "Default" }
        switch level {
        case "xhigh": return "Extra high"
        default: return level.prefix(1).uppercased() + level.dropFirst()
        }
    }
    /// The composer button: "Opus · High", "Default model". A provider with efforts but no
    /// model list (Codex) names the effort only: "Effort · High".
    static func button(_ options: ChatLaunchOptions, _ capabilities: ChatProviderCapabilities) -> String {
        if capabilities.models.isEmpty, !capabilities.efforts.isEmpty { return "Effort · " + effort(options.effort) }
        let name = model(options.model, in: capabilities)
        guard let effort = options.effort, !effort.isEmpty, !capabilities.efforts.isEmpty else { return name }
        return name + " · " + self.effort(effort)
    }
}

extension NativeChatModel {
    /// The running process was started with other flags; the next send restarts it with these.
    var launchOptionsPending: Bool { connectedOptions.map { $0 != launchOptions } ?? false }
    func chooseModel(_ id: String?) { launchOptions.model = id }
    func chooseEffort(_ level: String?) { launchOptions.effort = level }
}

/// The small button in the composer row; the panel opens above the composer.
struct ChatModelPickerButton: View {
    @ObservedObject var model: NativeChatModel
    @Binding var open: Bool
    var body: some View {
        let title = ChatModelPickerText.button(model.launchOptions, model.capabilities)
        EventButton(id: "ChatComposer.model_picker", surface: "chat", action: { open.toggle() }) {
            HStack(spacing: 4) {
                Text(title).lineLimit(1)
                Image(systemName: open ? "chevron.down" : "chevron.up").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            }
            .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(IconButtonStyle())
        .help("Model and effort")
        .accessibilityLabel("Model and effort")
        .accessibilityValue(title)
    }
}

/// Model rows, then effort levels, then the plain note that a change waits for the next message.
struct ChatModelPickerPanel: View {
    @ObservedObject var model: NativeChatModel
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !model.capabilities.models.isEmpty {
                heading("Model")
                row(nil, title: "Default model", detail: "The account’s own default")
                ForEach(model.capabilities.models) { option in row(option.id, title: option.label, detail: nil) }
            }
            if !model.capabilities.efforts.isEmpty {
                Divider().padding(.vertical, 4)
                heading("Effort")
                let levels: [String?] = [nil] + model.capabilities.efforts.map(Optional.some)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(stride(from: 0, to: levels.count, by: 3)), id: \.self) { start in
                        HStack(spacing: 4) {
                            ForEach(levels[start..<min(start + 3, levels.count)], id: \.self) { level in effort(level) }
                        }
                    }
                }.padding(.horizontal, 6)
            }
            Text(model.launchOptionsPending ? "Applies from your next message. The chat restarts and the conversation continues."
                 : "Applies from your next message. The conversation continues.")
                .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 2)
        }
        .padding(6)
        .frame(width: 300, alignment: .leading)
        .modifier(ChatComposerPanelChrome())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model and effort")
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
            .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ id: String?, title: String, detail: String?) -> some View {
        let selected = (model.launchOptions.model ?? "") == (id ?? "")
        return EventButton(id: "ChatComposer.model_" + (id ?? "default"), surface: "chat", action: { model.chooseModel(id); close() }) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DesignTokens.accentText).opacity(selected ? 1 : 0).frame(width: 12).accessibilityHidden(true)
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular)).foregroundStyle(DesignTokens.text)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(selected ? DesignTokens.accentTint : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(ChatQuietButtonStyle())
        .accessibilityLabel("Model: " + title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func effort(_ level: String?) -> some View {
        let selected = (model.launchOptions.effort ?? "") == (level ?? "")
        return EventButton(id: "ChatComposer.effort_" + (level ?? "default"), surface: "chat", ChatModelPickerText.effort(level)) {
            model.chooseEffort(level); close()
        }
        .buttonStyle(SecondaryButtonStyle(selected: selected))
        .accessibilityLabel("Effort: " + ChatModelPickerText.effort(level))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The raised look shared by the composer's picker, slash menu and help panels.
struct ChatComposerPanelChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).strokeBorder(DesignTokens.borderStrong))
            .shadow(color: DesignTokens.shadow.opacity(0.18), radius: 12, y: 4)
    }
}
