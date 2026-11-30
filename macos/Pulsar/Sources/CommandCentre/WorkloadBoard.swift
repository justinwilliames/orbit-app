import AppKit
import SwiftUI

// All visible cards, inspector navigation and acceptance share this identity.
struct WorkloadCardItem: Identifiable, Hashable {
    let node: AgentNode
    var need: NeedsItem?
    var section: String?
    var id: String { need?.id ?? node.id }
    var summary: String { need?.text ?? node.detail }
    var since: Double { need?.since ?? node.lastActivityAt }
    var suggestion: String {
        if let need, need.kind == .proposal {
            return node.proposals.first { need.id == node.id + ":proposal:" + $0.id }?.title ?? ""
        }
        return node.context.suggestedReply
    }
    var context: SessionContext {
        SessionContext(id: node.id, title: node.title, ask: summary, suggestedReply: suggestion, section: section)
    }
    var kindIcon: Icon.Name {
        switch need?.kind {
        case .question: return .circleHelp
        case .reviewReady, .pr: return .clipboardCheck
        case .proposal: return .listTodo
        case .blocked: return .ban
        case nil: return .messagesSquare
        }
    }
}

enum WorkloadColumn: String, CaseIterable {
    case waiting = "Waiting on you", moving = "Moving", stalled = "Stalled", idle = "Idle"
    case blocked = "Blocked, older", done = "Done", quiet = "Gone quiet", tucked = "Tucked away"
    var folded: Bool { [.blocked, .done, .quiet, .tucked].contains(self) }

    static func classify(_ node: AgentNode, needsIDs: Set<String>, tucked: Bool, now: Double = Date().timeIntervalSince1970 * 1000) -> Self {
        if needsIDs.contains(node.id) { return .waiting }
        if tucked { return .tucked }
        if node.state == .blocked { return .blocked }
        if [.done, .idle, .waiting].contains(node.state), now - node.lastActivityAt > TuckAway.quietPeriod { return .quiet }
        switch node.state {
        case .running: return .moving
        case .stalled: return .stalled
        case .done, .archived: return .done
        case .blocked: return .blocked
        case .idle, .waiting: return .idle
        }
    }
}

@MainActor
final class WorkloadPresentation: ObservableObject {
    @Published private(set) var selection: WorkloadCardItem?
    private var columnCards: [WorkloadCardItem] = []
    func open(_ item: WorkloadCardItem, in cards: [WorkloadCardItem]) {
        columnCards = cards
        selection = item
    }
    func close() { selection = nil; columnCards = [] }
    static func replacesSlack(width: CGFloat, isOpen: Bool) -> Bool {
        isOpen && width < DesignTokens.Layout.inspectorBreakpoint
    }
    func move(_ offset: Int) {
        guard let selection, let index = columnCards.firstIndex(where: { $0.id == selection.id }),
              columnCards.indices.contains(index + offset) else { return }
        self.selection = columnCards[index + offset]
    }
    func refresh(_ columns: [[WorkloadCardItem]]) {
        guard let selection else { return }
        guard let cards = columns.first(where: { $0.contains { $0.id == selection.id } }),
              let updated = cards.first(where: { $0.id == selection.id }) else { close(); return }
        columnCards = cards
        self.selection = updated
    }
}

struct ProgramsBoard: View {
    @ObservedObject var store: AgentMapStore
    @ObservedObject var presentation: WorkloadPresentation
    var waitingRequest = 0
    @State private var expanded = Set<WorkloadColumn>()
    @State private var filter: Filter = .active
    private enum Filter: String, CaseIterable { case active = "Active", tucked = "Tucked away", all = "All" }

    private var columns: [[WorkloadCardItem]] {
        let needs = store.snapshot.needs
        let needsIDs = Set(needs.map { $0.session.id })
        let nodes = store.snapshot.needsSessions() + store.snapshot.workloadNodes.filter { !needsIDs.contains($0.id) }
        return WorkloadColumn.allCases.map { column in
            nodes.filter { WorkloadColumn.classify($0, needsIDs: needsIDs, tucked: store.isTucked($0.id)) == column }
                .flatMap { node -> [WorkloadCardItem] in
                    let section = store.snapshot.source(for: node.id)?.section
                    let requests = (column == .waiting ? needs : store.snapshot.quietNeeds).filter { $0.session.id == node.id }
                    return requests.isEmpty ? [WorkloadCardItem(node: node, section: section)]
                        : requests.map { WorkloadCardItem(node: node, need: $0, section: section) }
                }
        }
    }

