import AppKit
import SwiftUI

/// The assistant's side of the chat: a bubble on the left, leaving room on the right.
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
        .accessibilityLabel("Replying: " + text)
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

/// The chat's quiet control style: the label keeps its own layout, and every control gets
/// the app's hover tint, press feedback and focus ring (the shared hover rule).
struct ChatQuietButtonStyle: ButtonStyle {
    var radius: CGFloat = DesignTokens.Radius.medium
    func makeBody(configuration: Configuration) -> some View { QuietLabel(configuration: configuration, radius: radius) }
    private struct QuietLabel: View {
        let configuration: ButtonStyle.Configuration
        let radius: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false
        var body: some View {
            configuration.label
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(DesignTokens.text.opacity(configuration.isPressed ? 0.12 : hovered && enabled ? 0.06 : 0))
                        .allowsHitTesting(false)
                }
                .onHover { hovered = $0 }
                .opacity(enabled ? 1 : 0.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        }
    }
}

struct ChatScrollAnchor: NSViewRepresentable {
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

/// One transcript row. The message list owns how each kind of entry is drawn.
struct ChatMessageRow: View {
    let entry: ChatEntry
    @ObservedObject var model: NativeChatModel
    var previews: ChatArtifactPreviews
    @Binding var expanded: Set<String>
    var openLink: (URL, String) -> Void
    private func openLink(_ url: URL, title: String) { openLink(url, title) }
    private func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
    @State private var hovering = false
    /// The reply that is still arriving: the last one while a turn runs.
    private var streaming: Bool {
        entry.kind == .assistant && model.busy && model.entries.last(where: { $0.kind == .assistant })?.id == entry.id
    }
    /// Typed while a turn runs and not sent yet.
    private var queued: Bool { entry.kind == .user && model.queuedEntryIDs.contains(entry.id) }
    private var actions: [ChatMessageAction] { ChatMessageActions.available(for: entry, in: model.entries, busy: model.busy) }
    private func perform(_ action: ChatMessageAction) { ChatMessageActions.perform(action, on: entry, model: model) }
    @ViewBuilder private var actionBar: some View {
        let actions = actions
        if !actions.isEmpty { ChatMessageActionBar(actions: actions, visible: hovering, perform: perform) }
    }
    var body: some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 4) {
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
                            .overlay {
                                if queued {
                                    RoundedRectangle(cornerRadius: 14).strokeBorder(DesignTokens.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                }
                            }
                            .opacity(queued ? 0.75 : 1)
                            .accessibilityLabel("You: " + entry.text)
                    }
                    if queued { ChatQueuedMarker(entryID: entry.id, model: model) } else { actionBar }
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .modifier(ChatRowAccessibility(label: queued ? "Your message, queued" : "Your message", actions: queued ? [] : actions, perform: perform))
        case .assistant:
            let generation = entry.turn ?? UUID()
            VStack(alignment: .leading, spacing: 4) {
                ChatReplyBubble {
                    ChatMarkdownView(text: entry.text, streaming: streaming, didDraw: { model.didDrawGlyph(generation: generation) },
                                     openLink: { openLink($0, title: "Link") })
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                actionBar.padding(.leading, 4)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .modifier(ChatRowAccessibility(label: streaming ? "Reply, still writing" : "Reply", actions: actions, perform: perform))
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
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Step: " + UserFacingText.line(entry.text, fallback: "Working on your request"))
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
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Mission: " + entry.text + ", " + UserFacingText.line(entry.detail))
        case .notice:
            Text(UserFacingText.line(entry.text)).foregroundStyle(DesignTokens.textSecondary)
                .accessibilityLabel("Notice: " + UserFacingText.line(entry.text))
        }
    }
}

/// Under a queued message: it sends when the current reply ends. Until then it can go back
/// to the composer to change, or be removed.
struct ChatQueuedMarker: View {
    let entryID: String
    @ObservedObject var model: NativeChatModel
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock").accessibilityHidden(true)
            Text(position).fontWeight(.medium)
            EventButton(id: "ChatQueuedMarker.edit", surface: "chat", action: { model.editQueued(entryID) }) {
                Text("Edit")
            }.buttonStyle(ChatQuietButtonStyle(radius: 4)).help("Move back to the composer to change it")
            EventButton(id: "ChatQueuedMarker.remove", surface: "chat", action: { model.removeQueued(entryID) }) {
                Text("Remove")
            }.buttonStyle(ChatQuietButtonStyle(radius: 4)).help("Remove; it will not be sent")
        }
        .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(position + ". Sends when the current reply ends.")
    }
    private var position: String {
        let ids = model.queuedEntryIDs
        guard ids.count > 1, let index = ids.firstIndex(of: entryID) else { return "Queued" }
        return "Queued \(index + 1) of \(ids.count)"
    }
}

/// One message as VoiceOver meets it: a named group whose children stay reachable, with the
/// message actions (Copy, Retry, Edit) offered as named actions.
struct ChatRowAccessibility: ViewModifier {
    let label: String
    let actions: [ChatMessageAction]
    let perform: (ChatMessageAction) -> Void
    func body(content: Content) -> some View {
        actions.reduce(AnyView(content.accessibilityElement(children: .contain).accessibilityLabel(label))) { view, action in
            AnyView(view.accessibilityAction(named: Text(action.title)) { perform(action) })
        }
    }
}
