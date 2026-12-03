import AppKit
import SwiftUI

struct LiveMapView: View {
    let flow: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    var missions = MissionBoard()
    let visible: Bool
    var open: (AgentNode) -> Void
    @WindowObservedObject private var live = LiveSessionStore.shared
    @WindowObservedObject private var inbox = AnswerInbox.shared
    @StateObject private var viewport = LiveMapViewport()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fetchState = LiveMapFetchState()
    @State private var staleHint = false
    @State private var expandedGroups: Set<String> = []
    @State private var scene = LiveMapScene(rows: [])
    @State private var selected: String?
    @State private var bannerHeight: CGFloat = 0
    @State private var focused: String?
    @State private var inputFocused = false
    @State private var showsList = false
    @State private var listOnly = false
    @State private var stacked = false
    @State private var searching = false
    @State private var query = ""
    @StateObject private var routes: LiveMapRoutes
    @State private var rows: [LiveSession] = []
    @State private var rowsByID: [String: LiveSession] = [:]
    @State private var reading = MapReading()
    @State private var membershipSignature: [String] = []
    @FocusState private var searchFocus: Bool
    init(flow: RoutingFlowSnapshot, metadata: AgentMapSnapshot, missions: MissionBoard = MissionBoard(),
         visible: Bool, open: @escaping (AgentNode) -> Void,
         routeCache: LiveMapRouteCache = LiveMapRouteCache(), sessionStore: LiveSessionStore = .shared,
         viewModel: DashboardViewModel? = nil) {
        self.viewModel = viewModel
        self.flow = flow; self.metadata = metadata; self.missions = missions
        self.visible = visible; self.open = open
        _routes = StateObject(wrappedValue: LiveMapRoutes(cache: routeCache))
        _live = WindowObservedObject(wrappedValue: sessionStore)
    }
    private let viewModel: DashboardViewModel?
    private struct Membership: Equatable {
        let flow: RoutingFlowSnapshot
        let live: LiveSessionsSnapshot
        let missions: MissionBoard
        let inbox: InboxSnapshot
        let visible: Bool
        let failed: Bool
        let loaded: Bool
    }
    private func refreshRows() {
        defer { refreshReading() }
        // Resolve attention once per input change, rather than once per session/frame.
        let needs = inbox.snapshot.needsYou
        let locals = Set(needs.compactMap { $0.target.session_local_id })
        let cli = Set(needs.compactMap { $0.target.cli_session_id })
        let waiting = Set(live.snapshot.sessions.filter { locals.contains($0.id) || cli.contains($0.cliSessionId ?? $0.id) }.map(\.id))
        guard let snapshot = fetchState.receive(live.snapshot, at: Date()) else { return }
        let next = LiveMapGraph.rows(flow: flow, live: snapshot, missions: missions, waiting: waiting)
        if rows != next {
            rows = next
            rowsByID = Dictionary(uniqueKeysWithValues: next.map { ($0.id, $0) })
        }
        let signature = LiveMapScene.signature(next, missions: missions)
        if membershipSignature != signature { membershipSignature = signature }
    }
    /// Set with the rows, so a start is read against the map it is drawn on.
    private func refreshReading() {
        let sessions = live.snapshot.sessions
        reading = MapReading(rows: sessions.isEmpty && live.updatedAt == nil ? nil : sessions,
            hops: flow == RoutingFlowSnapshot() ? nil : flow.hops,
            seats: Set(sessions.filter(isSeat).map(\.id) + [flow.team?.id, flow.seat?.id].compactMap { $0 }),
            failed: live.readerError != nil, visible: visible, stamp: reading.stamp + 1)
    }
    private var portraits: [String: Image] {
        Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in
            let image = AgentPresentation.shared.personasEnabled
                ? SharedFaceImageCache.shared.image(named: drone.portraitAsset)
                : NSImage(systemSymbolName: drone.symbol, accessibilityDescription: drone.role)
            return image.map { (drone.category, Image(nsImage: $0)) }
        })
    }
    var body: some View {
        GeometryReader { proxy in
            let available = Self.fitViewport(proxy.size, topInset: 48 + bannerHeight)
            let routeKey = LiveMapRouteKey(signature: scene.signature + scene.nodes.map(\.id), scale: viewport.transform.scale, zoom: viewport.zoom, size: proxy.size)
            let current = rows
            let byID = rowsByID
            let images = portraits
            let signature = membershipSignature
            ZStack(alignment: .topLeading) {
                if stacked && !listOnly {
                    let top = 48 + bannerHeight
                    StackedMapView(rows: current, byID: byID, portraits: images,
                        size: CGSize(width: proxy.size.width, height: max(120, proxy.size.height - top - StackedMapView.controlsHeight)), stale: staleHint,
                        isSeat: isSeat,
                        ask: { openSession($0) }, key: { key($0, size: proxy.size) },
                        interactive: visible && !showsList && !searching,
                        zoomKey: { event in
                            let find = event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "f"
                            return find ? key(event, size: proxy.size) : false
                        }, reading: reading, voice: viewModel,
                        talking: visible ? viewModel.flatMap { SpeakingFace.id($0.playback, rows: current, isSeat: isSeat) }.map { id in current.contains { $0.id == id && isSeat($0) } ? MapGeometry.pulsarID : id } : nil,
                        metadata: metadata, flow: flow)
                        .equatable()
                        .frame(width: proxy.size.width, alignment: .top)
                        .padding(.top, top)
                } else if !listOnly || current.isEmpty {
                LiveMapCanvas(scene: scene, rows: byID, portraits: images, transform: viewport.transform,
                    selected: selected, focused: inputFocused ? focused : nil, stale: staleHint,
                    waiting: [],
                    visible: visible, routedEdges: routes.edges(for: routeKey),
                    zoom: viewport.zoom)
                .clipShape(Path(Self.graphViewport(proxy.size, topInset: 48 + bannerHeight)))
                .accessibilityLabel("Live map. " + CountLabel.work(sessions: current.filter { $0.parentId == nil }.count, agents: current.filter { $0.parentId != nil }.count) + ". Use Tab to move between agents and Enter for details.")
                .accessibilityChildren {
                    ForEach(scene.nodes.filter { $0.id == LiveMapGraph.centreID || byID[$0.id] != nil || scene.collapsedGroups[$0.id] != nil }) { node in
                        EventButton(id: "LiveMapView.selected", surface: "map") {
                            if scene.collapsedGroups[node.id] != nil {
                                expandedGroups.insert(node.id); rebuild(current, size: proxy.size, animated: false)
                            } else { selected = node.id }
                        } label: {
                            Text(UserFacingText.line(node.title + ". " + (byID[node.id]?.status ?? "Coordinating live work")))
                        }.eventTarget(node.id).buttonStyle(GhostButtonStyle())
                    }
                }
                LiveMapInput(hit: { scene.hit(viewport.transform.world($0), scale: viewport.transform.scale, zoom: viewport.zoom) != nil }, select: { point in
                    let id = scene.hit(viewport.transform.world(point), scale: viewport.transform.scale, zoom: viewport.zoom)?.id
                    EventAction.perform("LiveMapView.selected", surface: "map", target: id) {
                        if let id, scene.collapsedGroups[id] != nil {
                            expandedGroups.insert(id); rebuild(current, size: proxy.size, animated: false)
                        } else { selected = id; focused = selected }
                    }
                }, fit: { EventAction.perform("LiveMapView.fit", surface: "map") { fit(available) } }, pan: { viewport.pan($0) }, zoom: { viewport.zoom($0, at: $1, animated: visible && !reduceMotion) },
                   coast: { viewport.coast(velocity: $0) }, key: { key($0, size: proxy.size) },
                   focusChanged: { inputFocused = $0 })
                    .accessibilityHidden(true)
                }
                if !listOnly {
                    topControls(listOnly: false).padding(8).padding(.top, bannerHeight)
                }
                if !listOnly && !current.isEmpty && !stacked { zoomControls(available).padding(.leading, 8).frame(maxHeight: .infinity, alignment: .center) }
                if searching { searchPanel(available).padding(.top, 48 + bannerHeight).padding(.leading, 56) }
                if listOnly {
                    VStack(spacing: 8) {
                        topControls(listOnly: true).padding(.top, 8)
                        if current.isEmpty { Spacer(minLength: 0) }
                        else { list(current).frame(maxHeight: .infinity) }
                        footer(current, listOnly: true)
                    }.padding(.horizontal, 8).padding(.top, bannerHeight)
                } else if showsList { list(current).frame(width: min(304, max(160, proxy.size.width - 64)), height: max(80, min(400, proxy.size.height - 104)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(.top, 48 + bannerHeight).padding(.trailing, 8) }
                if !listOnly && !showsList && !stacked, let id = selected, let node = scene.nodes.first(where: { $0.id == id }), id == LiveMapGraph.centreID || byID[id] != nil {
                    detail(node, row: byID[id] ?? (id == LiveMapGraph.centreID ? live.snapshot.sessions.first { $0.id == flow.team?.id } : nil), size: proxy.size)
                }
                if !listOnly {
                    VStack { Spacer(minLength: 0); footer(current, listOnly: false) }
                        .padding(.leading, stacked || current.isEmpty ? 8 : 56).padding(.trailing, stacked ? 108 : 8)
                        .frame(maxWidth: stacked || current.isEmpty ? .infinity : nil)
                }
            }
            .background(DesignTokens.surfaceAlt).clipped()
            .onAppear { if visible { LocalEvents.shared.record("map.open", surface: "map") }; rebuild(current, size: proxy.size, animated: false) }
            .onChange(of: visible) { _, shown in if shown { LocalEvents.shared.record("map.open", surface: "map") } }
            .onChange(of: signature) { _, _ in rebuild(current, size: proxy.size, animated: false) }
            .onChange(of: bannerHeight) { _, _ in updatePresentation(size: proxy.size, animated: false) }
            .onChange(of: proxy.size) { _, _ in
                if listOnly { selected = nil; searching = false }
                updatePresentation(size: proxy.size, animated: false)
            }
            .onChange(of: showsList) { _, _ in selected = nil }
            .onChange(of: searching) { _, value in if value { selected = nil } }
            .onChange(of: query) { _, _ in
                if let node = scene.nodes.first(where: { !query.isEmpty && $0.title.localizedCaseInsensitiveContains(query) }) {
                    viewport.jump(to: node, scene: scene, viewport: available); focused = node.id
                }
            }
            .task(id: scene.animationEnd) {
                guard let end = scene.animationEnd else { return }
                let delay = max(0, end.timeIntervalSinceNow)
                do { try await SafeSleep.sleep(.milliseconds(Int64(ceil(delay * 1000)))) } catch { return }
                guard !Task.isCancelled else { return }
                scene = scene.settled()
            }
            .task(id: fetchState.unhealthySince) {
                staleHint = false
                guard let since = fetchState.unhealthySince else { return }
                let delay = max(0, since.addingTimeInterval(10).timeIntervalSinceNow)
                do { try await SafeSleep.sleep(.milliseconds(Int64(ceil(delay * 1000)))) } catch { return }
                staleHint = fetchState.stale(at: Date())
            }
            .task(id: routeKey) {
                guard !stacked else { return }
                await routes.update(scene: scene, key: routeKey)
            }
            .task(id: Membership(flow: flow, live: live.snapshot, missions: missions, inbox: inbox.snapshot, visible: visible,
                                 failed: live.readerError != nil, loaded: live.updatedAt != nil)) {
                refreshRows()
                guard visible else { return }
                // Expire at the exact working boundary even without another disk event.
                for expiry in Set(rows.compactMap { $0.lastTurnEndedAt ?? ($0.recoveryEvidence?.turnEnded == true ? $0.lastActivityAt : nil) }.map { $0.addingTimeInterval(LiveMapGraph.grace) }).sorted() {
                    let remaining = expiry.timeIntervalSinceNow
                    guard !Task.isCancelled else { return }
                    if remaining > 0 {
                        do { try await SafeSleep.sleep(.milliseconds(Int64(ceil(remaining * 1000)))) } catch { return }
                        refreshRows()
                    }
                }
            }
            .onDisappear { viewport.stop(); selected = nil }
            .onChange(of: visible) { _, value in if !value { viewport.stop(); selected = nil } }
        }
        .onPreferenceChange(LiveMapBannerHeight.self) { if bannerHeight != $0 { bannerHeight = $0 } }
        .background {
            EventButton(id: "LiveMapView.search_live_map", surface: "map", "Search live map") { searching = true; searchFocus = true }.keyboardShortcut("f", modifiers: .command)
                .buttonStyle(GhostButtonStyle()).hidden().accessibilityHidden(true)
        }
    }
    private func footer(_ current: [LiveSession], listOnly: Bool) -> some View {
        VStack(spacing: 4) {
            if current.isEmpty && listOnly { Label("Idle", systemImage: "circle").font(.caption).foregroundStyle(DesignTokens.textSecondary) }
            // Good data needs no caption. Say something only when the reading is late.
            if staleHint || metadata.staleReason != nil {
                let freshness = metadata.staleReason.map { "Stale · " + $0 } ?? live.freshnessLabel
                Text(UserFacingText.line(freshness)).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                    .lineLimit(1).truncationMode(.tail).help(UserFacingText.line(freshness))
            }
        }.fixedSize(horizontal: false, vertical: true).padding(.bottom, 8).layoutPriority(1)
    }
    private func topControls(listOnly: Bool) -> some View {
        HStack(spacing: 4) {
            Text("Live map").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 8)
            Spacer(minLength: 0)
            if !rows.isEmpty {
                Circle().fill(DesignTokens.success).frame(width: 6, height: 6)
                Text(plural(rows.filter { !$0.isAgent && !isSeat($0) }.count, "session") + ", " + plural(rows.filter(\.isAgent).count, "agent"))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(DesignTokens.textSecondary).lineLimit(1).padding(.trailing, 6)
            }
            if listOnly {
                Text("List view").font(.caption).foregroundStyle(DesignTokens.textSecondary).padding(.horizontal, 8)
            } else {
                CommandCentreListControl(expanded: showsList) { showsList.toggle() }
            }
        }
    }
    private func zoomControls(_ available: CGRect) -> some View {
        VStack(spacing: 4) {
            EventButton(id: "LiveMapView.viewport_zoom", surface: "map") { viewport.zoom(1.2, at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) } label: { Image(systemName: "plus") }.buttonStyle(GhostButtonStyle()).accessibilityLabel("Zoom in")
            Slider(value: Binding(get: { Double(viewport.zoom) }, set: { viewport.setZoom(CGFloat($0), at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) }), in: 0.5...3)
                .rotationEffect(.degrees(-90)).frame(width: 72, height: 24).frame(width: 28, height: 80).accessibilityLabel("Map zoom")
            EventButton(id: "LiveMapView.viewport_zoom_2", surface: "map") { viewport.zoom(1 / 1.2, at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) } label: { Image(systemName: "minus") }.buttonStyle(GhostButtonStyle()).accessibilityLabel("Zoom out")
            EventButton(id: "LiveMapView.fit", surface: "map", "Fit") { fit(available) }.buttonStyle(GhostButtonStyle())
        }.padding(4).background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    private func detail(_ node: LiveMapScene.Node, row: LiveSession?, size: CGSize) -> some View {
        let face = scene.presentation(scale: viewport.transform.scale, zoom: viewport.zoom).nodes.first { $0.node.id == node.id }?.face ?? node.face
        let anchor = viewport.transform.screen(face)
        let frame = LiveMapDetailLayout.frame(anchor: anchor, container: size, topInset: 48 + bannerHeight)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                FaceView(category: node.category, size: 32)
                Text(UserFacingText.line(node.title)).font(.headline).lineLimit(2).help(UserFacingText.line(node.title))
                Spacer(minLength: 0)
                EventButton(id: "LiveMapView.selected_2", surface: "map") { selected = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(GhostButtonStyle()).accessibilityLabel("Close agent details").help("Close (Esc)")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(UserFacingText.line(row?.status ?? "Coordinating live work")).font(.callout)
                        .foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                    if let row {
                        LiveMapStateLabel(activity: row.activity(now: Date(), stale: live.readerError != nil), label: row.mapLabel(row.activity(now: Date(), stale: live.readerError != nil)))
                        age(row)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            EventButton(id: "LiveMapView.ask_orchestrator", surface: "map", "Ask Orchestrator") { openSession(row) }.buttonStyle(SecondaryButtonStyle()).disabled(row == nil && flow.team == nil)
        }.eventTarget(node.id).padding(16).frame(width: frame.width, height: frame.height, alignment: .topLeading)
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignTokens.border))
            .background(ModuleDetailDismissal { selected = nil })
            .shadow(color: DesignTokens.shadow.opacity(0.1), radius: 4, y: 2).position(x: frame.midX, y: frame.midY)
            .accessibilityElement(children: .contain).accessibilityLabel("Agent details")
    }
    /// Pulsar himself is the centre; his own session is never a second node or a counted job.
    private func isSeat(_ row: LiveSession) -> Bool {
        row.id == flow.team?.id || row.id == flow.seat?.id || row.recoverySeat?.lowercased() == "orchestrator"
    }
    private func openSession(_ row: LiveSession?) {
        guard let ref = row?.openSessionId ?? flow.team?.id else { return }
        if let node = metadata.requestNodes.first(where: { $0.id == ref }) { open(node); return }
        if let row { SessionLink.ask(title: row.displayTitle, status: row.status, sessionID: ref) }
        else if let node = metadata.requestNodes.first(where: { $0.id == ref }) { SessionLink.chat(node.context) }
        else { SessionLink.open(ref) }
    }
    private func list(_ rows: [LiveSession]) -> some View {
        LiveMapListViewport {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows.sorted { $0.sortRank == $1.sortRank ? $0.id < $1.id : $0.sortRank < $1.sortRank }) { row in
                    EventButton(id: "LiveMapView.opensession", surface: "map") { openSession(row) } label: {
                        HStack(spacing: 8) {
                            FaceView(category: row.castCategory, size: 24)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(UserFacingText.line(LiveMapGraph.title(row))).font(.caption.bold()).fixedSize(horizontal: false, vertical: true)
                                LiveMapStateLabel(activity: row.activity(now: Date(), stale: live.readerError != nil).resolving(waitingOnYou: inbox.snapshot.waiting(local: row.id, cli: row.cliSessionId ?? row.id)), label: row.mapLabel(row.activity(now: Date(), stale: live.readerError != nil).resolving(waitingOnYou: inbox.snapshot.waiting(local: row.id, cli: row.cliSessionId ?? row.id))))
                                age(row)
                            }
                        }.padding(.leading, row.parentId == nil ? 0 : 16).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(GhostButtonStyle()).accessibilityHint("Open session")
                }
            }.padding(8)
        }
    }
    private func age(_ row: LiveSession) -> some View {
        MinuteTimelineText(active: visible) { tick in
            let now = tick
            return SessionActivityPresentation(activity: row.activity(now: now, stale: live.readerError != nil),
                lastActivityAt: row.lastActivityAt).timeLabel(now: now)
        }.font(.caption2).foregroundStyle(DesignTokens.textSecondary)
    }
    private func searchPanel(_ available: CGRect) -> some View {
        TextField("Find a session", text: $query).textFieldStyle(.roundedBorder).focused($searchFocus)
            .frame(maxWidth: 240).onSubmit { searching = false; searchFocus = false }
    }
    static func requiresList(_ size: CGSize, topInset: CGFloat = 48) -> Bool {
        // Reserve usable space for controls and readable heads. Dense scenes stay
        // pannable: centred, minimum-size labels may extend beyond a fitted host.
        size.width < 320 || size.height < topInset + 212
    }
    static func graphViewport(_ size: CGSize, topInset: CGFloat = 48) -> CGRect {
        CGRect(x: 56, y: topInset, width: max(1, size.width - 64), height: max(1, size.height - 100 - topInset))
    }
    static func fitViewport(_ size: CGSize, topInset: CGFloat = 48) -> CGRect {
        // Target ten percent of the whole module, while respecting control
        // reservations in shorter hosts. Expand back out because Fit applies 0.8.
        let target = CGRect(origin: .zero, size: size).insetBy(dx: size.width * 0.1, dy: size.height * 0.1)
            .intersection(graphViewport(size, topInset: topInset))
        guard !target.isNull, target.width > 0, target.height > 0 else { return graphViewport(size, topInset: topInset) }
        return target.insetBy(dx: -target.width / 8, dy: -target.height / 8)
    }
    private func fit(_ available: CGRect) { selected = nil; viewport.fit(scene: scene, viewport: available, animated: visible && !reduceMotion) }
    private func rebuild(_ current: [LiveSession], size: CGSize, animated: Bool) {
        let next = LiveMapScene.signature(current, missions: missions)
        // Rebuild only when membership or fan expansion changed; reconciling keeps fades and positions.
        if scene.signature != next || scene.expandedFamilies != expandedGroups {
            scene = LiveMapScene(rows: current, missions: missions, expanded: expandedGroups).reconciling(scene, at: Date())
        }
        if selected != LiveMapGraph.centreID && !current.contains(where: { $0.id == selected }) { selected = nil }
        updatePresentation(size: size, animated: animated)
    }
    private func updatePresentation(size: CGSize, animated: Bool) {
        listOnly = Self.requiresList(size, topInset: 48 + bannerHeight)
        // Work is always the one arrangement, at every size; idle included, so Pulsar never moves.
        stacked = true
        if stacked { return }
        let fitted = viewport.fitted(scene: scene, viewport: Self.fitViewport(size, topInset: 48 + bannerHeight))
        viewport.update(fitted: fitted, animated: animated)
    }
    private func key(_ event: NSEvent, size: CGSize) -> Bool {
        let rect = Self.fitViewport(size, topInset: 48 + bannerHeight)
        let text = event.charactersIgnoringModifiers ?? ""
        if event.modifierFlags.contains(.command) && text == "f" { searching = true; searchFocus = true; return true }
        if event.keyCode == 53 { selected = nil; searching = false; searchFocus = false; return true }
        if event.keyCode == 48 {
            let ids = scene.nodes.map(\.id), index = focused.flatMap { ids.firstIndex(of: $0) } ?? -1
            guard !ids.isEmpty else { return true }
            let next = (index + (event.modifierFlags.contains(.shift) ? -1 : 1) + ids.count) % ids.count
            focused = ids[next]
            return true
        }
        if event.keyCode == 36 {
            let id = focused ?? scene.nodes.first?.id
            if let id, scene.collapsedGroups[id] != nil {
                expandedGroups.insert(id); rebuild(rows, size: size, animated: false)
            } else { selected = id }
            return true
        }
        if text == "+" || text == "=" { viewport.zoom(1.2, at: CGPoint(x: rect.midX, y: rect.midY), animated: visible && !reduceMotion); return true }
        if text == "-" { viewport.zoom(1 / 1.2, at: CGPoint(x: rect.midX, y: rect.midY), animated: visible && !reduceMotion); return true }
        return false
    }
}

