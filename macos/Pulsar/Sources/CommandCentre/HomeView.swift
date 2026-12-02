import SwiftUI

struct HomeView: View {
    let snapshot: AgentMapSnapshot
    @StateObject private var store = HomeStore()
    @State private var showingSkipped = false

    var body: some View {
        Group {
            if store.loading { SkeletonLayout(text: "Reading Home…") }
            else { content }
        }
        .background(DesignTokens.surface)
        .foregroundStyle(DesignTokens.textPrimary)
        .onAppear { store.reload() }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                Text("Home").font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
                ForEach(Array(store.errors.enumerated()), id: \.offset) { _, error in
                    ErrorState(text: error) { store.reload() }
                }
                if let error = store.actionError {
                    Text(UserFacingText.line(error)).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                if store.rows.isEmpty && store.errors.isEmpty {
                    Text("Nothing curated yet. The Orchestrator fills this in.")
                        .font(.system(size: DesignTokens.TypeSize.body)).foregroundStyle(DesignTokens.textSecondary).padding(.vertical, DesignTokens.Space.xl)
                }
                LazyVStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                    ForEach(store.rows.filter { !store.isSkipped($0) }) { row in
                        card(row)
                    }
                }
                let skipped = store.rows.filter { store.isSkipped($0) }
                if !skipped.isEmpty {
                    EventButton(id: "HomeView.showingskipped_toggle", surface: "HomeView") { showingSkipped.toggle() } label: {
                        HStack(spacing: DesignTokens.Space.sm) {
                            Icon(showingSkipped ? .chevronDown : .chevronRight)
                            Text("Not now (\(skipped.count))")
                        }
                    }
                    .buttonStyle(GhostButtonStyle())
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .accessibilityValue(showingSkipped ? "Expanded" : "Collapsed")
                    if showingSkipped {
                        LazyVStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                            ForEach(skipped) { row in card(row) }
                        }
                        .padding(.top, DesignTokens.Space.sm)
                    }
                }
            }
            .padding(DesignTokens.Space.lg)
        }
    }

    @ViewBuilder
    private func card(_ row: HomeRow) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            switch row.content {
            case .unreadable(let reason, let fieldName):
                Text("Unreadable item · \(fieldName)").font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                Text(reason).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            case .item(let item):
                HStack(alignment: .firstTextBaseline) {
                    Text(SessionTitle.plain(item.title)).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    Spacer(minLength: DesignTokens.Space.sm)
                    if let size = item.size {
                        Text(size).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)).monospaced()
                            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xxs)
                            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.small).strokeBorder(DesignTokens.border))
                            .fixedSize()
                            .padding(.trailing, DesignTokens.Space.xs)
                            .help("Size: " + sizeName(size))
                            .accessibilityLabel("Size: " + sizeName(size))
                    }
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    Text(item.why)
                    let attribution = [item.source.flatMap { sourceLabel($0) }, item.date].compactMap { $0 }.joined(separator: " · ")
                    if !attribution.isEmpty { Text(attribution).font(.system(size: DesignTokens.TypeSize.caption)) }
                }
                .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                if !item.evidence.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        evidence(item, vertical: false)
                        evidence(item, vertical: true)
                    }
                }
                if let outcome = item.outcome {
                    Text(outcome).font(.system(size: DesignTokens.TypeSize.caption)).lineLimit(1).help(outcome)
                }
                if let status = store.statuses[item.id] {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(status.state == .done ? "Done" : "Started")
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        if let source = snapshot.source(for: status.sessionId) {
                            SessionSourceChip(source: source)
                        }
                    }
                } else {
                    if store.actions[item.id]?.action == .start {
                        Text("Ready in Orchestrator — review and send")
                            .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                    }
                    HStack(spacing: DesignTokens.Space.sm) {
                        EventButton(id: "HomeView.store_start", surface: "HomeView") { store.start(item) } label: {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.messagesSquare); Text("Start") }
                        }
                        EventButton(id: "HomeView.store_skip", surface: "HomeView") { store.skip(item) } label: {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.ban); Text("Not now") }
                        }
                    }
                    .buttonStyle(GhostButtonStyle())
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .padding(.vertical, DesignTokens.Space.xs)
                    .disabled(store.workingItemID != nil)
                }
            }
        }
        .padding(DesignTokens.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).strokeBorder(DesignTokens.border))
    }

    private func sizeName(_ size: String) -> String {
        switch size {
        case "S": return "Small"
        case "M": return "Medium"
        case "L": return "Large"
        default: return size
        }
    }

    private func sourceLabel(_ source: String) -> String? {
        if let resolved = snapshot.source(for: source) { return resolved.title }
        return source.hasPrefix("local_") ? nil : source
    }

    @ViewBuilder
    private func evidence(_ item: HomeItem, vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Space.sm))
                              : AnyLayout(HStackLayout(spacing: DesignTokens.Space.sm))
        layout {
            ForEach(Array(item.evidence.enumerated()), id: \.offset) { _, source in
                if let resolved = snapshot.source(for: source.id) {
                    SessionSourceChip(source: resolved)
                }
            }
        }
    }
}
