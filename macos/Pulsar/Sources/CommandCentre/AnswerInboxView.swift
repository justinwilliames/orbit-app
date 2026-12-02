import SwiftUI

enum InboxGroup: String, CaseIterable { case needs = "Needs you", others = "Waiting on others", done = "Done today", parked = "Parked" }
enum InboxRowMode: Equatable { case read, reply, edit, confirm }

/// The same glyph, colour and words are used on every attention surface.
struct WaitingOnYou: View {
    var body: some View {
        Label("Waiting on you", systemImage: "hand.raised.fill")
            .font(.caption).foregroundStyle(DesignTokens.warning)
            .accessibilityLabel("Waiting on you")
    }
}

struct AnswerInboxView: View {
    static let focusWaiting = Notification.Name("Pulsar.focusWaitingInbox")
    @AppStorage(SessionLink.developerActionsKey) private var developerActions = false
    @ObservedObject var inbox: AnswerInbox
    @ObservedObject private var connection: ClaudeConnection
    init(inbox: AnswerInbox = .shared, permissions: PermissionCenter = .shared, compact: Bool = false, waitingRequest: Int = 0, initialAskID: String? = nil,
         showCompleted: Bool = false, previewInitiallyExpanded: Bool = false, sessionStore: LiveSessionStore = .shared) {
        self.inbox = inbox; self.connection = inbox.connection; self.permissions = permissions
        self._sessions = WindowObservedObject(wrappedValue: sessionStore)
        self.compact = compact; self.waitingRequest = waitingRequest; self.initialAskID = initialAskID
        _showDone = State(initialValue: showCompleted)
        _previewExpanded = State(initialValue: previewInitiallyExpanded || initialAskID.flatMap { id in
            inbox.snapshot.asks.first { $0.id == id }.map { inbox.snapshot.outcome(for: $0) == .refused }
        } == true)
    }
    @ObservedObject var permissions: PermissionCenter = .shared
    @WindowObservedObject private var sessions = LiveSessionStore.shared
    @ObservedObject private var native = NativeChatModel.shared
    @ObservedObject private var launcher = SessionLauncherService.shared
    @ObservedObject private var health = SystemHealthModel.shared
    @ObservedObject private var recovery = StallRecoveryService.shared
    @ObservedObject private var watch = ModelWatchService.shared
    var compact = false
    var waitingRequest = 0
    var initialAskID: String? = nil
    @State private var showingAllNeeds = false
    private var scopedAskID: String? { showingAllNeeds ? nil : initialAskID }
    @State private var selected: String?
    @State private var expanded: String?
    @State private var fullPanel: InboxAsk?
    @State private var group: InboxGroup = .needs
    @State private var showDone = false
    @State private var showParked = false
    @State private var mode: InboxRowMode = .read
    @State private var draft = ""
    @State private var previewExpanded = false
    @FocusState private var keyboardFocused: Bool
    @FocusState private var editorFocused: Bool
    private var now: Date { Date() }
    private var snapshot: InboxSnapshot { inbox.snapshot }
    private func rows(_ group: InboxGroup) -> [InboxAsk] {
        let rows = inbox.rows(group, now: now)
        guard let scopedAskID else { return rows }
        return rows.filter { $0.id == scopedAskID }
    }
    private var permissionPrompts: [PermissionPrompt] { scopedAskID == nil ? permissions.pending : [] }
    private var waitingSessions: [LiveSession] { scopedAskID == nil ? snapshot.waitingSessions(sessions.snapshot).filter { row in
        !snapshot.waiting(local: row.id, cli: row.cliSessionId) && !permissions.pending.contains { $0.session == row.id || $0.session == row.cliSessionId }
    } : [] }
    private var extraAttention: Int { recovery.cards.count + health.snapshot.alerts.count + (scopedAskID == nil && watch.proposal != nil ? 1 : 0) }
    private var needsCount: Int {
        if scopedAskID == nil {
            return launcher.entries.count + snapshot.attentionCount(sessions.snapshot, permissions: permissions.pending, recoveryCount: recovery.cards.count,
                hasProposal: watch.proposal != nil, healthCount: health.snapshot.alerts.count, snoozed: inbox.snoozed)
        }
        return rows(.needs).count + waitingSessions.count + permissionPrompts.count + extraAttention
    }
    private var current: InboxAsk? { snapshot.asks.first { $0.id == selected } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(compact ? "Missions" : "Needs you · \(needsCount)").font(.headline)
                    // Focus the navigation target, never the container of all controls.
                    .focusable().focused($keyboardFocused)
                Spacer()
                if inbox.unavailable {
                    Label("Unavailable", systemImage: "exclamationmark.circle").font(.caption)
                } else {
                    Text(sessions.snapshot.countLabel).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                }
            }
            if let message = inbox.unavailableMessage {
                Text(message).font(.callout).foregroundStyle(DesignTokens.textSecondary)
                Button(connection.checking ? "Checking…" : "Check again") { Task { await connection.check() } }
                    .disabled(connection.checking)
            } else if let freshness = inbox.freshness {
                Label(freshness, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(DesignTokens.warning)
                Text(connection.connected ? "Answers are disabled until the inbox refreshes." : "Reconnect Claude Code to answer; your last readable asks remain available.")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            }
            if !connection.connected && !inbox.unavailable {
                Button(connection.checking ? "Checking…" : "Check again") { Task { await connection.check() } }
                    .buttonStyle(GhostButtonStyle()).disabled(connection.checking)
            }
            if !connection.connected && !inbox.unavailable && !compact {
                ClaudeConnectionView(connection: connection, blocking: true)
                    .frame(maxWidth: 560).background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 8))
            }
            if let error = permissions.error { Text(error).font(.caption).foregroundStyle(DesignTokens.danger) }
            if let error = snapshot.error { Text(error).font(.caption).foregroundStyle(DesignTokens.danger) }
            if let error = inbox.actionError { Text(error).font(.caption).foregroundStyle(DesignTokens.danger).accessibilityLabel("Answer refused: " + error) }
            if !launcher.entries.isEmpty || !launcher.notices.isEmpty || !inbox.unavailable || !permissionPrompts.isEmpty || !waitingSessions.isEmpty || !recovery.cards.isEmpty || !health.snapshot.alerts.isEmpty || watch.proposal != nil {
                ScrollViewReader { proxy in
                    GeometryReader { bounds in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if scopedAskID == nil { LaunchRequestRows(); RoutingProposalCard() }
                            ForEach(health.snapshot.alerts, id: \.self) { alert in
                                VStack(alignment: .leading, spacing: 8) {
                                    Label("Needs you · System Health", systemImage: "exclamationmark.triangle.fill").font(.headline)
                                    Text(alert).font(.callout)
                                    Button("Review System Health") { health.review(alert) }.accessibilityIdentifier("needs-health-review")
                                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(DesignTokens.warningTint, in: RoundedRectangle(cornerRadius: 8))
                            }
                            if !recovery.cards.isEmpty {
                                Text("Needs you · session recovery").font(.subheadline.bold())
                                ForEach(recovery.cards) { card in
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Text(card.title).font(.headline)
                                            Spacer()
                                            if card.cause == .spinning { Label("Spinning", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(DesignTokens.warning) }
                                            else if card.stuck { Label("Stuck", systemImage: "exclamationmark.triangle.fill").foregroundStyle(DesignTokens.warning) }
                                        }
                                        WaitingOnYou()
                                        Text(card.detail).font(.caption).foregroundStyle(DesignTokens.warning)
                                        if !card.history.isEmpty {
                                            DisclosureGroup("Recovery history") {
                                                ForEach(Array(card.history.enumerated()), id: \.offset) { _, line in Text(line).font(.caption2) }
                                            }.font(.caption)
                                        }
                                        HStack {
                                            if card.cause == .spinning {
                                                Button("Let it continue") { recovery.continueFromCard(card.id) }
                                                Button("Stop it") { recovery.stopFromCard(card.id) }.disabled(!card.canStop)
                                            }
                                            Button("Ask Orchestrator") { SessionLink.ask(title: card.title, status: card.detail, sessionID: card.id) }
                                            if developerActions, card.cause != .permission, card.cause != .endedSession {
                                                Button("Resume worker") { recovery.resumeFromCard(card.id) }.disabled(!card.canResume)
                                            }
                                        }
                                        if let status = recovery.actionStatus[card.id] { Text(status).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            if let error = recovery.error { Text(error).font(.caption).foregroundStyle(DesignTokens.danger) }
                            if !inbox.unavailable && needsCount == 0 { Text("Nothing needs you").foregroundStyle(DesignTokens.textSecondary).padding(.vertical, 8) }
                            section(.needs)
                            section(.others)
                            DisclosureGroup("Done today · \(rows(.done).count)", isExpanded: $showDone) { section(.done) }.id(InboxGroup.done)
                            DisclosureGroup("Parked · \(rows(.parked).count)", isExpanded: $showParked) { section(.parked) }.id(InboxGroup.parked)
            if compact && !sessions.snapshot.live.isEmpty {
                Text("Running sessions").font(.caption.bold())
                ForEach(Array(sessions.snapshot.live.prefix(3))) { row in
                    Button { SessionLink.open(row.openSessionId) } label: {
                        HStack {
                            Text(row.displayTitle).font(.caption).lineLimit(1)
                            AccountNameTag(name: row.account)
                            Spacer()
                            if row.state == .waiting_on_user || snapshot.waiting(local: row.id, cli: row.cliSessionId) { WaitingOnYou() }
                            else { Text(row.status).font(.caption2).lineLimit(1).foregroundStyle(DesignTokens.textSecondary) }
                        }
                    }.buttonStyle(GhostButtonStyle())
                }
            }
                            if !snapshot.history.isEmpty {
                                DisclosureGroup("History · read only") {
                                    ForEach(snapshot.history) { row in
                                        VStack(alignment: .leading) {
                                            Text(row.title)
                                            Text(row.statusLine).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                                            Text("time unknown · Read-only history").font(.caption2)
                                        }.padding(.vertical, 4)
                                    }
                                }
                            }
                        }
                    }
                    .scrollIndicators(.visible)
                    .frame(height: bounds.size.height).clipped()
                    .onReceive(NotificationCenter.default.publisher(for: Self.focusWaiting)) { note in
                        if let id = note.object as? String { DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) } }
                    }
                    .onChange(of: selected) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
                    .onChange(of: group) { _, value in proxy.scrollTo(value, anchor: .top) }
                    }
                }
            } else {
                Spacer(minLength: 0)
            }
            if !compact && needsCount > 0 {
                Divider()
                Label("Scroll for more requests", systemImage: "arrow.up.arrow.down")
                    .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            }
            if !compact && !sessions.snapshot.live.isEmpty {
                HStack {
                    Text("Live work").font(.caption)
                    ForEach(Array(sessions.snapshot.live.prefix(6))) { row in
                        DroneFace(category: row.castCategory, size: 24).help(row.displayTitle)
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(compact ? 10 : 16)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
        .onAppear {
            if let initialAskID, let ask = snapshot.asks.first(where: { $0.id == initialAskID }) { select(ask) }
            else if compact { selected = rows(.needs).first?.id }
            else { selectFirst() }
            editorFocused = false; keyboardFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusWaiting)) { _ in
            showingAllNeeds = true; group = .needs; selectFirst(); editorFocused = false; keyboardFocused = true
        }
        .onChange(of: waitingRequest) { _, _ in group = .needs; selectFirst(); editorFocused = false; keyboardFocused = true }
        .onChange(of: snapshot.asks) { previous, updated in
            if previous.first(where: { $0.id == selected }) != updated.first(where: { $0.id == selected }) {
                mode = .read; draft = ""; previewExpanded = true; editorFocused = false
            }
            if current == nil { selectFirst() }
        }
        .onKeyPress(phases: .down) { press in
            if press.modifiers.contains(.command) {
                if press.key == .return { primary(); return .handled }
                if let index = Int(press.characters), (1...4).contains(index) {
                    group = InboxGroup.allCases[index - 1]
                    if group == .done { showDone = true }; if group == .parked { showParked = true }
                    selectFirst(); editorFocused = false; keyboardFocused = true
                    return .handled
                }
            }
            guard !editorFocused, press.modifiers.isEmpty else { return .ignored }
            if let number = Int(press.characters), let ask = current, (ask.kind == .decision || ask.kind == .approve_outward), ask.options.indices.contains(number - 1) {
                select(ask); draft = ask.options[number - 1]; return .handled
            }
            switch press.characters.lowercased() {
            case "j": move(1)
            case "k": move(-1)
            case "r": begin(.reply)
            case "e": begin(.edit)
            case "o": if let current { inbox.open(current) }
            case "s": snooze()
            default: return .ignored
            }
            return .handled
        }
        .sheet(isPresented: $health.reviewSheet) { SystemHealthView(model: health, embedded: false).frame(width: 700, height: 650) }
        .sheet(item: $fullPanel) { ask in
            FullAnswerPanel(inbox: inbox, ask: ask, close: { fullPanel = nil })
                .frame(width: 680, height: 680)
        }
    }
    @ViewBuilder private func section(_ section: InboxGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if section == .others {
                Text(section.rawValue + " · \(rows(section).count + (section == .needs ? waitingSessions.count + permissionPrompts.count : 0))").font(.subheadline.bold())
            }
            if section == .needs {
                ForEach(permissionPrompts) { PermissionCard(prompt: $0, center: permissions).id($0.id) }
                ForEach(waitingSessions) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.displayTitle).font(.headline)
                        WaitingOnYou()
                        Text(row.waitingDetail).font(.caption).textSelection(.enabled)
                        Button("Ask Orchestrator") { SessionLink.ask(title: row.displayTitle, status: row.waitingDetail, sessionID: row.openSessionId) }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.warningTint, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            ForEach(Array(rows(section).enumerated()), id: \.offset) { _, ask in
                let key = rowKey(ask)
                InboxMemoisedRow(key: key) { row(ask, key: key) }.equatable()
            }
        }.id(section)
    }
    private func rowKey(_ ask: InboxAsk) -> InboxRowKey {
        let live = sessions.snapshot.sessions
        let target = MissionDelivery.target(ask, sessions: live)
        let owns = native.ownsMissionTarget(ask.target)
        let canSend = InboxOutbox.canResume(ask, sessions: live) || owns || target.flatMap(MissionDelivery.remoteURL) != nil
        return InboxRowKey(version: inbox.version, ask: ask, connected: connection.connected,
            busy: inbox.busy.contains(ask.id), selected: selected == ask.id, expanded: expanded == ask.id,
            mode: mode, draft: draft, previewExpanded: previewExpanded, developerActions: developerActions,
            age: ask.age(now: now), account: sessions.snapshot.accountName(local: ask.target.session_local_id, cli: ask.target.cli_session_id),
            reason: connection.connected ? snapshot.disabledReason(ask, sessions: live) : "Reconnect Claude Code to answer.",
            notice: deliveryNotice(ask), sendLabel: MissionDelivery.sendLabel(ask, sessions: live), canSend: canSend,
            sentTo: target?.displayTitle, nativeStatus: owns ? native.status : nil)
    }
    private func row(_ ask: InboxAsk, key: InboxRowKey) -> some View {
        let reason = key.reason
        let locked = reason != nil || key.busy
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(ask.mission).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                AccountNameTag(name: key.account)
                Spacer()
                Text(key.age).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                Button { fullPanel = ask } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 28, height: 28) }
                    .buttonStyle(GhostButtonStyle()).help("Open full answer panel")
            }
            Button { select(ask) } label: {
                Text(ask.question).font(.headline).lineLimit(nil).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(GhostButtonStyle())
            if snapshot.requiresReview(ask) {
                HStack {
                    WaitingOnYou()
                    Spacer()
                    if expanded != ask.id { Button("Review") { select(ask) }.accessibilityLabel("Review " + ask.question) }
                }
            }
            else if !snapshot.isUser(ask.waiting_on) { Text("Waiting on " + ask.waiting_on).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
            if let status = snapshot.status(for: ask, now: now) { Text(status).font(.caption.bold()) }
            if snapshot.outcome(for: ask) == .refused, let answer = snapshot.answer(for: ask), let reason = snapshot.acks[answer.id]?.reason {
                Text(reason).font(.caption).foregroundStyle(DesignTokens.danger)
            }
            if let answer = snapshot.answer(for: ask), let outcome = snapshot.outcome(for: ask), outcome == .delivered || outcome == .done {
                Text("Sent to " + (key.sentTo ?? ask.target.cli_session_id ?? ask.target.session_local_id ?? "session"))
                    .font(.subheadline.bold()).accessibilityIdentifier("mission-sent-to")
                Text(key.nativeStatus ?? snapshot.acks[answer.id]?.reason ?? "Waiting for reply").font(.caption)
            }
            if let limitation = key.notice,
               snapshot.outcome(for: ask) != .done && snapshot.outcome(for: ask) != .delivered {
                Text(limitation).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                Button("Copy answer") {
                    let answer = snapshot.answer(for: ask)
                    let text = answer.map { InboxOutbox.userTurn($0, owner: inbox.ownerName) }
                        ?? (inbox.ownerName + " (via Pulsar Missions): " + draft)
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                }.disabled(draft.isEmpty && snapshot.answer(for: ask) == nil)
            }
            if snapshot.outcome(for: ask) == .sent, let answer = snapshot.answer(for: ask),
               key.canSend {
                Button(key.sendLabel) {
                    Task { _ = await inbox.send(ask, kind: answer.kind, answer: answer.answer, editedText: answer.edited_text, shownHash: answer.preview_sha256) }
                }.buttonStyle(PrimaryButtonStyle()).disabled(inbox.busy.contains(ask.id))
            }
            if expanded == ask.id {
                if !ask.options.isEmpty && (ask.kind == .decision || ask.kind == .approve_outward) {
                    ViewThatFits(in: .horizontal) {
                        HStack { optionButtons(ask, locked: locked) }
                        VStack(alignment: .leading) { optionButtons(ask, locked: locked) }
                    }
                } else if ask.kind == .reply {
                    Button("Reply") { select(ask); begin(.reply) }.disabled(locked)
                } else if ask.kind == .approve_outward {
                    Button { select(ask); previewExpanded = true; mode = .confirm } label: {
                        Text("Review: " + (ask.action?.label ?? "Missing action target")).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    }.buttonStyle(InboxActionButtonStyle()).disabled(locked)
                }
                if !ask.options.isEmpty && (ask.kind == .decision || ask.kind == .approve_outward), mode == .read {
                    Button { sendOption(ask) } label: { Label(key.sendLabel, systemImage: "paperplane.fill") }
                        .buttonStyle(PrimaryButtonStyle()).disabled(locked || draft.isEmpty)
                        .accessibilityIdentifier("mission-send-answer")
                }
                HStack {
                    replyAndEdit(ask, locked: locked)
                    Button("Ask Orchestrator") { inbox.open(ask) }
                    if snapshot.requiresReview(ask) {
                        Button("Snooze") { select(ask); snooze() }.disabled(!connection.connected)
                    }
                    if developerActions, let id = ask.target.session_local_id {
                        Menu {
                            Button("Open session (developer)") { SessionLink.openInClaudeApp(id) }
                        } label: { Text("Developer").font(.caption) }
                            .menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
            if expanded == ask.id {
                if let action = ask.action { Text("Action: " + action.label).font(.subheadline).textSelection(.enabled) }
                if let preview = ask.preview {
                    DisclosureGroup("Preview details", isExpanded: $previewExpanded) {
                        if mode != .edit, let text = preview.text {
                            Text(text).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8).background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 6))
                        }
                        if let link = preview.url, let url = MissionPreview.url(link) { Link("Open preview", destination: url) }
                        DisclosureGroup("Verification") {
                            Text("SHA256: " + preview.sha256).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                if mode == .reply || mode == .edit {
                    Text(mode == .edit ? "Edit draft — saving requests a new version; it does not approve." : "Reply to the owning session")
                        .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    TextEditor(text: $draft).frame(minHeight: 90).focused($editorFocused).accessibilityLabel(mode == .edit ? "Edit preview" : "Reply text")
                    Button(mode == .edit ? "Save edit" : MissionDelivery.limitation(ask, sessions: sessions.snapshot.sessions) == nil ? "Send reply" : "Save reply") { primary() }.disabled(locked || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else if mode == .confirm, let preview = ask.preview, let action = ask.action {
                    Text("Confirm this exact preview and target?").font(.subheadline.bold())
                    Button { send(ask, kind: .approve, answer: action.label, hash: preview.sha256) } label: {
                        Text("Confirm " + action.label).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    }.buttonStyle(InboxActionButtonStyle()).disabled(locked).accessibilityIdentifier("mission-confirm-answer")
                    Button("Cancel") { mode = .read }
                }
            }
            if let reason, snapshot.requiresReview(ask) { Text(reason).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected == ask.id ? DesignTokens.accentTint : DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
        .overlay(alignment: .leading) {
            if selected == ask.id { Capsule().fill(DesignTokens.accent).frame(width: 3).padding(.vertical, 10) }
        }
        .id(ask.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ask.mission + ": " + ask.question)
        .accessibilityIdentifier((selected == ask.id ? "mission-selected-card-" : "mission-card-") + ask.id)
        .accessibilityValue(selected == ask.id ? "Selected" : "Not selected")
    }
    private func deliveryNotice(_ ask: InboxAsk) -> String? {
        if snapshot.outcome(for: ask) == .undelivered {
            return snapshot.answer(for: ask).flatMap { snapshot.acks[$0.id]?.reason }
        }
        return MissionDelivery.limitation(ask, sessions: sessions.snapshot.sessions)
    }
    @ViewBuilder private func replyAndEdit(_ ask: InboxAsk, locked: Bool) -> some View {
        if ask.kind != .info {
            if ask.kind != .reply { Button("Reply") { select(ask); begin(.reply) }.disabled(locked) }
            Button("Edit") { select(ask); begin(.edit) }.disabled(locked || ask.preview?.text == nil)
        }
    }
    @ViewBuilder private func optionButtons(_ ask: InboxAsk, locked: Bool) -> some View {
        ForEach(Array(ask.options.enumerated()), id: \.offset) { _, option in
            Button { select(ask); draft = option } label: {
                Label(option, systemImage: selected == ask.id && draft == option ? "largecircle.fill.circle" : "circle")
            }
            .buttonStyle(SecondaryButtonStyle(selected: selected == ask.id && draft == option))
            .accessibilityLabel(option)
            .accessibilityValue(selected == ask.id && draft == option ? "Selected" : "Not selected")
            .accessibilityAddTraits(selected == ask.id && draft == option ? .isSelected : [])
            .disabled(locked)
        }
    }
    private func canOpen(_ ask: InboxAsk) -> Bool {
        snapshot.routeDisabledReason(ask, sessions: sessions.snapshot.sessions) == nil
    }
    private func select(_ ask: InboxAsk) {
        if selected != ask.id { draft = "" }
        selected = ask.id; expanded = ask.id; mode = .read; editorFocused = false
        if snapshot.outcome(for: ask) == .refused { previewExpanded = true }
    }
    private func selectFirst() { if let ask = rows(group).first { select(ask) } else { selected = nil } }
    private func move(_ delta: Int) {
        let asks = rows(group)
        guard !asks.isEmpty else { return }
        let index = asks.firstIndex { $0.id == selected } ?? (delta > 0 ? -1 : 1)
        select(asks[min(asks.count - 1, max(0, index + delta))])
    }
    private func begin(_ next: InboxRowMode) {
        guard connection.connected, let ask = current, snapshot.disabledReason(ask, sessions: sessions.snapshot.sessions) == nil else { return }
        if next == .edit && ask.preview?.text == nil { return }
        keyboardFocused = false
        expanded = ask.id; mode = next; draft = next == .edit ? ask.preview?.text ?? "" : ""; editorFocused = true
    }
    private func primary() {
        guard connection.connected, let ask = current, snapshot.disabledReason(ask, sessions: sessions.snapshot.sessions) == nil else { return }
        if expanded != ask.id { select(ask); return }
        switch mode {
        case .reply: send(ask, kind: .reply, answer: draft)
        case .edit: send(ask, kind: .edit, answer: "Edit draft", edited: draft)
        case .confirm:
            if let action = ask.action, let preview = ask.preview { send(ask, kind: .approve, answer: action.label, hash: preview.sha256) }
        case .read:
            switch ask.kind {
            case .decision: if !draft.isEmpty { sendOption(ask) }
            case .reply: begin(.reply)
            case .approve_outward:
                if !ask.options.isEmpty { if !draft.isEmpty { sendOption(ask) } }
                else { expanded = ask.id; previewExpanded = true; mode = .confirm }
            case .info: break
            }
        }
    }
    private func sendOption(_ ask: InboxAsk) {
        guard ask.options.contains(draft) else { return }
        send(ask, kind: ask.kind == .approve_outward ? .approve : .answer, answer: draft,
             hash: ask.kind == .approve_outward ? ask.preview?.sha256 : nil)
    }
    private func snooze() {
        guard connection.connected, let ask = current else { return }
        let next = rows(group).first { $0.id != ask.id }
        inbox.snoozed[ask.id] = now.addingTimeInterval(3600)
        if let next { select(next) } else { selected = nil }
        editorFocused = false; keyboardFocused = true
    }
    private func send(_ ask: InboxAsk, kind: InboxAnswer.Kind, answer: String, edited: String? = nil, hash: String? = nil) {
        let asks = rows(group)
        let index = asks.firstIndex { $0.id == ask.id } ?? 0
        let next = Array(asks.dropFirst(index + 1)).first ?? asks.first { $0.id != ask.id }
        Task {
            if await inbox.send(ask, kind: kind, answer: answer, editedText: edited, shownHash: hash ?? (kind == .approve ? ask.preview?.sha256 : nil)) {
                if let next { select(next) } else { selected = ask.id; expanded = ask.id }
                editorFocused = false; keyboardFocused = true
            }
        }
    }
}

struct FullAnswerPanel: View {
    @ObservedObject var inbox: AnswerInbox
    let ask: InboxAsk
    var close: () -> Void = {}
    var body: some View {
        VStack(alignment: .leading) {
            HStack { Text("Full answer panel").font(.title2); Spacer(); Button("Close", action: close) }
            Text(ask.mission).font(.headline)
            AnswerInboxView(inbox: inbox, initialAskID: ask.id).frame(minWidth: 520, minHeight: 520)
        }.padding()
    }
}

/// A native-control palette with a flexible height: exact action targets must never truncate.
private struct InboxActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SecondaryButtonStyle().makeBody(configuration: configuration)
    }
}

/// A transcript status update is not an inbox version. Keep the card body cached
/// until its rendered inputs, editing state, routing or age label change.
private struct InboxRowKey: Equatable {
    var version: UInt64
    var ask: InboxAsk
    var connected: Bool
    var busy: Bool
    var selected: Bool
    var expanded: Bool
    var mode: InboxRowMode
    var draft: String
    var previewExpanded: Bool
    var developerActions: Bool
    var age: String
    var account: String?
    var reason: String?
    var notice: String?
    var sendLabel: String
    var canSend: Bool
    var sentTo: String?
    var nativeStatus: String?
}
private struct InboxMemoisedRow<Content: View>: View, Equatable {
    var key: InboxRowKey
    @ViewBuilder var content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}