/// Shared LiveSession labels and the inbox's amber attention component.
struct LiveMapStateLabel: View {
    let activity: LiveSession.Activity
    var label: String? = nil
    var body: some View {
        if activity == .waiting { WaitingOnYou() }
        else { Label(label ?? activity.rawValue, systemImage: activity.symbol).font(.caption2).foregroundStyle(DesignTokens.textSecondary) }
    }
}

/// Only this leaf reads lip-sync samples. Static/hidden maps schedule no frame clock;
/// minute ticks refresh duration labels without rebuilding the workspace or geometry.
private struct LiveMapCanvas: View {
    let scene: LiveMapScene
    let rows: [String: LiveSession]
    let portraits: [String: Image]
    let transform: LiveMapTransform
    let selected: String?
    let focused: String?
    let stale: Bool
    let waiting: Set<String>
    let visible: Bool
    let routedEdges: [LiveMapScene.Edge]?
    let zoom: CGFloat

    var body: some View {
        // Speech has a visual surface only in the Agents module. The map remains
        // a static view of work, independent of audio playback and lip-sync ticks.
        TimelineView(VisibilityTimelineSchedule(active: visible, interval: scene.fades.isEmpty ? 60 : 1.0 / 30)) { minute in
            Canvas { context, size in
                LiveMapRenderer(scene: scene, rows: rows, portraits: portraits, transform: transform,
                    selected: selected, focused: focused, stale: stale, waiting: waiting,
                    now: minute.date, zoom: zoom, routedEdges: routedEdges).draw(context: &context, size: size)
            }
        }
    }
}