    var body: some View {
        let columns = columns
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            HStack(spacing: DesignTokens.Space.sm) {
                ForEach(Filter.allCases, id: \.self) { choice in
                    Button(choice.rawValue) {
                        filter = choice
                        if choice == .tucked { expanded.insert(.tucked) }
                    }.buttonStyle(SecondaryButtonStyle(selected: choice == filter))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Space.twenty)
            .padding(.top, DesignTokens.Space.sm)
            if let error = store.tuckError {
                HStack {
                    Text(error).pulsarText(.label)
                    Button("Retry") { store.windowOpened() }.buttonStyle(SecondaryButtonStyle())
                }.padding(.horizontal, DesignTokens.Space.twenty)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: DesignTokens.Space.lg) {
                        ForEach(Array(WorkloadColumn.allCases.enumerated()), id: \.element) { index, column in
                            columnView(column, cards: columns[index]).id(column)
                        }
                    }.padding(DesignTokens.Space.twenty)
                }
                .onAppear { if waitingRequest > 0 { filter = .active; proxy.scrollTo(WorkloadColumn.waiting, anchor: .leading) } }
                .onChange(of: waitingRequest) { _, _ in filter = .active; proxy.scrollTo(WorkloadColumn.waiting, anchor: .leading) }
            }
        }
        .onChange(of: columns) { _, updated in presentation.refresh(updated) }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in store.workloadScrolling(true) }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { _ in store.workloadScrolling(false) }
        .onDisappear { store.workloadScrolling(false) }
    }

    private func columnView(_ column: WorkloadColumn, cards: [WorkloadCardItem]) -> some View {
        let open = !column.folded || expanded.contains(column)
        let visible = filter == .all || (filter == .tucked ? column == .tucked : column != .tucked)
        return VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
            Button {
                if expanded.contains(column) { expanded.remove(column) } else {
                    expanded.insert(column)
                    if (column == .tucked && filter == .active) || (column != .tucked && filter == .tucked) { filter = .all }
                }
            } label: {
                HStack(spacing: DesignTokens.Space.sm) {
                    Text(column.rawValue).pulsarText(.eyebrow).lineLimit(1).fixedSize()
                    Text("\(Set(cards.map { $0.node.id }).count)").pulsarText(.mono)
                    Spacer(minLength: 0)
                    if column.folded { Icon(open ? .chevronDown : .chevronRight) }
                }.foregroundStyle(DesignTokens.textSecondary)
            }.buttonStyle(.plain).disabled(!column.folded)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open && visible {
                ScrollView {
                    LazyVStack(spacing: DesignTokens.Space.sm) {
                        ForEach(cards) { item in
                            WorkloadCard(item: item, selected: presentation.selection?.id == item.id,
                                open: { presentation.open(item, in: cards) }) {
                                    WorkloadActions(item: item, showsAccept: item.need != nil)
                                }.contextMenu { cardMenu(item.node) }
                        }
                    }.padding(.top, DesignTokens.Space.xxs)
                }
            }
        }
        .frame(width: open && !cards.isEmpty ? DesignTokens.Layout.column : DesignTokens.Layout.foldedColumn, alignment: .topLeading)
    }

    @ViewBuilder private func cardMenu(_ node: AgentNode) -> some View {
        if store.isTucked(node.id) { Button("Bring back") { store.bringBack(node.id) } }
        else {
            Button("Tuck away") { store.tuck(node.id) }
                .disabled(!store.snapshot.tuckSessions.contains { $0.id == node.id && TuckAway.canTuck($0, record: store.cleared[node.id]) })
        }
        Toggle("Keep", isOn: Binding(get: { store.cleared[node.id]?.keep == true }, set: { _ in store.keep(node.id) }))
    }
}

struct WorkloadCard<Actions: View>: View {
    let item: WorkloadCardItem
    let selected: Bool
    let open: () -> Void
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
            // The reading surface is a button; footer controls are independent siblings.
            Button(action: open) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        if let need = item.need {
                            HStack(spacing: DesignTokens.Space.xs) {
                                Icon(item.kindIcon).foregroundStyle(need.kind == .blocked ? DesignTokens.danger : DesignTokens.textSecondary)
                                Text(need.kind.rawValue).pulsarText(.eyebrow)
                            }.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        }
                        Spacer(minLength: DesignTokens.Space.xs)
                        Text(relativeTime(item.since)).pulsarText(.label)
                            .foregroundStyle(DesignTokens.textTertiary).lineLimit(1).fixedSize()
                    }
                    Text(item.node.title).pulsarText(.title).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(item.summary).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    Chip(text: item.section ?? "Session")
                    if !item.suggestion.isEmpty {
                        Text(item.suggestion).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                            .lineLimit(1).truncationMode(.tail).help(item.suggestion)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show session details")
            actions
        }
        .padding(DesignTokens.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CardStyle(selected: selected))
    }
}

