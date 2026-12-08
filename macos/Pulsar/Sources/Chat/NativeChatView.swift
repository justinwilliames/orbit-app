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
                                row(entry).background(ChatScrollAnchor(id: entry.id, bookmark: bookmark)).id(entry.id)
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
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    if !model.pendingImages.isEmpty { ChatPendingImages(model: model) }
                    HStack(alignment: .center, spacing: 10) {
                    ChatComposer(text: $model.draft, send: model.sendDraft, interrupt: { if model.openedLink != nil { closeLink() } else { model.interrupt() } }, focused: visible && model.openedLink == nil, focusRequest: model.composerFocusRequest,
                                 attachImages: model.attach)
                        .frame(height: 64)
                        .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
                        .accessibilityLabel("Message CLI chat")
                    VStack(spacing: 8) {
                        EventButton(id: "NativeChatView.model_senddraft", surface: "chat", model.busy ? "Queue ↵" : "Send ↵", action: model.sendDraft)
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.pendingImages.isEmpty)
                        HStack(spacing: 6) {
                            EventButton(id: "NativeChatView.attach_image", surface: "chat", action: pickImages) {
                                Image(systemName: "photo.badge.plus").accessibilityHidden(true)
                            }
                            .buttonStyle(GhostButtonStyle())
                            .help("Attach images")
                            .accessibilityLabel("Attach images")
                            .disabled(model.pendingImages.count >= ChatImageAttach.maxCount)
                            EventButton(id: "NativeChatView.interrupt_2", surface: "chat", "Interrupt", action: model.interrupt).disabled(!model.busy)
                        }
                    }
                    }
                    HStack {
                        // While a reply is on its way the bubble says what is happening; the footer only hints.
                        Text(model.busy ? "Esc to interrupt" + (model.queued.isEmpty ? "" : " · \(model.queued.count) queued")
                             : model.failedPrompt != nil ? "" : UserFacingText.line(model.status) + (model.queued.isEmpty ? "" : " · \(model.queued.count) queued"))
                            .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                        Spacer()
                        if model.waitingForUsageReset {
                            EventButton(id: "NativeChatView.use_overflow", surface: "chat", "Use overflow", action: model.useOverflow).disabled(model.busy)
                        }
                    }
                }.padding(12)
            }
        }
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

    @ViewBuilder private func row(_ entry: ChatEntry) -> some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 6) {
                    if !entry.images.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(entry.images) { ChatImageThumbnail(image: $0, side: 96) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(entry.images.count == 1 ? "You sent an image" : "You sent \(entry.images.count) images")
                    }
                    if !entry.text.isEmpty {
                        Text(entry.text).textSelection(.enabled)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(DesignTokens.accentTint, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel("You: " + entry.text)
                    }
                }
            }
        case .assistant:
            let generation = entry.turn ?? UUID()
            ChatReplyBubble {
                ChatMarkdown(text: entry.text, didDraw: { model.didDrawGlyph(generation: generation) }, openLink: { openLink($0, title: "Link") })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                EventButton(id: "NativeChatView.toggle", surface: "chat") { toggle(entry.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded.contains(entry.id) ? "chevron.down" : "chevron.right")
                        Text(UserFacingText.line(entry.text, fallback: "Working on your request")).lineLimit(1)
                        Spacer()
                    }.font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                }.buttonStyle(GhostButtonStyle())
                if expanded.contains(entry.id) { Text(UserFacingText.line(entry.detail)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
            }
        case .artifact:
            ChatArtifactCard(entry: entry, previews: previews) {
                if let url = entry.url { openLink(url, title: entry.text == "Artifact" ? previews.previews[url]?.title ?? entry.text : entry.text) }
            }
        case .mission:
            HStack {
                Image(systemName: "flag")
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.text).fontWeight(.medium)
                    Text(UserFacingText.line(entry.detail)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                }
                Spacer()
            }.padding(8).background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 6))
        case .notice: Text(UserFacingText.line(entry.text)).foregroundStyle(DesignTokens.textSecondary)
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
    private func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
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

/// The images waiting to go with the next message, each with its own remove button.
struct ChatPendingImages: View {
    @ObservedObject var model: NativeChatModel
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.pendingImages) { image in
                    ZStack(alignment: .topTrailing) {
                        ChatImageThumbnail(image: image, side: 56)
                        EventButton(id: "NativeChatView.remove_image", surface: "chat", action: { model.removeImage(image.id) }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(DesignTokens.textPrimary, DesignTokens.surface)
                                .accessibilityHidden(true)
                        }
                        .buttonStyle(IconButtonStyle())
                        .accessibilityLabel("Remove image")
                        .offset(x: 5, y: -5)
                    }
                }
            }.padding(.top, 6).padding(.trailing, 6)
        }
        .frame(height: 68)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.pendingImages.count == 1 ? "1 image attached" : "\(model.pendingImages.count) images attached")
    }
}

