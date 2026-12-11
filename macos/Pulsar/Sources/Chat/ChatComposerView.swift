import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The images waiting to go with the next message, each with its own remove button.
/// Kept for callers that show images only; the composer itself uses ChatAttachmentStrip.
struct ChatPendingImages: View {
    @ObservedObject var model: NativeChatModel
    var body: some View { ChatAttachmentStrip(model: model) }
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

struct ChatComposer: NSViewRepresentable {
    @Binding var text: String
    var send: () -> Void
    var interrupt: () -> Void
    var focused = true
    var focusRequest = 0
    var attachImages: ([ChatImage]) -> Void = { _ in }
    /// Finder-copied files that are not images; nil leaves them to ordinary paste.
    var attachFiles: (([URL]) -> Void)? = nil
    /// An open menu above the composer gets arrow keys, Return, Tab and Esc first.
    var menuKey: ((ChatComposerMenuKey) -> Bool)? = nil
    var focusChanged: (Bool) -> Void = { _ in }
    /// The height the box wants: one line, growing with the text up to its limit, then scrolling.
    var heightChanged: (CGFloat) -> Void = { _ in }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let view = ChatComposerTextView()
        view.font = .systemFont(ofSize: 13); view.drawsBackground = false
        view.isRichText = false; view.isAutomaticQuoteSubstitutionEnabled = false
        view.textContainerInset = ChatComposerTextView.inset
        view.isVerticallyResizable = true; view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        view.setAccessibilityLabel("Message")
        view.setAccessibilityPlaceholderValue(ChatComposerTextView.placeholder)
        view.setAccessibilityHelp("Return sends. Shift-Return adds a line. Type / for commands.")
        let scroll = NSScrollView(); scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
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
        view.attachFiles = attachFiles; view.menuKey = menuKey
        view.focusChanged = focusChanged; view.heightChanged = heightChanged
        if view.composerVisible != focused || view.focusRequest != focusRequest {
            view.composerVisible = focused
            view.focusRequest = focusRequest
            if focused { view.focusComposer() }
            else if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        }
        if view.string != text { view.string = text; view.needsDisplay = true }
        view.reportHeight()
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposer
        init(_ parent: ChatComposer) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? ChatComposerTextView else { return }
            parent.text = view.string
            view.reportHeight()
        }
    }
}

final class ChatComposerTextView: NSTextView {
    static let inset = NSSize(width: 6, height: 8)
    /// One line of 13 pt text plus the inset.
    static let minHeight: CGFloat = 34
    /// The box grows to this share of the space it lives in, then scrolls.
    static let maxShare: CGFloat = 0.4
    static let placeholder = "Write a message, or / for commands"
    var theme: ColourTheme?

    /// Content height clamped between one line and `maxShare` of the available height.
    static func clampedHeight(content: CGFloat, available: CGFloat) -> CGFloat {
        let limit = max(minHeight, floor(available * maxShare))
        return min(limit, max(minHeight, ceil(content)))
    }

