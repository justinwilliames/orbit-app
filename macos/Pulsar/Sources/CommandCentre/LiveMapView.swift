import AppKit
import SwiftUI

struct LiveMapView: View {
    let flow: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    var missions = MissionBoard()
    let visible: Bool
    var open: (AgentNode) -> Void
    var viewModel: DashboardViewModel? = nil
    var historyIndex = LiveMapHistory()
    @WindowObservedObject private var live = LiveSessionStore.shared
    @WindowObservedObject private var inbox = AnswerInbox.shared
    @StateObject private var viewport = LiveMapViewport()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scene = LiveMapScene(rows: [])
    @State private var selected: String?
    @State private var bannerHeight: CGFloat = 0
    @State private var detailSize = CGSize(width: 296, height: 220)
    @State private var focused: String?
    @State private var inputFocused = false
    @State private var showsList = false
    @State private var listOnly = false
    @State private var searching = false
    @State private var query = ""
    @State private var today = false
    @State private var timeline = LiveMapTimeline(events: [])
    @State private var historyEvents: [LiveMapHistory.Event] = []
    @State private var cursor = Date().timeIntervalSince1970
    @State private var playing = false
    @State private var speed = 60.0
    @FocusState private var searchFocus: Bool
    private var rows: [LiveSession] {
        let current = today ? LiveSessionsSnapshot(sessions: timeline.rows(at: Date(timeIntervalSince1970: cursor))) : live.snapshot
        return LiveMapGraph.rows(flow: today ? RoutingFlowSnapshot() : flow, live: current, missions: missions, today: today,
                                 at: today ? Date(timeIntervalSince1970: cursor) : Date())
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
            let available = Self.fitViewport(proxy.size, today: today, topInset: 48 + bannerHeight)
            let current = rows
            let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            let images = portraits
            let signature = LiveMapScene.signature(current, missions: missions)
            ZStack(alignment: .topLeading) {
                if !listOnly {
                LiveMapCanvas(scene: scene, rows: byID, portraits: images, transform: viewport.transform,
                    selected: selected, focused: inputFocused ? focused : nil, stale: live.readerError != nil || metadata.staleReason != nil,
                    waiting: Set(current.filter { inbox.snapshot.waiting(local: $0.id, cli: $0.cliSessionId ?? $0.id) }.map(\.id)),
                    visible: visible, replayDate: today ? Date(timeIntervalSince1970: cursor) : nil,
                    viewModel: viewModel, zoom: viewport.zoom)
                .clipShape(Path(Self.graphViewport(proxy.size, today: today, topInset: 48 + bannerHeight)))
                .accessibilityLabel("Live map. \(current.filter { $0.parentId == nil }.count) sessions · \(current.filter { $0.parentId != nil }.count) agents. Use Tab to move between agents and Enter for details.")
                .accessibilityChildren {
                    ForEach(scene.nodes) { node in
                        Button { selected = node.id } label: {
                            Text(node.title + ". " + (byID[node.id]?.status ?? "Coordinating live work"))
                        }.buttonStyle(GhostButtonStyle())
                    }
                }
                LiveMapInput(hit: { scene.hit(viewport.transform.world($0), scale: viewport.transform.scale, zoom: viewport.zoom) != nil }, select: { point in
                    selected = scene.hit(viewport.transform.world(point), scale: viewport.transform.scale, zoom: viewport.zoom)?.id; focused = selected
                }, fit: { fit(available) }, pan: { viewport.pan($0) }, zoom: { viewport.zoom($0, at: $1, animated: visible && !reduceMotion) },
                   coast: { viewport.coast(velocity: $0) }, key: { key($0, viewport: available) },
                   focusChanged: { inputFocused = $0 })
                    .accessibilityHidden(true)
                }
                if !listOnly {
                    topControls(listOnly: false).padding(8).padding(.top, bannerHeight)
                }
                if !listOnly { zoomControls(available).padding(.leading, 8).frame(maxHeight: .infinity, alignment: .center) }
                if searching { searchPanel(available).padding(.top, 48 + bannerHeight).padding(.leading, 56) }
                if listOnly {
                    VStack(spacing: 8) {
                        topControls(listOnly: true).padding(.top, 8)
                        list(current).frame(maxHeight: .infinity)
                        footer(current, listOnly: true)
                    }.padding(.horizontal, 8).padding(.top, bannerHeight)
                } else if showsList { list(current).frame(width: min(304, max(160, proxy.size.width - 64)), height: max(80, min(400, proxy.size.height - 104)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(.top, 48 + bannerHeight).padding(.trailing, 8) }
                if let id = selected, let node = scene.nodes.first(where: { $0.id == id }) {
                    detail(node, row: byID[id] ?? (id == LiveMapGraph.centreID ? live.snapshot.sessions.first { $0.id == flow.team?.id } : nil), size: proxy.size)
                }
                if !listOnly {
                    VStack { Spacer(minLength: 0); footer(current, listOnly: false) }
                        .padding(.leading, 56).padding(.trailing, 8)
                }
            }
            .background(DesignTokens.surfaceAlt).clipped()
            .onAppear { rebuild(current, size: proxy.size, animated: false) }
            .onChange(of: signature) { _, _ in rebuild(current, size: proxy.size, animated: visible && !reduceMotion) }
            .onChange(of: today) { _, _ in cursor = Date().timeIntervalSince1970; playing = false; selected = nil; viewport.resumeAutoFit(); rebuild(rows, size: proxy.size, animated: false) }
            .onChange(of: bannerHeight) { _, _ in updatePresentation(size: proxy.size, animated: false) }
            .onChange(of: proxy.size) { _, _ in updatePresentation(size: proxy.size, animated: false) }
            .onChange(of: query) { _, _ in
                if let node = scene.nodes.first(where: { !query.isEmpty && $0.title.localizedCaseInsensitiveContains(query) }) {
                    viewport.jump(to: node, scene: scene, viewport: available); selected = node.id
                }
            }
            .onChange(of: live.snapshot) { _, value in Task { await updateHistory(value) } }
            .task { await updateHistory(live.snapshot) }
            .task(id: playing && today && visible) {
                guard playing && today && visible else { return }
                var previous = Date()
                while !Task.isCancelled {
                    do { try await SafeSleep.sleep(.milliseconds(83)) } catch { return }
                    let now = Date()
                    cursor = min(now.timeIntervalSince1970, cursor + speed * now.timeIntervalSince(previous))
                    previous = now
                    if cursor >= now.timeIntervalSince1970 - 0.1 { playing = false; return }
                }
            }
            .onDisappear { viewport.stop() }
            .onChange(of: visible) { _, value in if !value { viewport.stop(); playing = false } }
        }
        .overlay(alignment: .top) {
            if let error = live.readerError {
                LiveReaderBanner(error: error, freshness: live.freshnessLabel) { live.retry() }
                    .background(GeometryReader { geometry in Color.clear.preference(key: LiveMapBannerHeight.self, value: geometry.size.height) })
            }
        }
        .onPreferenceChange(LiveMapBannerHeight.self) { if bannerHeight != $0 { bannerHeight = $0 } }
        .background {
            Button("Search live map") { searching = true; searchFocus = true }.keyboardShortcut("f", modifiers: .command)
                .buttonStyle(GhostButtonStyle()).hidden().accessibilityHidden(true)
        }
    }
    private func footer(_ current: [LiveSession], listOnly: Bool) -> some View {
        VStack(spacing: 4) {
            if current.isEmpty { Text(today ? "No recorded activity today" : "No live work").font(.caption).foregroundStyle(DesignTokens.textSecondary) }
            if !listOnly {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { mapLegend }
                    VStack(alignment: .leading, spacing: 2) { mapLegend }
                }.font(.system(size: 10)).foregroundStyle(DesignTokens.textSecondary)
            }
            if today { todayControls }
            else {
                LiveCapsule(count: current.filter { $0.parentId == nil }.count, agents: current.filter { $0.parentId != nil }.count)
                Text((metadata.staleReason.map { "Stale · " + $0 } ?? live.freshnessLabel)).font(.caption2).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
            }
        }
    }
    @ViewBuilder private var mapLegend: some View {
        Text("Status").bold()
        ForEach([LiveSession.Activity.working, .waiting, .idle, .done, .stale], id: \.rawValue) { state in
            Label(state.rawValue, systemImage: state.symbol)
        }
    }
    private func topControls(listOnly: Bool) -> some View {
        HStack(spacing: 4) {
            Picker("Time range", selection: $today) { Text("Live").tag(false); Text("Today").tag(true) }
                .pickerStyle(.segmented).frame(width: 128).labelsHidden()
                
            Spacer(minLength: 0)
            if listOnly {
                Text("List view").font(.caption).foregroundStyle(DesignTokens.textSecondary).padding(.horizontal, 8)
            } else {
                CommandCentreListControl(expanded: showsList) { showsList.toggle() }
            }
        }
    }
    private func zoomControls(_ available: CGRect) -> some View {
        VStack(spacing: 4) {
            Button { viewport.zoom(1.2, at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) } label: { Image(systemName: "plus") }.buttonStyle(GhostButtonStyle()).accessibilityLabel("Zoom in")
            Slider(value: Binding(get: { Double(viewport.zoom) }, set: { viewport.setZoom(CGFloat($0), at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) }), in: 0.5...3)
                .rotationEffect(.degrees(-90)).frame(width: 72, height: 24).frame(width: 28, height: 80).accessibilityLabel("Map zoom")
            Button { viewport.zoom(1 / 1.2, at: CGPoint(x: available.midX, y: available.midY), animated: visible && !reduceMotion) } label: { Image(systemName: "minus") }.buttonStyle(GhostButtonStyle()).accessibilityLabel("Zoom out")
            Button("Fit") { fit(available) }.buttonStyle(GhostButtonStyle())
        }.padding(4).background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    private func detail(_ node: LiveMapScene.Node, row: LiveSession?, size: CGSize) -> some View {
        let face = scene.presentation(scale: viewport.transform.scale, zoom: viewport.zoom).nodes.first { $0.node.id == node.id }?.face ?? node.face
        let anchor = viewport.transform.screen(face)
        let width = min(296, max(180, size.width - 24))
        let right = anchor.maxX + width / 2 + 16
        let preferred = right + width / 2 < size.width ? right : anchor.minX - width / 2 - 16
        let x = min(size.width - width / 2 - 8, max(width / 2 + 8, preferred))
        let halfHeight = min(detailSize.height, size.height - 72) / 2
        let y = min(size.height - halfHeight - 8, max(48 + halfHeight, anchor.midY))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) { FaceView(category: node.category, size: 32); Text(node.title).font(.headline).fixedSize(horizontal: false, vertical: true) }
            Text(row?.status ?? "Coordinating live work").font(.callout).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let row { LiveMapStateLabel(activity: row.activity(now: today ? Date(timeIntervalSince1970: cursor) : Date(), stale: live.readerError != nil || metadata.staleReason != nil).resolving(waitingOnYou: inbox.snapshot.waiting(local: row.id, cli: row.cliSessionId ?? row.id))) }
            if let row { age(row) }
            Button("Open session") { openSession(row) }.buttonStyle(SecondaryButtonStyle()).disabled(row == nil && flow.team == nil)
        }.padding(16).frame(width: width, alignment: .leading)
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignTokens.border))
            .background(GeometryReader { geometry in Color.clear.preference(key: LiveMapDetailSize.self, value: geometry.size) })
            .onPreferenceChange(LiveMapDetailSize.self) { detailSize = $0 }
            .shadow(color: DesignTokens.shadow.opacity(0.1), radius: 12, y: 4).position(x: x, y: y)
            .accessibilityElement(children: .contain).accessibilityLabel("Agent details")
    }
    private func openSession(_ row: LiveSession?) {
        guard let ref = row?.openSessionId ?? flow.team?.id else { return }
        if let node = metadata.requestNodes.first(where: { $0.id == ref }) { open(node) } else { SessionLink.open(ref) }
    }
    private func list(_ rows: [LiveSession]) -> some View {
        LiveMapListViewport {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows.sorted { $0.sortRank == $1.sortRank ? $0.id < $1.id : $0.sortRank < $1.sortRank }) { row in
                    Button { selected = row.id } label: {
                        HStack(spacing: 8) {
                            FaceView(category: row.castCategory, size: 24)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(LiveMapGraph.title(row)).font(.caption.bold()).fixedSize(horizontal: false, vertical: true)
                                LiveMapStateLabel(activity: row.activity(now: today ? Date(timeIntervalSince1970: cursor) : Date(), stale: live.readerError != nil || metadata.staleReason != nil).resolving(waitingOnYou: inbox.snapshot.waiting(local: row.id, cli: row.cliSessionId ?? row.id)))
                                age(row)
                            }
                        }.padding(.leading, row.parentId == nil ? 0 : 16).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(GhostButtonStyle())
                }
            }.padding(8)
        }
    }
    private func age(_ row: LiveSession) -> some View {
        MinuteTimelineText(active: visible && !today) { tick in
            let now = today ? Date(timeIntervalSince1970: cursor) : tick
            return SessionActivityPresentation(activity: row.activity(now: now, stale: live.readerError != nil || metadata.staleReason != nil),
                lastActivityAt: row.lastActivityAt).timeLabel(now: now)
        }.font(.caption2).foregroundStyle(DesignTokens.textSecondary)
    }
    private func searchPanel(_ available: CGRect) -> some View {
        TextField("Find a session", text: $query).textFieldStyle(.roundedBorder).focused($searchFocus)
            .frame(maxWidth: 240).onSubmit { searching = false; searchFocus = false }
    }
    private var todayControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button { playing.toggle() } label: { Image(systemName: playing ? "pause.fill" : "play.fill") }.buttonStyle(GhostButtonStyle()).accessibilityLabel(playing ? "Pause replay" : "Play replay")
                Slider(value: $cursor, in: Calendar.current.startOfDay(for: Date()).timeIntervalSince1970...max(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 1, Date().timeIntervalSince1970)).accessibilityLabel("Activity time")
                Text(Date(timeIntervalSince1970: cursor).formatted(date: .omitted, time: .shortened)).font(.caption2).monospacedDigit()
                Picker("Replay speed", selection: $speed) { Text("1×").tag(1.0); Text("60×").tag(60.0); Text("300×").tag(300.0) }.labelsHidden().frame(width: 68)
            }
            Text(timeline.summary.label).font(.caption2).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
        }.padding(8).background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous)).padding(.bottom, 8)
    }
    static func requiresList(_ size: CGSize, scene: LiveMapScene, today: Bool = false, topInset: CGFloat = 48, fitted: LiveMapTransform? = nil) -> Bool {
        // Fit composes screen-sized faces, labels and sectors at the drawing scale.
        // Use those actual bounds rather than a desktop-width breakpoint.
        let clip = graphViewport(size, today: today, topInset: topInset)
        guard size.width > 64, size.height > topInset + (today ? 128 : 100) else { return true }
        let fit = fitted ?? LiveMapTransform.fit(scene: scene, in: fitViewport(size, today: today, topInset: topInset))
        let painted = fit.screen(scene.visibleBounds(scale: fit.scale, zoom: 1))
        return !clip.insetBy(dx: -0.5, dy: -0.5).contains(painted)
    }
    static func graphViewport(_ size: CGSize, today: Bool, topInset: CGFloat = 48) -> CGRect {
        CGRect(x: 56, y: topInset, width: max(1, size.width - 64), height: max(1, size.height - (today ? 128 : 100) - topInset))
    }
    static func fitViewport(_ size: CGSize, today: Bool, topInset: CGFloat = 48) -> CGRect {
        // Target ten percent of the whole module, while respecting control
        // reservations in shorter hosts. Expand back out because Fit applies 0.8.
        let target = CGRect(origin: .zero, size: size).insetBy(dx: size.width * 0.1, dy: size.height * 0.1)
            .intersection(graphViewport(size, today: today, topInset: topInset))
        guard !target.isNull, target.width > 0, target.height > 0 else { return graphViewport(size, today: today, topInset: topInset) }
        return target.insetBy(dx: -target.width / 8, dy: -target.height / 8)
    }
    private func fit(_ available: CGRect) { selected = nil; viewport.fit(scene: scene, viewport: available, animated: visible && !reduceMotion) }
    private func rebuild(_ current: [LiveSession], size: CGSize, animated: Bool) {
        scene = LiveMapScene(rows: current, missions: missions)
        if selected != LiveMapGraph.centreID && !current.contains(where: { $0.id == selected }) { selected = nil }
        updatePresentation(size: size, animated: animated)
    }
    private func updatePresentation(size: CGSize, animated: Bool) {
        let fitted = LiveMapTransform.fit(scene: scene, in: Self.fitViewport(size, today: today, topInset: 48 + bannerHeight))
        listOnly = Self.requiresList(size, scene: scene, today: today, topInset: 48 + bannerHeight, fitted: fitted)
        viewport.update(fitted: fitted, animated: animated)
    }
    private func updateHistory(_ value: LiveSessionsSnapshot) async {
        let index = historyIndex
        let annotated = LiveMapGraph.rows(flow: .init(), live: value, missions: missions, today: true)
        await index.record(LiveSessionsSnapshot(sessions: annotated)); let events = await index.read()
        if historyEvents != events { historyEvents = events; timeline = LiveMapTimeline(events: events) }
    }
    private func key(_ event: NSEvent, viewport rect: CGRect) -> Bool {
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
        if event.keyCode == 36 { selected = focused ?? scene.nodes.first?.id; return true }
        if text == "+" || text == "=" { viewport.zoom(1.2, at: CGPoint(x: rect.midX, y: rect.midY), animated: visible && !reduceMotion); return true }
        if text == "-" { viewport.zoom(1 / 1.2, at: CGPoint(x: rect.midX, y: rect.midY), animated: visible && !reduceMotion); return true }
        return false
    }
}

