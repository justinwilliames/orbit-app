import AppKit
import SwiftUI
import WebKit

/// A self-contained module; the Command Centre only selects its slot and stages drafts.
struct NativeChatView: View {
    @ObservedObject var model: NativeChatModel
    @State private var expanded: Set<String> = []
    @State private var actions = false
    @State private var artifact: URL?
    @Environment(\.webPanelVisible) private var visible

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text("Orchestrator").font(.system(size: 13, weight: .semibold))
                    AccountNameTag(name: model.account.name)
                    if let url = model.phoneURL {
                        Link("On your phone", destination: url).font(.system(size: 11))
                    } else {
                        Text(model.remoteControlStatus).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Actions ⌘K") { actions.toggle() }.keyboardShortcut("k", modifiers: .command)
                }.padding(12)
                if actions {
                    HStack {
                        Button("New conversation") { model.newConversation(); actions = false }
                        Button("Interrupt") { model.interrupt(); actions = false }.disabled(!model.busy)
                        Spacer()
                    }.padding(.horizontal, 12).padding(.bottom, 8)
                }
                Divider()
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if model.entries.isEmpty {
                                Text("Start a conversation").foregroundStyle(.secondary).padding(.vertical, 12)
                            }
                            ForEach(model.entries) { entry in row(entry).id(entry.id) }
                            Color.clear.frame(height: 1).id("chat-bottom")
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: model.entries) { _, _ in scroll.scrollTo("chat-bottom", anchor: .bottom) }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ChatComposer(text: $model.draft, send: model.sendDraft, interrupt: model.interrupt, focused: visible)
                        .frame(minHeight: 52, maxHeight: 100)
                        .accessibilityLabel("Message Orchestrator")
                    HStack {
                        Text(model.status + (model.queued.isEmpty ? "" : " · \(model.queued.count) queued"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        if model.waitingForUsageReset {
                            Button("Use overflow", action: model.useOverflow).disabled(model.busy)
                        }
                        Button(model.busy ? "Queue ↵" : "Send ↵", action: model.sendDraft)
                            .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.padding(12)
            }
            if let artifact {
                Divider()
                VStack(spacing: 0) {
                    HStack {
                        Text("Artifact").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Button("Close") { self.artifact = nil }
                    }.padding(12)
                    ChatArtifactPane(url: artifact)
                }.frame(minWidth: 280, idealWidth: 420)
            }
        }
        .font(.system(size: 13))
        .background(DesignTokens.surface)
        .onExitCommand { model.interrupt(); actions = false }
    }

    @ViewBuilder private func row(_ entry: ChatEntry) -> some View {
        switch entry.kind {
        case .user:
            VStack(alignment: .leading, spacing: 4) {
                Text("You").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                Text(entry.text).textSelection(.enabled)
            }
        case .assistant:
            let generation = entry.turn ?? UUID()
            ChatMarkdown(text: entry.text) { model.didDrawGlyph(generation: generation) }
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                Button { toggle(entry.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded.contains(entry.id) ? "chevron.down" : "chevron.right")
                        Text(entry.text).lineLimit(1)
                        Spacer()
                    }.font(.system(size: 12)).foregroundStyle(.secondary)
                }.buttonStyle(.plain)
                if expanded.contains(entry.id) { Text(entry.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
            }
        case .permission:
            VStack(alignment: .leading, spacing: 6) {
                Text("Permission · " + entry.text).font(.system(size: 12, weight: .medium))
                Text(entry.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                if let prompt = entry.permission {
                    HStack {
                        Button("Allow once") { model.answer(prompt.requestID, allow: true) }.disabled(!prompt.canAllow)
                        Button("Deny") { model.answer(prompt.requestID, allow: false) }
                        Text("Defaults to Deny after 60 seconds").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        case .artifact:
            Button { artifact = entry.url } label: {
                Label(entry.text, systemImage: "doc.richtext").frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }.buttonStyle(.plain).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        case .mission:
            HStack {
                Image(systemName: "flag")
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.text).fontWeight(.medium)
                    Text(entry.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        case .notice: Text(entry.text).foregroundStyle(.secondary)
        }
    }
    private func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
}

/// AppKit draws streaming markdown without a web view. The draw callback measures glyphs,
/// rather than SwiftUI appearance, against a generation captured for this response.
struct ChatMarkdown: NSViewRepresentable {
    var text: String
    var didDraw: () -> Void
    func makeNSView(context: Context) -> ChatGlyphTextView {
        let view = ChatGlyphTextView()
        view.isEditable = false; view.isSelectable = true; view.drawsBackground = false
        view.textContainerInset = .zero; view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false; view.isVerticallyResizable = true
        return view
    }
    func updateNSView(_ view: ChatGlyphTextView, context: Context) {
        view.didDraw = didDraw
        if view.source != text {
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
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            if block != previousBlock && !prefix.isEmpty { output.append(NSAttributedString(string: prefix, attributes: attributes)) }
            let piece = NSMutableAttributedString(attributedString: NSAttributedString(AttributedString(parsed[run.range])))
            piece.addAttributes(attributes, range: NSRange(location: 0, length: piece.length))
            output.append(piece)
            previousBlock = block
        }
        if output.length == 0 { output.append(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])) }
        return output
    }
}

final class ChatGlyphTextView: NSTextView {
    var source = ""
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
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let view = ChatComposerTextView()
        view.font = .systemFont(ofSize: 13); view.drawsBackground = false
        view.isRichText = false; view.isAutomaticQuoteSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 4)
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
        view.send = send; view.interrupt = interrupt
        if view.composerVisible != focused {
            view.composerVisible = focused
            if focused { view.focusComposer() }
            else if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        }
        if view.string != text { view.string = text }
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
    var send: (() -> Void)?
    var interrupt: (() -> Void)?
    var composerVisible = false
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

/// Constructed only after an explicit artifact-card click; chat itself is entirely native.
struct ChatArtifactPane: NSViewRepresentable {
    var url: URL
    func makeNSView(context: Context) -> WKWebView {
        let model = ChiefOfStaffWebModel.shared
        let config = Self.configuration(store: model.store, pool: model.chatProcessPool)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = model
        context.coordinator.requestedURL = url
        view.load(URLRequest(url: url))
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        if context.coordinator.requestedURL != url {
            context.coordinator.requestedURL = url
            view.load(URLRequest(url: url))
        }
    }
    static func configuration(store: WKWebsiteDataStore, pool: WKProcessPool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.processPool = pool
        return config
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var requestedURL: URL?
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            decisionHandler(url?.scheme == "https" && url?.host == "claude.ai" ? .allow : .cancel)
        }
    }
}

struct NativeChatSettingsView: View {
    @AppStorage(NativeChatSettings.key) private var enabled = NativeChatSettings.defaultEnabled
    var body: some View { Toggle("Use native chat (beta)", isOn: $enabled) }
}

struct OrchestratorChatSlot: View {
    @AppStorage(NativeChatSettings.key) private var enabled = NativeChatSettings.defaultEnabled
    @ObservedObject private var native = NativeChatModel.shared
    var body: some View {
        Group {
            if enabled {
                ClaudeConnectionGate(feature: .commandCentre) { NativeChatView(model: native) }
            } else { ChiefOfStaffPanel(model: .shared) }
        }
        .onChange(of: enabled) { _, enabled in if !enabled { native.disconnect() } }
        .onReceive(NotificationCenter.default.publisher(for: ClaudeConnection.changed)) { _ in
            if !ClaudeConnection.shared.connected { native.disconnect() }
        }
    }
}