    /// Where the first glyph sits, so the placeholder and typed text start at the same point.
    var placeholderOrigin: CGPoint {
        CGPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            (Self.placeholder as NSString).draw(at: placeholderOrigin, withAttributes: [
                .font: font ?? NSFont.systemFont(ofSize: 13), .foregroundColor: DesignTokens.nativeColour(.textSecondary)])
        }
    }

    var send: (() -> Void)?
    var interrupt: (() -> Void)?
    var attachImages: (([ChatImage]) -> Void)?
    var attachFiles: (([URL]) -> Void)?
    var menuKey: ((ChatComposerMenuKey) -> Bool)?
    var focusChanged: ((Bool) -> Void)?
    var heightChanged: ((CGFloat) -> Void)?
    /// The space the box may grow into; nil uses the window's content height.
    var availableHeight: CGFloat?
    private var reportedHeight: CGFloat = 0
    var composerVisible = false
    /// Screenshots and copied images become image attachments, copied files become file
    /// chips, and text pastes as text.
    override func paste(_ sender: Any?) {
        if pasteImages(from: .general) || pasteFiles(from: .general) { return }
        super.paste(sender)
    }
    func pasteImages(from pasteboard: NSPasteboard) -> Bool {
        guard let attachImages else { return false }
        let images = ChatImageAttach.images(from: pasteboard)
        guard !images.isEmpty else { return false }
        attachImages(images); return true
    }
    func pasteFiles(from pasteboard: NSPasteboard) -> Bool {
        guard let attachFiles else { return false }
        let files = ChatAttachFiles.fileURLs(from: pasteboard)
        guard !files.isEmpty else { return false }
        attachFiles(files); return true
    }
    /// ⌘V reaches the composer even where no Edit menu routes paste: to it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "v", pasteImages(from: .general) || pasteFiles(from: .general) { return true }
        return super.performKeyEquivalent(with: event)
    }
    var focusRequest = 0
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if composerVisible { focusComposer() }
        reportHeight()
    }
    func focusComposer() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.composerVisible else { return }
            self.window?.makeFirstResponder(self)
        }
    }
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged?(true) }
        return became
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged?(false) }
        return resigned
    }
    /// Tab and Shift-Tab move focus on (attach, model, send), like every other field.
    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(self) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(self) }
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !hasMarkedText(), let menuKey, let key = Self.menuKeyFor(event.keyCode, flags: flags), menuKey(key) { return }
        if !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 {
            if flags.contains(.shift) { insertNewline(nil) }
            else { send?() }
        } else if event.keyCode == 53 { interrupt?() }
        else { super.keyDown(with: event) }
    }
    static func menuKeyFor(_ code: UInt16, flags: NSEvent.ModifierFlags) -> ChatComposerMenuKey? {
        switch code {
        case 126: return .up
        case 125: return .down
        case 36, 76: return flags.contains(.shift) ? nil : .choose
        case 48: return flags.isEmpty ? .choose : nil
        case 53: return .close
        default: return nil
        }
    }

    /// One line tall when empty, growing with the text up to `maxShare` of the space, then scrolling.
    var fittingHeight: CGFloat {
        guard let layoutManager, let textContainer else { return Self.minHeight }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).height
        let line = layoutManager.defaultLineHeight(for: font ?? .systemFont(ofSize: 13))
        let available = availableHeight ?? window?.contentLayoutRect.height ?? 600
        return Self.clampedHeight(content: max(used, line) + textContainerInset.height * 2, available: available)
    }
    func reportHeight() {
        guard bounds.width > 1 || reportedHeight == 0 else { return }
        let height = fittingHeight
        guard abs(height - reportedHeight) > 0.5 else { return }
        reportedHeight = height
        let callback = heightChanged
        DispatchQueue.main.async { callback?(height) }
    }
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { reportHeight() }
    }
}

/// The input area under the transcript: attachments, the growing text box, then one row with
/// attach, the model picker and one Send button that becomes Stop while a reply streams.
struct ChatComposerBar: View {
    @ObservedObject var model: NativeChatModel
    var visible: Bool
    var closeLink: () -> Void
    /// Image-only picker, used when the provider takes images but no other files.
    var pickImages: () -> Void
    @State private var height = ChatComposerTextView.minHeight
    @State private var hasFocus = false
    @State private var slashSelection = 0
    /// The draft the slash menu was closed on; typing reopens it.
    @State private var slashDismissed: String?
    @State private var pickerOpen = false
    @State private var helpOpen = false

