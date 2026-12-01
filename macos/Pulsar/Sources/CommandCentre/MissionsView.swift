import SwiftUI

extension WorkloadCardItem {
    static func mission(_ mission: Mission) -> Self {
        let node = AgentNode(id: mission.id, title: mission.title, depth: 0, role: .program, region: nil,
            state: mission.column == .active ? .running : mission.column == .waiting ? .waiting : mission.column == .done ? .done : .idle,
            detail: mission.summary, openPRs: 0, lastActivityAt: mission.latest.updatedAt.timeIntervalSince1970 * 1000, children: [])
        return WorkloadCardItem(node: node, mission: mission, section: mission.latest.section)
    }
}

struct ProgramsBoard: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    @ObservedObject var store: AgentMapStore
    @ObservedObject var presentation: WorkloadPresentation
    var waitingRequest = 0
    @ObservedObject private var launcher = SessionLauncherService.shared
    @State private var showDone = false
    @State private var showParked = false
    @State private var showPrioritised = false
    @FocusState private var focusedCard: String?

    private var board: MissionBoard { store.missions }
    private func cards(_ column: MissionColumn) -> [Mission] {
        if column == .prioritised && showPrioritised { return board.missions.filter { $0.column == column } }
        return board.cards(column, showDone: showDone)
    }
    private var columns: [[WorkloadCardItem]] {
        MissionColumn.allCases.map { column in cards(column).map { WorkloadCardItem.mission($0) } }
    }
    var body: some View {
        ClaudeConnectionGate(connection: connection, feature: .missions) { connectedContent }
    }
    private var connectedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Your work").pulsarText(.title)
                Spacer()
                Toggle("Show done", isOn: $showDone).toggleStyle(.checkbox)
            }.padding(.horizontal, 20)
            ForEach(launcher.queued, id: \.id) { request in
                HStack {
                    Text(SessionTitle.plain(request.title)).pulsarText(.body)
                    Spacer()
                    Button("Start session") { Task { await launcher.approve(request.id) } }
                }.padding(.horizontal, 20)
            }
            if let error = board.error { Text(error).pulsarText(.label).padding(.horizontal, 20) }
            if board.missions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No missions yet").pulsarText(.title)
                    Text("Add your work to the asks log, or choose an Asks log in Settings.")
                        .pulsarText(.body).foregroundStyle(DesignTokens.textSecondary)
                }.padding(20)
            }
            GeometryReader { geometry in
                let layout = WorkloadBoardLayout(width: geometry.size.width, columnCount: 4)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: WorkloadBoardLayout.spacing) {
                            ForEach(Array(MissionColumn.allCases.prefix(4)), id: \.self) { column in
                                ScrollView(.vertical) {
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text(column.rawValue).pulsarText(.title)
                                        Text(plural(cards(column).count, "mission")).pulsarText(.mono)
                                            .foregroundStyle(DesignTokens.textSecondary)
                                        missionCards(cards(column))
                                        if column == .prioritised {
                                            let extra = board.missions.filter { $0.column == .prioritised }.count - cards(.prioritised).count
                                            if extra > 0 { Button("+\(extra) more") { showPrioritised = true }.buttonStyle(SecondaryButtonStyle()) }
                                            if showPrioritised { Button("Show fewer") { showPrioritised = false }.buttonStyle(SecondaryButtonStyle()) }
                                        }
                                    }.frame(width: layout.columnWidth, alignment: .topLeading).padding(.bottom, 16)
                                }.frame(width: layout.columnWidth).id(column)
                            }
                        }.scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, WorkloadBoardLayout.inset, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.visible)
                    .safeAreaInset(edge: .bottom) {
                        if layout.visibleCount < 4 {
                            Label("Scroll for more columns", systemImage: "arrow.left.and.right")
                                .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).padding(.vertical, 6)
                        }
                    }
                    .onChange(of: waitingRequest) { _, _ in proxy.scrollTo(MissionColumn.waiting, anchor: .topLeading) }
                    .onChange(of: presentation.focusReturnID) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center); focusedCard = id }
                    }
                }
            }
            DisclosureGroup("Parked · \(board.cards(.parked).count)", isExpanded: $showParked) {
                ScrollView(.vertical) { missionCards(board.cards(.parked)) }.frame(maxHeight: 200)
            }.padding(.horizontal, 20)
        }
        .padding(.vertical, 12)
        .onChange(of: columns) { _, value in presentation.refresh(value) }
        .onChange(of: focusedCard) { _, id in presentation.lastFocusedID = id }
    }

    private func missionCards(_ missions: [Mission]) -> some View {
        LazyVStack(spacing: 8) {
            ForEach(missions) { mission in
                Button {
                    presentation.open(.mission(mission), in: missions.map { .mission($0) })
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(SessionTitle.plain(mission.title)).pulsarText(.title).lineLimit(2)
                        Text(Mission.trimmed(mission.summary)).pulsarText(.body)
                            .foregroundStyle(DesignTokens.textSecondary).multilineTextAlignment(.leading)
                        if !mission.liveSessions.isEmpty {
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(mission.liveSessions) { session in
                                        VStack(spacing: 3) {
                                            DroneFace(category: session.castCategory, size: session.parentId == nil ? 32 : 28)
                                            Text(session.displayTitle).font(.caption2)
                                        }
                                        .help(session.displayTitle + ": " + session.status)
                                        .accessibilityLabel(session.displayTitle + ", " + session.status)
                                    }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12))
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(presentation.selection?.id == mission.id ? DesignTokens.accent : DesignTokens.border) }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focusedCard, equals: mission.id).id(mission.id)
            }
        }
    }
}

