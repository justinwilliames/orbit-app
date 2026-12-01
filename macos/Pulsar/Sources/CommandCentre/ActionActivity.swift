import SwiftUI

/// A single transient presentation, plus a bounded durable history. Restores never show a toast.
@MainActor
final class ActionActivity: ObservableObject {
    struct Entry: Codable, Equatable, Identifiable {
        let id: String
        var time: Date
        let kind: String
        let title: String
        var outcome: String
        var fallbackRequests: [MarkDoneQueue.Request]? = nil
        var fallbackURL: URL? = nil
    }
    static let shared = ActionActivity(url: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Pulsar/action-activity.json"))
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var toast: Entry?
    private(set) var undo: [String: () -> Void] = [:]
    private(set) var retry: [String: () -> Void] = [:]
    private let url: URL
    private var dismissal: Task<Void, Never>?

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Array(saved.suffix(50))
        }
        for entry in entries {
            if let requests = entry.fallbackRequests, let queue = entry.fallbackURL {
                retry[entry.id] = fallbackRetry(id: entry.id, title: entry.title, requests: requests, queue: queue)
            }
        }
    }

    func restore(id: String, kind: String, title: String, outcome: String, time: Date, retry: (() -> Void)? = nil) {
        if entries.contains(where: { $0.id == id }) { self.retry[id] = retry; return }
        record(id: id, kind: kind, title: title, outcome: outcome, showToast: false, retry: retry, time: time)
    }

    func record(id: String = UUID().uuidString, kind: String, title: String, outcome: String,
                showToast: Bool = true, undo: (() -> Void)? = nil, retry: (() -> Void)? = nil,
                time: Date = Date(), fallbackRequests: [MarkDoneQueue.Request]? = nil, fallbackURL: URL? = nil) {
        let entry = Entry(id: id, time: time, kind: kind, title: title, outcome: outcome,
                          fallbackRequests: fallbackRequests, fallbackURL: fallbackURL)
        entries.removeAll { $0.id == id }
        entries.append(entry)
        entries.sort { $0.time < $1.time }
        entries = Array(entries.suffix(50))
        self.undo[id] = undo
        self.retry[id] = retry
        let retained = Set(entries.map(\.id))
        self.undo = self.undo.filter { retained.contains($0.key) }
        self.retry = self.retry.filter { retained.contains($0.key) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        } catch { NSLog("[Pulsar] activity save fail") }
        guard showToast else { return }
        dismissal?.cancel()
        toast = entry
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.dismiss(id)
        }
    }

    func recordFallback(id: String, title: String, requests: [MarkDoneQueue.Request], queue: URL, saved: Bool) {
        record(id: id, kind: "Remove", title: title,
               outcome: saved ? "Removed locally · queued for Orchestrator" : "Removed locally · couldn't save fallback",
               retry: saved ? nil : fallbackRetry(id: id, title: title, requests: requests, queue: queue),
               fallbackRequests: saved ? nil : requests, fallbackURL: saved ? nil : queue)
    }

    private func fallbackRetry(id: String, title: String, requests: [MarkDoneQueue.Request], queue: URL) -> () -> Void {
        { [weak self] in
            Task {
                let saved = await Task.detached(priority: .utility) {
                    do { try MarkDoneQueue.append(requests, to: queue); return true } catch { return false }
                }.value
                OrchestratorSender.log("remove", "fallback-retry", saved)
                self?.recordFallback(id: id, title: title, requests: requests, queue: queue, saved: saved)
            }
        }
    }

    func dismiss(_ id: String) {
        if toast?.id == id { toast = nil }
    }
    func expireUndo(_ id: String) { undo[id] = nil; objectWillChange.send() }
}

/// Exactly one toast, mounted as a content overlay. No action feed occupies header space.
struct ActionToast: View {
    @ObservedObject var activity: ActionActivity
    var body: some View {
        if let entry = activity.toast {
            HStack(spacing: DesignTokens.Space.sm) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.kind + " · " + entry.title).lineLimit(1)
                    Text(entry.outcome).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                }
                if let undo = activity.undo[entry.id] { Button("Undo", action: undo) }
                Button { activity.dismiss(entry.id) } label: { Text("×") }.accessibilityLabel("Dismiss notification")
            }
            .pulsarText(.label)
            .padding(12)
            .frame(maxWidth: 420, alignment: .trailing)
            .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
            .shadow(radius: 6)
            .accessibilityElement(children: .contain)
        }
    }
}

struct ActivityLogButton: View {
    @ObservedObject var activity: ActionActivity
    @State private var showing = false
    var body: some View {
        Button { showing.toggle() } label: { Icon(.history, size: .medium) }
            .buttonStyle(GhostButtonStyle())
            .help("Activity log").accessibilityLabel("Activity log")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    Text("Activity").pulsarText(.title)
                    if activity.entries.isEmpty { Text("No activity yet").pulsarText(.label) }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(activity.entries.reversed()) { entry in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.time.timeIntervalSince1970 == 0 ? "Earlier build" : entry.time.formatted(date: .abbreviated, time: .standard)).foregroundStyle(DesignTokens.textTertiary)
                                        Text(entry.kind + " · " + entry.title).lineLimit(2)
                                        Text(entry.outcome).foregroundStyle(DesignTokens.textSecondary)
                                    }
                                    Spacer(minLength: 8)
                                    if let retry = activity.retry[entry.id] { Button("Retry", action: retry) }
                                }.pulsarText(.label)
                            }
                        }
                    }.frame(maxHeight: 440)
                }.padding(16).frame(width: 400)
            }
    }
}