struct ChatImageThumbnail: View {
    let image: ChatImage
    let side: CGFloat
    var body: some View {
        Image(nsImage: image.thumbnail)
            .resizable().aspectRatio(contentMode: .fill)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
    }
}

/// Claude's side of the chat: a bubble on the left, leaving room on the right.
struct ChatReplyBubble<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 0) {
            content
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DesignTokens.border))
            Spacer(minLength: 60)
        }
    }
}

/// Three pulsing dots and what the reply is doing now. Still dots when Reduce Motion is on.
struct ChatTypingStatus: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { index in
                        Circle().fill(DesignTokens.textSecondary).frame(width: 6, height: 6)
                            .opacity(reduceMotion ? 0.7 : 0.35 + 0.65 * max(0, sin((t * 2 * .pi / 1.2) - Double(index) * 0.7)))
                    }
                }
            }.accessibilityHidden(true)
            Text(text + "…").font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Claude is replying: " + text)
    }
}

/// Lazy stacks may revise their estimated document height as rows become visible.
/// Preserve the visible row and its viewport offset, rather than an estimated document y.
@MainActor
final class ChatScrollBookmark {
    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    private var anchors: [String: WeakView] = [:]
    private var saved: (id: String, offset: CGFloat, origin: CGPoint)?
    func register(_ id: String, view: NSView) { anchors[id] = WeakView(view) }
    private func scrollView(for view: NSView) -> NSScrollView? {
        var parent = view.superview
        while let current = parent {
            if let scroll = current as? NSScrollView { return scroll }
            parent = current.superview
        }
        return nil
    }
    func capture() {
        let visible = anchors.compactMap { id, reference -> (String, NSView, NSScrollView, CGRect)? in
            guard let view = reference.view, let scroll = scrollView(for: view) else { return nil }
            let rect = view.convert(view.bounds, to: scroll.contentView)
            return rect.intersects(scroll.contentView.bounds) ? (id, view, scroll, rect) : nil
        }.sorted { $0.3.minY < $1.3.minY }
        guard let first = visible.first else { saved = nil; return }
        saved = (first.0, first.3.minY - first.2.contentView.bounds.minY, first.2.contentView.bounds.origin)
    }
    func restore() {
        guard let saved else { return }
        self.saved = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = self.anchors[saved.id]?.view, let scroll = self.scrollView(for: view) else { return }
            scroll.window?.contentView?.layoutSubtreeIfNeeded()
            let rect = view.convert(view.bounds, to: scroll.contentView)
            let target = CGRect(origin: CGPoint(x: saved.origin.x, y: rect.minY - saved.offset), size: scroll.contentView.bounds.size)
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}

private struct ChatScrollAnchor: NSViewRepresentable {
    let id: String
    let bookmark: ChatScrollBookmark
    func makeNSView(context: Context) -> NSView {
        let view = NSView(); view.setAccessibilityElement(false)
        bookmark.register(id, view: view); return view
    }
    func updateNSView(_ view: NSView, context: Context) { bookmark.register(id, view: view) }
}

/// AppKit draws streaming markdown without a web view. The draw callback measures glyphs,
/// rather than SwiftUI appearance, against a generation captured for this response.
struct ChatMarkdown: NSViewRepresentable {
    var text: String
    var didDraw: () -> Void
    var openLink: ((URL) -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var openLink: ((URL) -> Void)?
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)), let openLink else { return false }
            openLink(url); return true
        }
    }
    func makeNSView(context: Context) -> ChatGlyphTextView {
        let view = ChatGlyphTextView()
        view.isEditable = false; view.isSelectable = true; view.drawsBackground = false
        view.textContainerInset = .zero; view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false; view.isVerticallyResizable = true
        return view
    }
    func updateNSView(_ view: ChatGlyphTextView, context: Context) {
        context.coordinator.openLink = openLink; view.delegate = context.coordinator
        view.didDraw = didDraw
        if view.source != text || view.theme != ThemeStore.shared.selected {
            view.linkTextAttributes = [.foregroundColor: DesignTokens.nativeColour(.accentText), .underlineStyle: NSUnderlineStyle.single.rawValue]
            view.insertionPointColor = DesignTokens.nativeColour(.accentText)
            view.theme = ThemeStore.shared.selected
            view.source = text
            view.textStorage?.setAttributedString(Self.markdown(text))
            view.needsDisplay = true
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChatGlyphTextView, context: Context) -> CGSize? {
        let width = max(1, proposal.width ?? 400)
        nsView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        guard let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: max(18, ceil(layout.usedRect(for: container).height)))
    }
    static func markdown(_ text: String) -> NSAttributedString {
        let parsed = (try? AttributedString(markdown: text)) ?? AttributedString(text)
        let output = NSMutableAttributedString(string: "")
        var previousBlock: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            let startsBlock = output.length > 0 && block != previousBlock
            if startsBlock { output.append(NSAttributedString(string: "\n\n")) }
            var font = NSFont.systemFont(ofSize: 13)
            var code = run.inlinePresentationIntent?.contains(.code) == true
            var prefix = ""
            for component in components {
                switch component.kind {
                case .header(let level): font = .systemFont(ofSize: CGFloat(max(14, 21 - level * 2)), weight: .semibold)
                case .codeBlock: code = true
                case .listItem(let ordinal):
                    let ordered = components.contains { if case .orderedList = $0.kind { return true }; return false }
                    prefix = ordered ? "\(ordinal). " : "• "
                default: break
                }
            }
            if code { font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if run.inlinePresentationIntent?.contains(.emphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: DesignTokens.nativeColour(.text)]
            if block != previousBlock && !prefix.isEmpty { output.append(NSAttributedString(string: prefix, attributes: attributes)) }
            let piece = NSMutableAttributedString(attributedString: NSAttributedString(AttributedString(parsed[run.range])))
            piece.addAttributes(attributes, range: NSRange(location: 0, length: piece.length))
            output.append(piece)
            previousBlock = block
        }
        if output.length == 0 { output.append(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: DesignTokens.nativeColour(.text)])) }
        return output
    }
}

