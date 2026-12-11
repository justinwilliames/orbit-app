import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// A self-contained module; the Command Centre only selects its slot and stages drafts.
struct NativeChatView: View {
    @ObservedObject var model: NativeChatModel
    @State private var expanded: Set<String> = []
    @State private var actions = false
    @State private var bookmark = ChatScrollBookmark()
    @State private var dropTargeted = false
    @State private var follow = ChatScrollFollow()
    @State private var copiedAt: Date?
    @AppStorage(ChatReplyNotifier.enabledKey) private var notifyOnReply = true
    var embedded = false
    var previews: ChatArtifactPreviews = .shared
    var makeLinkWebView: (() -> WKWebView)? = nil
    var notifier: ChatReplyNotifier = .shared
    @ObservedObject var network: ChatNetworkStatus = .shared
    @Environment(\.webPanelVisible) private var visible

    /// The header's title: the conversation's first message, as other chat apps name a thread.
    static func title(for entries: [ChatEntry]) -> String {
        guard let first = entries.first(where: { $0.kind == .user })?.text
            .split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces), !first.isEmpty
        else { return "New conversation" }
        return first.count > 60 ? String(first.prefix(59)) + "…" : first
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                if actions { actionsPanel }
                Divider()
                PermissionSummary()
                transcript
                Divider()
                ChatComposerBar(model: model, visible: visible, closeLink: closeLink, pickImages: pickImages)
            }
        }
        .modifier(ChatHistoryHost(model: model)) // chat-c
        .font(.system(size: 13))
        .background(DesignTokens.surface)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).strokeBorder(DesignTokens.accent, lineWidth: 2).padding(4).allowsHitTesting(false)
            }
        }
        .onDrop(of: Self.dropTypes, isTargeted: $dropTargeted) { Self.drop($0, into: model) }
        .task {
            model.warm()
            let notifier = self.notifier
            model.onTurnFinished = { reply, isError in
                ChatAnnouncer.replyFinished(isError: isError)
                Task { await notifier.turnFinished(reply: reply, isError: isError) }
            }
        }
        .onAppear { notifier.chatVisible = visible }
        .onChange(of: visible) { _, now in notifier.chatVisible = now }
        .onDisappear { notifier.chatVisible = false }
        .disabled(model.openedLink != nil)
        .overlay {
            if let link = model.openedLink {
                ZStack {
                    DesignTokens.shadow.opacity(0.15).contentShape(Rectangle())
                    ChatLinkSheet(link: link, makeWebView: makeLinkWebView,
                                  didLoadTitle: { model.artifactPageLoaded(link.url, title: $0) }, close: closeLink)
                        .padding(24)
                }
            }
        }
        .environment(\.openURL, OpenURLAction { url in openLink(url, title: "Link"); return .handled })
        .onExitCommand {
            if model.openedLink != nil { closeLink() }
            else if actions && !model.busy { actions = false }
            else { model.interrupt(); actions = false }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            ChatHistoryHeaderButtons(model: model) // chat-c
            if model.usesPhoneTransport {
                if !embedded { Text("CLI chat").font(.system(size: 13, weight: .semibold)) }
                AccountNameTag(name: model.account.name)
                if let url = model.phoneURL {
                    Link("On your phone", destination: url).font(.system(size: 11))
                } else {
                    Text(model.headerLine).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                }
            } else {
                // The process chat has no phone link; errors stay in the footer and the Not sent bubble.
                // The title gives way first, so the account and model stay readable when narrow.
                Text(Self.title(for: model.entries)).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    .frame(minWidth: 90, alignment: .leading).layoutPriority(-2)
                    .accessibilityAddTraits(.isHeader)
                ChatHeaderTag(text: model.account.label, systemImage: "person.crop.circle", spoken: "Account").fixedSize()
                // The provider's display name, and the model once the provider reports it. When Codex
                // is installed the tag is a menu that switches the chat between the two.
                let providerText = ([model.providerName] + [model.currentModel ?? model.launchOptions.model].compactMap { $0 }).joined(separator: " · ")
                if model.codexAvailable {
                    ChatProviderMenu(model: model, text: providerText)
                } else {
                    ChatHeaderTag(text: providerText, systemImage: "cpu", spoken: "Model")
                }
            }
            Spacer(minLength: 8)
            if copiedAt != nil {
                Text("Copied").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    .accessibilityLabel("Last reply copied")
            }
            // When narrow the button drops its shortcut hint rather than truncating the word.
            EventButton(id: "NativeChatView.actions_k", surface: "chat", action: { actions.toggle() }) {
                ViewThatFits(in: .horizontal) {
                    Text("Actions ⌘K").fixedSize()
                    Text("Actions").fixedSize()
                }
            }
                .keyboardShortcut("k", modifiers: .command)
                .layoutPriority(1)
                .accessibilityHint("Shows conversation actions, settings and keyboard shortcuts")
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat header")
    }

    private var actionsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                EventButton(id: "NativeChatView.new_conversation", surface: "chat", "New conversation") { startNew(); actions = false }
                    .help("New conversation (⌘N)")
                EventButton(id: "NativeChatView.interrupt", surface: "chat", "Interrupt") { model.interrupt(); actions = false }.disabled(!model.busy)
                    .help("Stop the reply (Esc)")
                EventButton(id: "NativeChatView.copy_last_reply", surface: "chat", "Copy last reply") { copyLastReply() }
                    .disabled(ChatShortcuts.lastReply(in: model.entries) == nil)
                    .help("Copy the last reply (⌘⇧C)")
                Spacer(minLength: 0)
            }
            Toggle("Notify me when a reply lands while I'm elsewhere", isOn: $notifyOnReply)
                .toggleStyle(.checkbox).font(.system(size: 12))
            ChatShortcutList()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesignTokens.border))
        .padding(.horizontal, 12).padding(.bottom, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat actions")
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let problem = model.setupProblem {
                        ChatStateBanner(kind: .setup(problem), openSettings: Self.openSettings, retry: { model.sendDraft() })
                    } else if !network.online {
                        ChatStateBanner(kind: .offline, openSettings: Self.openSettings, retry: nil)
                    }
                    if model.entries.isEmpty && model.failedPrompt == nil {
                        GeometryReader { proxy in
                            ChatEmptyState(compact: proxy.size.width < 480) { prompt in
                                model.draft = prompt.text; model.focusComposer()
                            }
                        }.frame(minHeight: 260)
                    }
                    ForEach(model.entries) { entry in
                        ChatMessageRow(entry: entry, model: model, previews: previews, expanded: $expanded, openLink: openLink).background(ChatScrollAnchor(id: entry.id, bookmark: bookmark)).id(entry.id)
                    }
                    if model.busy, let activity = model.activity {
                        ChatReplyBubble { ChatTypingStatus(text: activity) }.id("chat-activity")
                    }
                    if model.failedPrompt != nil {
                        ChatReplyBubble {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.circle").foregroundStyle(DesignTokens.warning).accessibilityHidden(true)
                                    Text("Not sent").fontWeight(.medium)
                                    EventButton(id: "NativeChatView.retry", surface: "chat", "Retry") { model.retry() }.buttonStyle(GhostButtonStyle())
                                }
                                Text(UserFacingText.line(model.status)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                            }
                        }.accessibilityElement(children: .combine)
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(ChatScrollObserver { distance, byReader in
                    var next = follow
                    next.scrolled(distanceFromBottom: distance, byReader: byReader)
                    if next != follow { follow = next }
                })
            }
            .overlay(alignment: .bottom) {
                if !follow.isFollowing && !model.entries.isEmpty {
                    ChatJumpToLatestPill(follow: follow) { jumpToLatest(scroll) }.padding(.bottom, 10)
                }
            }
            .background(ChatShortcutKeys(composerHasText: !model.draft.isEmpty) { perform($0, scroll) })
            .onAppear {
                // A conversation opens at its latest message. Lazy rows settle their heights over
                // the next pass, so the jump is repeated once they have.
                scrollToBottom(scroll)
                DispatchQueue.main.async { if follow.isFollowing { scrollToBottom(scroll) } }
            }
            .onChange(of: model.entries.count) { old, new in
                guard new > old else { follow.jumpToLatest(); return }
                let added = model.entries.suffix(new - old).map(\.kind)
                if follow.entriesAdded(added) { scrollToBottom(scroll) }
            }
            .onChange(of: model.entries.last?.text) { _, _ in if follow.followsGrowth { scrollToBottom(scroll) } }
            .onChange(of: model.activity) { _, _ in if follow.followsGrowth { scrollToBottom(scroll) } }
            .onChange(of: model.scrollRequest) { _, request in ChatHistoryScroll.apply(request, scroll) } // chat-c
        }
    }

    private func scrollToBottom(_ scroll: ScrollViewProxy) {
        if model.openedLink == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
    }
    private func jumpToLatest(_ scroll: ScrollViewProxy) {
        follow.jumpToLatest()
        scroll.scrollTo("chat-bottom", anchor: .bottom)
    }
    private func perform(_ action: ChatShortcut.Action, _ scroll: ScrollViewProxy) {
        guard model.openedLink == nil else { return }
        switch action {
        case .actions: actions.toggle()
        case .newConversation: startNew()
        case .focusComposer: model.focusComposer()
        case .stop: model.interrupt()
        case .copyLastReply: copyLastReply()
        case .jumpToTop:
            guard let first = model.entries.first else { return }
            follow.stopFollowing()
            scroll.scrollTo(first.id, anchor: .top)
        case .jumpToLatest: jumpToLatest(scroll)
        }
    }
    private func startNew() {
        model.newConversation(); follow.jumpToLatest(); model.focusComposer()
    }
    private func copyLastReply() {
        guard let reply = ChatShortcuts.lastReply(in: model.entries) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reply, forType: .string)
        let stamp = Date(); copiedAt = stamp
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copiedAt == stamp { copiedAt = nil } }
    }
    static func openSettings() {
        NotificationCenter.default.post(name: CommandCentreView.navigate, object: "Settings")
    }

    private func openLink(_ url: URL, title: String) {
        bookmark.capture()
        model.openLink(url, title: title)
    }
    private func closeLink() {
        model.closeLink()
        bookmark.restore()
    }
    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ChatImageAttach.pickerTypes
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.message = "Choose images to send with your message"
        if panel.runModal() == .OK { model.attach(ChatImageAttach.load(panel.urls)) }
    }
    static let dropTypes: [UTType] = [.fileURL, .image]
    /// Files are read and converted on the main actor, as they arrive.
    @discardableResult
    static func drop(_ providers: [NSItemProvider], into model: NativeChatModel) -> Bool {
        var accepted = false
        for provider in providers.prefix(ChatImageAttach.maxCount) {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    // Finder hands over the URL itself or its data form, depending on the source.
                    let url = item as? URL ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in model.attach(ChatImageAttach.load([url])) }
                }
            } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
                // Ask for the type the source registered (public.png, public.tiff…); a request
                // for plain public.image does not always resolve.
                accepted = true
                provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                    // Sources hand over bytes, a file, or an image object.
                    let data = item as? Data ?? (item as? URL).flatMap { $0.isFileURL ? try? Data(contentsOf: $0) : nil }
                        ?? (item as? NSImage)?.tiffRepresentation
                    guard let data else { return }
                    Task { @MainActor in if let image = ChatImageAttach.prepare(data) { model.attach([image]) } }
                }
            }
        }
        return accepted
    }
}

