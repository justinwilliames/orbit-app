import SwiftUI

struct HomeView: View {
    @StateObject private var store = HomeStore()
    @State private var showingSkipped = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("HOME").font(.system(size: 10, weight: .bold)).tracking(0.8)
                ForEach(Array(store.errors.enumerated()), id: \.offset) { _, error in
                    Text(error).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if let error = store.actionError {
                    Text(error).font(.system(size: 12)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                if store.rows.isEmpty && store.errors.isEmpty {
                    Text("Nothing high-leverage right now")
                        .font(.system(size: 14)).foregroundStyle(.secondary).padding(.vertical, 24)
                }
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(store.rows.filter { !store.isSkipped($0) }) { row in
                        card(row)
                    }
                }
                let skipped = store.rows.filter { store.isSkipped($0) }
                if !skipped.isEmpty {
                    DisclosureGroup("Not now (\(skipped.count))", isExpanded: $showingSkipped) {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(skipped) { row in card(row).opacity(0.5) }
                        }
                        .padding(.top, 8)
                    }
                    .font(.system(size: 12)).tint(.primary)
                }
            }
            .padding(18)
        }
        .onAppear { store.reload() }
    }

    @ViewBuilder
    private func card(_ row: HomeRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch row.content {
            case .unreadable(let reason, let fieldName):
                Text("Unreadable item · \(fieldName)").font(.system(size: 12, weight: .semibold))
                Text(reason).font(.system(size: 12)).foregroundStyle(.secondary)
            case .item(let item):
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 8)
                    if let size = item.size {
                        Text(size).font(.system(size: 10, weight: .semibold)).monospaced()
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.primary.opacity(0.2)))
                            .accessibilityLabel("Size \(size)")
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.why)
                    let attribution = [item.source, item.date].compactMap { $0 }.joined(separator: " · ")
                    if !attribution.isEmpty { Text(attribution).font(.system(size: 11)) }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                if !item.evidence.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        evidence(item, vertical: false)
                        evidence(item, vertical: true)
                    }
                }
                if let outcome = item.outcome {
                    Text(outcome).font(.system(size: 12)).lineLimit(1).help(outcome)
                }
                if let status = store.statuses[item.id] {
                    HStack(spacing: 8) {
                        Text(status.state == .done ? "Done" : "Started")
                            .font(.system(size: 12, weight: .semibold))
                        SessionSourceChip(source: SessionSource(id: status.sessionId,
                                                                title: "Started session", section: nil))
                    }
                } else {
                    if store.actions[item.id]?.action == .start {
                        Text("Copied for Pulsar Team — paste to send")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button("Start") { store.start(item) }
                        Button("Not now") { store.skip(item) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.vertical, 4)
                    .disabled(store.workingItemID != nil)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
    }

    @ViewBuilder
    private func evidence(_ item: HomeItem, vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                              : AnyLayout(HStackLayout(spacing: 6))
        layout {
            ForEach(Array(item.evidence.enumerated()), id: \.offset) { _, source in
                SessionSourceChip(source: source)
            }
        }
    }
}