struct MissionInspector: View {
    let mission: Mission
    @ObservedObject var presentation: WorkloadPresentation
    @FocusState private var backFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(SessionTitle.plain(mission.title)).pulsarText(.title).textSelection(.enabled)
                Spacer()
                Button("Back") { presentation.close() }.focused($backFocused)
            }
            HStack {
                Button("Previous mission") { presentation.move(-1) }
                Button("Next mission") { presentation.move(1) }
            }.buttonStyle(SecondaryButtonStyle())
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(mission.summary).pulsarText(.body).textSelection(.enabled)
                    Text("History").pulsarText(.eyebrow)
                    ForEach(Array(mission.history.enumerated().reversed()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(SessionTitle.plain(row.title)).pulsarText(.title)
                            Text(row.statusLine).pulsarText(.body).textSelection(.enabled)
                            if let owner = row.ownerTitle { Text(SessionTitle.plain(owner)).pulsarText(.label) }
                            if let question = row.question, question != row.statusLine { Text(question).pulsarText(.body).textSelection(.enabled) }
                            if !row.words.isEmpty { Text(row.words).pulsarText(.body).textSelection(.enabled) }
                            if !row.section.isEmpty { Text(row.section).pulsarText(.label) }
                            Text(row.updatedAt.formatted(date: .abbreviated, time: .shortened)).pulsarText(.label)
                                .foregroundStyle(DesignTokens.textTertiary)
                            ForEach(Array(row.links.enumerated()), id: \.offset) { _, link in
                                if let url = URL(string: link), ["http", "https"].contains(url.scheme ?? "") { Link(link, destination: url) }
                            }
                        }
                    }
                    ForEach(Array(mission.sessionIDs.sorted()), id: \.self) { id in
                        Button("Open linked session") { SessionLink.open(id) }.buttonStyle(SecondaryButtonStyle())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(DesignTokens.Space.card)
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl))
            .onAppear { backFocused = true }
            .onKeyPress(.escape) { presentation.close(); return .handled }
            .accessibilityLabel("Mission inspector")
    }
}

struct MissionSettingsView: View {
    @AppStorage("missions.asksLog") private var asksLog = "~/.claude/pulsar/asks-log.md"
    @AppStorage("missions.doneHideHours") private var doneHours = 24.0
    @AppStorage("missions.parkedDays") private var parkedDays = 3.0
    @AppStorage("missions.prioritisedCap") private var prioritisedCap = 5
    @AppStorage("missions.visibleCap") private var visibleCap = 15
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Missions").font(.headline)
            TextField("Asks log", text: $asksLog)
            Text("Uses asks.json when available, then this log.").font(.caption).foregroundStyle(.secondary)
            Stepper("Hide done after \(doneHours.formatted()) hours", value: $doneHours, in: 0...8760)
            Stepper("Park after \(parkedDays.formatted()) days", value: $parkedDays, in: 0...365)
            Stepper("Prioritised cards: \(prioritisedCap)", value: $prioritisedCap, in: 0...100)
            Stepper("Visible cards: \(visibleCap)", value: $visibleCap, in: 1...100)
            Text("Waiting on you and Active always stay visible. Parked work and done history are kept.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