/// The provider tag as a menu: Claude Code or Codex. Choosing the other starts a new
/// conversation; the menu is disabled while a reply is on its way.
struct ChatProviderMenu: View {
    @ObservedObject var model: NativeChatModel
    let text: String
    var body: some View {
        Menu {
            EventButton(id: "ChatProviderMenu.claude_code", surface: "chat", action: { model.chooseProvider(.claudeCode) }) { item(.claudeCode) }
            EventButton(id: "ChatProviderMenu.codex", surface: "chat", action: { model.chooseProvider(.codex) }) { item(.codex) }
            Divider()
            Text("Switching starts a new conversation")
        } label: {
            // When narrow the label keeps the provider's name and drops the model first.
            ViewThatFits(in: .horizontal) {
                label(text)
                label(model.providerName)
                label(nil)
            }
            .foregroundStyle(DesignTokens.textSecondary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(DesignTokens.fill, in: Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.busy)
        .help("Choose who answers: Claude Code or Codex")
        .accessibilityLabel("Chat provider: " + text)
        .accessibilityHint("Switching starts a new conversation")
    }
    /// nil shows the icon and chevron only; the accessibility label still names the provider.
    private func label(_ text: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "cpu").font(.system(size: 10)).accessibilityHidden(true)
            if let text { Text(text).font(.system(size: 11)).lineLimit(1).fixedSize() }
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
        }
    }
        @ViewBuilder private func item(_ choice: ChatProviderChoice) -> some View {
        if choice == model.providerChoice { Label(choice.label, systemImage: "checkmark") } else { Text(choice.label) }
    }
}