final class ChatGlyphTextView: NSTextView {
    var source = ""
    var theme: ColourTheme?
    var didDraw: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !string.isEmpty, let layoutManager, let textContainer,
              layoutManager.numberOfGlyphs > 0, !layoutManager.usedRect(for: textContainer).intersection(dirtyRect).isEmpty else { return }
        let callback = didDraw
        DispatchQueue.main.async { callback?() }
    }
}

struct ChatComposer: NSViewRepresentable {
    @Binding var text: String
    var send: () -> Void
    var interrupt: () -> Void
    var focused = true
    var focusRequest = 0
    var attachImages: ([ChatImage]) -> Void = { _ in }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let view = ChatComposerTextView()
        view.font = .systemFont(ofSize: 13); view.drawsBackground = false
        view.isRichText = false; view.isAutomaticQuoteSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.isVerticallyResizable = true; view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? ChatComposerTextView else { return }
        if view.theme != ThemeStore.shared.selected {
            view.theme = ThemeStore.shared.selected
            view.textColor = DesignTokens.nativeColour(.text)
            view.insertionPointColor = DesignTokens.nativeColour(.accentText)
        }
        view.send = send; view.interrupt = interrupt; view.attachImages = attachImages
        if view.composerVisible != focused || view.focusRequest != focusRequest {
            view.composerVisible = focused
            view.focusRequest = focusRequest
            if focused { view.focusComposer() }
            else if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        }
        if view.string != text { view.string = text; view.needsDisplay = true }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposer
        init(_ parent: ChatComposer) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { parent.text = view.string }
        }
    }
}

final class ChatComposerTextView: NSTextView {
    var theme: ColourTheme?
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            ("Message CLI chat…" as NSString).draw(at: CGPoint(x: 10, y: 10), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: DesignTokens.nativeColour(.textSecondary)])
        }
    }

    var send: (() -> Void)?
    var interrupt: (() -> Void)?
    var attachImages: (([ChatImage]) -> Void)?
    var composerVisible = false
    /// Screenshots and copied images become attachments; text pastes as text.
    override func paste(_ sender: Any?) {
        if pasteImages(from: .general) { return }
        super.paste(sender)
    }
    func pasteImages(from pasteboard: NSPasteboard) -> Bool {
        guard let attachImages else { return false }
        let images = ChatImageAttach.images(from: pasteboard)
        guard !images.isEmpty else { return false }
        attachImages(images); return true
    }
    /// ⌘V reaches the composer even where no Edit menu routes paste: to it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "v", pasteImages(from: .general) { return true }
        return super.performKeyEquivalent(with: event)
    }
    var focusRequest = 0
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if composerVisible { focusComposer() }
    }
    func focusComposer() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.composerVisible else { return }
            self.window?.makeFirstResponder(self)
        }
    }
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.shift) { insertNewline(nil) }
            else { send?() }
        } else if event.keyCode == 53 { interrupt?() }
        else { super.keyDown(with: event) }
    }
}