    private var capabilities: ChatProviderCapabilities { model.capabilities }
    private var slashCommands: [ChatSlashCommand] {
        slashDismissed == model.draft ? [] : ChatSlashCommand.matches(model.draft, in: capabilities)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.attachmentCount > 0 || model.attachmentNotice != nil { ChatAttachmentStrip(model: model) }
            box
            HStack {
                Text(Self.hint(busy: model.busy, queued: model.queued.count, hasContent: model.hasDraftContent,
                               status: model.status, failed: model.failedPrompt != nil, optionsPending: model.launchOptionsPending))
                    .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    .lineLimit(2)
                Spacer()
                if let context = ChatContextMeter.line(tokens: model.contextTokens, window: model.contextWindow) {
                    let warns = ChatContextMeter.warns(tokens: model.contextTokens, window: model.contextWindow)
                    Text(context)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(warns ? DesignTokens.warning : DesignTokens.textSecondary)
                        .lineLimit(1).fixedSize()
                        .help(ChatContextMeter.explanation(tokens: model.contextTokens, window: model.contextWindow))
                        .accessibilityLabel(ChatContextMeter.explanation(tokens: model.contextTokens, window: model.contextWindow))
                }
                if model.waitingForUsageReset {
                    EventButton(id: "NativeChatView.use_overflow", surface: "chat", "Use overflow", action: model.useOverflow).disabled(model.busy)
                }
            }
        }
        .padding(12)
        .onChange(of: model.draft) { _, draft in
            slashSelection = 0
            if slashDismissed != draft { slashDismissed = nil }
        }
    }

    private var attachFilesAction: (([URL]) -> Void)? {
        guard capabilities.acceptsFiles else { return nil }
        let model = model
        return { urls in model.attachFiles(urls) }
    }

    private var box: some View {
        VStack(spacing: 0) {
            ChatComposer(text: $model.draft, send: model.sendDraft, interrupt: escape,
                         focused: visible && model.openedLink == nil, focusRequest: model.composerFocusRequest,
                         attachImages: { images in model.attach(images) }, attachFiles: attachFilesAction,
                         menuKey: { key in menuKey(key) }, focusChanged: { hasFocus = $0 }, heightChanged: { height = $0 })
                .frame(height: height)
            HStack(spacing: 6) {
                attachButton
                if !capabilities.models.isEmpty || !capabilities.efforts.isEmpty {
                    ChatModelPickerButton(model: model, open: Binding(get: { pickerOpen }, set: { pickerOpen = $0; if $0 { helpOpen = false } }))
                }
                Spacer(minLength: 0)
                sendButton
            }
            .padding(.horizontal, 6).padding(.bottom, 6)
        }
        .background(DesignTokens.surfaceAlt, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(hasFocus ? DesignTokens.accent : DesignTokens.border, lineWidth: hasFocus ? 1.5 : 1))
        .overlay(alignment: .topLeading) { panel.alignmentGuide(.top) { $0[.bottom] + 6 } }
        .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: nil) { providers in ChatAttachFiles.drop(providers, into: model) }
    }

    @ViewBuilder private var panel: some View {
        let commands = slashCommands
        if !commands.isEmpty {
            ChatSlashMenu(commands: commands, selection: min(slashSelection, commands.count - 1), choose: run)
        } else if helpOpen {
            ChatComposerHelp(commands: ChatSlashCommand.available(capabilities), close: { helpOpen = false })
        } else if pickerOpen {
            ChatModelPickerPanel(model: model, close: { pickerOpen = false })
        }
    }

    private var attachButton: some View {
        let files = capabilities.acceptsFiles
        let full = model.pendingImages.count >= ChatImageAttach.maxCount && (!files || model.pendingFiles.count >= ChatAttachFiles.maxFiles)
        return EventButton(id: "NativeChatView.attach_image", surface: "chat", action: files ? pickFiles : pickImages) {
            Image(systemName: "paperclip").font(.system(size: 13, weight: .medium)).accessibilityHidden(true)
        }
        .buttonStyle(IconButtonStyle())
        .help(files ? "Attach images or files" : "Attach images")
        .accessibilityLabel(files ? "Attach files" : "Attach images")
        .disabled(full || !(files || capabilities.acceptsImages))
    }

    @ViewBuilder private var sendButton: some View {
        if model.busy && capabilities.canInterrupt {
            EventButton(id: "ChatComposer.stop", surface: "chat", action: model.interrupt) {
                Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold)).accessibilityHidden(true)
            }
            .buttonStyle(ChatSendStopButtonStyle(kind: .stop))
            .help("Stop the reply (Esc)")
            .accessibilityLabel("Stop reply")
        } else {
            EventButton(id: "NativeChatView.model_senddraft", surface: "chat", action: model.sendDraft) {
                Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).accessibilityHidden(true)
            }
            .buttonStyle(ChatSendStopButtonStyle(kind: .send))
            .disabled(!model.hasDraftContent)
            .help(model.busy ? "Queue (Return)" : "Send (Return)")
            .accessibilityLabel(model.busy ? "Queue message" : "Send message")
        }
    }

    /// Esc closes a panel first, then the link sheet, then stops the reply.
    private func escape() {
        if pickerOpen || helpOpen { pickerOpen = false; helpOpen = false }
        else if model.openedLink != nil { closeLink() }
        else { model.interrupt() }
    }

    private func menuKey(_ key: ChatComposerMenuKey) -> Bool {
        let commands = slashCommands
        if !commands.isEmpty {
            switch key {
            case .up: slashSelection = (min(slashSelection, commands.count - 1) + commands.count - 1) % commands.count
            case .down: slashSelection = (min(slashSelection, commands.count - 1) + 1) % commands.count
            case .choose: run(commands[min(slashSelection, commands.count - 1)])
            case .close: slashDismissed = model.draft
            }
            return true
        }
        if key == .close, pickerOpen || helpOpen { pickerOpen = false; helpOpen = false; return true }
        return false
    }

    private func run(_ command: ChatSlashCommand) {
        Self.perform(command.action, on: model)
        helpOpen = command.action == .help
        pickerOpen = command.action == .model || command.action == .effort
    }

    /// What a command does to the model; the panels it opens are the bar's own state.
    static func perform(_ action: ChatSlashCommand.Action, on model: NativeChatModel) {
        switch action {
        case .newConversation: model.newConversation()
        case .model, .effort, .clear, .help: model.draft = ""
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false; panel.canChooseFiles = true
        panel.message = "Choose images or files to send with your message"
        if panel.runModal() == .OK { model.attachFiles(panel.urls) }
    }

    /// The line under the composer: what keys do now, the queue, and the chat's status.
    static func hint(busy: Bool, queued: Int, hasContent: Bool, status: String, failed: Bool, optionsPending: Bool = false) -> String {
        let queue = queued > 0 ? " · \(queued) queued" : ""
        if busy { return "Replying · Esc or Stop to end it" + (hasContent ? " · Return to queue" : "") + queue }
        if failed { return "" }
        if optionsPending { return "Model or effort changed · applies from your next message" + queue }
        if status == "Ready" { return "Return to send · Shift-Return for a new line · / for commands" + queue }
        return UserFacingText.line(status) + queue
    }
}

/// Send and Stop: one round button whose face says which it is, in both themes.
struct ChatSendStopButtonStyle: ButtonStyle {
    enum Kind { case send, stop }
    let kind: Kind
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, kind: kind) }
    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        let kind: Kind
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let fill: Color, ink: Color
            switch kind {
            case .send:
                fill = enabled ? DesignTokens.primaryButtonFill : DesignTokens.fill
                ink = enabled ? DesignTokens.onPrimary : DesignTokens.textTertiary
            case .stop: fill = DesignTokens.textPrimary; ink = DesignTokens.surface
            }
            return configuration.label
                .foregroundStyle(ink)
                .frame(width: 28, height: 28)
                .background(fill, in: Circle())
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Circle())
        }
    }
}
