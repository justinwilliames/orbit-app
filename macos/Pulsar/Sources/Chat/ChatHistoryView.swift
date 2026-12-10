import SwiftUI

/// Header buttons for history: the conversations list and a new conversation (Command-N).
struct ChatHistoryHeaderButtons: View {
    @ObservedObject var model: NativeChatModel
    var body: some View {
        HStack(spacing: 4) {
            EventButton(id: "ChatHistory.toggle", surface: "chat", action: { model.historyVisible.toggle() }) {
                Image(systemName: "sidebar.left").accessibilityHidden(true)
            }
            .buttonStyle(GhostButtonStyle())
            .help("Conversations")
            .accessibilityLabel(model.historyVisible ? "Hide conversations" : "Show conversations")
            EventButton(id: "ChatHistory.new", surface: "chat", action: { model.newConversation() }) {
                Image(systemName: "square.and.pencil").accessibilityHidden(true)
            }
            .buttonStyle(GhostButtonStyle())
            .disabled(model.busy)
            // ⌘N lives in ChatShortcuts, the one shortcut table.
            .help("New conversation (⌘N)")
            .accessibilityLabel("New conversation")
        }
    }
}

/// Places the conversations list beside the chat when there is room, and over it when the
/// module is narrow.
struct ChatHistoryHost: ViewModifier {
    @ObservedObject var model: NativeChatModel
    static let sidebarWidth: CGFloat = 260
    static let sidebarMinimumChatWidth: CGFloat = 420

    /// Measured from a background reader, so the chat itself keeps its own layout and
    /// identity whether the list is open or not (no GeometryReader around the transcript).
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let store = model.historyVisible ? model.conversations : nil
        let wide = width >= Self.sidebarWidth + Self.sidebarMinimumChatWidth
        HStack(spacing: 0) {
            if let store, wide {
                ChatHistoryPanel(model: model, store: store).frame(width: Self.sidebarWidth)
                Divider()
            }
            content
                .accessibilityHidden(store != nil && !wide)
        }
        .overlay(alignment: .leading) {
            if let store, !wide {
                ZStack(alignment: .leading) {
                    EventButton(id: "ChatHistory.scrim_close", surface: "chat", action: { model.historyVisible = false }) {
                        DesignTokens.shadow.opacity(0.18).contentShape(Rectangle())
                    }
                    .buttonStyle(ChatQuietButtonStyle(radius: 0))
                    .accessibilityHidden(true) // Esc and the sidebar button close it for VoiceOver
                    ChatHistoryPanel(model: model, store: store)
                        .frame(width: max(0, min(width - 40, 320)))
                        .compositingGroup() // one shadow for the panel, not one per row
                        .shadow(color: DesignTokens.shadow.opacity(0.25), radius: 12)
                }
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { width = geometry.size.width }
                    .onChange(of: geometry.size.width) { _, new in width = new }
            }
        }
    }
}

/// The conversations list: grouped by day, newest first, with search across every saved
/// conversation. Rows open on click; their menu renames, exports or moves to the Trash.
struct ChatHistoryPanel: View {
    @ObservedObject var model: NativeChatModel
    @ObservedObject var store: ChatConversationStore
    @State private var renaming: String?
    @State private var newTitle = ""
    @State private var note: String?
    @FocusState private var searchFocused: Bool
    var now: () -> Date = Date.init