private struct LiveMapBannerHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Fill the allocated space and keep the continuation cue outside the clipped rows.
struct LiveMapListViewport<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0
    @StateObject private var scroll = OverlayScrollState()

    var body: some View {
        GeometryReader { bounds in
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    content
                        .padding(.trailing, 12)
                        .background(OverlayScrollProbe(state: scroll))
                        .background(GeometryReader { geometry in
                            Color.clear.preference(key: LiveMapListContentHeight.self, value: geometry.size.height)
                        })
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: .infinity).clipped()
                .overlay(alignment: .topTrailing) {
                    GeometryReader { geometry in
                        let thumb = scroll.thumb(in: geometry.size.height)
                        if thumb.height > 0 {
                            Capsule().fill(DesignTokens.border)
                                .frame(width: 6, height: max(0, geometry.size.height - 4))
                                .offset(x: geometry.size.width - 8, y: 2)
                                .allowsHitTesting(false)
                            Capsule().fill(DesignTokens.textSecondary)
                                .frame(width: 6, height: thumb.height)
                                .contentShape(Rectangle())
                                .offset(x: geometry.size.width - 8, y: thumb.minY)
                                .gesture(DragGesture(minimumDistance: 0)
                                    .onChanged { scroll.drag(translation: $0.translation.height, height: geometry.size.height) }
                                    .onEnded { _ in scroll.endDrag() })
                                .accessibilityLabel("Scroll live work")
                                .accessibilityValue("\(Int(scroll.fraction * 100)) percent")
                                .accessibilityAdjustableAction { scroll.scroll(to: scroll.fraction + ($0 == .increment ? 0.1 : -0.1)) }
                        }
                    }
                }
                if contentHeight > bounds.size.height {
                    Divider()
                    Label("Scroll for more", systemImage: "arrow.up.arrow.down")
                        .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                        .padding(8)
                }
            }
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onPreferenceChange(LiveMapListContentHeight.self) { contentHeight = $0 }
        }
    }
}

private struct LiveMapListContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