/// The expanded page stays inside the module; its overlay never changes transcript geometry.
/// This also allows all test windows to remain OffscreenTestWindow instances.
struct ChatLinkSheet: View {
    let link: ChatOpenedLink
    var makeWebView: (() -> WKWebView)? = nil
    var didLoadTitle: (String?) -> Void = { _ in }
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext")
                Text(link.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(link.url.host ?? "").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                EventButton(id: "NativeChatView.close", surface: "chat", "Close", action: close).keyboardShortcut(.cancelAction)
            }.padding(14)
            Divider()
            ChatArtifactPane(url: link.url, makeWebView: makeWebView, didLoadTitle: didLoadTitle)
        }
        .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
        .shadow(color: DesignTokens.shadow.opacity(0.33), radius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-artifact-sheet")
        .onExitCommand(perform: close)
    }
}

/// Expanded pages share the exact persistent data store and process pool with legacy chat.
struct ChatArtifactPane: NSViewRepresentable {
    var url: URL
    var makeWebView: (() -> WKWebView)? = nil
    var didLoadTitle: (String?) -> Void = { _ in }
    func makeNSView(context: Context) -> NSView {
        context.coordinator.didLoadTitle = didLoadTitle
        if let makeWebView {
            context.coordinator.requestedURL = url
            return makeWebView() // offline fixture owns its local loading policy
        }
        if UISnapshotMode.enabled {
            context.coordinator.requestedURL = url
            return NSHostingView.frameSized(rootView: UISnapshotWebPlaceholder(label: "Artifact preview"))
        }
        let model = ChiefOfStaffWebModel.shared
        let view = WKWebView(frame: .zero, configuration: Self.configuration(store: model.store, pool: model.chatProcessPool))
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.requestedURL = url
        context.coordinator.watchTitle(view)
        view.load(URLRequest(url: url))
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? WKWebView else { return }
        context.coordinator.didLoadTitle = didLoadTitle
        if context.coordinator.requestedURL != url {
            context.coordinator.requestedURL = url
            if !UISnapshotMode.enabled && makeWebView == nil { view.load(URLRequest(url: url)) }
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        guard let view = view as? WKWebView else { return }
        coordinator.titleObservation = nil
        view.stopLoading(); view.navigationDelegate = nil; view.uiDelegate = nil
    }
    static func configuration(store: WKWebsiteDataStore, pool: WKProcessPool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store; config.processPool = pool
        return config
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        @objc(_webCryptoMasterKeyForWebView:)
        func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }
        @objc(_webCryptoMasterKeyForWebView:completionHandler:)
        func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
            completionHandler(WebCryptoMasterKey.key())
        }
        var requestedURL: URL?
        var didLoadTitle: (String?) -> Void = { _ in }
        var titleObservation: NSKeyValueObservation?
        func watchTitle(_ view: WKWebView) {
            titleObservation = view.observe(\.title, options: [.new]) { [weak self] view, _ in self?.publishTitle(view) }
        }
        private func publishTitle(_ view: WKWebView) {
            guard let requestedURL, let identity = ChatArtifactURL.identity(requestedURL),
                  let currentURL = view.url, ChatArtifactURL.identity(currentURL) == identity else { return }
            didLoadTitle(view.title)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { publishTitle(webView) }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            WebDownloads.shared.accept(download, panel: "chat")
        }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            WebDownloads.shared.accept(download, panel: "chat")
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
            decisionHandler(["https", "http", "about"].contains(action.request.url?.scheme?.lowercased() ?? "") ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runOpenPanelWith: parameters, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runJavaScriptAlertPanelWithMessage: message, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runJavaScriptConfirmPanelWithMessage: message, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            // Keep target=_blank links within this same in-app page and cookie store.
            if let url = action.request.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                webView.load(action.request)
            }
            return nil
        }
    }
}

struct NativeChatSettingsView: View {
    @AppStorage(NativeChatSettings.fallbackKey) private var fallback = true
    var body: some View {
        Toggle("Use the CLI chat instead of claude.ai (beta: starts a separate chat, not your Orchestrator)", isOn: Binding(get: { !fallback }, set: { fallback = !$0 }))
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
