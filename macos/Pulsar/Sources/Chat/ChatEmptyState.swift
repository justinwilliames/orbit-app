import Network
import SwiftUI

/// A starter prompt on the empty chat. It only stages text in the message box; it never sends.
struct ChatStarterPrompt: Identifiable, Equatable {
    let title: String
    /// What lands in the message box, ending where the reader carries on typing.
    let text: String
    var id: String { title }

    static let all: [ChatStarterPrompt] = [
        .init(title: "Think through a decision", text: "Help me think through a decision. The options are: "),
        .init(title: "Draft a reply", text: "Draft a short, friendly reply to this message: "),
        .init(title: "Explain something simply", text: "Explain this in plain words, as if I'm new to it: "),
        .init(title: "Make a plan", text: "Make a step-by-step plan for: "),
    ]
}

/// The welcome shown before the first message.
struct ChatEmptyState: View {
    var compact = false
    var stage: (ChatStarterPrompt) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("What can I help with?").font(.system(size: 17, weight: .semibold)).foregroundStyle(DesignTokens.text)
                    .accessibilityAddTraits(.isHeader)
                Text("Ask anything, or start from one of these. Nothing sends until you press Return.")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: compact ? 1 : 2),
                      alignment: .leading, spacing: 8) {
                ForEach(ChatStarterPrompt.all) { prompt in
                    EventButton(id: "NativeChatView.starter_prompt", surface: "chat", action: { stage(prompt) }) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(prompt.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(DesignTokens.text)
                            Text(prompt.text.trimmingCharacters(in: .whitespaces) + "…").font(.system(size: 11))
                                .foregroundStyle(DesignTokens.textSecondary).lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesignTokens.border))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(ChatQuietButtonStyle())
                    .accessibilityLabel("Starter prompt: " + prompt.title)
                    .accessibilityHint("Puts the prompt in the message box without sending it")
                }
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("New conversation")
    }
}

/// A state the chat cannot fix by itself: setup missing, or no network. Says what to do.
struct ChatStateBanner: View {
    enum Kind: Equatable {
        /// The chat's command-line app is missing or its account cannot be read; the text says which.
        case setup(String)
        case offline
    }
    let kind: Kind
    var openSettings: () -> Void
    var retry: (() -> Void)?

    var title: String {
        switch kind {
        case .setup: return "The chat can't start yet"
        case .offline: return "You're offline"
        }
    }
    var message: String {
        switch kind {
        case .setup(let detail): return UserFacingText.line(detail)
        case .offline: return "Replies need a connection. A message sent now may fail. Use Retry once you're back online."
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: kind == .offline ? "wifi.slash" : "wrench.and.screwdriver")
                .font(.system(size: 14)).foregroundStyle(DesignTokens.warning).accessibilityHidden(true)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(DesignTokens.text)
                    .accessibilityAddTraits(.isHeader)
                Text(message).font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if case .setup = kind {
                        EventButton(id: "NativeChatView.open_settings", surface: "chat", "Open Settings", action: openSettings)
                            .buttonStyle(SecondaryButtonStyle())
                    }
                    if let retry {
                        EventButton(id: "NativeChatView.try_again", surface: "chat", "Try again", action: retry)
                            .buttonStyle(GhostButtonStyle())
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(DesignTokens.warningTint, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesignTokens.border))
        // The title is a header inside the group; a label on the group itself made VoiceOver
        // resolve the group's name through its own children without end (a crash in the AX walk).
        .accessibilityElement(children: .contain)
    }
}

/// Network reachability for the offline banner. Tests set `online` directly.
@MainActor
final class ChatNetworkStatus: ObservableObject {
    static let shared = ChatNetworkStatus(monitor: !UISnapshotMode.enabled && !ChatReplyNotifier.underTest)
    @Published var online = true
    private var monitor: NWPathMonitor?
    init(monitor: Bool) {
        guard monitor else { return }
        let path = NWPathMonitor()
        path.pathUpdateHandler = { [weak self] update in
            let online = update.status == .satisfied
            Task { @MainActor in self?.online = online }
        }
        path.start(queue: DispatchQueue(label: "pulsar.chat.network"))
        self.monitor = path
    }
    deinit { monitor?.cancel() }
}
