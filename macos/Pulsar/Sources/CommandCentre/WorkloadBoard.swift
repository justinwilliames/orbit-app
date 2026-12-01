import AppKit
import SwiftUI

// All visible cards, inspector navigation and acceptance share this identity.
struct WorkloadCardItem: Identifiable, Hashable {
    let node: AgentNode
    var need: NeedsItem?
    var section: String?
    var requests: [NeedsItem] = []
    var id: String { requests.isEmpty ? (need?.id ?? node.id) : node.id }
    var allRequests: [NeedsItem] { requests.isEmpty ? need.map { [$0] } ?? [] : requests }
    var requestItems: [WorkloadCardItem] { allRequests.map { WorkloadCardItem(node: $0.session, need: $0, section: section) } }
    static func runLabel(_ count: Int) -> String { count > 99 ? "99+" : "×\(count)" }
    var summary: String { need?.text ?? (node.statusDetail.isEmpty ? node.detail : node.statusDetail) }
    var since: Double { need?.since ?? node.lastActivityAt }
    var proposal: Proposal? {
        guard let need, need.kind == .proposal else { return nil }
        return node.proposals.first { need.id == node.id + ":proposal:" + $0.id }
    }
    var suggestion: String { proposal?.instruction ?? "" }
    var action: AcceptedAction? {
        guard let need, proposal != nil, !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return AcceptedAction(requestID: need.id, context: context)
    }
    var namedSection: String? {
        section.flatMap { ["Session", "Sessions", "Other sessions"].contains($0) ? nil : $0 }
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
    case done = "Done", quiet = "Gone quiet", tucked = "Tucked away"
    var folded: Bool { [.done, .quiet, .tucked].contains(self) }

    static func classify(_ node: AgentNode, needsIDs: Set<String>, tucked: Bool, now: Double = Date().timeIntervalSince1970 * 1000) -> Self {
        if needsIDs.contains(node.id) { return .waiting }
        if tucked { return .tucked }
        if node.state == .blocked { return .quiet }
        if [.done, .idle, .waiting].contains(node.state), now - node.lastActivityAt > TuckAway.quietPeriod { return .quiet }
        switch node.state {
        case .running: return .moving
        case .stalled: return .stalled
        case .done, .archived: return .done
        case .blocked: return .quiet
        case .idle, .waiting: return .idle
        }
    }
}

@MainActor
final class WorkloadPresentation: ObservableObject {
    @Published private(set) var selection: WorkloadCardItem?
    @Published private(set) var focusReturnID: String?
    var lastFocusedID: String?
    private var columnCards: [WorkloadCardItem] = []
    func open(_ item: WorkloadCardItem, in cards: [WorkloadCardItem]) {
        columnCards = cards
        focusReturnID = nil
        selection = item
    }
    func close() { focusReturnID = selection?.id; selection = nil; columnCards = [] }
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
              let updated = cards.first(where: { $0.id == selection.id }) else { close(); focusReturnID = columns.flatMap { $0 }.first?.id; return }
        columnCards = cards
        self.selection = updated
    }
}

struct ProgramsBoard: View {
    @ObservedObject var store: AgentMapStore
    @ObservedObject var presentation: WorkloadPresentation
    @ObservedObject private var sender = OrchestratorSender.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var waitingRequest = 0
    @State private var expanded = Set<WorkloadColumn>()
    @State private var filter: Filter = .active
    @State private var displayedColumns: [[WorkloadCardItem]]?
    @State private var retiringColumns: [WorkloadColumn: UUID] = [:]
    private enum Filter: String, CaseIterable { case active = "Active", tucked = "Tucked away", all = "All" }

