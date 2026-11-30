import SwiftUI

struct HomeView: View {
    @StateObject private var store = HomeStore()
    @State private var showingSkipped = false

    var body: some View {
        Group {
            if store.loading { SurfaceLoading(message: "Reading Home…") }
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
                    SurfaceError(message: error) { store.reload() }
                }
                if let error = store.actionError {
                    Text(error).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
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
                    Button { showingSkipped.toggle() } label: {
                        HStack(spacing: DesignTokens.Space.sm) {
                            Icon(showingSkipped ? .chevronDown : .chevronRight)
                            Text("Not now (\(skipped.count))")
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .accessibilityValue(showingSkipped ? "Expanded" : "Collapsed")
                    if showingSkipped {
                        LazyVStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                            ForEach(skipped) { row in card(row).opacity(DesignTokens.Opacity.subdued) }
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
                    Text(item.title).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    Spacer(minLength: DesignTokens.Space.sm)
                    if let size = item.size {
                        Text(size).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)).monospaced()
                            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xxs)
                            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.small).strokeBorder(DesignTokens.border))
                            .accessibilityLabel("Size \(size)")
                    }
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    Text(item.why)
                    let attribution = [item.source, item.date].compactMap { $0 }.joined(separator: " · ")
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
                        SessionSourceChip(source: SessionSource(id: status.sessionId,
                                                                title: "Started session", section: nil))
                    }
                } else {
                    if store.actions[item.id]?.action == .start {
                        Text("Ready in Orchestrator — review and send")
                            .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                    }
                    HStack(spacing: DesignTokens.Space.sm) {
                        Button { store.start(item) } label: {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.messagesSquare); Text("Start") }
                        }
                        Button { store.skip(item) } label: {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.ban); Text("Not now") }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .padding(.vertical, DesignTokens.Space.xs)
                    .disabled(store.workingItemID != nil)
                }
            }
        }
        .padding(DesignTokens.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.raisedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).strokeBorder(DesignTokens.border))
    }

    @ViewBuilder
    private func evidence(_ item: HomeItem, vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Space.sm))
                              : AnyLayout(HStackLayout(spacing: DesignTokens.Space.sm))
        layout {
            ForEach(Array(item.evidence.enumerated()), id: \.offset) { _, source in
                SessionSourceChip(source: source)
            }
        }
    }
}
