import SwiftUI

/// Missions: a compact log of ongoing work, exactly as the Orchestrator last wrote it.
struct WorkLogView: View {
    @ObservedObject var store: WorkLogStore
    /// Replaced in tests; otherwise the message starts in the Orchestrator's composer.
    var about: (@MainActor (String) -> Void)?
    /// Fixed in tests; live views follow the clock once a minute.
    var fixedNow: Date?
    /// Replaced in tests; otherwise the link opens inside the app (`MissionLinks`), never in the system.
    var openLink: @MainActor (URL, String) -> Void
    @WindowObservedObject private var live: LiveSessionStore
    init(store: WorkLogStore = .shared, about: (@MainActor (String) -> Void)? = nil, fixedNow: Date? = nil, sessions: LiveSessionStore = .shared,
         openLink: @escaping @MainActor (URL, String) -> Void = { MissionLinks.open($0, title: $1) }) {
        self.store = store; self.about = about; self.fixedNow = fixedNow; self.openLink = openLink
        _live = WindowObservedObject(wrappedValue: sessions)
    }
    private var shown: WorkLog? { UserWaits(log: store.log, sessions: live.snapshot.sessions).merged(into: store.log) }
    @State private var selected: String?

    var body: some View {
        ModuleLoadingGate(ready: store.loaded, fetching: "Reading the work log…",
                          timedOut: "The work log didn’t load.", retry: { store.reload() }) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                content(now: fixedNow ?? context.date)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .environment(\.openURL, OpenURLAction { url in openLink(url, "Link"); return .handled })
        .onAppear { store.start() }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.log != nil || store.problem != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let log = store.log {
                        if log.isStale(now: now) {
                            Label(log.header(now: now), systemImage: "exclamationmark.triangle").foregroundStyle(DesignTokens.warning)
                        } else {
                            Text(log.header(now: now)).foregroundStyle(DesignTokens.textSecondary)
                        }
                        if store.problem == nil, log.skipped > 0 {
                            Label(log.skipped == 1 ? "1 item couldn’t be read" : "\(log.skipped) items couldn’t be read",
                                  systemImage: "exclamationmark.triangle").foregroundStyle(DesignTokens.warning)
                        }
                    }
                    if let problem = store.problem {
                        Label(problem + (store.log == nil ? " Orbit will show it once the Orchestrator rewrites it." : " Showing the last readable list."),
                              systemImage: "exclamationmark.triangle").foregroundStyle(DesignTokens.warning)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            if let log = shown {
                let groups = WorkLogRow.shownStates.map { ($0, log.rows($0, now: now)) }.filter { !$0.1.isEmpty }
                if groups.isEmpty { message("Nothing in progress", "The Orchestrator adds work here as it starts.") }
                else { list(groups, now: now) }
            } else if store.problem == nil {
                message("No work log yet", "This is a short log of ongoing work. The Orchestrator fills it in and updates it about every 30 minutes.")
            } else { Spacer(minLength: 0) }
        }
        .foregroundStyle(DesignTokens.text)
    }

    private func message(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private func list(_ groups: [(WorkLogRow.State, [WorkLogRow])], now: Date) -> some View {
        let rows = groups.flatMap(\.1)
        return ScrollViewReader { proxy in
            List(selection: $selected) {
                ForEach(groups, id: \.0) { state, rows in
                    Section {
                        ForEach(rows) { row in
                            EventButton(id: "WorkLogView.open", surface: "missions") { open(row) } label: { label(row, now: now) }
                                .buttonStyle(WorkLogRowStyle())
                                .eventTarget(row.id)
                                .accessibilityLabel(spoken(row, now: now))
                                .accessibilityHint(row.link == nil ? "Starts a message to the Orchestrator" : "Opens the link in Orbit")
                                .accessibilityIdentifier("work-log-" + row.id)
                                .id(row.id).tag(row.id)
                                .listRowBackground(selected == row.id ? DesignTokens.accentTint : nil)
                        }
                    } header: {
                        Text("\(state.heading) · \(rows.count)").font(.caption.bold()).foregroundStyle(DesignTokens.textSecondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .accessibilityLabel("Ongoing work")
            .onKeyPress(.return) {
                guard let row = rows.first(where: { $0.id == selected }) else { return .ignored }
                open(row); return .handled
            }
            .onReceive(NotificationCenter.default.publisher(for: AnswerInboxView.focusWaiting)) { _ in
                guard let first = rows.first else { return }
                selected = first.id
                proxy.scrollTo(first.id, anchor: .top)
            }
        }
    }

    private func label(_ row: WorkLogRow, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.title).font(.body.weight(.medium)).foregroundStyle(DesignTokens.text)
                Spacer(minLength: 0)
                if let date = row.updatedAt {
                    Text(RelativeAge.label(since: date, now: now)).font(.caption).monospacedDigit()
                        .foregroundStyle(DesignTokens.textSecondary).fixedSize()
                }
            }
            (Text("\(Image(systemName: row.state.symbol)) \(row.state.word)").foregroundStyle(row.state.colour).fontWeight(.medium)
                + Text(row.line.isEmpty ? "" : " · " + row.line).foregroundStyle(DesignTokens.textSecondary))
                .font(.callout)
            if let needs = row.needs { Text(needs).font(.callout).foregroundStyle(DesignTokens.text) }
        }
        .lineLimit(nil).multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func spoken(_ row: WorkLogRow, now: Date) -> String {
        [row.state.word, row.title, row.line.isEmpty ? nil : row.line, row.needs,
         row.updatedAt.map { RelativeAge.label(since: $0, now: now) }].compactMap { $0 }.joined(separator: ", ")
    }

    private func open(_ row: WorkLogRow) {
        selected = row.id
        if let link = row.link { openLink(link, row.title) }
        else if let about { about(row.title) }
        else { SessionLink.about(row.title, hint: row.needs) }
    }
}

private extension WorkLogRow.State {
    var colour: Color {
        switch self {
        case .needsYou: return DesignTokens.warning
        case .working: return DesignTokens.accentText
        case .waiting: return DesignTokens.textSecondary
        case .done: return DesignTokens.success
        }
    }
}

/// A list row that presses as a whole: no card, no border, only pressed and hover feedback.
private struct WorkLogRowStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(DesignTokens.text.opacity(configuration.isPressed ? 0.12 : hovered ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .onHover { hovered = $0 }
    }
}