    @FocusState private var focusedCard: String?
    static func columns(snapshot: AgentMapSnapshot, tucked: (String) -> Bool, activeOnly: Bool = false, removed: (String) -> Bool = { _ in false }, acceptedAt: (String) -> Double? = { _ in nil }) -> [[WorkloadCardItem]] {
        let allRequests = snapshot.requests
        let acceptedBySession = Dictionary(grouping: allRequests.filter { acceptedAt($0.id) != nil }, by: { $0.session.id })
        let exitedIDs = Set(acceptedBySession.compactMap { id, accepted -> String? in
            let cutoff = accepted.compactMap { acceptedAt($0.id) }.max() ?? 0
            // A later question/proposal must be able to surface on this session again.
            return allRequests.contains { $0.session.id == id && acceptedAt($0.id) == nil && $0.since > cutoff } ? nil : id
        })
        let requests = allRequests.filter { !removed($0.session.id) && acceptedAt($0.id) == nil && !exitedIDs.contains($0.session.id) }
        let activeIDs = Set(snapshot.activeScope(tucked: tucked).map(\.id))
        let cutoff = Date().timeIntervalSince1970 * 1000 - TuckAway.quietPeriod
        let requestsBySession = Dictionary(grouping: requests, by: { $0.session.id })
        var groups: [WorkloadColumn: [WorkloadCardItem]] = [:]
        let routines = Dictionary(grouping: snapshot.requestNodes.filter { !exitedIDs.contains($0.id) }) {
            ($0.scheduledTaskId ?? $0.id) + (tucked($0.id) ? ":tucked" : $0.state == .archived ? ":archived" : ":active")
        }
        for allRuns in routines.values {
            let runs = allRuns.filter { !activeOnly || activeIDs.contains($0.id) || requestsBySession[$0.id] != nil }
            let runRequests: [NeedsItem] = runs.flatMap { requestsBySession[$0.id] ?? [] }
            let ordered = runRequests.sorted { lhs, rhs in
                if lhs.since == rhs.since { return lhs.id < rhs.id }
                return lhs.since > rhs.since
            }
            guard var node = ordered.first?.session ?? runs.max(by: { $0.lastActivityAt < $1.lastActivityAt }) else { continue }
            node.runCount = tucked(node.id) ? runs.count : runs.filter { activeIDs.contains($0.id) }.count
            node.olderRuns = runs.filter { $0.id != node.id }
            let column: WorkloadColumn
            if let newest = ordered.first { column = newest.since < cutoff ? .quiet : .waiting }
            else { column = WorkloadColumn.classify(node, needsIDs: [], tucked: tucked(node.id)) }
            groups[column, default: []].append(WorkloadCardItem(node: node, need: ordered.first,
                section: snapshot.source(for: node.id)?.section, requests: ordered))
        }
        return WorkloadColumn.allCases.map { column in
            return (groups[column] ?? []).sorted { $0.since == $1.since ? $0.id < $1.id : $0.since > $1.since }
        }
    }
    private var columns: [[WorkloadCardItem]] { Self.columns(snapshot: store.snapshot, tucked: store.isTucked, activeOnly: filter == .active, removed: store.isRemoved, acceptedAt: sender.dismissedAt) }

