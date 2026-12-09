import AppKit
import SwiftUI
import UniformTypeIdentifiers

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

/// The input area under the transcript: pending images, the text box, send, attach and status.
struct ChatComposerBar: View {
    @ObservedObject var model: NativeChatModel
    var visible: Bool
    var closeLink: () -> Void
    var pickImages: () -> Void
    var body: some View {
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
