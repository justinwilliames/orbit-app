import AppKit
import SwiftUI

/// Settings, Drones. The user edits the shared About you form, approves or rejects
/// brain edits that drones propose, and sees each drone's brain. Drones never edit
/// their own brain: approve() in DroneContextStore is the only path into brain.md.

/// Every user-facing string on this page, kept together so tests can check them.
enum DronesCopy {
    static let aboutHeader = "About you"
    static let aboutCaption = "Every drone reads this. It stays on this Mac."
    static let save = "Save"
    static let saved = "Saved."
    static let pendingHeader = "Waiting for your yes"
    static let pendingEmpty = "Nothing waiting. When a drone suggests something to remember, it shows here."
    static let pendingCaption = "A drone can only suggest changes to its brain. Nothing enters it until you approve."
    static let approve = "Approve"
    static let reject = "Reject"
    static let approved = "Approved. It is now in the brain."
    static let rejected = "Rejected. The brain is unchanged."
    static let brainsHeader = "Brains"
    static let brainsCaption = "What each drone has learned, with your approval. Read only."
    static let noBrain = "No brain yet. It starts with the first thing you approve."
    static let stale = "Stale"
    static let staleHelp = "Unchanged for 90 days or more. It may be out of date."
    static let notChanged = "Never changed"
    static let noTools = "No tools"
    static let reveal = "Reveal in Finder"
    static let noDrones = "No drone packs in this build."
    static func lastChanged(_ date: String) -> String { "Last changed \(date)" }
    static func tools(_ count: Int) -> String { count == 0 ? noTools : (count == 1 ? "1 tool" : "\(count) tools") }
    static func proposedBy(_ name: String, _ date: String) -> String { "\(name), \(date)" }
    static func truncated(_ limit: Int) -> String { "Showing the first \(limit) characters. Reveal the folder to read the rest." }
    static func failed(_ error: Error) -> String { "That did not work: \(error)" }

    static let fields: [(title: String, keyPath: WritableKeyPath<AboutYou, String>, prompt: String)] = [
        ("Role", \.role, "What you do"),
        ("Business", \.business, "What your business does"),
        ("Audience", \.audience, "Who you serve"),
        ("Tools", \.tools, "The tools you use"),
        ("Tone", \.tone, "How you like things written"),
        ("Things never to do", \.neverDo, "Lines a drone must never cross"),
    ]

    /// The fixed strings, for checks.
    static var all: [String] {
        [aboutHeader, aboutCaption, save, saved, pendingHeader, pendingEmpty, pendingCaption, approve, reject,
         approved, rejected, brainsHeader, brainsCaption, noBrain, stale, staleHelp, notChanged, noTools, reveal,
         noDrones, lastChanged("2026-01-01"), tools(0), tools(1), tools(5), truncated(1), proposedBy("A", "B")]
            + fields.flatMap { [$0.title, $0.prompt] }
    }
}

/// The pending-proposals count for the Drones row in the Settings sidebar.
@MainActor
final class DronesPendingBadge: ObservableObject {
    static let shared = DronesPendingBadge()
    @Published var count = 0
    func refresh(store: DroneContextStore = DronesSettingsModel.liveStore()) {
        count = store.pendingProposals().count
    }
}

@MainActor
final class DronesSettingsModel: ObservableObject {
    struct PendingRow: Identifiable, Equatable {
        let id: String
        let drone: String
        let droneName: String
        let date: String
        let text: String
    }

    struct DroneRow: Identifiable, Equatable {
        let id: String
        let name: String
        let brain: String
        let truncated: Bool
        let isStale: Bool
        let lastChanged: Date?
        let toolCount: Int
        let folder: URL?
    }

    static let brainDisplayLimit = 20_000

    @Published var about = AboutYou()
    @Published private(set) var pending: [PendingRow] = []
    @Published private(set) var drones: [DroneRow] = []
    @Published var aboutNote: String?
    @Published var pendingNote: String?

    let store: DroneContextStore
    private let catalog: ToolkitCatalog?
    private let displayName: (String) -> String
    private let onChange: ((Int) -> Void)?

    /// - Parameters:
    ///   - store: the context store. Tests pass one rooted in a temporary folder.
    ///   - catalog: the toolkit catalog; drones with a pack get a brain row.
    ///   - displayName: the drone's name from cast.json.
    ///   - onChange: called with the pending count after every reload.
    init(store: DroneContextStore, catalog: ToolkitCatalog?,
         displayName: @escaping (String) -> String = DronesSettingsModel.castName,
         onChange: ((Int) -> Void)? = nil) {
        self.store = store
        self.catalog = catalog
        self.displayName = displayName
        self.onChange = onChange
    }

    nonisolated static func liveStore() -> DroneContextStore {
        DroneContextStore(knownDrones: Set(DroneRegistry.categories))
    }

    /// The cast.json name, or the folder name when the cast has no such drone.
    nonisolated static func castName(_ drone: String) -> String {
        DroneRegistry.categories.contains(drone) ? DroneRegistry.speaker(for: drone).name : drone.capitalized
    }

    /// Drones with a pack in toolkits.json, in catalog order, with their tool counts summed.
    var packDrones: [(drone: String, tools: Int)] {
        var order: [String] = []
        var tools: [String: Int] = [:]
        for kit in catalog?.toolkits ?? [] where !kit.pack.isEmpty {
            if tools[kit.drone] == nil { order.append(kit.drone) }
            tools[kit.drone, default: 0] += kit.tools.count
        }
        return order.map { ($0, tools[$0] ?? 0) }
    }

    func reload() {
        about = store.readAboutYou()
        reloadPending()
        reloadDrones()
    }