    var body: some View {
        let columns = displayedColumns ?? self.columns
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
            if let reason = store.snapshot.staleReason {
                HStack {
                    Text(reason).lineLimit(2)
                    if let date = store.snapshot.refreshedAt { Text("As of " + date.formatted(date: .omitted, time: .shortened)) }
                    Button("Retry") { store.refresh() }
                }.pulsarText(.label).padding(.horizontal, 20)
            }
            if store.snapshot.needs.isEmpty, !store.snapshot.requestNodes.isEmpty {
                Text(store.snapshot.quietNeeds.isEmpty ? "Nothing waiting on you" : "Older requests are in Gone quiet")
                    .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).padding(.horizontal, 20)
            }
            GeometryReader { geometry in
                let visibleColumns = WorkloadColumn.allCases.enumerated().filter { index, column in
                    (!columns[index].isEmpty || retiringColumns[column] != nil) && (filter == .all || (filter == .tucked ? column == .tucked : column != .tucked))
                }
                let layout = WorkloadBoardLayout(width: geometry.size.width, columnCount: visibleColumns.count)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        if visibleColumns.isEmpty {
                            VStack(spacing: 12) {
                                Text(store.snapshot.requestNodes.isEmpty ? "No missions yet" : filter == .tucked ? "No tucked-away missions" : "No missions match this view").pulsarText(.title)
                                Button("Show all") { filter = .all }
                                Button("Refresh") { store.refresh() }
                                if store.snapshot.requestNodes.isEmpty {
                                    Button("Open setup") { NotificationCenter.default.post(name: CommandCentreView.navigate, object: "Settings") }
                                }
                            }.frame(maxWidth: .infinity).padding(20)
                        }
                        HStack(alignment: .top, spacing: WorkloadBoardLayout.spacing) {
                            ForEach(visibleColumns, id: \.element) { index, column in
                                ScrollView(.vertical) {
                                    columnView(column, cards: columns[index], width: layout.columnWidth)
                                        .padding(.bottom, 20)
                                }
                                .frame(width: layout.columnWidth)
                                .id(column)
                            }
                        }
                        .scrollTargetLayout()
                    }.contentMargins(.horizontal, WorkloadBoardLayout.inset, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .defaultScrollAnchor(.leading)
                    .safeAreaInset(edge: .bottom) {
                        if visibleColumns.count > layout.visibleCount {
                            HStack {
                                Image(systemName: "arrow.left.and.right")
                                Text("Scroll for more columns")
                            }.pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                    }
                    .scrollIndicators(.visible)
                    .onAppear {
                        if let id = presentation.lastFocusedID { proxy.scrollTo(id, anchor: .center); focusedCard = id }
                    }
                    .onChange(of: focusedCard) { _, id in if let id { presentation.lastFocusedID = id } }
                    .onChange(of: waitingRequest) { _, _ in filter = .active; proxy.scrollTo(WorkloadColumn.waiting, anchor: .topLeading) }
                    .onChange(of: presentation.focusReturnID) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id, anchor: .center)
                        focusedCard = id
                    }
                }
            }
        }
        .onAppear { displayedColumns = self.columns }
        .animation(WorkloadPoof.animation(reduceMotion: reduceMotion), value: columns)
        .onExitCommand { store.confirmation.cancel() }
        .onChange(of: self.columns) { old, updated in
            // Keep an emptied column mounted until its last card finishes the exit.
            // This lets the card (rather than its entire column/header) perform the puff.
            for (index, column) in WorkloadColumn.allCases.enumerated() {
                if !updated[index].isEmpty { retiringColumns[column] = nil }
                else if !old[index].isEmpty {
                    let token = UUID()
                    retiringColumns[column] = token
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(reduceMotion ? 150 : 300))
                        guard retiringColumns[column] == token else { return }
                        withAnimation(DesignTokens.Motion.animation(reduceMotion: reduceMotion)) {
                            retiringColumns[column] = nil
                        }
                    }
                }
            }
            displayedColumns = updated
            presentation.refresh(updated)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in store.workloadScrolling(true) }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { _ in store.workloadScrolling(false) }
        .onDisappear { store.workloadScrolling(false); store.confirmation.cancel() }
    }

    private func columnView(_ column: WorkloadColumn, cards: [WorkloadCardItem], width: CGFloat) -> some View {
        let open = !column.folded || expanded.contains(column)
        return VStack(alignment: .leading, spacing: 12) {
            if column.folded {
                Button {
                    if open { expanded.remove(column) } else { expanded.insert(column) }
                } label: { columnHeader(column, cards: cards, open: open) }
                    .buttonStyle(.plain).accessibilityValue(open ? "Expanded" : "Collapsed")
            } else { columnHeader(column, cards: cards, open: true) }
            if open {
                LazyVStack(spacing: 8) {
                    ForEach(cards) { item in
                        WorkloadCard(item: item, selected: presentation.selection?.id == item.id,
                            open: { presentation.open(item, in: cards) }, focus: $focusedCard) {
                                WorkloadActionRow(item: item.requestItems.first ?? item, store: store,
                                    confirmation: store.confirmation)
                            }.id(item.id)
                            .transition(WorkloadPoof.transition(color: sectionColor(item.node.id), reduceMotion: reduceMotion))
                            .contextMenu { cardMenu(item.node) }
                    }
                }
            }
        }
        .frame(width: width, alignment: .topLeading)
    }
    private func sectionColor(_ id: String) -> Color {
        store.snapshot.source(for: id)?.sectionColor.flatMap { Color(hex: $0) } ?? DesignTokens.accent
    }

    static func countLabel(_ cards: [WorkloadCardItem]) -> String {
        let count = cards.reduce(0) { $0 + $1.allRequests.count }
        return count > 0 ? plural(count, "request") + " across " + plural(cards.count, "mission") : plural(cards.count, "mission")
    }

    private func columnHeader(_ column: WorkloadColumn, cards: [WorkloadCardItem], open: Bool) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
            HStack(spacing: 8) {
                Text(column.rawValue).pulsarText(.title)
                Spacer(minLength: 0)
                if column.folded { Icon(open ? .chevronDown : .chevronRight) }
            }
            Text(Self.countLabel(cards)).pulsarText(.mono)
        }.foregroundStyle(DesignTokens.textPrimary)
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
    var focus: FocusState<String?>.Binding? = nil
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: item.need == nil ? 4 : 12) {
            // The reading surface is a button; footer controls are independent siblings.
            Button(action: open) {
                VStack(alignment: .leading, spacing: item.need == nil ? 4 : 8) {
                    if item.need != nil {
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
                    }
                    HStack {
                        Text(item.requests.isEmpty ? (item.proposal?.title ?? item.node.title) : item.node.title).pulsarText(.title).lineLimit(2)
                        if item.node.runCount > 1 { Text(WorkloadCardItem.runLabel(item.node.runCount)).pulsarText(.mono) }
                        if item.need == nil {
                            Spacer()
                            Text(relativeTime(item.since)).pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                        }
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !item.summary.isEmpty {
                        Text(item.summary).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    }
                    if item.allRequests.count > 1 {
                        Text(plural(item.allRequests.count, "request")).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                    }
                    if let section = item.namedSection {
                        Text(section).pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show mission details")
                .modifier(CardFocus(binding: focus, id: item.id))
                .accessibilityLabel("Details for " + item.node.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            actions
        }
        .padding(item.need == nil ? 12 : DesignTokens.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(CardStyle(selected: selected))
    }
}

struct WorkloadActionRow: View {
    let item: WorkloadCardItem
    @ObservedObject var store: AgentMapStore
    @ObservedObject var confirmation: WorkloadConfirmation
    var consolidatesRequests = true
    var showsRemove = true
    @ObservedObject private var sender = OrchestratorSender.shared
    @FocusState private var confirmFocused: Bool
    private var pending: WorkloadConfirmation.Pending? {
        guard let pending = confirmation.pending, pending.sessionID == item.node.id else { return nil }
        switch pending {
        case .remove: return showsRemove ? pending : nil
        case .accept(let action): return consolidatesRequests || action.requestID == item.id ? pending : nil
        }
    }
    var body: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            if let pending {
                Text(pending.prompt).pulsarText(.label)
                Button("Confirm") { confirmation.confirm(store: store, sender: sender) }
                    .focused($confirmFocused)
                    .accessibilityLabel("Confirm " + pending.prompt.dropLast() + " " + item.node.title)
                Button("Cancel") { confirmation.cancel() }
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
            } else if store.isTucked(item.node.id) {
                Button("Bring back") { store.bringBack(item.node.id) }
                Spacer(minLength: 0)
            } else if sender.phases[item.id] == .sent {
                Text("Sent ✓").pulsarText(.label).foregroundStyle(DesignTokens.success)
                    .accessibilityLabel("Sent to Orchestrator")
                Spacer(minLength: 0)
            } else {
                Button("Chat") { SessionLink.chat(item.context) }
                    .accessibilityLabel("Reply in chat about " + item.node.title)
                if let action = item.action {
                    Button("Accept") { confirmation.request(.accept(action)) }
                        .disabled(!sender.canAccept(item.id))
                        .help("Confirm the suggested action on this card")
                }
                if let link = item.need?.link { Link("Open pull request", destination: link) }
                Spacer(minLength: 0)
                if showsRemove, store.canRemove(item.node.id) {
                    Button("Remove") { confirmation.request(.remove(item.node.id)) }
                        .disabled(store.tuckError != nil)
                        .accessibilityLabel("Remove " + item.node.title + " from Missions")
                        .help("Confirm removal on this card")
                }
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .onChange(of: pending) { _, pending in
            confirmFocused = pending != nil
        }
        .onKeyPress(.escape) { confirmation.cancel() ? .handled : .ignored }
    }
}

struct WorkloadInspector: View {
    let item: WorkloadCardItem
    @ObservedObject var store: AgentMapStore
    @ObservedObject var presentation: WorkloadPresentation
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
            HStack(alignment: .top) {
                Text(item.node.title).pulsarText(.title).textSelection(.enabled)
                Spacer(minLength: DesignTokens.Space.sm)
                Button("Back") { presentation.close() }.buttonStyle(GhostButtonStyle())
                    .focused($focused)
            }
            HStack {
                Button("Previous mission") { presentation.move(-1) }
                Button("Next mission") { presentation.move(1) }
                Spacer(minLength: 0)
            }.buttonStyle(SecondaryButtonStyle())
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                    if let section = item.namedSection { Text(section).pulsarText(.label) }
                    if item.allRequests.isEmpty { detail("Now", item.summary) }
                    ForEach(item.requestItems) { request in
                        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                            detail(request.need?.kind.rawValue ?? "Asking", request.summary)
                            Text(relativeTime(request.since)).pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                            if !request.suggestion.isEmpty { detail("Send proposal to Orchestrator", request.suggestion) }
                            WorkloadActionRow(item: request, store: store, confirmation: store.confirmation,
                                consolidatesRequests: false, showsRemove: request.id == item.requestItems.first?.id)
                        }
                    }
                    detail("Source report", sourceReport)
                    Text("Mission report · " + Date(timeIntervalSince1970: item.node.lastActivityAt / 1000).formatted(date: .abbreviated, time: .shortened))
                        .pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                    if let link = item.need?.link {
                        Link("Open source report", destination: link).buttonStyle(SecondaryButtonStyle())
                    }
                    Button("Open in Pulsar") { SessionLink.open(item.node) }.buttonStyle(SecondaryButtonStyle())
                    if item.allRequests.isEmpty { WorkloadActionRow(item: item, store: store, confirmation: store.confirmation) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(DesignTokens.Space.card)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl))
        .overlay { RoundedRectangle(cornerRadius: DesignTokens.Radius.xl).strokeBorder(DesignTokens.border) }
        .onAppear { focused = true }
        .onKeyPress(.escape) {
            if !store.confirmation.cancel() { presentation.close() }
            return .handled
        }
        .accessibilityLabel("Mission inspector")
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

private struct CardFocus: ViewModifier {
    var binding: FocusState<String?>.Binding?
    let id: String
    @ViewBuilder func body(content: Content) -> some View {
        if let binding { content.focused(binding, equals: id) } else { content }
    }
}