private struct WorkloadActions: View {
    let item: WorkloadCardItem
    var showsAccept = true
    @ObservedObject private var sender = OrchestratorSender.shared
    @ObservedObject private var panel = ChiefOfStaffWebModel.shared
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            if let phase = sender.phases[item.id] {
                VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                    Text(phase.notice).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                    if phase == .undoable {
                        Button("Undo") { sender.undo(item.id) }.buttonStyle(SecondaryButtonStyle())
                    }
                    if phase == .unconfirmed {
                        Button("Open the Orchestrator") {
                            NotificationCenter.default.post(name: SessionLink.showOrchestrator, object: nil)
                        }.buttonStyle(SecondaryButtonStyle())
                    }
                }.accessibilityAddTraits(.updatesFrequently)
            } else if sender.accepted.contains(item.id) {
                Text("Accepted").pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
            }
            if panel.contextSessionId == item.node.id, let notice = panel.pasteNotice {
                Text(notice).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
            }
            HStack(spacing: DesignTokens.Space.sm) {
                Button("Chat") { SessionLink.chat(item.context) }.buttonStyle(SecondaryButtonStyle())
                if showsAccept {
                    Button("Accept") { sender.accept(itemID: item.id, context: item.context) }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(item.suggestion.isEmpty || !sender.canAccept(item.id))
                        .help(item.suggestion.isEmpty ? "No suggested action was reported" : "Send the suggested action to the Orchestrator after five seconds")
                }
                Spacer(minLength: 0)
                Button { SessionLink.open(item.node) } label: {
                    Icon(.squareArrowOutUpRight).foregroundStyle(DesignTokens.textTertiary)
                }.buttonStyle(GhostButtonStyle()).help("Open in Pulsar").accessibilityLabel("Open in Pulsar")
            }
        }
    }
}

struct WorkloadInspector: View {
    let item: WorkloadCardItem
    @ObservedObject var presentation: WorkloadPresentation
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
            HStack(alignment: .top) {
                Text(item.node.title).pulsarText(.title).textSelection(.enabled)
                Spacer(minLength: DesignTokens.Space.sm)
                Button("Close") { presentation.close() }.buttonStyle(GhostButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                    Chip(text: item.section ?? "Session")
                    detail(item.need == nil ? "Now" : "Asking", item.summary)
                    detail("Suggested action", item.suggestion.isEmpty ? "No suggested action was reported." : item.suggestion)
                    detail("Source report", sourceReport)
                    Text("Session report · " + Date(timeIntervalSince1970: item.node.lastActivityAt / 1000).formatted(date: .abbreviated, time: .shortened))
                        .pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                    if let link = item.need?.link {
                        Link("Open source report", destination: link).buttonStyle(SecondaryButtonStyle())
                    }
                    Button("Open in Pulsar") { SessionLink.open(item.node) }.buttonStyle(SecondaryButtonStyle())
                    WorkloadActions(item: item)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(DesignTokens.Space.card)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl))
        .overlay { RoundedRectangle(cornerRadius: DesignTokens.Radius.xl).strokeBorder(DesignTokens.border) }
        .focusable().focused($focused).focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.upArrow) { presentation.move(-1); return .handled }
        .onKeyPress(.downArrow) { presentation.move(1); return .handled }
        .onKeyPress(.escape) { presentation.close(); return .handled }
        .accessibilityLabel("Session inspector")
    }

    private var sourceReport: String {
        if !item.node.sourceReport.isEmpty { return item.node.sourceReport }
        return item.node.detail.isEmpty ? "No report text was supplied." : item.node.detail
    }

    private func detail(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            Text(label).pulsarText(.eyebrow).foregroundStyle(DesignTokens.textTertiary)
            Text(text).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary).textSelection(.enabled)
        }
    }
}

private func relativeTime(_ ms: Double) -> String {
    let minutes = max(0, (Date().timeIntervalSince1970 * 1000 - ms) / 60_000)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(Int(minutes))m ago" }
    if minutes < 1440 { return "\(Int(minutes / 60))h ago" }
    return "\(Int(minutes / 1440))d ago"
}