    func reloadPending() {
        pending = store.pendingProposals().map {
            PendingRow(id: $0.id, drone: $0.drone, droneName: displayName($0.drone), date: $0.date, text: $0.text)
        }
        onChange?(pending.count)
    }

    func reloadDrones() {
        drones = packDrones.map { entry in
            let brain = (try? store.brain(for: entry.drone)) ?? ""
            let cut = brain.count > Self.brainDisplayLimit
            return DroneRow(id: entry.drone, name: displayName(entry.drone),
                            brain: cut ? String(brain.prefix(Self.brainDisplayLimit)) : brain, truncated: cut,
                            isStale: (try? store.isBrainStale(entry.drone)) ?? false,
                            lastChanged: (try? store.brainLastChanged(entry.drone)) ?? nil,
                            toolCount: entry.tools, folder: try? store.droneFolder(entry.drone))
        }
    }

    func saveAboutYou() {
        do { try store.writeAboutYou(about); aboutNote = DronesCopy.saved }
        catch { aboutNote = DronesCopy.failed(error) }
        about = store.readAboutYou()
    }

    func approve(_ row: PendingRow) {
        do { try store.approve(id: row.id, drone: row.drone); pendingNote = DronesCopy.approved }
        catch { pendingNote = DronesCopy.failed(error) }
        reloadPending()
        reloadDrones()
    }

    func reject(_ row: PendingRow) {
        do { try store.reject(id: row.id, drone: row.drone); pendingNote = DronesCopy.rejected }
        catch { pendingNote = DronesCopy.failed(error) }
        reloadPending()
        reloadDrones()
    }

    nonisolated static func dayString(_ date: Date?) -> String {
        guard let date else { return DronesCopy.notChanged }
        return DronesCopy.lastChanged(date.formatted(date: .abbreviated, time: .omitted))
    }

    /// Opens the drone's folder in Finder, creating it (and its knowledge folder) first.
    func reveal(_ row: DroneRow) {
        guard let folder = row.folder else { return }
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("knowledge", isDirectory: true),
                                                 withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}

struct DronesSettingsView: View {
    @StateObject private var model = DronesSettingsModel(
        store: DronesSettingsModel.liveStore(), catalog: ToolkitCatalog.bundled(),
        onChange: { count in DronesPendingBadge.shared.count = count })

    var body: some View {
        Form {
            aboutSection
            pendingSection
            brainsSection
        }
        .formStyle(.grouped)
        .onAppear { model.reload() }
    }

    private var aboutSection: some View {
        Section {
            ForEach(DronesCopy.fields, id: \.title) { field in
                TextField(field.title, text: Binding(get: { model.about[keyPath: field.keyPath] },
                                                     set: { model.about[keyPath: field.keyPath] = $0 }),
                          prompt: Text(field.prompt), axis: .vertical)
                    .lineLimit(1...4)
            }
            HStack {
                EventButton(id: "Drones.about.save", surface: "settings", DronesCopy.save) { model.saveAboutYou() }
                Spacer()
                if let note = model.aboutNote {
                    Text(verbatim: note).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        } header: {
            Text(DronesCopy.aboutHeader)
        } footer: {
            Text(DronesCopy.aboutCaption).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    private var pendingSection: some View {
        Section {
            if model.pending.isEmpty {
                Text(DronesCopy.pendingEmpty).foregroundStyle(DesignTokens.textSecondary)
            }
            ForEach(model.pending) { row in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: DronesCopy.proposedBy(row.droneName, row.date))
                        .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    // Verbatim: a proposal is shown as plain text, never rendered as markdown or links.
                    Text(verbatim: row.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        EventButton(id: "Drones.pending.approve", surface: "settings", DronesCopy.approve) { model.approve(row) }
                        EventButton(id: "Drones.pending.reject", surface: "settings", DronesCopy.reject) { model.reject(row) }
                    }
                }
                .padding(.vertical, 2)
            }
            if let note = model.pendingNote {
                Text(verbatim: note).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            }
        } header: {
            Text(DronesCopy.pendingHeader)
        } footer: {
            Text(DronesCopy.pendingCaption).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    private var brainsSection: some View {
        Section {
            if model.drones.isEmpty {
                Text(DronesCopy.noDrones).foregroundStyle(DesignTokens.textSecondary)
            }
            ForEach(model.drones) { row in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView {
                            Text(verbatim: row.brain.isEmpty ? DronesCopy.noBrain : row.brain)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        .frame(height: 160)
                        .background(DesignTokens.surface)
                        if row.truncated {
                            Text(verbatim: DronesCopy.truncated(DronesSettingsModel.brainDisplayLimit))
                                .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                        }
                        HStack {
                            Text(verbatim: row.folder?.path ?? "")
                                .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                            EventButton(id: "Drones.brain.reveal.\(row.id)", surface: "settings", DronesCopy.reveal) { model.reveal(row) }
                                .disabled(row.folder == nil)
                        }
                    }
                } label: {
                    HStack {
                        Text(verbatim: row.name)
                        if row.isStale {
                            Text(DronesCopy.stale).font(.caption.bold()).foregroundStyle(DesignTokens.warning)
                                .help(DronesCopy.staleHelp)
                        }
                        Spacer()
                        Text(verbatim: DronesCopy.tools(row.toolCount))
                            .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        Text(verbatim: DronesSettingsModel.dayString(row.lastChanged))
                            .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    }
                }
            }
        } header: {
            Text(DronesCopy.brainsHeader)
        } footer: {
            Text(DronesCopy.brainsCaption).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
        }
    }
}