/// Shared LiveSession labels and the inbox's amber attention component.
struct LiveMapStateLabel: View {
    let activity: LiveSession.Activity
    var body: some View {
        if activity == .waiting { WaitingOnYou() }
        else { Label(activity.rawValue, systemImage: activity.symbol).font(.caption2).foregroundStyle(DesignTokens.textSecondary) }
    }
}

private struct LiveMapDetailSize: PreferenceKey {
    static var defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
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
    let replayDate: Date?
    let viewModel: DashboardViewModel?
    let zoom: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let now = Date()
        let speaking = viewModel?.playback.isPlaying == true
        let deadline = LiveMapActivity.deadline(rows: Array(rows.values), waiting: waiting,
            stale: stale, speaking: speaking, replay: replayDate != nil, now: now)
        let active = visible && !reduceMotion && deadline > now
        TimelineView(VisibilityTimelineSchedule(active: visible, interval: 60)) { minute in
            TimelineView(VisibilityTimelineSchedule(active: active, interval: 1.0 / 12, until: deadline)) { clock in
                    Canvas { context, size in
                        LiveMapRenderer(scene: scene, rows: rows, portraits: portraits, transform: transform,
                            selected: selected, focused: focused, stale: stale,
                            waiting: waiting,
                            now: replayDate ?? (active ? clock.date : minute.date),
                            time: clock.date.timeIntervalSinceReferenceDate, animate: active && clock.date < deadline,
                            speaking: viewModel?.playback.isPlaying == true ? viewModel?.playback.currentAgentCategory : nil,
                            amplitude: CGFloat(viewModel?.lipSync.amplitude ?? 0), zoom: zoom).draw(context: &context, size: size)
                    }
            }
        }
    }
}

enum LiveMapActivity {
    static func deadline(rows: [LiveSession], waiting: Set<String>, stale: Bool,
                         speaking: Bool, replay: Bool, now: Date) -> Date {
        if speaking { return .distantFuture }
        guard !stale && !replay else { return now }
        return rows.filter { !waiting.contains($0.id) && $0.activity(now: now) == .working }
            .map { $0.lastActivityAt.addingTimeInterval(90) }.max() ?? now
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
