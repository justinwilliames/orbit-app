import Foundation
import SwiftUI

@MainActor
final class ModelWatchService: ObservableObject {
    static let shared = ModelWatchService(defaults: UISnapshotMode.defaults,
        review: RoutingReview(home: UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser))
    @Published private(set) var proposal: RoutingProposal?
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private let catalog: any ModelCatalogReading
    private let defaults: UserDefaults
    private let review: RoutingReview
    private var task: Task<Void, Never>?
    init(catalog: any ModelCatalogReading = CLIModelCatalog(), defaults: UserDefaults = .standard,
         review: RoutingReview = RoutingReview()) {
        self.catalog = catalog; self.defaults = defaults; self.review = review
        proposal = review.loadProposal()
    }
    static func watchDue(last: Date?, now: Date) -> Bool { last == nil || now.timeIntervalSince(last!) >= 7 * 86400 }
    static func monthDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return !Calendar(identifier: .gregorian).isDate(last, equalTo: now, toGranularity: .month)
    }
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await check()
                do { try await SafeSleep.sleep(nanoseconds: 3_600_000_000_000) } catch { return }
            }
        }
    }
    func check(force: Bool = false, now: Date = Date()) async {
        guard !checking else { return }
        let enabled = defaults.object(forKey: "routing.watchModels") as? Bool ?? true
        let watch = enabled && (force || Self.watchDue(last: defaults.object(forKey: "routing.lastWatch") as? Date, now: now))
        let monthly = force || Self.monthDue(last: defaults.object(forKey: "routing.lastReview") as? Date, now: now)
        guard watch || monthly else { return }
        checking = true; error = nil
        defer { checking = false }
        do {
            let catalogs = watch ? await catalog.read() : []
            let policy = try RoutingPolicy.bundled(home: review.home)
            let skillURL = review.managed.appendingPathComponent("SKILL.md")
            let bundledSkill = PulsarResources.root.appendingPathComponent("claude-integration/skills/pulsar-delegation/SKILL.md")
            let skill = try String(contentsOf: FileManager.default.fileExists(atPath: skillURL.path) ? skillURL : bundledSkill, encoding: .utf8)
            var configured = review
            configured.trialGoodOutcomes = max(1, defaults.object(forKey: "routing.trialGoodOutcomes") as? Int ?? 5)
            // Keep one pending card. Its original preview is never silently replaced by a timer.
            let canBuild = proposal == nil || force
            if canBuild {
                if let next = try configured.makeProposal(policy: policy, skill: skill, catalogs: catalogs,
                    outcomes: RoutingLearning.read(home: review.home), monthly: monthly, now: now) {
                    try configured.save(next); proposal = next
                }
            }
            if watch { defaults.set(now, forKey: "routing.lastWatch") }
            if monthly && canBuild { defaults.set(now, forKey: "routing.lastReview") }
        } catch { self.error = error.localizedDescription }
    }
    func installUISnapshot(_ proposal: RoutingProposal?) {
        precondition(UISnapshotMode.enabled)
        self.proposal = proposal; error = nil
    }
    func apply() {
        guard let proposal else { return }
        do { try review.apply(proposal); self.proposal = nil; error = nil }
        catch { self.error = error.localizedDescription }
    }
    func dismiss() {
        do { try review.dismiss(); proposal = nil; error = nil }
        catch { self.error = error.localizedDescription }
    }
}

struct RoutingProposalCard: View {
    @ObservedObject private var watch = ModelWatchService.shared
    @State private var showDetails = false
    var body: some View {
        if let proposal = watch.proposal {
            VStack(alignment: .leading, spacing: 8) {
                Text("Review model routing update").font(.headline)
                Text(proposal.reason).font(.caption)
                DisclosureGroup("Evidence and unified diff", isExpanded: $showDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(proposal.evidence.joined(separator: "\n")).font(.caption)
                            Text(proposal.diff).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 260)
                }
                Text("Routing checks passed. Apply saves backups and updates the delegation skills.").font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                HStack {
                    Button("Apply") { watch.apply() }
                    Button("Dismiss") { watch.dismiss() }
                }
                if let error = watch.error { Text(error).font(.caption).foregroundStyle(DesignTokens.danger) }
            }.padding(16).background(DesignTokens.fill, in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 20).padding(.vertical, 6)
        }
    }
}