/// A quiet capsule in the chat header: the account, the model.
struct ChatHeaderTag: View {
    let text: String
    let systemImage: String
    let spoken: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).font(.system(size: 10)).accessibilityHidden(true)
            Text(text).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(DesignTokens.textSecondary)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(DesignTokens.fill, in: Capsule())
        .frame(minWidth: 64)
        .layoutPriority(-1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken + ": " + text)
    }
}

struct NativeChatSettingsView: View {
    @AppStorage(NativeChatSettings.fallbackKey) private var fallback = true
    var body: some View {
        Toggle("Use the CLI chat instead of claude.ai (beta: starts a separate chat, not your Pulsar chat)", isOn: Binding(get: { !fallback }, set: { fallback = !$0 }))
    }
}

struct OrchestratorChatSlot: View {
    @AppStorage(NativeChatSettings.fallbackKey) private var fallback = true
    @ObservedObject var native: NativeChatModel = .shared
    @ObservedObject var connection: ClaudeConnection = .shared
    var legacyChat: () -> AnyView = { AnyView(ChiefOfStaffPanel(model: .shared)) }
    var body: some View {
        VStack(spacing: 0) {
            if fallback { legacyChat() }
            else { ClaudeConnectionGate(connection: connection, feature: .commandCentre) { NativeChatView(model: native, embedded: true) } }
        }
        .onChange(of: fallback) { _, fallback in if fallback { native.disconnect() } }
        .onReceive(NotificationCenter.default.publisher(for: ClaudeConnection.changed)) { _ in
            if !connection.connected { native.disconnect() }
        }
    }
}
