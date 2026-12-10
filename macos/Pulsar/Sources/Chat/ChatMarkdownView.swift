import AppKit
import SwiftUI

/// Selectable AppKit text for one block. It reports its first drawn glyph (the submit-to-glyph
/// measurement), opens links in the chat's own sheet, and either wraps to the proposed width
/// or, for code, keeps each line whole at its natural width inside a sideways scroll.
struct ChatTextBlock: NSViewRepresentable {
    /// Identifies the content; the text is only built and replaced when this changes, so a
    /// streaming reply rebuilds only its last block.
    var key: String
    var text: () -> NSAttributedString
    var wraps = true
    var accessibilityLabel: String? = nil
    var didDraw: () -> Void = {}
    var openLink: ((URL) -> Void)? = nil
    func makeCoordinator() -> ChatMarkdown.Coordinator { ChatMarkdown.Coordinator() }
    func makeNSView(context: Context) -> ChatGlyphTextView {
        let view = ChatGlyphTextView()
        view.isEditable = false; view.isSelectable = true; view.drawsBackground = false
        view.textContainerInset = .zero; view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = !wraps; view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = wraps
        return view
    }
    func updateNSView(_ view: ChatGlyphTextView, context: Context) {
        context.coordinator.openLink = openLink; view.delegate = context.coordinator
        view.didDraw = didDraw
        if let accessibilityLabel { view.setAccessibilityLabel(accessibilityLabel) }
        if view.source != key || view.theme != ThemeStore.shared.selected {
            view.linkTextAttributes = [.foregroundColor: DesignTokens.nativeColour(.accentText), .underlineStyle: NSUnderlineStyle.single.rawValue]
            view.insertionPointColor = DesignTokens.nativeColour(.accentText)
            view.theme = ThemeStore.shared.selected
            view.source = key
            view.textStorage?.setAttributedString(text())
            view.needsDisplay = true
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChatGlyphTextView, context: Context) -> CGSize? {
        guard let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        if wraps {
            let width = max(1, proposal.width ?? 400)
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            return CGSize(width: width, height: max(16, ceil(layout.usedRect(for: container).height)))
        }
        container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let width = max(ceil(used.width) + 1, proposal.width.map { $0.isFinite ? $0 : 0 } ?? 0)
        return CGSize(width: width, height: max(16, ceil(used.height)))
    }
}

/// A fenced code block: its own surface, a language label, a Copy button that copies exactly
/// the code between the fences, and a sideways scroll instead of wrapping mid-token.
struct ChatCodeBlockView: View {
    let language: String
    let code: String
    var didDraw: () -> Void = {}
    var pasteboard: NSPasteboard = .general
    @State private var copied = false

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var label: String { Self.label(language) }
    static func label(_ language: String) -> String {
        let name = ChatSyntax.normalised(language)
        return name.isEmpty ? "Code" : name
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(DesignTokens.textSecondary)
                    .accessibilityLabel(label == "Code" ? "Code block" : "Code block, " + label)
                Spacer(minLength: 8)
                EventButton(id: "ChatCodeBlock.copy", surface: "chat", action: copy) {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").accessibilityHidden(true)
                        Text(copied ? "Copied" : "Copy")
                    }
                    .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 2).contentShape(Rectangle())
                }
                .buttonStyle(ChatQuietButtonStyle())
                .help("Copy code")
                .accessibilityLabel(copied ? "Copied" : "Copy code")
            }
            .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 5)
            Rectangle().fill(DesignTokens.border).frame(height: 1).accessibilityHidden(true)
            ScrollView(.horizontal) {
                ChatTextBlock(key: "c:" + language + "\u{0}" + code,
                              text: { ChatSyntax.highlighted(code, language: language, font: Self.font) }, wraps: false,
                              accessibilityLabel: label == "Code" ? "Code" : label + " code", didDraw: didDraw)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .scrollIndicators(.automatic)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private func copy() {
        Self.copy(code, to: pasteboard)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    /// Copies exactly the code between the fences: no language label, no fence lines.
    static func copy(_ code: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
    }
}

/// A markdown table as a grid with a header row. Columns size to their content up to a cap;
/// wider tables scroll sideways instead of collapsing into one column.
struct ChatTableView: View {
    let header: [String]
    let rows: [[String]]
    let alignments: [ChatMarkdownBlock.Alignment]
    static let maxColumn: CGFloat = 280

    private var widths: [CGFloat] {
        let regular = NSFont.systemFont(ofSize: ChatProse.bodySize), bold = NSFont.systemFont(ofSize: ChatProse.bodySize, weight: .semibold)
        return header.indices.map { column in
            let cells = [(header[column], bold)] + rows.map { ($0[column], regular) }
            let widest = cells.map { text, font in ceil((Self.plain(text) as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
            return min(Self.maxColumn, max(32, widest + 2))
        }
    }
    static func plain(_ cell: String) -> String {
        (try? AttributedString(markdown: cell, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))).map { String($0.characters) } ?? cell
    }
    private func text(_ cell: String) -> AttributedString {
        var value = (try? AttributedString(markdown: cell, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(cell)
        for run in value.runs where run.inlinePresentationIntent?.contains(.code) == true {
            value[run.range].font = .system(size: 12, design: .monospaced)
            value[run.range].backgroundColor = DesignTokens.fill
        }
        return value
    }
    private func alignment(_ column: Int) -> SwiftUI.Alignment {
        switch alignments.indices.contains(column) ? alignments[column] : .leading {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var body: some View {
        let widths = widths
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(header.indices, id: \.self) { column in
                        cell(Text(text(header[column])).fontWeight(.semibold), width: widths[column], column: column)
                    }
                }
                .background(DesignTokens.fill)
                ForEach(rows.indices, id: \.self) { row in
                    Rectangle().fill(DesignTokens.border).frame(height: 1).gridCellUnsizedAxes(.horizontal).accessibilityHidden(true)
                    GridRow {
                        ForEach(header.indices, id: \.self) { column in
                            cell(Text(text(rows[row][column])), width: widths[column], column: column)
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table, \(header.count) columns, \(rows.count) rows")
    }
    private func cell(_ content: Text, width: CGFloat, column: Int) -> some View {
        content.font(.system(size: ChatProse.bodySize)).foregroundStyle(DesignTokens.text)
            .multilineTextAlignment(alignment(column) == .trailing ? .trailing : alignment(column) == .center ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, alignment: alignment(column))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .textSelection(.enabled)
    }
}

/// A blockquote: a left rule and muted text.
struct ChatQuoteView: View {
    let markdown: String
    var didDraw: () -> Void = {}
    var openLink: ((URL) -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5).fill(DesignTokens.borderStrong).frame(width: 3).accessibilityHidden(true)
            ChatTextBlock(key: "q:" + markdown, text: { ChatProse.attributed(markdown, muted: true) },
                          accessibilityLabel: "Quote", didDraw: didDraw, openLink: openLink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An image in a reply. It is not fetched until the person asks: a reply can carry an image
/// URL built to send data to a third party the moment it loads. Once loaded it shows inline
/// at most 360 by 240 points. Only https images can be loaded; others stay a link card.
struct ChatMarkdownImageCard: View {
    let alt: String
    let url: String
    var openLink: ((URL) -> Void)? = nil
    @State private var loading = false
    static let maxSize = CGSize(width: 360, height: 240)

    static func loadable(_ url: String) -> URL? {
        guard let parsed = URL(string: url), parsed.scheme?.lowercased() == "https", parsed.host?.isEmpty == false else { return nil }
        return parsed
    }
    private var title: String { alt.isEmpty ? "Image" : alt }
    private var host: String { URL(string: url)?.host ?? url }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "photo").font(.system(size: 16)).foregroundStyle(DesignTokens.textSecondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(DesignTokens.text).lineLimit(2)
                    Text(Self.loadable(url) == nil ? "Image not shown: only https images can load" : host)
                        .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if let remote = Self.loadable(url) {
                    if !loading {
                        EventButton(id: "ChatMarkdownImage.load", surface: "chat", "Show image") { loading = true }
                            .buttonStyle(GhostButtonStyle())
                            .help("Load this image from " + host)
                            .accessibilityLabel("Show image from " + host)
                    }
                    EventButton(id: "ChatMarkdownImage.open", surface: "chat", "Open") { openLink?(remote) }
                        .buttonStyle(GhostButtonStyle())
                        .accessibilityLabel("Open image link")
                }
            }
            if loading, let remote = Self.loadable(url) {
                AsyncImage(url: remote) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: .fit)
                            .frame(maxWidth: Self.maxSize.width, maxHeight: Self.maxSize.height, alignment: .leading)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityLabel(title)
                    case .failure:
                        Text("The image could not be loaded.").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    default:
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: 420, alignment: .leading)
        .background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Image: " + title)
    }
}

/// A whole reply rendered as blocks: prose, code, tables, quotes, images and rules.
struct ChatMarkdownView: View {
    let text: String
    var streaming = false
    var didDraw: () -> Void = {}
    var openLink: ((URL) -> Void)? = nil
    var body: some View {
        let blocks = ChatMarkdownBlocks.parse(text, streaming: streaming)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let markdown):
                    ChatTextBlock(key: "p:" + markdown, text: { ChatProse.attributed(markdown) }, didDraw: didDraw, openLink: openLink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let language, let code):
                    ChatCodeBlockView(language: language, code: code, didDraw: didDraw)
                case .table(let header, let rows, let alignments):
                    ChatTableView(header: header, rows: rows, alignments: alignments)
                case .quote(let markdown):
                    ChatQuoteView(markdown: markdown, didDraw: didDraw, openLink: openLink)
                case .image(let alt, let url):
                    ChatMarkdownImageCard(alt: alt, url: url, openLink: openLink)
                case .rule:
                    Rectangle().fill(DesignTokens.border).frame(height: 1).padding(.vertical, 4).accessibilityHidden(true)
                }
            }
        }
    }
}