    private var query: String { model.historySearch }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var hits: [ChatHistory.Hit] { searching ? store.search(query) : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Conversations").font(.system(size: 13, weight: .semibold))
                Spacer()
                EventButton(id: "ChatHistory.panel_new", surface: "chat", action: { model.newConversation(); model.historyVisible = false }) {
                    Label("New", systemImage: "square.and.pencil")
                }.buttonStyle(GhostButtonStyle()).disabled(model.busy)
                EventButton(id: "ChatHistory.close", surface: "chat", action: { model.historyVisible = false }) {
                    Image(systemName: "xmark").accessibilityHidden(true)
                }.buttonStyle(GhostButtonStyle()).accessibilityLabel("Close conversations")
            }.padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(DesignTokens.textSecondary).accessibilityHidden(true)
                TextField("Search conversations", text: $model.historySearch)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit(openFirstHit)
                    .accessibilityLabel("Search saved conversations")
                if searching {
                    EventButton(id: "ChatHistory.clear_search", surface: "chat", action: { model.historySearch = "" }) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(DesignTokens.textTertiary).accessibilityHidden(true)
                    }.buttonStyle(ChatQuietButtonStyle()).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searchFocused ? DesignTokens.accent : DesignTokens.border, lineWidth: 1))
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if searching { results } else { grouped }
                }.padding(6)
            }
            if let line = note ?? store.problem {
                Divider()
                Text(line).font(.system(size: 11)).foregroundStyle(store.problem != nil && note == nil ? DesignTokens.warning : DesignTokens.textSecondary)
                    .lineLimit(2).padding(10)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Saved conversations")
        .onAppear { store.reload() }
        .onExitCommand { model.historyVisible = false }
    }

    @ViewBuilder private var grouped: some View {
        let groups = ChatHistory.groups(store.summaries, now: now())
        if groups.isEmpty {
            Text("No saved conversations yet. A conversation appears here after its first reply.")
                .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary).padding(10)
        }
        ForEach(groups) { group in
            Text(group.bucket.rawValue.uppercased())
                .font(.system(size: 10, weight: .semibold)).tracking(0.6)
                .foregroundStyle(DesignTokens.textTertiary)
                .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.items) { row($0) }
        }
    }

    @ViewBuilder private var results: some View {
        let found = hits
        if found.isEmpty {
            Text("No conversations match “\(query.trimmingCharacters(in: .whitespaces))”.")
                .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary).padding(10)
        } else {
            Text(found.count == 1 ? "1 conversation" : "\(found.count) conversations")
                .font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(DesignTokens.textTertiary)
                .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
        }
        ForEach(found) { hit in
            EventButton(id: "ChatHistory.open_result", surface: "chat", action: { open(hit.conversationID, at: hit.messageID) }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(hit.title).font(.system(size: 13, weight: .medium)).foregroundStyle(DesignTokens.text).lineLimit(1)
                    if hit.messageID == nil {
                        Text("Matches the title").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    } else {
                        highlighted(hit.snippet).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    }
                    Text(relative(hit.updatedAt)).font(.system(size: 10)).foregroundStyle(DesignTokens.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 6)
                .background(hit.id == found.first?.id ? DesignTokens.fill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(ChatQuietButtonStyle())
            .disabled(model.busy)
            .accessibilityLabel("Open " + hit.title + ": " + hit.snippet)
        }
    }

    private func highlighted(_ snippet: String) -> Text {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var attributed = AttributedString(snippet)
        for word in words {
            var search = attributed.startIndex..<attributed.endIndex
            while let range = attributed[search].range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                attributed[range].foregroundColor = DesignTokens.text
                attributed[range].font = .system(size: 11, weight: .semibold)
                search = range.upperBound..<attributed.endIndex
            }
        }
        return Text(attributed)
    }

    private func isCurrent(_ id: String) -> Bool { id == model.conversationID }

    @ViewBuilder private func row(_ summary: ChatConversationStore.Summary) -> some View {
        if renaming == summary.id {
            HStack(spacing: 6) {
                TextField("Title", text: $newTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitRename(summary.id) }
                    .onExitCommand { renaming = nil }
                    .accessibilityLabel("New title")
                EventButton(id: "ChatHistory.save_title", surface: "chat", "Save") { commitRename(summary.id) }
                    .buttonStyle(GhostButtonStyle())
            }.padding(6)
        } else {
            HStack(spacing: 2) {
                EventButton(id: "ChatHistory.open", surface: "chat", action: { open(summary.id, at: nil) }) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if summary.parentID != nil {
                                Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                                    .foregroundStyle(DesignTokens.textSecondary).help("Edited copy of another conversation")
                                    .accessibilityHidden(true)
                            }
                            Text(summary.title)
                                .font(.system(size: 13, weight: isCurrent(summary.id) ? .semibold : .regular))
                                .foregroundStyle(DesignTokens.text).lineLimit(1)
                        }
                        Text(relative(summary.updatedAt)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ChatQuietButtonStyle())
                .disabled(model.busy && !isCurrent(summary.id))
                .accessibilityLabel("Open " + summary.title + (isCurrent(summary.id) ? ", open now" : "") + (summary.parentID != nil ? ", edited copy" : ""))
                Menu {
                    EventButton(id: "ChatHistory.rename", surface: "chat", "Rename") { newTitle = summary.title; renaming = summary.id }
                    EventButton(id: "ChatHistory.export", surface: "chat", "Export as Markdown…") { export(summary.id) }
                    Divider()
                    EventButton(id: "ChatHistory.trash", surface: "chat", "Move to Trash", role: .destructive) { trash(summary.id) }
                        .disabled(model.busy && isCurrent(summary.id))
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(DesignTokens.textSecondary).accessibilityHidden(true)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .padding(.trailing, 6)
                .accessibilityLabel("More for " + summary.title)
            }
            .background(isCurrent(summary.id) ? DesignTokens.accentTint : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contextMenu {
                EventButton(id: "ChatHistory.context_rename", surface: "chat", "Rename") { newTitle = summary.title; renaming = summary.id }
                EventButton(id: "ChatHistory.context_export", surface: "chat", "Export as Markdown…") { export(summary.id) }
                EventButton(id: "ChatHistory.context_trash", surface: "chat", "Move to Trash", role: .destructive) { trash(summary.id) }
            }
        }
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let seconds = now().timeIntervalSince(date)
        return seconds < 60 ? "Just now" : formatter.localizedString(for: date, relativeTo: now())
    }
    private func open(_ id: String, at messageID: String?) {
        if model.openConversation(id, scrollTo: messageID) { model.historySearch = "" }
    }
    private func openFirstHit() {
        guard let first = hits.first else { return }
        open(first.conversationID, at: first.messageID)
    }
    private func commitRename(_ id: String) {
        model.renameConversation(id, to: newTitle); renaming = nil
    }
    private func trash(_ id: String) {
        model.trashConversation(id)
        note = "Moved to the Trash. Restore it from the Trash in Finder."
    }
    private func export(_ id: String) {
        guard let record = model.exportRecord(id) else { return }
        if let url = ChatHistory.exportWithSavePanel(record, assistantName: model.provider.displayName) { note = "Exported " + url.lastPathComponent }
    }
}

/// Scrolls the transcript to a requested message. Lazy rows size over the next passes, so
/// the jump repeats once the estimates settle.
enum ChatHistoryScroll {
    static func apply(_ request: ChatScrollRequest?, _ proxy: ScrollViewProxy) {
        guard let request else { return }
        proxy.scrollTo(request.entryID, anchor: .center)
        for delay in [0.05, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo(request.entryID, anchor: .center) }
        }
    }
}
