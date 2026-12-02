import AppKit
import SwiftUI

// All visible cards, inspector navigation and acceptance share this identity.
struct WorkloadCardItem: Identifiable, Hashable {
    let node: AgentNode
    var mission: Mission? = nil
    var need: NeedsItem?
    var section: String?
    var requests: [NeedsItem] = []
    var id: String { mission?.id ?? (requests.isEmpty ? (need?.id ?? node.id) : node.id) }
    var allRequests: [NeedsItem] { requests.isEmpty ? need.map { [$0] } ?? [] : requests }
    var requestItems: [WorkloadCardItem] { allRequests.map { WorkloadCardItem(node: $0.session, need: $0, section: section) } }
    static func runLabel(_ count: Int) -> String { count > 99 ? "99+" : "×\(count)" }
    var summary: String { mission?.summary ?? need?.text ?? (node.statusDetail.isEmpty ? node.detail : node.statusDetail) }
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

struct WorkloadCard<Actions: View>: View {
    @ObservedObject private var sessions = LiveSessionStore.shared
    let item: WorkloadCardItem
    let selected: Bool
    let open: () -> Void
    var focus: FocusState<String?>.Binding? = nil
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: item.need == nil ? 4 : 12) {
            // The reading surface is a button; footer controls are independent siblings.
            EventButton(id: "WorkloadBoard.open", surface: "missions", action: open) {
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
                        Text(UserFacingText.line(SessionTitle.plain(item.requests.isEmpty ? (item.proposal?.title ?? item.node.title) : item.node.title))).pulsarText(.title).lineLimit(2)
                        if item.node.runCount > 1 { Text(WorkloadCardItem.runLabel(item.node.runCount)).pulsarText(.mono) }
                        if item.need == nil {
                            Spacer()
                            Text(relativeTime(item.since)).pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                        }
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let mission = item.mission {
                        Text(mission.accountLabels)
                            .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                    } else {
                        AccountNameTag(name: sessions.snapshot.accountName(local: item.node.id, cli: item.node.id))
                    }
                    let route = item.mission?.liveSessions.compactMap(\.modelRoute).first?.line
                        ?? sessions.snapshot.sessions.first { $0.id == item.node.id || item.node.cliIds.contains($0.cliSessionId ?? $0.id) }?.routeLine
                        ?? "Model unknown: route not recorded"
                    Text(UserFacingText.line(route)).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).help(UserFacingText.line(route))
                    if !item.summary.isEmpty {
                        Text(UserFacingText.line(item.summary)).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    }
                    if item.allRequests.count > 1 {
                        Text(plural(item.allRequests.count, "request")).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                    }
                    if let section = item.namedSection {
                        Text(UserFacingText.line(section)).pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(GhostButtonStyle()).help("Show mission details")
                .modifier(CardFocus(binding: focus, id: item.id))
                .accessibilityLabel("Details for " + UserFacingText.line(item.node.title))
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
                Text(UserFacingText.line(pending.prompt)).pulsarText(.label)
                EventButton(id: "WorkloadBoard.confirm", surface: "missions", "Confirm") { confirmation.confirm(store: store, sender: sender) }
                    .focused($confirmFocused)
                    .accessibilityLabel("Confirm " + pending.prompt.dropLast() + " " + item.node.title)
                EventButton(id: "WorkloadBoard.cancel", surface: "missions", "Cancel") { confirmation.cancel() }
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
            } else if store.isTucked(item.node.id) {
                EventButton(id: "WorkloadBoard.bring_back", surface: "missions", "Bring back") { store.bringBack(item.node.id) }
                Spacer(minLength: 0)
            } else if sender.phases[item.id] == .sent {
                Text("Sent ✓").pulsarText(.label).foregroundStyle(DesignTokens.success)
                    .accessibilityLabel("Sent to Orchestrator")
                Spacer(minLength: 0)
            } else {
                EventButton(id: "WorkloadBoard.ask_orchestrator", surface: "missions", "Ask Orchestrator") { SessionLink.chat(item.context) }
                    .accessibilityLabel("Reply in chat about " + item.node.title)
                if let action = item.action {
                    EventButton(id: "WorkloadBoard.accept", surface: "missions", "Accept") { confirmation.request(.accept(action)) }
                        .disabled(!sender.canAccept(item.id))
                        .help("Confirm the suggested action on this card")
                }
                if let link = item.need?.link { EventLink(id: "WorkloadBoard.link1", surface: "WorkloadBoard", "Open pull request", destination: link) }
                Spacer(minLength: 0)
                if showsRemove, store.canRemove(item.node.id) {
                    EventButton(id: "WorkloadBoard.remove", surface: "missions", "Remove") { confirmation.request(.remove(item.node.id)) }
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
        if let mission = item.mission {
            MissionInspector(mission: mission, presentation: presentation)
        } else { legacyBody }
    }
    private var legacyBody: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
            HStack(alignment: .top) {
                Text(UserFacingText.line(SessionTitle.plain(item.node.title))).pulsarText(.title).textSelection(.enabled)
                Spacer(minLength: DesignTokens.Space.sm)
                EventButton(id: "WorkloadBoard.back", surface: "missions", "Back") { presentation.close() }.buttonStyle(GhostButtonStyle())
                    .focused($focused)
            }
            HStack {
                EventButton(id: "WorkloadBoard.previous_mission", surface: "missions", "Previous mission") { presentation.move(-1) }
                EventButton(id: "WorkloadBoard.next_mission", surface: "missions", "Next mission") { presentation.move(1) }
                Spacer(minLength: 0)
            }.buttonStyle(SecondaryButtonStyle())
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                    if let section = item.namedSection { Text(UserFacingText.line(section)).pulsarText(.label) }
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
                        EventLink(id: "WorkloadBoard.link2", surface: "WorkloadBoard", "Open source report", destination: link).buttonStyle(SecondaryButtonStyle())
                    }
                    EventButton(id: "WorkloadBoard.ask_orchestrator_2", surface: "missions", "Ask Orchestrator") { SessionLink.open(item.node) }.buttonStyle(SecondaryButtonStyle())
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
            Text(UserFacingText.line(text)).pulsarText(.body).foregroundStyle(DesignTokens.textSecondary).textSelection(.enabled)
        }
    }
}

private func relativeTime(_ ms: Double) -> String {
    RelativeAge.label(since: Date(timeIntervalSince1970: ms / 1000))
}

private struct CardFocus: ViewModifier {
    var binding: FocusState<String?>.Binding?
    let id: String
    @ViewBuilder func body(content: Content) -> some View {
        if let binding { content.focused(binding, equals: id) } else { content }
    }
}
