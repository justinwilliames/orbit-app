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
    var embedded = false
    var previews: ChatArtifactPreviews = .shared
    var makeLinkWebView: (() -> WKWebView)? = nil
    @Environment(\.webPanelVisible) private var visible

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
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
                        Text(model.headerLine).font(.system(size: 13, weight: .semibold))
                    }
                    Spacer()
                    EventButton(id: "NativeChatView.actions_k", surface: "chat", "Actions ⌘K") { actions.toggle() }.keyboardShortcut("k", modifiers: .command)
                }.padding(12)
                if actions {
                    HStack {
                        EventButton(id: "NativeChatView.new_conversation", surface: "chat", "New conversation") { model.newConversation(); actions = false }
                        EventButton(id: "NativeChatView.interrupt", surface: "chat", "Interrupt") { model.interrupt(); actions = false }.disabled(!model.busy)
                        Spacer()
                    }.padding(.horizontal, 12).padding(.bottom, 8)
                }
                Divider()
                PermissionSummary()
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if model.entries.isEmpty {
                                Text("Start a conversation").foregroundStyle(DesignTokens.textSecondary).padding(.vertical, 12)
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
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: model.entries.filter { $0.kind == .user || $0.kind == .assistant }.last) { _, _ in
                        if model.openedLink == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
                    }
                    .onChange(of: model.activity) { _, _ in
                        if model.openedLink == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
                    }
                    .onChange(of: model.scrollRequest) { _, request in ChatHistoryScroll.apply(request, scroll) } // chat-c
                }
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
        .task { model.warm() }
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
            else { model.interrupt(); actions = false }
        }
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
